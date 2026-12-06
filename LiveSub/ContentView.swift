import SwiftUI
import AVFoundation
import Translation

struct SourceLanguage: Identifiable, Hashable {
    let id: String          // 語音辨識 locale
    let name: String
    var translationLanguage: Locale.Language { Locale.Language(identifier: String(id.prefix(2))) }
}

@MainActor
final class SessionController: ObservableObject {
    @Published var isRunning = false
    @Published var broadcastConnected = false
    @Published var statusText = "尚未開始"

    let translator = Translator()
    private let receiver = AudioReceiver()
    private let pipManager = PiPManager()
    private var speech: SpeechEngine?

    func start(source: SourceLanguage, targetName: String, geminiEnabled: Bool, geminiModel: String) async {
        guard !isRunning else { return }

        translator.geminiEnabled = geminiEnabled
        translator.geminiModel = geminiModel
        translator.sourceName = source.name
        translator.targetName = targetName
        if geminiEnabled, KeychainStore.load() == nil {
            translator.statusMessage = "Gemini 已開啟但尚未儲存 key，目前用裝置端翻譯"
        }

        // 1. 語音辨識權限
        let authorized = await SpeechEngine.requestAuthorization()
        guard authorized else {
            statusText = "需要語音辨識權限（設定 → LiveSub → 語音辨識）"
            return
        }

        // 2. Audio Session：背景存活且不打斷 YouTube 播放
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            statusText = "Audio Session 設定失敗：\(error.localizedDescription)"
            return
        }

        // 3. 語音辨識引擎
        guard let speech = SpeechEngine(locale: Locale(identifier: source.id)) else {
            statusText = "此語言不支援語音辨識：\(source.name)"
            return
        }
        self.speech = speech
        speech.onPartial = { [weak self] text in
            Task { @MainActor in self?.translator.partialOriginal = text }
        }
        speech.onSentence = { [weak self] text in
            Task { @MainActor in
                guard let self else { return }
                self.translator.partialOriginal = ""
                await self.translator.translateSentence(text)
            }
        }

        // 4. 音訊接收（先開監聽，廣播開始後 Extension 才連得上）
        receiver.onPCM = { [weak speech] data in speech?.appendPCM16(data) }
        receiver.onConnected = { [weak self] in
            Task { @MainActor in
                self?.broadcastConnected = true
                self?.statusText = "廣播已連接，辨識中…"
            }
        }
        do {
            try receiver.start()
        } catch {
            statusText = "音訊監聽啟動失敗：\(error.localizedDescription)"
            return
        }

        // 5. 辨識與 PiP 浮窗
        speech.start()
        pipManager.onStopped = { [weak self] in
            Task { @MainActor in self?.stop() }
        }
        pipManager.onFailed = { [weak self] message in
            Task { @MainActor in
                guard let self else { return }
                self.stop()
                self.statusText = "浮窗啟動失敗：\(message)（請確認沒有其他 PiP 正在用，再重試）"
            }
        }
        pipManager.start(content: SubtitleView(translator: translator))

        isRunning = true
        statusText = speech.supportsOnDevice
            ? "已開始：點下方廣播按鈕開始分享，再切到 YouTube"
            : "已開始（此語言用伺服器辨識）：點下方廣播按鈕，再切到 YouTube"
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        speech?.stop()
        receiver.stop()
        speech = nil
        broadcastConnected = false
        statusText = "正在翻完最後字幕…"
        Task {
            await translator.flushRemaining()
            pipManager.stop()
            statusText = "已停止（廣播請點狀態列紅色指示停止）"
        }
    }
}

struct ContentView: View {
    @StateObject private var session = SessionController()
    @State private var source: SourceLanguage = ContentView.sources[0]
    @State private var targetID = "zh-Hant"
    @AppStorage("geminiEnabled") private var geminiEnabled = false
    @AppStorage("geminiModel") private var geminiModel = "gemini-3.5-flash-lite"
    @State private var apiKeyText = ""
    @State private var keySaved = false

    static let sources: [SourceLanguage] = [
        SourceLanguage(id: "en-US", name: "English"),
        SourceLanguage(id: "ja-JP", name: "日本語"),
        SourceLanguage(id: "ko-KR", name: "한국어"),
        SourceLanguage(id: "zh-CN", name: "简体中文"),
    ]
    static let targets: [(id: String, name: String)] = [
        ("zh-Hant", "繁體中文"),
        ("zh-Hans", "简体中文"),
        ("en", "English"),
        ("ja", "日本語"),
    ]

    var body: some View {
        NavigationStack {
            Form {
                Section("語言") {
                    Picker("來源語言（直播說的話）", selection: $source) {
                        ForEach(Self.sources) { lang in
                            Text(lang.name).tag(lang)
                        }
                    }
                    Picker("翻譯成", selection: $targetID) {
                        ForEach(Self.targets, id: \.id) { target in
                            Text(target.name).tag(target.id)
                        }
                    }
                }
                .disabled(session.isRunning)

                Section("翻譯引擎（選用）") {
                    Toggle("Gemini 批次翻譯（品質優先）", isOn: $geminiEnabled)
                    if geminiEnabled {
                        SecureField("Gemini API key", text: $apiKeyText)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        TextField("模型", text: $geminiModel)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        HStack {
                            Button("儲存 key") {
                                let trimmed = apiKeyText.trimmingCharacters(in: .whitespacesAndNewlines)
                                if trimmed.isEmpty {
                                    KeychainStore.delete()
                                    keySaved = false
                                } else {
                                    KeychainStore.save(trimmed)
                                    keySaved = true
                                }
                            }
                            Spacer()
                            Button("清除 key", role: .destructive) {
                                KeychainStore.delete()
                                apiKeyText = ""
                                keySaved = false
                            }
                        }
                        Text(keySaved ? "key 已存在手機 Keychain（不會進程式碼）。" : "尚未儲存 key；沒 key 時自動用裝置端翻譯。")
                            .font(.footnote)
                        Text("免費額度約每天 500 次請求（以 Google project 計，實際以 AI Studio 顯示為準）。App 滿 4 句或約 8 秒打包送一次，約可看 80 分鐘以上直播；額度用完自動退回裝置端翻譯，不中斷字幕。免費層送出的文字 Google 可能用來改善產品。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("目前用 Apple 裝置端翻譯：即時、離線、無限量。開啟 Gemini 模式品質較好，但字幕會一波一波出來。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                .disabled(session.isRunning)

                Section("操作") {
                    if session.isRunning {
                        HStack {
                            Text("2. 開始螢幕廣播")
                            Spacer()
                            BroadcastPickerView().frame(width: 60, height: 60)
                        }
                        Text("3. 切到 YouTube 開直播，字幕浮窗會浮在上面")
                            .font(.footnote)
                        Button("停止", role: .destructive) { session.stop() }
                    } else {
                        Button("1. 開始翻譯") {
                            let targetName = Self.targets.first { $0.id == targetID }?.name ?? "繁體中文"
                            Task { await session.start(source: source, targetName: targetName, geminiEnabled: geminiEnabled, geminiModel: geminiModel) }
                        }
                    }
                }

                Section("狀態") {
                    Text(session.statusText)
                    if session.isRunning {
                        Text(session.broadcastConnected ? "廣播：已連接" : "廣播：等待開始分享…")
                    }
                    if !session.translator.statusMessage.isEmpty {
                        Text(session.translator.statusMessage).foregroundStyle(.orange)
                    }
                }

                if session.isRunning {
                    Section("目前字幕") {
                        Text(session.translator.partialOriginal.isEmpty
                             ? session.translator.latestOriginal
                             : session.translator.partialOriginal)
                            .font(.caption).foregroundStyle(.secondary)
                        Text(session.translator.latestTranslated)
                            .font(.headline)
                    }
                }
            }
            .navigationTitle("LiveSub 即時字幕")
            .onAppear {
                apiKeyText = KeychainStore.load() ?? ""
                keySaved = !apiKeyText.isEmpty
            }
            .translationTask(
                source: source.translationLanguage,
                target: Locale.Language(identifier: targetID)
            ) { translationSession in
                session.translator.session = translationSession
                try? await translationSession.prepareTranslation()
            }
            .id("\(source.id)-\(targetID)")
        }
    }
}
