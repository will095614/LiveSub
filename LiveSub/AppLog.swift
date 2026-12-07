import AVFoundation
import Foundation
import OSLog

/// 集中管理的結構化 OSLog（僅記錄生命週期與錯誤，不輸出高頻音訊封包、字幕內容或任何金鑰）。
enum AppLog {
    private static let subsystem = "com.will095614.LiveSub"

    static let session = Logger(subsystem: subsystem, category: "session")
    static let audio = Logger(subsystem: subsystem, category: "audio")
    static let speech = Logger(subsystem: subsystem, category: "speech")
    static let translation = Logger(subsystem: subsystem, category: "translation")
    static let pip = Logger(subsystem: subsystem, category: "pip")
}

/// 共用的 AVAudioSession 與背景保活管理：
/// - 以 `.playback` + `.mixWithOthers` 混音，絕不打斷 YouTube 或其他 App 的聲音
/// - 播放記憶體內純靜音（全零樣本）循環音軌，確保使用者按 X 暫時隱藏 PiP 或被其他 App PiP 讓位時，
///   App 在背景仍不會被系統掛起，音訊擷取、語音辨識、翻譯與 PiP 回收重試皆持續運作。
@MainActor
enum AudioSessionManager {
    private static var keepalivePlayer: AVAudioPlayer?
    private static let silentWAVData: Data = makeSilentWAVData(sampleRate: 16_000, durationSeconds: 1)

    static func activateForPiP() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
        try session.setActive(true)
    }

    static func startBackgroundKeepalive() {
        if let player = keepalivePlayer {
            if !player.isPlaying {
                player.play()
            }
            return
        }
        do {
            let player = try AVAudioPlayer(data: silentWAVData, fileTypeHint: AVFileType.wav.rawValue)
            player.numberOfLoops = -1
            player.volume = 0.01 // 樣本本身全為 0x0000，純數位靜音且讓系統認定音訊處於作用中
            player.prepareToPlay()
            player.play()
            keepalivePlayer = player
        } catch {
            AppLog.audio.notice("Silent keepalive player failed to start: \(error.localizedDescription, privacy: .public)")
        }
    }

    static func pauseBackgroundKeepalive() {
        keepalivePlayer?.pause()
    }

    static func resumeBackgroundKeepalive() {
        if let player = keepalivePlayer {
            if !player.isPlaying {
                if !player.play() {
                    keepalivePlayer = nil
                    startBackgroundKeepalive()
                }
            }
        } else {
            startBackgroundKeepalive()
        }
    }

    static func restartBackgroundKeepalive() {
        stopBackgroundKeepalive()
        startBackgroundKeepalive()
    }

    static func stopBackgroundKeepalive() {
        keepalivePlayer?.stop()
        keepalivePlayer = nil
    }

    static func deactivate() {
        stopBackgroundKeepalive()
        do {
            try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        } catch {
            AppLog.audio.debug("AudioSession deactivate skipped: \(error.localizedDescription, privacy: .public)")
        }
    }

    private static func makeSilentWAVData(sampleRate: UInt32, durationSeconds: Int) -> Data {
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let byteRate = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign = channels * (bitsPerSample / 8)
        let dataSize = byteRate * UInt32(max(1, durationSeconds))
        let riffChunkSize = 36 + dataSize

        var data = Data()
        data.reserveCapacity(44 + Int(dataSize))

        func appendASCII(_ s: String) {
            data.append(contentsOf: s.utf8)
        }
        func appendLE<T: FixedWidthInteger>(_ value: T) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }

        appendASCII("RIFF")
        appendLE(riffChunkSize)
        appendASCII("WAVE")
        appendASCII("fmt ")
        appendLE(UInt32(16))        // PCM subchunk size
        appendLE(UInt16(1))         // AudioFormat = PCM
        appendLE(channels)
        appendLE(sampleRate)
        appendLE(byteRate)
        appendLE(blockAlign)
        appendLE(bitsPerSample)
        appendASCII("data")
        appendLE(dataSize)
        data.append(Data(count: Int(dataSize)))
        return data
    }
}
