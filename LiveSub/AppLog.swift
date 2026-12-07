import AVFoundation
import Foundation
import OSLog

/// 集中管理的結構化 OSLog（記錄管線狀態、生命週期與錯誤；不輸出高頻逐封包噪音、字幕原文或任何金鑰）。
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
/// - 播放記憶體內純靜音（全零樣本）循環音軌，確保隱藏 PiP 或讓位期間背景不被系統掛起
/// - 避免在背景重複呼叫 setCategory / setActive 造成與 YouTube 互搶音訊焦點或觸發連續中斷
@MainActor
enum AudioSessionManager {
    private static var keepalivePlayer: AVAudioPlayer?
    private static var isSessionActive = false
    private static var isInterruptedByExternalAudio = false
    private static let silentWAVData: Data = makeSilentWAVData(sampleRate: 16_000, durationSeconds: 1)

    /// 設定並啟用 PiP 所需 AudioSession。
    /// 若 `force == false` 且目前設定與啟用狀態皆正確（或正由外部媒體暫時中斷且不應搶奪焦點），則略過無謂重設。
    static func activateForPiP(force: Bool = false) throws {
        let session = AVAudioSession.sharedInstance()
        let needsCategory = session.category != .playback
            || session.mode != .moviePlayback
            || !session.categoryOptions.contains(.mixWithOthers)

        if needsCategory || force {
            try session.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
        }
        if !isSessionActive || force {
            try session.setActive(true)
            isSessionActive = true
            isInterruptedByExternalAudio = false
        }
    }

    /// 供背景狀態下溫和確認 AudioSession：若正處於外部媒體中斷（例如 YouTube 正在播放影片），
    /// 不強行呼叫 setActive(true) 避免與 YouTube 互搶音訊焦點。
    static func ensureActiveForPiPInBackground() {
        guard !isInterruptedByExternalAudio else { return }
        try? activateForPiP(force: false)
        resumeBackgroundKeepalive()
    }

    static func markInterrupted() {
        isInterruptedByExternalAudio = true
        isSessionActive = false
        pauseBackgroundKeepalive()
    }

    static func handleInterruptionEnded(shouldResume: Bool) {
        isInterruptedByExternalAudio = false
        guard shouldResume else { return }
        do {
            try activateForPiP(force: true)
            resumeBackgroundKeepalive()
        } catch {
            AppLog.audio.notice("AudioSession resume after interruption failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    static func startBackgroundKeepalive() {
        if let player = keepalivePlayer {
            if !player.isPlaying {
                if !player.play() {
                    keepalivePlayer = nil
                } else {
                    return
                }
            } else {
                return
            }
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
        guard !isInterruptedByExternalAudio else { return }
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
        isInterruptedByExternalAudio = false
        stopBackgroundKeepalive()
        startBackgroundKeepalive()
    }

    static func stopBackgroundKeepalive() {
        keepalivePlayer?.stop()
        keepalivePlayer = nil
    }

    static func deactivate() {
        isSessionActive = false
        isInterruptedByExternalAudio = false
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
