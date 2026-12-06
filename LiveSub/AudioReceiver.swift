import Network
import Foundation

/// 在 127.0.0.1:8765 監聽 Broadcast Extension 送來的 PCM 音訊。
/// 封包格式：4-byte big-endian 長度 + PCM16 16kHz mono 資料。
final class AudioReceiver {
    private static let maxPacketBytes = 512 * 1024 // 512KB (~16 秒 16kHz Int16 mono)，防止異常封包耗盡記憶體

    private let queue = DispatchQueue(label: "com.will095614.LiveSub.AudioReceiver", qos: .userInitiated)
    private var listener: NWListener?
    private var activeConnection: NWConnection?

    var onPCM: ((Data) -> Void)?
    var onConnected: (() -> Void)?
    var onDisconnected: (() -> Void)?
    var onError: ((String) -> Void)?

    deinit {
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        activeConnection?.stateUpdateHandler = nil
        activeConnection?.cancel()
    }

    func start() throws {
        stop()

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcpOptions)
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: 8765)

        let listener = try NWListener(using: params)
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener, self.listener === listener else { return }
            if case .failed(let error) = state {
                self.listener = nil
                listener.cancel()
                self.onError?("音訊監聽失敗：\(error.localizedDescription)")
            }
        }
        listener.newConnectionHandler = { [weak self] conn in
            self?.acceptConnection(conn)
        }

        queue.sync {
            self.listener = listener
        }
        listener.start(queue: queue)
    }

    func stop() {
        queue.sync {
            if let listener {
                listener.stateUpdateHandler = nil
                listener.newConnectionHandler = nil
                listener.cancel()
                self.listener = nil
            }
            if let conn = activeConnection {
                conn.stateUpdateHandler = nil
                conn.cancel()
                activeConnection = nil
            }
        }
    }

    // MARK: - Private (queue)

    private func acceptConnection(_ conn: NWConnection) {
        // 若 Extension 重連，先關掉舊連線避免兩個來源交錯送 PCM
        if let oldConn = activeConnection {
            oldConn.stateUpdateHandler = nil
            oldConn.cancel()
            activeConnection = nil
        }

        activeConnection = conn
        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self, let conn else { return }
            switch state {
            case .ready:
                guard self.activeConnection === conn else { return }
                self.onConnected?()
            case .failed, .cancelled:
                self.closeConnection(conn, notifyDisconnect: true)
            default:
                break
            }
        }
        conn.start(queue: queue)
        receiveHeader(conn, collected: Data())
    }

    private func closeConnection(_ conn: NWConnection, notifyDisconnect: Bool) {
        guard activeConnection === conn else { return }
        activeConnection = nil
        conn.stateUpdateHandler = nil
        conn.cancel()
        if notifyDisconnect {
            onDisconnected?()
        }
    }

    private func receiveHeader(_ conn: NWConnection, collected: Data) {
        guard activeConnection === conn else { return }
        let needed = 4 - collected.count
        conn.receive(minimumIncompleteLength: 1, maximumLength: needed) { [weak self, weak conn] data, _, isComplete, error in
            guard let self, let conn, self.activeConnection === conn else { return }
            if error != nil {
                self.closeConnection(conn, notifyDisconnect: true)
                return
            }

            var buffer = collected
            if let data, !data.isEmpty {
                buffer.append(data)
            }

            if buffer.count == 4 {
                let len = Int(buffer.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian })
                if len == 0 {
                    if isComplete {
                        self.closeConnection(conn, notifyDisconnect: true)
                    } else {
                        self.receiveHeader(conn, collected: Data())
                    }
                    return
                }
                if len > Self.maxPacketBytes {
                    self.closeConnection(conn, notifyDisconnect: true)
                    return
                }
                if isComplete {
                    self.closeConnection(conn, notifyDisconnect: true)
                    return
                }
                self.receivePayload(conn, expectedLength: len, collected: Data(capacity: len))
            } else if isComplete || data == nil || data?.isEmpty == true {
                self.closeConnection(conn, notifyDisconnect: true)
            } else {
                self.receiveHeader(conn, collected: buffer)
            }
        }
    }

    private func receivePayload(_ conn: NWConnection, expectedLength: Int, collected: Data) {
        guard activeConnection === conn else { return }
        let remaining = expectedLength - collected.count
        conn.receive(minimumIncompleteLength: 1, maximumLength: remaining) { [weak self, weak conn] data, _, isComplete, error in
            guard let self, let conn, self.activeConnection === conn else { return }
            if error != nil {
                self.closeConnection(conn, notifyDisconnect: true)
                return
            }

            var buffer = collected
            if let data, !data.isEmpty {
                buffer.append(data)
            }

            if buffer.count >= expectedLength {
                self.onPCM?(buffer)
                if isComplete {
                    self.closeConnection(conn, notifyDisconnect: true)
                } else {
                    self.receiveHeader(conn, collected: Data())
                }
            } else if isComplete || data == nil || data?.isEmpty == true {
                self.closeConnection(conn, notifyDisconnect: true)
            } else {
                self.receivePayload(conn, expectedLength: expectedLength, collected: buffer)
            }
        }
    }
}
