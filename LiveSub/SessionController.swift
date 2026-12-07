import AVFoundation
import Foundation
import Translation
import UIKit

struct SourceLanguage: Identifiable, Hashable, Sendable {
    static let storageKey = "sourceLanguageID"
    static let legacyAutoIDs: Set<String> = ["auto-zh-en-ja"]

    static let auto = SourceLanguage(
        id: "auto-en-ja-ko",
        translationID: "auto",
        languageCode: "auto",
        name: "自動（英日韓）",
        isAutoDetect: true
    )

    let id: String              // 語音辨識 locale 或 "auto-en-ja-ko"
    let translationID: String   // Translation framework 語言代碼（中文需明確區分 zh-Hans / zh-Hant）
    let languageCode: String    // Translator 路由代碼（"en" / "ja" / "ko" / "zh" / "auto"）
    let name: String
    let isAutoDetect: Bool

    var translationLanguage: Locale.Language { Locale.Language(identifier: translationID) }

    static func isLegacyAutoID(_ value: String) -> Bool {
        legacyAutoIDs.contains(value)
            || value == "auto"
            || (value.hasPrefix("auto-") && value != auto.id)
    }

    static func migrateLegacySelectionIfNeeded(defaults: UserDefaults = .standard) {
        guard let stored = defaults.string(forKey: storageKey) else { return }
        if isLegacyAutoID(stored) {
            defaults.set(auto.id, forKey: storageKey)
        }
    }
}

@MainActor
final class SessionController: ObservableObject {
    @Published var isRunning = false
    @Published var isStarting = false
    @Published var isStopping = false
    @Published var broadcastConnected = false
    @Published var isPiPActive = false
    @Published var hasFatalError = false
    @Published var statusText = "尚未開始"
    @Published var speechErrorText = ""

    let translator = Translator()
    private let receiver = AudioReceiver()
    private let pipManager = PiPManager()
    private var speech: SpeechEngine?
    private var activeSessionID = UUID()
    private var lifecycleObservers: [NSObjectProtocol] = []
    private var availabilityCheckTask: Task<Void, Never>?

    deinit {
        availabilityCheckTask?.cancel()
        let center = NotificationCenter.default
        for observer in lifecycleObservers {
            center.removeObserver(observer)
        }
    }

    /// 供主畫面底部停駐字幕區綁定真實 UIView，作為 PiP 進出停駐與背景浮窗的承載容器。
    func attachDockedSourceView(_ view: DockedPiPContainerView) {
        pipManager.attachDockedSourceView(view)
    }

    func start(
        source: SourceLanguage,
        targetID: String,
        targetName: String,
        displayMode: SubtitleDisplayMode,
        geminiEnabled: Bool,
        geminiModel: String
    ) async {
        guard !isRunning, !isStarting, !isStopping else { return }
        isStarting = true
        hasFatalError = false
        defer { isStarting = false }

        let sessionID = UUID()
        activeSessionID = sessionID
        speechErrorText = ""
        availabilityCheckTask?.cancel()
        availabilityCheckTask = nil

        // 清除上一次停止寫入的 App Group 停止旗標與標記檔，避免影響即將啟動的螢幕廣播。
        BroadcastIPC.clearStopFlag()

        let targetLanguage = Locale.Language(identifier: targetID)
        let isSameLanguage = !source.isAutoDetect && (source.translationLanguage == targetLanguage)

        translator.displayMode = displayMode
        translator.beginSession(
            sourceName: source.name,
            targetID: targetID,
            targetName: targetName,
            isAutoDetect: source.isAutoDetect,
            isSameLanguage: isSameLanguage,
            geminiEnabled: geminiEnabled,
            geminiModel: geminiModel
        )

        // 語言支援度僅作狀態提示，不阻斷啟動路徑；以並行背景任務檢查以縮短啟動至首句字幕延遲。
        if isSameLanguage {
            translator.setStatus("來源與目標語言相同，將直接顯示即時原文", severity: .info)
        } else {
            scheduleLanguageAvailabilityCheck(
                source: source,
                targetID: targetID,
                targetLanguage: targetLanguage,
                sessionID: sessionID
            )
        }

        // 1. 語音辨識權限
        let authorized = await SpeechEngine.requestAuthorization()
        guard activeSessionID == sessionID else { return }
        guard authorized else {
            hasFatalError = true
            statusText = "需要語音辨識權限（設定 → LiveSub → 語音辨識）"
            AppLog.session.notice("Pipeline[session]: speech recognition authorization denied")
            return
        }

        // 2. Audio Session + 背景靜音保活（不打斷 YouTube，並確保隱藏 PiP 或讓位期間背景不被掛起）
        do {
            try AudioSessionManager.activateForPiP(force: true)
            AudioSessionManager.startBackgroundKeepalive()
        } catch {
            hasFatalError = true
            statusText = "Audio Session 設定失敗：\(error.localizedDescription)"
            AppLog.session.error("Pipeline[session]: AudioSession activation failed: \(error.localizedDescription, privacy: .public)")
            return
        }

        // 3. 語音辨識引擎（先啟動辨識再開啟音訊接收，避免既有廣播立刻重連時漏接 onConnected / 首幀音訊）
        let recognitionMode: SpeechRecognitionMode = source.isAutoDetect
            ? .autoEnJaKo
            : .single(localeID: source.id, languageCode: source.languageCode)
        guard let speech = SpeechEngine(mode: recognitionMode) else {
            AudioSessionManager.deactivate()
            hasFatalError = true
            statusText = "此語言不支援語音辨識：\(source.name)"
            return
        }

        self.speech = speech
        self.isRunning = true
        self.broadcastConnected = false
        self.isPiPActive = false
        addLifecycleObservers()

        speech.start(
            onPartial: { [weak self] transcript in
                Task { @MainActor [weak self] in
                    guard let self, self.activeSessionID == sessionID, self.isRunning else { return }
                    self.translator.updatePartial(transcript)
                }
            },
            onSentence: { [weak self] transcript in
                Task { @MainActor [weak self] in
                    guard let self, self.activeSessionID == sessionID, self.isRunning else { return }
                    self.translator.enqueueSentence(transcript)
                }
            },
            onError: { [weak self] message in
                Task { @MainActor [weak self] in
                    guard let self, self.activeSessionID == sessionID, self.isRunning else { return }
                    self.speechErrorText = message ?? ""
                }
            }
        )

        // 4. 音訊接收（辨識已就緒後立即開啟監聽，廣播連上即可直接送入 SpeechEngine）
        do {
            try receiver.start(
                onPCM: { [weak speech] data in
                    speech?.appendPCM16(data)
                },
                onConnected: { [weak self, weak speech] in
                    speech?.setBroadcastConnected(true)
                    Task { @MainActor [weak self] in
                        guard let self, self.activeSessionID == sessionID, self.isRunning else { return }
                        self.broadcastConnected = true
                        self.statusText = "廣播已連接，辨識中…"
                        AppLog.session.info("Pipeline[session]: broadcast connected")
                    }
                },
                onDisconnected: { [weak self, weak speech] in
                    speech?.setBroadcastConnected(false)
                    Task { @MainActor [weak self] in
                        guard let self, self.activeSessionID == sessionID, self.isRunning else { return }
                        self.broadcastConnected = false
                        self.statusText = "廣播已中斷，等待重新連接…"
                        AppLog.session.info("Pipeline[session]: broadcast disconnected")
                    }
                },
                onError: { [weak self] message in
                    Task { @MainActor [weak self] in
                        guard let self, self.activeSessionID == sessionID, self.isRunning else { return }
                        self.stop(finalStatus: message, isError: true)
                    }
                }
            )
        } catch {
            removeLifecycleObservers()
            _ = speech.stop()
            self.speech = nil
            self.isRunning = false
            AudioSessionManager.deactivate()
            hasFatalError = true
            statusText = "音訊監聽啟動失敗：\(error.localizedDescription)"
            AppLog.session.error("Pipeline[session]: AudioReceiver start failed: \(error.localizedDescription, privacy: .public)")
            return
        }

        // 5. 停駐式 PiP 準備（前景停駐於底部，不彈浮窗；切到背景自動轉 PiP）
        if !broadcastConnected {
            if source.isAutoDetect {
                statusText = speech.supportsOnDevice
                    ? "已開始（自動英日韓）：點下方廣播按鈕開始分享，切到 YouTube 時字幕將自動浮窗"
                    : "已開始（自動英日韓，部分語言用伺服器辨識）：點下方廣播按鈕，切到 YouTube 時自動浮窗"
            } else {
                statusText = speech.supportsOnDevice
                    ? "已開始：點下方廣播按鈕開始分享，切到 YouTube 時字幕將自動浮窗"
                    : "已開始（此語言用伺服器辨識）：點下方廣播按鈕，切到 YouTube 時自動浮窗"
            }
        }

        pipManager.onActiveChanged = { [weak self] active in
            guard let self, self.activeSessionID == sessionID else { return }
            self.isPiPActive = active
        }
        pipManager.onFailed = { [weak self] message in
            guard let self, self.activeSessionID == sessionID else { return }
            self.stop(finalStatus: "浮窗初始化失敗：\(message)", isError: true)
        }
        pipManager.beginSession(translator: translator)
        AppLog.session.info("Pipeline[session]: session started (source=\(source.id, privacy: .public), target=\(targetID, privacy: .public), gemini=\(geminiEnabled), onDevice=\(speech.supportsOnDevice))")
    }

    /// 完整停止整個階段：通知 Broadcast Extension 結束廣播、立刻關閉 PiP、停止辨識與翻譯並停用音訊保活。
    func stop(finalStatus: String? = nil, isError: Bool = false) {
        guard isRunning else { return }
        isRunning = false
        isStopping = true
        broadcastConnected = false
        speechErrorText = ""
        hasFatalError = isError

        availabilityCheckTask?.cancel()
        availabilityCheckTask = nil

        let stopSessionID = UUID()
        activeSessionID = stopSessionID
        removeLifecycleObservers()

        // 1. 立刻通知 Broadcast Extension 結束系統螢幕廣播（App Group 旗標／檔案 + Darwin 通知 + Socket STOP 指令）
        BroadcastIPC.requestStopBroadcast()
        receiver.stop(notifyBroadcastStop: true)

        // 2. 立刻關閉 PiP 與語音辨識
        pipManager.stop()
        isPiPActive = false

        let remainingSpeech = speech?.stop()
        speech = nil

        statusText = finalStatus ?? "正在結束…"
        AppLog.session.info("Pipeline[session]: session stopping everything (isError=\(isError))")

        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.translator.flushRemaining(finalSpeech: remainingSpeech)
            guard self.activeSessionID == stopSessionID else { return }
            self.isStopping = false
            AudioSessionManager.deactivate()
            self.statusText = finalStatus ?? "已停止"
            AppLog.session.info("Pipeline[session]: session fully stopped")
        }
    }

    // MARK: - Parallel Language Availability Check

    private func scheduleLanguageAvailabilityCheck(
        source: SourceLanguage,
        targetID: String,
        targetLanguage: Locale.Language,
        sessionID: UUID
    ) {
        // 單一中文轉繁體／簡體直接由裝置端 ChineseScriptConverter 處理，無需 Apple Translation 語言對檢查
        if !source.isAutoDetect && source.languageCode == "zh" && (targetID == "zh-Hant" || targetID == "zh-Hans") {
            return
        }

        availabilityCheckTask = Task { @MainActor [weak self] in
            let reasons: [String]
            if source.isAutoDetect {
                let candidateIDs = ["en", "ja", "ko"].filter { $0 != targetID }
                reasons = await withTaskGroup(of: (Int, String?).self) { group in
                    for (index, langID) in candidateIDs.enumerated() {
                        group.addTask {
                            let reason = await Translator.unsupportedReason(
                                source: Locale.Language(identifier: langID),
                                target: targetLanguage
                            )
                            return (index, reason)
                        }
                    }
                    var ordered: [(Int, String)] = []
                    for await (index, reason) in group {
                        if let reason {
                            ordered.append((index, reason))
                        }
                    }
                    return ordered.sorted { $0.0 < $1.0 }.map(\.1)
                }
            } else {
                if let reason = await Translator.unsupportedReason(
                    source: source.translationLanguage,
                    target: targetLanguage
                ) {
                    reasons = [reason]
                } else {
                    reasons = []
                }
            }

            guard !Task.isCancelled, let self, self.activeSessionID == sessionID else { return }
            if !reasons.isEmpty && self.translator.statusMessage.isEmpty {
                self.translator.setStatus(reasons.joined(separator: "；"), severity: .warning)
            }
        }
    }

    // MARK: - Audio Interruptions, Route Changes & App Lifecycle

    private func addLifecycleObservers() {
        removeLifecycleObservers()
        let center = NotificationCenter.default
        let audioSession = AVAudioSession.sharedInstance()

        let interruptionObserver = center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: audioSession,
            queue: .main
        ) { [weak self] notification in
            let typeRaw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let optionsRaw = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            Task { @MainActor [weak self] in
                guard let self, self.isRunning,
                      let typeRaw,
                      let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }
                switch type {
                case .began:
                    // 關鍵：SpeechEngine 音訊來自 ReplayKit loopback socket，不使用麥克風也不依賴 AVAudioSession。
                    // 當 YouTube 等非混音播放 App 開始播放影片而中斷我們的 playback session 時，
                    // 僅暫停靜音保活播放器以不搶佔音訊焦點，絕不暫停語音辨識或翻譯管線！
                    AudioSessionManager.markInterrupted()
                    AppLog.session.info("Pipeline[session]: AVAudioSession interruption began (keepalive paused; speech/translation continue uninterrupted)")
                case .ended:
                    let options = AVAudioSession.InterruptionOptions(rawValue: optionsRaw)
                    let shouldResume = options.contains(.shouldResume)
                        || UIApplication.shared.applicationState == .active
                        || !AVAudioSession.sharedInstance().isOtherAudioPlaying
                    AudioSessionManager.handleInterruptionEnded(shouldResume: shouldResume)
                    self.receiver.ensureListening()
                    self.speech?.ensureHealthyAfterRouteChange()
                    AppLog.session.info("Pipeline[session]: AVAudioSession interruption ended (shouldResume=\(shouldResume))")
                @unknown default:
                    break
                }
            }
        }

        let routeChangeObserver = center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: audioSession,
            queue: .main
        ) { [weak self] notification in
            let reasonRaw = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            Task { @MainActor [weak self] in
                guard let self, self.isRunning,
                      let reasonRaw,
                      let reason = AVAudioSession.RouteChangeReason(rawValue: reasonRaw) else { return }
                switch reason {
                case .newDeviceAvailable, .oldDeviceUnavailable, .override, .wakeFromSleep:
                    if UIApplication.shared.applicationState == .active {
                        try? AudioSessionManager.activateForPiP(force: false)
                        AudioSessionManager.resumeBackgroundKeepalive()
                    } else {
                        AudioSessionManager.ensureActiveForPiPInBackground()
                    }
                    // 音訊來自 ReplayKit socket 而非麥克風，只檢查並補救異常 slot，避免無謂重啟健康辨識器
                    self.speech?.ensureHealthyAfterRouteChange()
                default:
                    break
                }
            }
        }

        let mediaResetObserver = center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: audioSession,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning else { return }
                try? AudioSessionManager.activateForPiP(force: true)
                AudioSessionManager.restartBackgroundKeepalive()
                self.receiver.ensureListening()
                self.speech?.resetAfterMediaServicesReset()
                self.pipManager.handleMediaServicesReset()
                AppLog.session.info("Pipeline[session]: recovered audio, speech, and PiP after media services reset")
            }
        }

        let foregroundObserver = center.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning else { return }
                do {
                    try AudioSessionManager.activateForPiP(force: true)
                    AudioSessionManager.resumeBackgroundKeepalive()
                } catch {
                    AppLog.session.notice("Pipeline[session]: foreground AudioSession reactivation failed: \(error.localizedDescription, privacy: .public)")
                }
                self.receiver.ensureListening()
                self.speech?.ensureHealthyAfterRouteChange()
            }
        }

        lifecycleObservers = [
            interruptionObserver,
            routeChangeObserver,
            mediaResetObserver,
            foregroundObserver,
        ]
    }

    private func removeLifecycleObservers() {
        let center = NotificationCenter.default
        for observer in lifecycleObservers {
            center.removeObserver(observer)
        }
        lifecycleObservers.removeAll()
    }
}
