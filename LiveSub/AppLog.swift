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

/// 共用的 AVAudioSession 管理：避免 SessionController 與 PiPManager 重複設定。
@MainActor
enum AudioSessionManager {
    static func activateForPiP() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
        try session.setActive(true)
    }

    static func deactivate() {
        do {
            try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        } catch {
            AppLog.audio.debug("AudioSession deactivate skipped: \(error.localizedDescription, privacy: .public)")
        }
    }
}
