import SwiftUI
import Translation

// MARK: - Subviews Observing Translator Independently

/// 獨立觀察 Translator 狀態訊息，避免高頻字幕更新重繪整個設定 Form。
private struct TranslatorStatusBanner: View {
    @ObservedObject var translator: Translator

    var body: some View {
        if !translator.statusMessage.isEmpty {
            let isInfo = translator.statusSeverity == .info
            let tint: Color = isInfo ? .blue : .orange
            let icon = isInfo ? "info.circle.fill" : "exclamationmark.triangle.fill"

            InlineStatusCallout(icon: icon, message: translator.statusMessage, tint: tint)
        }
    }
}

/// 獨立觀察 Translator 引擎狀態標籤（執行中顯示目前實際運作的翻譯引擎）。
private struct EngineStatusBadge: View {
    @ObservedObject var translator: Translator

    var body: some View {
        let isGemini = translator.isUsingGeminiActive
        StatusPill(
            icon: isGemini ? "sparkles" : "iphone",
            text: isGemini ? "Gemini 批次" : "裝置端翻譯",
            tint: isGemini ? .indigo : .teal
        )
    }
}

/// 獨立觀察自動偵測語言標籤，避免高頻字幕更新重繪整個設定 Form。
private struct DetectedLanguageBadge: View {
    @ObservedObject var translator: Translator

    var body: some View {
        if translator.isAutoDetectMode && !translator.detectedLanguageDisplayName.isEmpty {
            HStack(spacing: 4) {
                Image(systemName: "waveform")
                    .font(.caption2.weight(.semibold))
                    .accessibilityHidden(true)
                Text(translator.detectedLanguageDisplayName)
                    .font(.caption2.weight(.semibold))
            }
            .foregroundStyle(.blue)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Color.blue.opacity(0.14), in: Capsule())
        }
    }
}

/// 將 SwiftUI 底部停駐區橋接至 UIKit `DockedPiPContainerView`，承載 PiP 的 `AVSampleBufferDisplayLayer`。
private struct DockedPiPSourceRepresentable: UIViewRepresentable {
    let onLayoutReady: (DockedPiPContainerView) -> Void

    func makeUIView(context: Context) -> DockedPiPContainerView {
        let view = DockedPiPContainerView()
        view.onLayoutReady = onLayoutReady
        return view
    }

    func updateUIView(_ uiView: DockedPiPContainerView, context: Context) {
        uiView.onLayoutReady = onLayoutReady
    }
}

/// 前景執行期間固定停駐於 App 底部的字幕區域（如 YouTube / Bilibili / Netflix 停駐式播放器）：
/// 切出 App 時系統會由此停駐區自動彈出 PiP 浮窗，返回 App 時則平滑停駐回此處。
private struct DockedSubtitleBar: View {
    @ObservedObject var session: SessionController

    private static let aspectRatio = PiPManager.preferredPiPSize.width / PiPManager.preferredPiPSize.height

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Circle()
                    .fill(session.broadcastConnected ? Color.green : Color.orange)
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)
                Text("即時字幕")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                DetectedLanguageBadge(translator: session.translator)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: 460)

            ZStack {
                SubtitleView(translator: session.translator)
                DockedPiPSourceRepresentable { view in
                    session.attachDockedSourceView(view)
                }
            }
            .frame(maxWidth: 460)
            .aspectRatio(Self.aspectRatio, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
            )
            .shadow(color: Color.black.opacity(0.16), radius: 10, x: 0, y: 4)
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity)
        .background(.bar)
        .overlay(alignment: .top) {
            Divider()
        }
    }
}

// MARK: - Reusable Semantic UI Components

private struct StatusPill: View {
    let icon: String
    let text: String
    let tint: Color

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.caption2.weight(.semibold))
                .accessibilityHidden(true)
            Text(text)
                .font(.caption.weight(.medium))
                .lineLimit(1)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(tint.opacity(0.14), in: Capsule())
        .accessibilityElement(children: .combine)
    }
}

private struct InlineStatusCallout: View {
    let icon: String
    let message: String
    let tint: Color

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(tint)
                .padding(.top, 1)
                .accessibilityHidden(true)
            Text(message)
                .font(.footnote)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

private struct StepBadge: View {
    let number: Int
    let tint: Color

    var body: some View {
        Text("\(number)")
            .font(.caption.weight(.bold))
            .foregroundStyle(.white)
            .frame(width: 22, height: 22)
            .background(tint, in: Circle())
            .accessibilityHidden(true)
    }
}

// MARK: - Main ContentView

struct ContentView: View {
    private enum Field: Hashable {
        case apiKey
        case geminiModel
    }

    private static let targetLanguageStorageKey = "targetLanguageID"
    private static let geminiModelSelectionKey = "geminiModelSelection"
    private static let geminiCustomModelKey = "geminiCustomModel"
    private static let legacyGeminiModelKey = "geminiModel"

    @Environment(\.scenePhase) private var scenePhase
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

    private var settingsLocked: Bool {
        session.isRunning || session.isStarting || session.isStopping
    }

    private var statusBadgeColor: Color {
        if session.hasFatalError { return .red }
        if session.isStarting || session.isStopping { return .blue }
        if session.isRunning {
            return session.broadcastConnected ? .green : .orange
        }
        return .secondary
    }

    private var statusHeadline: String {
        if session.hasFatalError { return "發生錯誤" }
        if session.isStopping { return "正在結束…" }
        if session.isStarting { return "啟動中…" }
        if session.isRunning {
            return session.broadcastConnected ? "即時翻譯中" : "等待螢幕廣播"
        }
        return "準備就緒"
    }

    var body: some View {
        NavigationStack {
            Form {
                sessionControlSection
                languageSection
                displayModeSection
                translationEngineSection
            }
            .formStyle(.grouped)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if session.isRunning {
                    DockedSubtitleBar(session: session)
                }
            }
            .navigationTitle("LiveSub 即時字幕")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("完成") {
                        focusedField = nil
                    }
                }
            }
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
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    reviveMissingTranslationWorkersIfNeeded()
                }
            }
            .background {
                ZStack {
                    Color.clear
                        .translationTask(enTranslationConfig) { translationSession in
                            await session.translator.runAppleTranslationLoop(
                                for: "en",
                                sourceLanguage: Locale.Language(identifier: "en"),
                                targetLanguage: Locale.Language(identifier: targetID),
                                using: translationSession
                            )
                        }
                    Color.clear
                        .translationTask(jaTranslationConfig) { translationSession in
                            await session.translator.runAppleTranslationLoop(
                                for: "ja",
                                sourceLanguage: Locale.Language(identifier: "ja"),
                                targetLanguage: Locale.Language(identifier: targetID),
                                using: translationSession
                            )
                        }
                    Color.clear
                        .translationTask(zhTranslationConfig) { translationSession in
                            await session.translator.runAppleTranslationLoop(
                                for: "zh",
                                sourceLanguage: Locale.Language(identifier: "zh-Hans"),
                                targetLanguage: Locale.Language(identifier: targetID),
                                using: translationSession
                            )
                        }
                    Color.clear
                        .translationTask(koTranslationConfig) { translationSession in
                            await session.translator.runAppleTranslationLoop(
                                for: "ko",
                                sourceLanguage: Locale.Language(identifier: "ko"),
                                targetLanguage: Locale.Language(identifier: targetID),
                                using: translationSession
                            )
                        }
                }
                .allowsHitTesting(false)
            }
        }
    }

    // MARK: - Sections

    private var sessionControlSection: some View {
        Section {
            // 狀態摘要卡片
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(statusBadgeColor)
                        .frame(width: 9, height: 9)
                        .accessibilityHidden(true)
                    Text(statusHeadline)
                        .font(.headline)
                        .foregroundStyle(.primary)
                    Spacer(minLength: 4)
                    if session.isStarting || session.isStopping {
                        ProgressView()
                            .controlSize(.small)
                    }
                }

                Text(session.statusText)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if session.isRunning {
                    liveStatusPills
                }

                if !session.speechErrorText.isEmpty {
                    InlineStatusCallout(
                        icon: "exclamationmark.triangle.fill",
                        message: session.speechErrorText,
                        tint: .orange
                    )
                }

                TranslatorStatusBanner(translator: session.translator)
            }
            .padding(.vertical, 4)
            .accessibilityElement(children: .contain)

            // 操作控制列
            if session.isRunning {
                HStack(alignment: .center, spacing: 12) {
                    StepBadge(number: 2, tint: .blue)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("開始螢幕廣播")
                            .font(.body.weight(.medium))
                            .foregroundStyle(.primary)
                        Text(session.broadcastConnected ? "系統音訊已連接" : "點右側按鈕分享系統音訊")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    ZStack {
                        Circle()
                            .fill(Color.blue.opacity(0.12))
                            .frame(width: 52, height: 52)
                            .allowsHitTesting(false)
                        BroadcastPickerView()
                            .frame(width: 56, height: 56)
                    }
                }
                .padding(.vertical, 2)

                HStack(alignment: .top, spacing: 12) {
                    StepBadge(number: 3, tint: .secondary)
                    Text("切到 YouTube 開直播，底部字幕會自動變成浮窗；回到 App 會自動停駐回底部")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 2)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("步驟 3：切到 YouTube 開直播，底部字幕會自動變成浮窗；回到 App 會自動停駐回底部")

                Button(role: .destructive) {
                    session.stop()
                } label: {
                    Label("停止", systemImage: "stop.circle.fill")
                        .font(.body.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .accessibilityLabel("停止即時字幕翻譯")
                .accessibilityHint("停止螢幕廣播、語音辨識、翻譯並關閉字幕浮窗")
            } else {
                Button {
                    focusedField = nil
                    reviveMissingTranslationWorkersIfNeeded()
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
                } label: {
                    HStack(spacing: 8) {
                        if session.isStarting {
                            ProgressView()
                                .tint(.white)
                        } else {
                            Image(systemName: "play.fill")
                                .accessibilityHidden(true)
                        }
                        Text(session.isStarting ? "啟動中…" : "1. 開始翻譯")
                            .font(.headline)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16))
                .disabled(session.isStarting || session.isStopping)
                .accessibilityLabel(session.isStarting ? "啟動翻譯中" : "步驟 1：開始翻譯")
                .accessibilityHint("啟動語音辨識、音訊接收與底部即時字幕")
            }
        } header: {
            Text("即時字幕")
        }
    }

    @ViewBuilder
    private var liveStatusPills: some View {
        let broadcastPill = StatusPill(
            icon: session.broadcastConnected ? "antenna.radiowaves.left.and.right" : "antenna.radiowaves.left.and.right.slash",
            text: session.broadcastConnected ? "廣播已連接" : "等待廣播",
            tint: session.broadcastConnected ? .green : .orange
        )
        let pipPill = StatusPill(
            icon: "dock.rectangle",
            text: "底部停駐・背景浮窗",
            tint: .blue
        )
        let enginePill = EngineStatusBadge(translator: session.translator)

        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                broadcastPill
                pipPill
                enginePill
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    broadcastPill
                    pipPill
                }
                enginePill
            }
            VStack(alignment: .leading, spacing: 6) {
                broadcastPill
                pipPill
                enginePill
            }
        }
    }

    private var languageSection: some View {
        Section {
            Picker(selection: $sourceID) {
                ForEach(Self.sources) { lang in
                    Text(lang.name).tag(lang.id)
                }
            } label: {
                Label("來源語言", systemImage: "waveform")
            }
            .accessibilityLabel("來源語言，直播說的話")

            Picker(selection: $targetID) {
                ForEach(Self.targets, id: \.id) { target in
                    Text(target.name).tag(target.id)
                }
            } label: {
                Label("翻譯成", systemImage: "character.book.closed")
            }
            .accessibilityLabel("翻譯目標語言")
        } header: {
            Text("語言")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if selectedSource.isAutoDetect {
                    Text("英、日、韓語音將自動辨識並翻譯，無需手動切換。")
                } else {
                    Text("選擇直播說的語言與想要顯示的字幕語言。")
                }
                if settingsLocked {
                    Text("翻譯進行中暫時鎖定語言設定；停止後可變更。")
                }
            }
        }
        .disabled(settingsLocked)
    }

    private var displayModeSection: some View {
        Section {
            Picker(selection: $subtitleDisplayModeRaw) {
                ForEach(SubtitleDisplayMode.allCases) { mode in
                    Text(mode.displayName).tag(mode.rawValue)
                }
            } label: {
                Label("顯示模式", systemImage: "pip")
            }
            .accessibilityLabel("字幕浮窗顯示模式")
        } header: {
            Text("字幕顯示")
        } footer: {
            Text("可於翻譯進行中即時切換底部與浮窗的顯示模式。")
        }
    }

    private var translationEngineSection: some View {
        Section {
            Toggle(isOn: $geminiEnabled) {
                Label("Gemini 批次翻譯（品質優先）", systemImage: "sparkles")
            }
            .accessibilityHint("開啟後使用 Gemini 批次翻譯提升口語品質，等待期間先顯示裝置端暫定譯文")

            if geminiEnabled {
                HStack(spacing: 8) {
                    Image(systemName: keySaved ? "checkmark.shield.fill" : "key.fill")
                        .foregroundStyle(keySaved ? Color.green : Color.secondary)
                        .accessibilityHidden(true)
                    Text(keyStatusText)
                        .font(.footnote)
                        .foregroundStyle(keySaved ? Color.green : Color.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)

                SecureField("Gemini API key", text: $apiKeyText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($focusedField, equals: .apiKey)
                    .submitLabel(.done)
                    .accessibilityLabel("Gemini API key 輸入欄")
                    .onSubmit {
                        if !apiKeyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            saveAPIKey()
                        }
                    }

                Picker(selection: $geminiModelSelection) {
                    ForEach(GeminiModelOption.allCases) { option in
                        Text(option.displayName).tag(option.rawValue)
                    }
                } label: {
                    Label("模型", systemImage: "cpu")
                }
                .accessibilityLabel("Gemini 模型選擇")

                if selectedGeminiModelOption == .custom {
                    TextField("自訂模型名稱（例：gemini-2.5-flash）", text: $geminiCustomModel)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($focusedField, equals: .geminiModel)
                        .submitLabel(.done)
                        .accessibilityLabel("自訂 Gemini 模型名稱")
                }

                if !keySaveError.isEmpty {
                    InlineStatusCallout(
                        icon: "exclamationmark.circle.fill",
                        message: keySaveError,
                        tint: .red
                    )
                }

                // 兩個按鈕各自獨立成 Form 列，避免同一 HStack 列在 SwiftUI Form 中點擊時同時觸發儲存與清除。
                Button {
                    saveAPIKey()
                } label: {
                    Label("儲存 key", systemImage: "checkmark.circle")
                }
                .accessibilityHint("將 API key 安全儲存至裝置 Keychain")

                Button(role: .destructive) {
                    clearAPIKey()
                } label: {
                    Label("清除 key", systemImage: "trash")
                }
                .accessibilityHint("從裝置 Keychain 移除已儲存的 API key")
            }
        } header: {
            Text("翻譯引擎（選用）")
        } footer: {
            if geminiEnabled {
                Text("免費額度約每天 500 次請求（以 Google project 計，實際以 AI Studio 顯示為準）。App 滿 4 句或約 8 秒打包送一次，等待期間會先顯示裝置端暫定譯文；額度用完自動退回裝置端翻譯，不中斷字幕。免費層送出的文字 Google 可能用來改善產品。")
            } else {
                Text("目前用 Apple 裝置端即時串流翻譯：離線、無限量。開啟 Gemini 模式品質較好，等待批次期間仍會先顯示裝置端暫定譯文。")
            }
        }
        .disabled(settingsLocked)
    }

    // MARK: - Keychain & Settings Helpers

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

    /// 若先前有 `.translationTask` 因背景切換或暫時性錯誤而退出，透過 `invalidate()` 自動重新啟動該語種 worker。
    private func reviveMissingTranslationWorkersIfNeeded() {
        if enTranslationConfig != nil && session.translator.needsWorkerRevival(for: "en") {
            enTranslationConfig?.invalidate()
        }
        if jaTranslationConfig != nil && session.translator.needsWorkerRevival(for: "ja") {
            jaTranslationConfig?.invalidate()
        }
        if zhTranslationConfig != nil && session.translator.needsWorkerRevival(for: "zh") {
            zhTranslationConfig?.invalidate()
        }
        if koTranslationConfig != nil && session.translator.needsWorkerRevival(for: "ko") {
            koTranslationConfig?.invalidate()
        }
    }
}
