import ReplayKit
import AVFoundation
import Foundation
import Network

/// Broadcast Upload Extension：只負責把系統音訊轉成 16kHz mono PCM 送給主 App。
/// 記憶體上限 50MB —— 不保留 frame、不做辨識，斷線或背壓時直接丟棄封包避免記憶體堆積。
final class SampleHandler: RPBroadcastSampleHandler {
    private let networkQueue = DispatchQueue(label: "com.will095614.LiveSub.Broadcast.net", qos: .userInitiated)
    private let stateLock = NSLock()
    private let audioLock = NSLock()

    // 受 stateLock 保護
    private var isBroadcastActive = false
    private var isPaused = false
    private var isReady = false
    private var inFlightSends = 0
    private var activeConnection: NWConnection?
    private let maxInFlightSends = 8

    // 僅在 networkQueue 上存取
    private var reconnectWorkItem: DispatchWorkItem?
    private var reconnectDelay: TimeInterval = 1.0

    // 受 audioLock 保護
    private var converter: AVAudioConverter?
    private var sourceFormat: AVAudioFormat?
    private var reusableSrcBuffer: AVAudioPCMBuffer?
    private var reusableOutBuffer: AVAudioPCMBuffer?

    private let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16,
        sampleRate: 16000,
        channels: 1,
        interleaved: true
    )!

    deinit {
        activeConnection?.stateUpdateHandler = nil
        activeConnection?.cancel()
        reconnectWorkItem?.cancel()
    }

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        stateLock.withLock {
            isBroadcastActive = true
            isPaused = false
            isReady = false
            inFlightSends = 0
        }
        networkQueue.async { [weak self] in
            guard let self else { return }
            self.reconnectDelay = 1.0
            self.connectOnNetworkQueue()
        }
    }

    override func broadcastPaused() {
        stateLock.withLock {
            isPaused = true
        }
    }

    override func broadcastResumed() {
        audioLock.withLock {
            converter?.reset()
        }
        stateLock.withLock {
            isPaused = false
        }
    }

    override func broadcastFinished() {
        let oldConn: NWConnection? = stateLock.withLock {
            isBroadcastActive = false
            isPaused = false
            isReady = false
            inFlightSends = 0
            let conn = activeConnection
            activeConnection = nil
            return conn
        }
        oldConn?.stateUpdateHandler = nil
        oldConn?.cancel()

        networkQueue.async { [weak self] in
            self?.reconnectWorkItem?.cancel()
            self?.reconnectWorkItem = nil
        }

        audioLock.withLock {
            converter = nil
            sourceFormat = nil
            reusableSrcBuffer = nil
            reusableOutBuffer = nil
        }
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer,
                                      with sampleBufferType: RPSampleBufferType) {
        guard sampleBufferType == .audioApp else { return }

        // 尚未連線或傳送佇列已滿時直接丟棄，不轉換也不堆積記憶體（避免超過 50MB 上限）
        let conn: NWConnection? = stateLock.withLock {
            guard isBroadcastActive, !isPaused, isReady,
                  inFlightSends < maxInFlightSends,
                  let activeConnection else { return nil }
            inFlightSends += 1
            return activeConnection
        }
        guard let conn else { return }

        let pcm: Data? = autoreleasepool {
            convertToPCM16(sampleBuffer)
        }
        guard let pcm, !pcm.isEmpty else {
            releaseSendSlot(for: conn)
            return
        }

        var len = UInt32(pcm.count).bigEndian
        var packet = Data(capacity: 4 + pcm.count)
        withUnsafeBytes(of: &len) { packet.append(contentsOf: $0) }
        packet.append(pcm)

        conn.send(content: packet, completion: .contentProcessed { [weak self, weak conn] error in
            guard let self, let conn else { return }
            self.releaseSendSlot(for: conn)
            if error != nil {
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
        let params = NWParameters(tls: nil, tcp: tcpOptions)
        let conn = NWConnection(host: .ipv4(.loopback), port: 8765, using: params)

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
    }

    private func handleConnectionStateOnNetworkQueue(_ conn: NWConnection, state: NWConnection.State) {
        let isCurrent = stateLock.withLock { activeConnection === conn }
        guard isCurrent else { return }

        switch state {
        case .ready:
            reconnectDelay = 1.0
            stateLock.withLock {
                if activeConnection === conn {
                    isReady = true
                    inFlightSends = 0
                }
            }
        case .waiting, .failed:
            // Loopback 127.0.0.1 在主 App 未監聽時會進 .waiting(ECONNREFUSED) 且不會自動重試，
            // 必須取消並排程重連，同時釋放任何未送出的緩衝區。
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
        reconnectDelay = min(reconnectDelay * 1.5, 3.0)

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

    // MARK: - Audio Conversion

    private func convertToPCM16(_ sb: CMSampleBuffer) -> Data? {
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

        let ablMemory = UnsafeMutableRawPointer.allocate(
            byteCount: neededSize,
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { ablMemory.deallocate() }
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

        return audioLock.withLock {
            guard let srcFormat = AVAudioFormat(streamDescription: &nativeASBD) else { return nil }

            if converter == nil || sourceFormat != srcFormat {
                converter = AVAudioConverter(from: srcFormat, to: targetFormat)
                sourceFormat = srcFormat
                reusableSrcBuffer = nil
            }
            guard let converter else { return nil }

            let srcBuffer: AVAudioPCMBuffer
            if let existing = reusableSrcBuffer, existing.format == srcFormat, existing.frameCapacity >= frameCount {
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
            return Data(bytes: channelData[0], count: Int(outBuffer.frameLength) * MemoryLayout<Int16>.size)
        }
    }
}
