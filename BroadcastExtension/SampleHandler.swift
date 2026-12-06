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

    // 僅在 networkQueue 上存取
    private var reconnectWorkItem: DispatchWorkItem?
    private var reconnectDelay: TimeInterval = SampleHandler.initialReconnectDelay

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
        activeConnection?.cancel()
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
            let needsConnect = self.stateLock.withLock { self.isBroadcastActive && self.activeConnection == nil }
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
            let conn = activeConnection
            activeConnection = nil
            let obs = stopObserver
            stopObserver = nil
            return (conn, obs)
        }
        oldObserver?.invalidate()
        oldConn?.stateUpdateHandler = nil
        oldConn?.cancel()

        networkQueue.async { [weak self] in
            self?.reconnectWorkItem?.cancel()
            self?.reconnectWorkItem = nil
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
        // 定期檢查 App Group 停止旗標（每 ~0.4 秒一次，避免在音訊回呼高頻存取 UserDefaults）
        let flagCheckTarget: TimeInterval? = stateLock.withLock {
            guard isBroadcastActive, !didRequestFinish else { return nil }
            let now = CFAbsoluteTimeGetCurrent()
            if now - lastAppGroupFlagCheck >= 0.40 {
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

        // 尚未連線或傳送佇列已滿時直接丟棄，不轉換也不堆積記憶體（避免超過 50MB 上限）
        let conn: NWConnection? = stateLock.withLock {
            guard isBroadcastActive, !isPaused, isReady,
                  inFlightSends < Self.maxInFlightSends,
                  let activeConnection else { return nil }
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

        let shouldConnect = stateLock.withLock { isBroadcastActive }
        guard shouldConnect else { return }

        let previousConn: NWConnection? = stateLock.withLock {
            let prev = activeConnection
            activeConnection = nil
            isReady = false
            inFlightSends = 0
            return prev
        }
        previousConn?.stateUpdateHandler = nil
        previousConn?.cancel()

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
        conn.receive(minimumIncompleteLength: 1, maximumLength: 64) { [weak self, weak conn] data, _, isComplete, error in
            guard let self, let conn else { return }
            let isCurrent = self.stateLock.withLock { self.activeConnection === conn && self.isBroadcastActive }
            guard isCurrent else { return }

            if let data, !data.isEmpty, data.range(of: BroadcastIPC.socketStopCommand) != nil {
                self.handleHostStopRequest(source: "socket")
                return
            }
            if error != nil || isComplete {
                return
            }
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

        logger.info("Host requested broadcast stop (source=\(source, privacy: .public))")
        oldObserver?.invalidate()
        oldConn?.stateUpdateHandler = nil
        oldConn?.cancel()

        networkQueue.async { [weak self] in
            self?.reconnectWorkItem?.cancel()
            self?.reconnectWorkItem = nil
        }

        let stopError = NSError(
            domain: "com.will095614.LiveSub.Broadcast",
            code: 0,
            userInfo: [
                NSLocalizedDescriptionKey: "LiveSub 已停止即時字幕",
                NSLocalizedFailureReasonErrorKey: "使用者已停止即時字幕翻譯",
            ]
        )
        DispatchQueue.main.async { [weak self] in
            self?.finishBroadcastWithError(stopError)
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
            stateLock.withLock {
                if activeConnection === conn {
                    isReady = false
                    inFlightSends = 0
                    activeConnection = nil
                }
            }
            conn.stateUpdateHandler = nil
            conn.cancel()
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
        let shouldReconnect: Bool = stateLock.withLock {
            guard activeConnection === conn else { return false }
            isReady = false
            inFlightSends = 0
            activeConnection = nil
            return isBroadcastActive
        }
        guard shouldReconnect else { return }
        conn.stateUpdateHandler = nil
        conn.cancel()
        scheduleReconnectOnNetworkQueue()
    }

    private func scheduleReconnectOnNetworkQueue() {
        let active = stateLock.withLock { isBroadcastActive }
        guard active else { return }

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

        let frameCount = AVAudioFrameCount(CMSampleBufferGetNumSamples(sb))
        guard frameCount > 0 else { return nil }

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

            let pcmBytes = Int(outBuffer.frameLength) * MemoryLayout<Int16>.size
            guard pcmBytes > 0 else { return nil }

            var packet = Data(count: 4 + pcmBytes)
            var lenBE = UInt32(pcmBytes).bigEndian
            packet.withUnsafeMutableBytes { dstRaw in
                guard let base = dstRaw.baseAddress else { return }
                withUnsafeBytes(of: &lenBE) { headerBytes in
                    if let headerBase = headerBytes.baseAddress {
                        memcpy(base, headerBase, 4)
                    }
                }
                memcpy(base.advanced(by: 4), channelData[0], pcmBytes)
            }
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
