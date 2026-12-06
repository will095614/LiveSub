import SwiftUI
import AVFoundation
import Translation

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
    @Published var broadcastConnected = false
    @Published var isPiPActive = false
    @Published var statusText = "尚未開始"
    @Published var speechErrorText = ""

    let translator = Translator()
    private let receiver = AudioReceiver()
    private let pipManager = PiPManager()
    private var speech: SpeechEngine?
    private var activeSessionID = UUID()
    private var audioObservers: [NSObjectProtocol] = []

    func start(
        source: SourceLanguage,
        targetID: String,
        targetName: String,
        displayMode: SubtitleDisplayMode,
        geminiEnabled: Bool,
        geminiModel: String
    ) async {
        guard !isRunning, !isStarting else { return }
        isStarting = true
        defer { isStarting = false }

        let sessionID = UUID()
        activeSessionID = sessionID
        speechErrorText = ""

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

        if source.isAutoDetect {
            var unsupportedPairs: [String] = []
            if targetID != "en",
               let reason = await Translator.unsupportedReason(
                   source: Locale.Language(identifier: "en"),
                   target: targetLanguage
               ) {
                unsupportedPairs.append(reason)
            }
            guard activeSessionID == sessionID else { return }
            if targetID != "ja",
               let reason = await Translator.unsupportedReason(
                   source: Locale.Language(identifier: "ja"),
                   target: targetLanguage
               ) {
                unsupportedPairs.append(reason)
            }
            guard activeSessionID == sessionID else { return }
            if targetID != "ko",
               let reason = await Translator.unsupportedReason(
                   source: Locale.Language(identifier: "ko"),
                   target: targetLanguage
               ) {
                unsupportedPairs.append(reason)
            }
            guard activeSessionID == sessionID else { return }
            if !unsupportedPairs.isEmpty && translator.statusMessage.isEmpty {
                translator.statusMessage = unsupportedPairs.joined(separator: "；")
            }
        } else if isSameLanguage {
            translator.statusMessage = "來源與目標語言相同，將直接顯示即時原文"
        } else if source.languageCode == "zh" && (targetID == "zh-Hant" || targetID == "zh-Hans") {
            // 單一中文選項轉繁體／簡體直接由裝置端 ChineseScriptConverter 處理，無需 Apple Translation 語言對檢查
        } else if let unsupported = await Translator.unsupportedReason(
            source: source.translationLanguage,
            target: targetLanguage
        ) {
            guard activeSessionID == sessionID else { return }
            if translator.statusMessage.isEmpty {
                translator.statusMessage = unsupported
            }
        }

        // 1. 語音辨識權限
        let authorized = await SpeechEngine.requestAuthorization()
        guard activeSessionID == sessionID else { return }
        guard authorized else {
            statusText = "需要語音辨識權限（設定 → LiveSub → 語音辨識）"
            return
        }

        // 2. Audio Session：背景存活且不打斷 YouTube 播放
        do {
            try configureAndActivateAudioSession()
        } catch {
            statusText = "Audio Session 設定失敗：\(error.localizedDescription)"
            return
        }

        // 3. 語音辨識引擎
        let recognitionMode: SpeechRecognitionMode = source.isAutoDetect
            ? .autoEnJaKo
            : .single(localeID: source.id, languageCode: source.languageCode)
        guard let speech = SpeechEngine(mode: recognitionMode) else {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            statusText = "此語言不支援語音辨識：\(source.name)"
            return
        }

        speech.onPartial = { [weak self] transcript in
            Task { @MainActor [weak self] in
                guard let self, self.activeSessionID == sessionID, self.isRunning else { return }
                self.translator.updatePartial(transcript)
            }
        }
        speech.onSentence = { [weak self] transcript in
            Task { @MainActor [weak self] in
                guard let self, self.activeSessionID == sessionID, self.isRunning else { return }
                self.translator.enqueueSentence(transcript)
            }
        }
        speech.onError = { [weak self] message in
            Task { @MainActor [weak self] in
                guard let self, self.activeSessionID == sessionID, self.isRunning else { return }
                self.speechErrorText = message ?? ""
            }
        }

        // 4. 音訊接收（先開監聽，廣播開始後 Extension 才連得上）
        receiver.onPCM = { [weak speech] data in speech?.appendPCM16(data) }
        receiver.onConnected = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.activeSessionID == sessionID, self.isRunning else { return }
                self.broadcastConnected = true
                self.statusText = "廣播已連接，辨識中…"
            }
        }
        receiver.onDisconnected = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.activeSessionID == sessionID, self.isRunning else { return }
                self.broadcastConnected = false
                self.statusText = "廣播已中斷，等待重新連接…"
            }
        }
        receiver.onError = { [weak self] message in
            Task { @MainActor [weak self] in
                guard let self, self.activeSessionID == sessionID, self.isRunning else { return }
                self.stop(finalStatus: message)
            }
        }
        do {
            try receiver.start()
        } catch {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            statusText = "音訊監聽啟動失敗：\(error.localizedDescription)"
            return
        }

        // 5. 啟動辨識、音訊事件監聽與 PiP 浮窗
        self.speech = speech
        addAudioObservers()
        speech.start()

        isRunning = true
        isPiPActive = false
        if source.isAutoDetect {
            statusText = speech.supportsOnDevice
                ? "已開始（自動英日韓）：點下方廣播按鈕開始分享，再切到 YouTube"
                : "已開始（自動英日韓，部分語言用伺服器辨識）：點下方廣播按鈕，再切到 YouTube"
        } else {
            statusText = speech.supportsOnDevice
                ? "已開始：點下方廣播按鈕開始分享，再切到 YouTube"
                : "已開始（此語言用伺服器辨識）：點下方廣播按鈕，再切到 YouTube"
        }

        pipManager.onActiveChanged = { [weak self] active in
            guard let self, self.activeSessionID == sessionID else { return }
            self.isPiPActive = active
        }
        pipManager.onStopped = { [weak self] in
            guard let self, self.activeSessionID == sessionID else { return }
            self.stop()
        }
        pipManager.onFailed = { [weak self] message in
            guard let self, self.activeSessionID == sessionID else { return }
            self.stop(finalStatus: "浮窗啟動失敗：\(message)")
        }
        pipManager.start(content: SubtitleView(translator: translator))
    }

    func resumePiP() {
        guard isRunning else { return }
        try? configureAndActivateAudioSession()
        pipManager.resume()
    }

    func stop(finalStatus: String? = nil) {
        guard isRunning else { return }
        isRunning = false
        broadcastConnected = false
        speechErrorText = ""

        let stopSessionID = UUID()
        activeSessionID = stopSessionID
        removeAudioObservers()

        let remainingSpeech = speech?.stop()
        speech = nil
        receiver.stop()

        statusText = finalStatus ?? "正在翻完最後字幕…"
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.translator.flushRemaining(finalSpeech: remainingSpeech)
            guard self.activeSessionID == stopSessionID else { return }
            self.pipManager.stop()
            self.isPiPActive = false
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            self.statusText = finalStatus ?? "已停止（廣播請點狀態列紅色指示停止）"
        }
    }

    // MARK: - Audio Session & Notifications

    private func configureAndActivateAudioSession() throws {
        let audioSession = AVAudioSession.sharedInstance()
        try audioSession.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
        try audioSession.setActive(true)
    }

    private func addAudioObservers() {
        removeAudioObservers()
        let center = NotificationCenter.default

        let interruptionObserver = center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            let typeRaw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            Task { @MainActor [weak self] in
                guard let self, self.isRunning,
                      let typeRaw,
                      let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }
                if type == .ended {
                    try? self.configureAndActivateAudioSession()
                    self.speech?.handleAudioRouteOrInterruptionChange()
                }
            }
        }

        let routeChangeObserver = center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            let reasonRaw = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            Task { @MainActor [weak self] in
                guard let self, self.isRunning,
                      let reasonRaw,
                      let reason = AVAudioSession.RouteChangeReason(rawValue: reasonRaw) else { return }
                switch reason {
                case .newDeviceAvailable, .oldDeviceUnavailable, .override, .wakeFromSleep:
                    try? self.configureAndActivateAudioSession()
                    self.speech?.handleAudioRouteOrInterruptionChange()
                default:
                    break
                }
            }
        }

        audioObservers = [interruptionObserver, routeChangeObserver]
    }

    private func removeAudioObservers() {
        let center = NotificationCenter.default
        for observer in audioObservers {
            center.removeObserver(observer)
        }
        audioObservers.removeAll()
    }
}

/// 獨立觀察 Translator，避免巢狀 ObservableObject 變更未觸發主畫面重繪，同時不影響整個 Form 效能。
private struct TranslatorStatusView: View {
    @ObservedObject var translator: Translator

    var body: some View {
        if !translator.statusMessage.isEmpty {
            Text(translator.statusMessage)
                .foregroundStyle(.orange)
        }
    }
}

private struct CurrentSubtitleSection: View {
    @ObservedObject var translator: Translator

    var body: some View {
        Section("目前字幕") {
            if translator.isAutoDetectMode && !translator.detectedLanguageDisplayName.isEmpty {
                Text("偵測語言：\(translator.detectedLanguageDisplayName)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if !translator.latestOriginal.isEmpty {
                Text(translator.latestOriginal)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(translator.latestTranslated.isEmpty ? "等待字幕…" : translator.latestTranslated)
                .font(.headline)
        }
    }
}

struct ContentView: View {
    private enum Field: Hashable {
        case apiKey
        case geminiModel
    }

    private static let targetLanguageStorageKey = "targetLanguageID"
    private static let geminiModelSelectionKey = "geminiModelSelection"
    private static let geminiCustomModelKey = "geminiCustomModel"
    private static let legacyGeminiModelKey = "geminiModel"

    @StateObject private var session = SessionController()
    @AppStorage(SourceLanguage.storageKey) private var sourceID = SourceLanguage.auto.id
    @AppStorage(ContentView.targetLanguageStorageKey) private var targetID = "zh-Hant"
    @AppStorage(SubtitleDisplayMode.storageKey) private var subtitleDisplayModeRaw = SubtitleDisplayMode.translationOnly.rawValue
    @AppStorage("geminiEnabled") private var geminiEnabled = false
    @AppStorage(ContentView.geminiModelSelectionKey) private var geminiModelSelection = GeminiModelOption.flashLite35.rawValue
    @AppStorage(ContentView.geminiCustomModelKey) private var geminiCustomModel = ""

    @State private var enTranslationConfig: TranslationSession.Configuration?
    @State private var jaTranslationConfig: TranslationSession.Configuration?
    @State private var zhTranslationConfig: TranslationSession.Configuration?
    @State private var koTranslationConfig: TranslationSession.Configuration?

    @FocusState private var focusedField: Field?
    @State private var apiKeyText = ""
    @State private var keySaved = false
    @State private var keyJustSaved = false
    @State private var keySaveError = ""

    static let autoSource = SourceLanguage.auto

    static let sources: [SourceLanguage] = [
        autoSource,
        SourceLanguage(id: "en-US", translationID: "en", languageCode: "en", name: "English", isAutoDetect: false),
        SourceLanguage(id: "ja-JP", translationID: "ja", languageCode: "ja", name: "日本語", isAutoDetect: false),
        SourceLanguage(id: "ko-KR", translationID: "ko", languageCode: "ko", name: "한국어", isAutoDetect: false),
        SourceLanguage(id: "zh-CN", translationID: "zh-Hans", languageCode: "zh", name: "简体中文", isAutoDetect: false),
    ]
    static let targets: [(id: String, name: String)] = [
        ("zh-Hant", "繁體中文"),
        ("zh-Hans", "简体中文"),
        ("en", "English"),
        ("ja", "日本語"),
    ]

    private var selectedSource: SourceLanguage {
        if SourceLanguage.isLegacyAutoID(sourceID) {
            return Self.autoSource
        }
        return Self.sources.first { $0.id == sourceID } ?? Self.autoSource
    }

    private var selectedDisplayMode: SubtitleDisplayMode {
        SubtitleDisplayMode(rawValue: subtitleDisplayModeRaw) ?? .translationOnly
    }

    private var selectedGeminiModelOption: GeminiModelOption {
        GeminiModelOption(rawValue: geminiModelSelection) ?? .flashLite35
    }

    private var effectiveGeminiModel: String {
        GeminiModelOption.resolveEffectiveModel(
            selectionRaw: geminiModelSelection,
            customModel: geminiCustomModel
        )
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("語言") {
                    Picker("來源語言（直播說的話）", selection: $sourceID) {
                        ForEach(Self.sources) { lang in
                            Text(lang.name).tag(lang.id)
                        }
                    }
                    Picker("翻譯成", selection: $targetID) {
                        ForEach(Self.targets, id: \.id) { target in
                            Text(target.name).tag(target.id)
                        }
                    }
                    if selectedSource.isAutoDetect {
                        Text("英、日、韓語音將自動辨識並翻譯，無需手動切換。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                .disabled(session.isRunning || session.isStarting)

                Section("浮窗顯示") {
                    Picker("顯示模式", selection: $subtitleDisplayModeRaw) {
                        ForEach(SubtitleDisplayMode.allCases) { mode in
                            Text(mode.displayName).tag(mode.rawValue)
                        }
                    }
                    Text("可於字幕播放中即時切換；浮窗也會依直向／橫向自動調整比例。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section("翻譯引擎（選用）") {
                    Toggle("Gemini 批次翻譯（品質優先）", isOn: $geminiEnabled)
                    if geminiEnabled {
                        SecureField("Gemini API key", text: $apiKeyText)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .focused($focusedField, equals: .apiKey)
                            .submitLabel(.done)
                            .onSubmit {
                                if !apiKeyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    saveAPIKey()
                                }
                            }
                        Picker("模型", selection: $geminiModelSelection) {
                            ForEach(GeminiModelOption.allCases) { option in
                                Text(option.displayName).tag(option.rawValue)
                            }
                        }
                        if selectedGeminiModelOption == .custom {
                            TextField("自訂模型名稱（例：gemini-2.5-flash）", text: $geminiCustomModel)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .focused($focusedField, equals: .geminiModel)
                        }
                        // 兩個按鈕各自獨立成 Form 列，避免同一 HStack 列在 SwiftUI Form 中點擊時同時觸發儲存與清除。
                        Button("儲存 key") {
                            saveAPIKey()
                        }
                        Button("清除 key", role: .destructive) {
                            clearAPIKey()
                        }
                        if !keySaveError.isEmpty {
                            Text(keySaveError)
                                .font(.footnote)
                                .foregroundStyle(.red)
                        }
                        Text(keyStatusText)
                            .font(.footnote)
                            .foregroundStyle(keySaved ? Color.green : Color.secondary)
                        Text("免費額度約每天 500 次請求（以 Google project 計，實際以 AI Studio 顯示為準）。App 滿 4 句或約 8 秒打包送一次，等待期間會先顯示裝置端暫定譯文；額度用完自動退回裝置端翻譯，不中斷字幕。免費層送出的文字 Google 可能用來改善產品。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("目前用 Apple 裝置端即時串流翻譯：離線、無限量。開啟 Gemini 模式品質較好，等待批次期間仍會先顯示裝置端暫定譯文。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                .disabled(session.isRunning || session.isStarting)

                Section("操作") {
                    if session.isRunning {
                        HStack {
                            Text("2. 開始螢幕廣播")
                            Spacer()
                            BroadcastPickerView().frame(width: 60, height: 60)
                        }
                        if !session.isPiPActive {
                            Button("重新顯示字幕浮窗") {
                                session.resumePiP()
                            }
                        }
                        Text("3. 切到 YouTube 開直播，字幕浮窗會浮在上面")
                            .font(.footnote)
                        Button("停止", role: .destructive) { session.stop() }
                    } else {
                        Button(session.isStarting ? "啟動中…" : "1. 開始翻譯") {
                            let targetName = Self.targets.first { $0.id == targetID }?.name ?? "繁體中文"
                            Task {
                                await session.start(
                                    source: selectedSource,
                                    targetID: targetID,
                                    targetName: targetName,
                                    displayMode: selectedDisplayMode,
                                    geminiEnabled: geminiEnabled,
                                    geminiModel: effectiveGeminiModel
                                )
                            }
                        }
                        .disabled(session.isStarting)
                    }
                }

                Section("狀態") {
                    Text(session.statusText)
                    if session.isRunning {
                        Text(session.broadcastConnected ? "廣播：已連接" : "廣播：等待開始分享…")
                    }
                    if !session.speechErrorText.isEmpty {
                        Text(session.speechErrorText)
                            .foregroundStyle(.orange)
                    }
                    TranslatorStatusView(translator: session.translator)
                }

                if session.isRunning {
                    CurrentSubtitleSection(translator: session.translator)
                }
            }
            .navigationTitle("LiveSub 即時字幕")
            .onAppear {
                SourceLanguage.migrateLegacySelectionIfNeeded()
                if SourceLanguage.isLegacyAutoID(sourceID) {
                    sourceID = SourceLanguage.auto.id
                }
                migrateLegacyGeminiModelIfNeeded()
                loadSavedAPIKey()
                session.translator.displayMode = selectedDisplayMode
                updateTranslationConfigs()
            }
            .onChange(of: apiKeyText) { oldValue, newValue in
                if oldValue.trimmingCharacters(in: .whitespacesAndNewlines)
                    != newValue.trimmingCharacters(in: .whitespacesAndNewlines) {
                    keyJustSaved = false
                    keySaveError = ""
                }
            }
            .onChange(of: geminiEnabled) { _, enabled in
                if enabled && apiKeyText.isEmpty {
                    loadSavedAPIKey()
                }
            }
            .onChange(of: subtitleDisplayModeRaw) { _, _ in
                session.translator.displayMode = selectedDisplayMode
            }
            .onChange(of: sourceID) { _, _ in
                updateTranslationConfigs()
            }
            .onChange(of: targetID) { _, _ in
                updateTranslationConfigs()
            }
            .background {
                ZStack {
                    Color.clear
                        .translationTask(enTranslationConfig) { translationSession in
                            await session.translator.runAppleTranslationLoop(for: "en", using: translationSession)
                        }
                    Color.clear
                        .translationTask(jaTranslationConfig) { translationSession in
                            await session.translator.runAppleTranslationLoop(for: "ja", using: translationSession)
                        }
                    Color.clear
                        .translationTask(zhTranslationConfig) { translationSession in
                            await session.translator.runAppleTranslationLoop(for: "zh", using: translationSession)
                        }
                    Color.clear
                        .translationTask(koTranslationConfig) { translationSession in
                            await session.translator.runAppleTranslationLoop(for: "ko", using: translationSession)
                        }
                }
                .allowsHitTesting(false)
            }
        }
    }

    private var keyStatusText: String {
        if keyJustSaved && keySaved {
            return "已儲存！key 已存在手機 Keychain（不會進程式碼）。"
        }
        return keySaved
            ? "key 已存在手機 Keychain（不會進程式碼）。"
            : "尚未儲存 key；沒 key 時自動用裝置端翻譯。"
    }

    private func migrateLegacyGeminiModelIfNeeded() {
        let defaults = UserDefaults.standard
        guard defaults.string(forKey: Self.geminiModelSelectionKey) == nil,
              let legacyRaw = defaults.string(forKey: Self.legacyGeminiModelKey) else { return }
        let cleaned = legacyRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }

        if cleaned == GeminiModelOption.flashLite35.rawValue {
            geminiModelSelection = GeminiModelOption.flashLite35.rawValue
        } else if cleaned == GeminiModelOption.flashLite31.rawValue {
            geminiModelSelection = GeminiModelOption.flashLite31.rawValue
        } else {
            geminiModelSelection = GeminiModelOption.custom.rawValue
            geminiCustomModel = cleaned
        }
    }

    private func loadSavedAPIKey() {
        switch KeychainStore.loadResult() {
        case .success(let savedKey):
            if let savedKey {
                apiKeyText = savedKey
                keySaved = true
            } else {
                keySaved = false
            }
            keyJustSaved = false
            keySaveError = ""
        case .failure(let error):
            keySaved = false
            keyJustSaved = false
            keySaveError = error.localizedDescription
        }
    }

    private func saveAPIKey() {
        let trimmed = apiKeyText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            keyJustSaved = false
            keySaveError = "請先輸入或貼上 Gemini API key（若要刪除已儲存的 key，請點「清除 key」）。"
            refreshStoredKeyFlag()
            return
        }

        switch KeychainStore.save(trimmed) {
        case .success:
            if apiKeyText != trimmed {
                apiKeyText = trimmed
            }
            keySaved = true
            keyJustSaved = true
            keySaveError = ""
            focusedField = nil
        case .failure(let error):
            // 寫入失敗時保留輸入欄內容，讓使用者看得到錯誤碼也不必重新貼上。
            keyJustSaved = false
            keySaveError = error.localizedDescription
            refreshStoredKeyFlag()
        }
    }

    private func clearAPIKey() {
        switch KeychainStore.delete() {
        case .success:
            apiKeyText = ""
            keySaved = false
            keyJustSaved = false
            keySaveError = ""
            focusedField = nil
        case .failure(let error):
            keyJustSaved = false
            keySaveError = error.localizedDescription
            refreshStoredKeyFlag()
        }
    }

    private func refreshStoredKeyFlag() {
        if case .success(let existing) = KeychainStore.loadResult() {
            keySaved = (existing != nil)
        } else {
            keySaved = false
        }
    }

    private func updateTranslationConfigs() {
        let targetLanguage = Locale.Language(identifier: targetID)
        let source = selectedSource

        if source.isAutoDetect {
            enTranslationConfig = (targetID == "en")
                ? nil
                : TranslationSession.Configuration(source: Locale.Language(identifier: "en"), target: targetLanguage)
            jaTranslationConfig = (targetID == "ja")
                ? nil
                : TranslationSession.Configuration(source: Locale.Language(identifier: "ja"), target: targetLanguage)
            koTranslationConfig = (targetID == "ko")
                ? nil
                : TranslationSession.Configuration(source: Locale.Language(identifier: "ko"), target: targetLanguage)
            zhTranslationConfig = nil
            return
        }

        enTranslationConfig = nil
        jaTranslationConfig = nil
        zhTranslationConfig = nil
        koTranslationConfig = nil

        guard source.translationLanguage != targetLanguage else { return }
        if source.languageCode == "zh" && (targetID == "zh-Hant" || targetID == "zh-Hans") {
            return
        }
        let cfg = TranslationSession.Configuration(source: source.translationLanguage, target: targetLanguage)
        switch source.languageCode {
        case "en": enTranslationConfig = cfg
        case "ja": jaTranslationConfig = cfg
        case "zh": zhTranslationConfig = cfg
        case "ko": koTranslationConfig = cfg
        default: break
        }
    }
}
