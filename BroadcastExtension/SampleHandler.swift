import ReplayKit
import AVFoundation
import Foundation
import Network
import OSLog

/// Broadcast Upload Extension：只負責把系統音訊轉成 16kHz mono PCM 送給主 App。
/// 記憶體上限 50MB —— 不保留 frame、不做辨識，斷線或背壓時直接丟棄封包避免記憶體堆積。
final class SampleHandler: RPBroadcastSampleHandler {
    private static let initialReconnectDelay: TimeInterval = 0.30
    private static let maxReconnectDelay: TimeInterval = 3.0
    private static let maxInFlightSends = 8
    private static let maxReusableFrameCount: AVAudioFrameCount = 96_000 // 上限 ~2 秒 @ 48kHz，防止異常大緩衝區常駐記憶體
    private static let appGroupFlagCheckInterval: CFAbsoluteTime = 0.25
    private static let audioLogHeartbeatInterval: CFAbsoluteTime = 10.0
    private static let maxControlBufferBytes = 64
    private static let loopbackPort: NWEndpoint.Port = 8765

    private let logger = Logger(subsystem: "com.will095614.LiveSub.Broadcast", category: "SampleHandler")
    private let networkQueue = DispatchQueue(label: "com.will095614.LiveSub.Broadcast.net", qos: .userInitiated)
    private let stateLock = NSLock()
    private let audioLock = NSLock()

    // 受 stateLock 保護
    private var isBroadcastActive = false
    private var isPaused = false
    private var isReady = false
    private var inFlightSends = 0
    private var activeConnection: NWConnection?
    private var broadcastStartTimestamp: TimeInterval = 0
    private var didRequestFinish = false
    private var lastAppGroupFlagCheck: CFAbsoluteTime = 0
    private var stopObserver: BroadcastIPC.DarwinStopObserver?
    private var sentAudioFrames: UInt64 = 0
    private var droppedAudioFrames: UInt64 = 0
    private var lastAudioHeartbeat: CFAbsoluteTime = 0

    // 僅在 networkQueue 上存取
    private var reconnectWorkItem: DispatchWorkItem?
    private var reconnectDelay: TimeInterval = SampleHandler.initialReconnectDelay
    private var controlReceiveBuffer = Data()

    // 受 audioLock 保護（重用緩衝區與轉換器，避免每秒數十次堆積分配）
    private var converter: AVAudioConverter?
    private var sourceFormat: AVAudioFormat?
    private var lastNativeASBD: AudioStreamBasicDescription?
    private var reusableSrcBuffer: AVAudioPCMBuffer?
    private var reusableOutBuffer: AVAudioPCMBuffer?
    private var reusableABLMemory: UnsafeMutableRawPointer?
    private var reusableABLCapacity = 0

    private let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16,
        sampleRate: 16000,
        channels: 1,
        interleaved: true
    )!

    deinit {
        stopObserver?.invalidate()
        stopObserver = nil
        activeConnection?.stateUpdateHandler = nil
        activeConnection?.forceCancel()
        reconnectWorkItem?.cancel()
        reusableABLMemory?.deallocate()
    }

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        logger.info("Broadcast started")
        let startTime = Date().timeIntervalSince1970
        let observer = BroadcastIPC.DarwinStopObserver { [weak self] in
            self?.handleHostStopRequest(source: "darwin")
        }
        let previousObserver: BroadcastIPC.DarwinStopObserver? = stateLock.withLock {
            let prev = stopObserver
            stopObserver = observer
            broadcastStartTimestamp = startTime
            didRequestFinish = false
            lastAppGroupFlagCheck = 0
            isBroadcastActive = true
            isPaused = false
            isReady = false
            inFlightSends = 0
            sentAudioFrames = 0
            droppedAudioFrames = 0
            lastAudioHeartbeat = 0
            return prev
        }
        previousObserver?.invalidate()

        if BroadcastIPC.isStopRequested(since: startTime) {
            handleHostStopRequest(source: "appGroup-start")
            return
        }

        networkQueue.async { [weak self] in
            guard let self else { return }
            self.reconnectDelay = Self.initialReconnectDelay
            self.connectOnNetworkQueue()
        }
    }

    override func broadcastPaused() {
        logger.info("Broadcast paused")
        stateLock.withLock {
            isPaused = true
        }
    }

    override func broadcastResumed() {
        logger.info("Broadcast resumed")
        audioLock.withLock {
            converter?.reset()
        }
        stateLock.withLock {
            isPaused = false
        }
        networkQueue.async { [weak self] in
            guard let self else { return }
            let needsConnect = self.stateLock.withLock {
                self.isBroadcastActive && !self.didRequestFinish && self.activeConnection == nil
            }
            if needsConnect && self.reconnectWorkItem == nil {
                self.reconnectDelay = Self.initialReconnectDelay
                self.connectOnNetworkQueue()
            }
        }
    }

    override func broadcastFinished() {
        logger.info("Broadcast finished")
        let (oldConn, oldObserver): (NWConnection?, BroadcastIPC.DarwinStopObserver?) = stateLock.withLock {
            isBroadcastActive = false
            isPaused = false
            isReady = false
            inFlightSends = 0
            didRequestFinish = false
            broadcastStartTimestamp = 0
            lastAppGroupFlagCheck = 0
            let conn = activeConnection
            activeConnection = nil
            let obs = stopObserver
            stopObserver = nil
            return (conn, obs)
        }
        oldObserver?.invalidate()
        oldConn?.stateUpdateHandler = nil
        oldConn?.forceCancel()

        networkQueue.async { [weak self] in
            self?.reconnectWorkItem?.cancel()
            self?.reconnectWorkItem = nil
            self?.controlReceiveBuffer.removeAll(keepingCapacity: false)
        }

        audioLock.withLock {
            converter = nil
            sourceFormat = nil
            lastNativeASBD = nil
            reusableSrcBuffer = nil
            reusableOutBuffer = nil
            reusableABLMemory?.deallocate()
            reusableABLMemory = nil
            reusableABLCapacity = 0
        }
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer,
                                      with sampleBufferType: RPSampleBufferType) {
        // 備援通道：於所有 sample buffer（含視訊幀，靜音期間同樣生效）以 0.25s 節流檢查 App Group 停止旗標。
        let now = CFAbsoluteTimeGetCurrent()
        let flagCheckTarget: TimeInterval? = stateLock.withLock {
            guard isBroadcastActive, !didRequestFinish else { return nil }
            if now - lastAppGroupFlagCheck >= Self.appGroupFlagCheckInterval {
                lastAppGroupFlagCheck = now
                return broadcastStartTimestamp
            }
            return nil
        }
        if let startTimestamp = flagCheckTarget, BroadcastIPC.isStopRequested(since: startTimestamp) {
            handleHostStopRequest(source: "appGroup")
            return
        }

        guard sampleBufferType == .audioApp else { return }

        // 尚未連線、已收到停止訊號或傳送佇列已滿時直接丟棄，不堆積記憶體（避免超過 50MB 上限）
        let conn: NWConnection? = stateLock.withLock {
            guard isBroadcastActive, !didRequestFinish, !isPaused, isReady,
                  let activeConnection else { return nil }
            guard inFlightSends < Self.maxInFlightSends else {
                droppedAudioFrames &+= 1
                return nil
            }
            inFlightSends += 1
            return activeConnection
        }
        guard let conn else { return }

        let packet: Data? = autoreleasepool {
            convertToFramedPCM16(sampleBuffer)
        }
        guard let packet else {
            releaseSendSlot(for: conn)
            return
        }

        let logSnapshot: (isFirst: Bool, sent: UInt64, dropped: UInt64, packetBytes: Int)? = stateLock.withLock {
            sentAudioFrames &+= 1
            if sentAudioFrames == 1 {
                lastAudioHeartbeat = now
                return (true, sentAudioFrames, droppedAudioFrames, packet.count)
            }
            if now - lastAudioHeartbeat >= Self.audioLogHeartbeatInterval {
                lastAudioHeartbeat = now
                return (false, sentAudioFrames, droppedAudioFrames, packet.count)
            }
            return nil
        }
        if let snap = logSnapshot {
            if snap.isFirst {
                logger.info("Broadcast pipeline: first audio frame queued to host (bytes=\(snap.packetBytes))")
            } else {
                logger.info("Broadcast pipeline: audio frames flowing (sent=\(snap.sent), dropped=\(snap.dropped), lastBytes=\(snap.packetBytes))")
            }
        }

        conn.send(content: packet, completion: .contentProcessed { [weak self, weak conn] error in
            guard let self, let conn else { return }
            self.releaseSendSlot(for: conn)
            if let error {
                self.logger.notice("Socket send failed: \(error.localizedDescription, privacy: .public)")
                self.handleSendFailureOnNetworkQueue(conn)
            }
        })
    }

    // MARK: - Network Lifecycle (networkQueue)

    private func connectOnNetworkQueue() {
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil

        let (shouldConnect, startTimestamp): (Bool, TimeInterval) = stateLock.withLock {
            (isBroadcastActive && !didRequestFinish, broadcastStartTimestamp)
        }
        guard shouldConnect else { return }
        if BroadcastIPC.isStopRequested(since: startTimestamp) {
            handleHostStopRequest(source: "appGroup-reconnect")
            return
        }

        let previousConn: NWConnection? = stateLock.withLock {
            let prev = activeConnection
            activeConnection = nil
            isReady = false
            inFlightSends = 0
            return prev
        }
        previousConn?.stateUpdateHandler = nil
        previousConn?.cancel()
        controlReceiveBuffer.removeAll(keepingCapacity: true)

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.enableKeepalive = true
        tcpOptions.keepaliveIdle = 10
        tcpOptions.keepaliveInterval = 5
        tcpOptions.keepaliveCount = 3
        let params = NWParameters(tls: nil, tcp: tcpOptions)
        let conn = NWConnection(host: .ipv4(.loopback), port: Self.loopbackPort, using: params)

        stateLock.withLock {
            activeConnection = conn
            isReady = false
            inFlightSends = 0
        }

        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self, let conn else { return }
            self.handleConnectionStateOnNetworkQueue(conn, state: state)
        }
        conn.start(queue: networkQueue)
        startControlReceiveLoopOnNetworkQueue(conn)
    }

    private func startControlReceiveLoopOnNetworkQueue(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: Self.maxControlBufferBytes) { [weak self, weak conn] data, _, isComplete, error in
            guard let self, let conn else { return }

            // 注意：即使先前 send 失敗已清空 activeConnection，只要廣播仍處於啟動狀態且未結束，
            // 仍必須檢查剛抵達的 "STOP" 控制指令，避免 TCP 關閉競態丟棄停止訊號。
            let (stillActive, isCurrentConn, startTimestamp): (Bool, Bool, TimeInterval) = self.stateLock.withLock {
                (
                    self.isBroadcastActive && !self.didRequestFinish,
                    self.activeConnection === conn,
                    self.broadcastStartTimestamp
                )
            }
            guard stillActive else { return }

            if let data, !data.isEmpty {
                self.controlReceiveBuffer.append(data)
                if self.controlReceiveBuffer.count > Self.maxControlBufferBytes {
                    self.controlReceiveBuffer.removeFirst(self.controlReceiveBuffer.count - Self.maxControlBufferBytes)
                }
                if self.controlReceiveBuffer.range(of: BroadcastIPC.socketStopCommand) != nil {
                    self.controlReceiveBuffer.removeAll(keepingCapacity: false)
                    self.handleHostStopRequest(source: "socket")
                    return
                }
            }

            if error != nil || isComplete {
                if BroadcastIPC.isStopRequested(since: startTimestamp) {
                    self.handleHostStopRequest(source: "appGroup-eof")
                }
                return
            }

            guard isCurrentConn else { return }
            self.startControlReceiveLoopOnNetworkQueue(conn)
        }
    }

    private func handleHostStopRequest(source: String) {
        let (shouldFinish, oldConn, oldObserver): (Bool, NWConnection?, BroadcastIPC.DarwinStopObserver?) = stateLock.withLock {
            guard isBroadcastActive, !didRequestFinish else { return (false, nil, nil) }
            didRequestFinish = true
            isBroadcastActive = false
            isPaused = false
            isReady = false
            inFlightSends = 0
            let conn = activeConnection
            activeConnection = nil
            let obs = stopObserver
            stopObserver = nil
            return (true, conn, obs)
        }
        guard shouldFinish else { return }

        logger.info("Host requested broadcast stop (source=\(source, privacy: .public)); finishing immediately")

        // 立刻強制關閉 socket，不等待 TCP 優雅結束或進行中音訊封包。
        oldConn?.stateUpdateHandler = nil
        oldConn?.forceCancel()

        oldObserver?.invalidate()
        networkQueue.async { [weak self] in
            self?.reconnectWorkItem?.cancel()
            self?.reconnectWorkItem = nil
            self?.controlReceiveBuffer.removeAll(keepingCapacity: false)
        }

        // 在主執行緒立刻呼叫 finishBroadcastWithError（零 sleep／零輪詢延遲），確保 ReplayKit 立即結束並保留既有文字。
        let stopError = NSError(
            domain: "com.will095614.LiveSub.Broadcast",
            code: 0,
            userInfo: [
                NSLocalizedDescriptionKey: "LiveSub 已停止即時字幕",
                NSLocalizedFailureReasonErrorKey: "使用者已停止即時字幕翻譯",
            ]
        )
        if Thread.isMainThread {
            finishBroadcastWithError(stopError)
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.finishBroadcastWithError(stopError)
            }
        }
    }

    private func handleConnectionStateOnNetworkQueue(_ conn: NWConnection, state: NWConnection.State) {
        let isCurrent = stateLock.withLock { activeConnection === conn }
        guard isCurrent else { return }

        switch state {
        case .ready:
            logger.info("Connected to LiveSub host app")
            reconnectDelay = Self.initialReconnectDelay
            stateLock.withLock {
                if activeConnection === conn {
                    isReady = true
                    inFlightSends = 0
                }
            }
        case .waiting(let error), .failed(let error):
            // Loopback 127.0.0.1 在主 App 未監聽時會進 .waiting(ECONNREFUSED) 且不會自動重試，
            // 必須取消並排程重連，同時釋放任何未送出的緩衝區。
            logger.notice("Connection unavailable (\(error.localizedDescription, privacy: .public)); scheduling reconnect")
            let startTimestamp: TimeInterval = stateLock.withLock {
                if activeConnection === conn {
                    isReady = false
                    inFlightSends = 0
                    activeConnection = nil
                }
                return broadcastStartTimestamp
            }
            conn.stateUpdateHandler = nil
            conn.cancel()
            if BroadcastIPC.isStopRequested(since: startTimestamp) {
                handleHostStopRequest(source: "appGroup-disconnect")
                return
            }
            scheduleReconnectOnNetworkQueue()
        case .cancelled:
            stateLock.withLock {
                if activeConnection === conn {
                    isReady = false
                    inFlightSends = 0
                    activeConnection = nil
                }
            }
        default:
            break
        }
    }

    private func handleSendFailureOnNetworkQueue(_ conn: NWConnection) {
        let (shouldReconnect, startTimestamp): (Bool, TimeInterval) = stateLock.withLock {
            guard activeConnection === conn else { return (false, broadcastStartTimestamp) }
            isReady = false
            inFlightSends = 0
            activeConnection = nil
            return (isBroadcastActive && !didRequestFinish, broadcastStartTimestamp)
        }
        guard shouldReconnect else { return }
        if BroadcastIPC.isStopRequested(since: startTimestamp) {
            handleHostStopRequest(source: "appGroup-sendFail")
            return
        }
        conn.stateUpdateHandler = nil
        // 使用優雅 cancel（而非 forceCancel），讓尚未被讀取的 "STOP" 控制封包仍有機會送達 receive 回呼。
        conn.cancel()
        scheduleReconnectOnNetworkQueue()
    }

    private func scheduleReconnectOnNetworkQueue() {
        let (active, startTimestamp): (Bool, TimeInterval) = stateLock.withLock {
            (isBroadcastActive && !didRequestFinish, broadcastStartTimestamp)
        }
        guard active else { return }
        if BroadcastIPC.isStopRequested(since: startTimestamp) {
            handleHostStopRequest(source: "appGroup-retry")
            return
        }

        reconnectWorkItem?.cancel()
        let delay = reconnectDelay
        reconnectDelay = min(reconnectDelay * 1.6, Self.maxReconnectDelay)

        let item = DispatchWorkItem { [weak self] in
            self?.connectOnNetworkQueue()
        }
        reconnectWorkItem = item
        networkQueue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func releaseSendSlot(for conn: NWConnection) {
        stateLock.withLock {
            if activeConnection === conn, inFlightSends > 0 {
                inFlightSends -= 1
            }
        }
    }

    // MARK: - Audio Conversion (single-allocation framed output)

    /// 將系統音訊轉換為 16kHz mono Int16 PCM，並直接封裝為「4-byte big-endian 長度 + PCM」單次配置封包。
    private func convertToFramedPCM16(_ sb: CMSampleBuffer) -> Data? {
        guard let fmtDesc = CMSampleBufferGetFormatDescription(sb),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(fmtDesc) else { return nil }

        let asbd = asbdPtr.pointee
        guard asbd.mFormatID == kAudioFormatLinearPCM, asbd.mSampleRate > 0 else { return nil }

        let isBigEndian = (asbd.mFormatFlags & kAudioFormatFlagIsBigEndian) != 0
        var nativeASBD = asbd
        if isBigEndian {
            nativeASBD.mFormatFlags &= ~kAudioFormatFlagIsBigEndian
        }

        let rawNumSamples = CMSampleBufferGetNumSamples(sb)
        guard rawNumSamples > 0, rawNumSamples <= Int(Self.maxReusableFrameCount) else { return nil }
        let frameCount = AVAudioFrameCount(rawNumSamples)

        // 先查詢 AudioBufferList 實際所需大小，正確支援多聲道 / non-interleaved 音訊
        var neededSize = 0
        let sizeStatus = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sb,
            bufferListSizeNeededOut: &neededSize,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: UInt32(kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment),
            blockBufferOut: nil
        )
        guard sizeStatus == noErr, neededSize > 0 else { return nil }

        return audioLock.withLock {
            let ablMemory: UnsafeMutableRawPointer
            if let existing = reusableABLMemory, reusableABLCapacity >= neededSize {
                ablMemory = existing
            } else {
                reusableABLMemory?.deallocate()
                let allocSize = max(neededSize, 128)
                let allocated = UnsafeMutableRawPointer.allocate(
                    byteCount: allocSize,
                    alignment: MemoryLayout<AudioBufferList>.alignment
                )
                reusableABLMemory = allocated
                reusableABLCapacity = allocSize
                ablMemory = allocated
            }
            let ablPtr = ablMemory.bindMemory(to: AudioBufferList.self, capacity: 1)

            var blockBuffer: CMBlockBuffer?
            let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
                sb,
                bufferListSizeNeededOut: nil,
                bufferListOut: ablPtr,
                bufferListSize: neededSize,
                blockBufferAllocator: kCFAllocatorDefault,
                blockBufferMemoryAllocator: kCFAllocatorDefault,
                flags: UInt32(kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment),
                blockBufferOut: &blockBuffer
            )
            guard status == noErr, let retainedBlock = blockBuffer else { return nil }

            let srcFormat: AVAudioFormat
            if let cached = sourceFormat,
               let cachedASBD = lastNativeASBD,
               Self.asbdEquals(cachedASBD, nativeASBD) {
                srcFormat = cached
            } else {
                guard let created = AVAudioFormat(streamDescription: &nativeASBD) else { return nil }
                sourceFormat = created
                lastNativeASBD = nativeASBD
                converter = AVAudioConverter(from: created, to: targetFormat)
                reusableSrcBuffer = nil
                srcFormat = created
                logger.info("Broadcast pipeline: audio format \(Int(nativeASBD.mSampleRate))Hz \(nativeASBD.mChannelsPerFrame)ch \(nativeASBD.mBitsPerChannel)bit bigEndian=\(isBigEndian)")
            }

            if converter == nil {
                converter = AVAudioConverter(from: srcFormat, to: targetFormat)
            }
            guard let converter else { return nil }

            let srcBuffer: AVAudioPCMBuffer
            if let existing = reusableSrcBuffer, existing.frameCapacity >= frameCount {
                srcBuffer = existing
            } else if let created = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: frameCount) {
                reusableSrcBuffer = created
                srcBuffer = created
            } else {
                return nil
            }
            srcBuffer.frameLength = frameCount

            withExtendedLifetime(retainedBlock) {
                let dstABL = UnsafeMutableAudioBufferListPointer(srcBuffer.mutableAudioBufferList)
                let srcABL = UnsafeMutableAudioBufferListPointer(ablPtr)
                let bufferCount = min(dstABL.count, srcABL.count)
                for i in 0..<bufferCount {
                    guard let dst = dstABL[i].mData, let src = srcABL[i].mData else { continue }
                    let copyBytes = min(Int(dstABL[i].mDataByteSize), Int(srcABL[i].mDataByteSize))
                    guard copyBytes > 0 else { continue }
                    if isBigEndian && asbd.mBitsPerChannel == 16 {
                        let sampleCount = copyBytes / 2
                        let rawSrc = UnsafeRawPointer(src)
                        for s in 0..<sampleCount {
                            let swapped = rawSrc.loadUnaligned(fromByteOffset: s * 2, as: UInt16.self).byteSwapped
                            dst.storeBytes(of: swapped, toByteOffset: s * 2, as: UInt16.self)
                        }
                    } else if isBigEndian && asbd.mBitsPerChannel == 32 {
                        let sampleCount = copyBytes / 4
                        let rawSrc = UnsafeRawPointer(src)
                        for s in 0..<sampleCount {
                            let swapped = rawSrc.loadUnaligned(fromByteOffset: s * 4, as: UInt32.self).byteSwapped
                            dst.storeBytes(of: swapped, toByteOffset: s * 4, as: UInt32.self)
                        }
                    } else {
                        memcpy(dst, src, copyBytes)
                    }
                    dstABL[i].mDataByteSize = UInt32(copyBytes)
                }
            }

            let ratio = targetFormat.sampleRate / srcFormat.sampleRate
            let outCapacity = AVAudioFrameCount(ceil(Double(frameCount) * ratio)) + 1024
            let outBuffer: AVAudioPCMBuffer
            if let existing = reusableOutBuffer, existing.frameCapacity >= outCapacity {
                outBuffer = existing
            } else if let created = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) {
                reusableOutBuffer = created
                outBuffer = created
            } else {
                return nil
            }
            outBuffer.frameLength = 0

            var error: NSError?
            var consumed = false
            let convertStatus = converter.convert(to: outBuffer, error: &error) { _, outStatus in
                if consumed {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                consumed = true
                outStatus.pointee = .haveData
                return srcBuffer
            }
            guard convertStatus != .error, error == nil, outBuffer.frameLength > 0,
                  let channelData = outBuffer.int16ChannelData else { return nil }

            let sampleCount = Int(outBuffer.frameLength)
            let pcmBytes = sampleCount * MemoryLayout<Int16>.size
            guard pcmBytes > 0 else { return nil }

            // 單次配置且不預先清零：直接寫入 4-byte big-endian 長度與 Int16 PCM 資料。
            var packet = Data(capacity: 4 + pcmBytes)
            var lenBE = UInt32(pcmBytes).bigEndian
            withUnsafeBytes(of: &lenBE) { headerBytes in
                packet.append(contentsOf: headerBytes)
            }
            packet.append(UnsafeBufferPointer(start: channelData[0], count: sampleCount))
            return packet
        }
    }

    private static func asbdEquals(_ a: AudioStreamBasicDescription, _ b: AudioStreamBasicDescription) -> Bool {
        a.mSampleRate == b.mSampleRate
            && a.mFormatID == b.mFormatID
            && a.mFormatFlags == b.mFormatFlags
            && a.mBytesPerPacket == b.mBytesPerPacket
            && a.mFramesPerPacket == b.mFramesPerPacket
            && a.mBytesPerFrame == b.mBytesPerFrame
            && a.mChannelsPerFrame == b.mChannelsPerFrame
            && a.mBitsPerChannel == b.mBitsPerChannel
    }
}
