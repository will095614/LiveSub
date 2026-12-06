import Network
import Foundation

/// 在 localhost:8765 監聽 Broadcast Extension 送來的 PCM 音訊。
/// 封包格式：4-byte big-endian 長度 + PCM16 16kHz mono 資料。
final class AudioReceiver {
    private var listener: NWListener?
    var onPCM: ((Data) -> Void)?
    var onConnected: (() -> Void)?

    func start() throws {
        let listener = try NWListener(using: .tcp, on: 8765)
        listener.newConnectionHandler = { [weak self] conn in
            conn.start(queue: .global(qos: .userInitiated))
            self?.onConnected?()
            self?.receiveHeader(conn)
        }
        listener.start(queue: .global(qos: .userInitiated))
        self.listener = listener
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    private func receiveHeader(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] data, _, _, error in
            guard let self, error == nil, let data, data.count == 4 else { return }
            let len = data.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian }
            self.receivePayload(conn, remaining: Int(len), collected: Data())
        }
    }

    private func receivePayload(_ conn: NWConnection, remaining: Int, collected: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: remaining) { [weak self] data, _, _, error in
            guard let self, error == nil, let data else { return }
            var collected = collected
            collected.append(data)
            if collected.count >= remaining {
                self.onPCM?(collected)
                self.receiveHeader(conn)
            } else {
                self.receivePayload(conn, remaining: remaining - data.count, collected: collected)
            }
        }
    }
}
