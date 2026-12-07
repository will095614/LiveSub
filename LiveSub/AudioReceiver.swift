import Foundation
import Network

/// 在 127.0.0.1:8765 監聽 Broadcast Extension 送來的 PCM 音訊。
/// 封包格式：4-byte big-endian 長度 + PCM16 16kHz mono 資料。
/// 所有網路與回呼狀態皆序列化在專屬 queue 上，避免資料競爭並支援監聽器自動恢復。
final class AudioReceiver {
    private static let loopbackPort: NWEndpoint.Port = 8765
    private static let maxPacketBytes = 512 * 1024 // 512KB (~16 秒 16kHz Int16 mono)，防止異常封包耗盡記憶體
    private static let readChunkBytes = 64 * 1024
    private static let compactThresholdBytes = 16 * 1024
    private static let maxListenerRetries = 5
    private static let stopDrainTimeoutSeconds: TimeInterval = 0.40
    private static let heartbeatIntervalSeconds: CFAbsoluteTime = 10.0

    private let queue = DispatchQueue(label: "com.will095614.LiveSub.AudioReceiver", qos: .userInitiated)

    // 以下所有狀態僅在 queue 上讀寫
    private var isRunning = false
    private var listener: NWListener?
    private var activeConnection: NWConnection?
    private var receiveBuffer = Data()
    private var readOffset = 0
    private var listenerRetryCount = 0
    private var listenerRetryWorkItem: DispatchWorkItem?
    private var framesReceivedCount: UInt64 = 0
    private var bytesReceivedCount: UInt64 = 0
    private var lastFrameHeartbeat: CFAbsoluteTime = 0

    private var onPCM: ((Data) -> Void)?
    private var onConnected: (() -> Void)?
    private var onDisconnected: (() -> Void)?
    private var onError: ((String) -> Void)?

    deinit {
        listenerRetryWorkItem?.cancel()
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        activeConnection?.stateUpdateHandler = nil
        activeConnection?.forceCancel()
    }

    func start(
        onPCM: @escaping (Data) -> Void,
        onConnected: @escaping () -> Void,
        onDisconnected: @escaping () -> Void,
        onError: @escaping (String) -> Void
    ) throws {
        stop()

        let newListener = try makeListener()
        queue.sync {
            self.isRunning = true
            self.listenerRetryCount = 0
            self.framesReceivedCount = 0
            self.bytesReceivedCount = 0
            self.lastFrameHeartbeat = 0
            self.onPCM = onPCM
            self.onConnected = onConnected
            self.onDisconnected = onDisconnected
            self.onError = onError
            self.installListenerOnQueue(newListener)
        }
    }

    /// App 從背景回到前景或音訊中斷恢復後呼叫：若監聽器曾因系統掛起而中斷，立即恢復監聽。
    func ensureListening() {
        queue.async { [weak self] in
            guard let self, self.isRunning, self.listener == nil else { return }
            self.listenerRetryWorkItem?.cancel()
            self.listenerRetryWorkItem = nil
            self.listenerRetryCount = 0
            self.recreateListenerOnQueue()
        }
    }

    func stop(notifyBroadcastStop: Bool = false) {
        queue.sync {
            isRunning = false
            listenerRetryWorkItem?.cancel()
            listenerRetryWorkItem = nil
            listenerRetryCount = 0

            if let listener {
                listener.stateUpdateHandler = nil
                listener.newConnectionHandler = nil
                listener.cancel()
                self.listener = nil
            }
            if let conn = activeConnection {
                conn.stateUpdateHandler = nil
                activeConnection = nil
                if notifyBroadcastStop {
                    // 送出 4-byte "STOP" 並以 finalMessage 送出乾淨 TCP FIN，同時持續排空 Extension 端
                    // 進行中的音訊資料直到對端收到 STOP 後關閉連線（或 0.40s 逾時），避免因未讀資料觸發
                    // TCP RST 而將 "STOP" 抹除，亦不阻塞主 App 立即反映停止狀態。
                    sendStopAndDrainOnQueue(conn)
                } else {
                    conn.forceCancel()
                }
            }
            receiveBuffer.removeAll(keepingCapacity: false)
            readOffset = 0
            framesReceivedCount = 0
            bytesReceivedCount = 0
            lastFrameHeartbeat = 0

            onPCM = nil
            onConnected = nil
            onDisconnected = nil
            onError = nil
        }
    }

    private final class StopDrainState {
        var closed = false
        var timeoutWork: DispatchWorkItem?
    }

    /// 送出 socket "STOP" + FIN，並丟棄對端在途音訊直到對端關閉或逾時，確保不發送 TCP RST。
    private func sendStopAndDrainOnQueue(_ conn: NWConnection) {
        let state = StopDrainState()
        let cleanupWork = DispatchWorkItem {
            guard !state.closed else { return }
            state.closed = true
            state.timeoutWork = nil
            conn.forceCancel()
        }
        state.timeoutWork = cleanupWork
        queue.asyncAfter(deadline: .now() + Self.stopDrainTimeoutSeconds, execute: cleanupWork)

        AppLog.audio.info("Sending socket STOP command to BroadcastExtension")
        conn.send(
            content: BroadcastIPC.socketStopCommand,
            contentContext: .finalMessage,
            isComplete: true,
            completion: .contentProcessed { error in
                if let error {
                    AppLog.audio.notice("Socket STOP send error: \(error.localizedDescription, privacy: .public)")
                    Self.finishDrainingStoppedConnection(conn, state: state)
                }
            }
        )
        Self.drainStoppedConnection(conn, state: state)
    }

    private static func finishDrainingStoppedConnection(_ conn: NWConnection, state: StopDrainState) {
        guard !state.closed else { return }
        state.closed = true
        state.timeoutWork?.cancel()
        state.timeoutWork = nil
        conn.cancel()
    }

    private static func drainStoppedConnection(_ conn: NWConnection, state: StopDrainState) {
        guard !state.closed else { return }
        conn.receive(minimumIncompleteLength: 1, maximumLength: readChunkBytes) { data, _, isComplete, error in
            if isComplete || error != nil || data == nil || data?.isEmpty == true {
                finishDrainingStoppedConnection(conn, state: state)
                return
            }
            drainStoppedConnection(conn, state: state)
        }
    }

    // MARK: - Listener Lifecycle (queue)

    private func makeListener() throws -> NWListener {
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.enableKeepalive = true
        tcpOptions.keepaliveIdle = 10
        tcpOptions.keepaliveInterval = 5
        tcpOptions.keepaliveCount = 3

        let params = NWParameters(tls: nil, tcp: tcpOptions)
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: Self.loopbackPort)
        return try NWListener(using: params)
    }

    private func installListenerOnQueue(_ newListener: NWListener) {
        self.listener = newListener
        newListener.stateUpdateHandler = { [weak self, weak newListener] state in
            guard let self, let newListener, self.listener === newListener else { return }
            switch state {
            case .ready:
                self.listenerRetryCount = 0
                AppLog.audio.info("AudioReceiver listening on 127.0.0.1:8765")
            case .waiting(let error):
                AppLog.audio.notice("AudioReceiver listener waiting: \(error.localizedDescription, privacy: .public)")
            case .failed(let error):
                AppLog.audio.error("AudioReceiver listener failed: \(error.localizedDescription, privacy: .public)")
                self.listener = nil
                newListener.stateUpdateHandler = nil
                newListener.newConnectionHandler = nil
                newListener.cancel()
                self.scheduleListenerRecoveryOnQueue(lastError: error)
            default:
                break
            }
        }
        newListener.newConnectionHandler = { [weak self] conn in
            self?.acceptConnectionOnQueue(conn)
        }
        newListener.start(queue: queue)
    }

    private func scheduleListenerRecoveryOnQueue(lastError: Error) {
        guard isRunning else { return }
        guard listenerRetryCount < Self.maxListenerRetries else {
            let errorHandler = onError
            errorHandler?("音訊監聽失敗：\(lastError.localizedDescription)")
            return
        }

        listenerRetryCount += 1
        let delay = min(0.30 * pow(2.0, Double(listenerRetryCount - 1)), 3.0)
        AppLog.audio.info("Scheduling AudioReceiver listener recovery #\(self.listenerRetryCount) in \(delay, format: .fixed(precision: 2))s")

        listenerRetryWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.recreateListenerOnQueue()
        }
        listenerRetryWorkItem = item
        queue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func recreateListenerOnQueue() {
        listenerRetryWorkItem = nil
        guard isRunning, listener == nil else { return }
        do {
            let newListener = try makeListener()
            installListenerOnQueue(newListener)
        } catch {
            AppLog.audio.error("AudioReceiver listener recreate failed: \(error.localizedDescription, privacy: .public)")
            scheduleListenerRecoveryOnQueue(lastError: error)
        }
    }

    // MARK: - Connection & Streaming Frame Parser (queue)

    private func acceptConnectionOnQueue(_ conn: NWConnection) {
        guard isRunning else {
            conn.cancel()
            return
        }

        // 若 Extension 重連，先靜默關掉舊連線避免兩個來源交錯送 PCM，也不觸發誤判的斷線通知
        if let oldConn = activeConnection {
            oldConn.stateUpdateHandler = nil
            oldConn.forceCancel()
            activeConnection = nil
        }

        activeConnection = conn
        receiveBuffer.removeAll(keepingCapacity: true)
        readOffset = 0
        framesReceivedCount = 0
        bytesReceivedCount = 0
        lastFrameHeartbeat = 0

        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self, let conn else { return }
            switch state {
            case .ready:
                guard self.activeConnection === conn else { return }
                AppLog.audio.info("Pipeline[audio]: broadcast socket connected")
                self.onConnected?()
            case .failed(let error):
                AppLog.audio.notice("Pipeline[audio]: broadcast socket failed: \(error.localizedDescription, privacy: .public)")
                self.closeConnectionOnQueue(conn, notifyDisconnect: true)
            case .cancelled:
                self.closeConnectionOnQueue(conn, notifyDisconnect: true)
            default:
                break
            }
        }
        conn.start(queue: queue)
        receiveLoopOnQueue(conn)
    }

    private func closeConnectionOnQueue(_ conn: NWConnection, notifyDisconnect: Bool) {
        guard activeConnection === conn else { return }
        activeConnection = nil
        receiveBuffer.removeAll(keepingCapacity: false)
        readOffset = 0
        conn.stateUpdateHandler = nil
        conn.cancel()
        if notifyDisconnect {
            AppLog.audio.info("Pipeline[audio]: broadcast socket disconnected (totalFrames=\(self.framesReceivedCount), totalBytes=\(self.bytesReceivedCount))")
            onDisconnected?()
        }
    }

    private func receiveLoopOnQueue(_ conn: NWConnection) {
        guard isRunning, activeConnection === conn else { return }
        conn.receive(minimumIncompleteLength: 1, maximumLength: Self.readChunkBytes) { [weak self, weak conn] data, _, isComplete, error in
            guard let self, let conn, self.isRunning, self.activeConnection === conn else { return }

            if error != nil {
                self.closeConnectionOnQueue(conn, notifyDisconnect: true)
                return
            }

            if let data, !data.isEmpty {
                self.receiveBuffer.append(data)
                guard self.drainFramesOnQueue(for: conn) else {
                    return
                }
            }

            if isComplete || data == nil || data?.isEmpty == true {
                self.closeConnectionOnQueue(conn, notifyDisconnect: true)
                return
            }

            self.receiveLoopOnQueue(conn)
        }
    }

    /// 從串流緩衝區連續解出所有完整封包，回傳 false 代表遇到非法長度封包且已關閉連線。
    private func drainFramesOnQueue(for conn: NWConnection) -> Bool {
        while true {
            let available = receiveBuffer.count - readOffset
            guard available >= 4 else { break }

            let payloadLength: Int = receiveBuffer.withUnsafeBytes { raw in
                Int(raw.loadUnaligned(fromByteOffset: readOffset, as: UInt32.self).bigEndian)
            }

            if payloadLength == 0 {
                readOffset += 4
                continue
            }
            if payloadLength > Self.maxPacketBytes {
                AppLog.audio.error("Rejected oversized audio packet: \(payloadLength) bytes")
                closeConnectionOnQueue(conn, notifyDisconnect: true)
                return false
            }

            let frameEnd = readOffset + 4 + payloadLength
            guard frameEnd <= receiveBuffer.count else { break }

            let payloadStart = readOffset + 4
            let payload = receiveBuffer.subdata(in: payloadStart..<frameEnd)
            readOffset = frameEnd

            framesReceivedCount &+= 1
            bytesReceivedCount &+= UInt64(payloadLength)
            let now = CFAbsoluteTimeGetCurrent()
            if framesReceivedCount == 1 {
                lastFrameHeartbeat = now
                AppLog.audio.info("Pipeline[audio]: first PCM frame received (bytes=\(payloadLength))")
            } else if now - lastFrameHeartbeat >= Self.heartbeatIntervalSeconds {
                lastFrameHeartbeat = now
                AppLog.audio.info("Pipeline[audio]: audio frames flowing (frames=\(self.framesReceivedCount), totalBytes=\(self.bytesReceivedCount), lastBytes=\(payloadLength))")
            }

            onPCM?(payload)
        }

        if readOffset == receiveBuffer.count {
            receiveBuffer.removeAll(keepingCapacity: true)
            readOffset = 0
        } else if readOffset >= Self.compactThresholdBytes {
            receiveBuffer.removeSubrange(0..<readOffset)
            readOffset = 0
        }
        return true
    }
}
