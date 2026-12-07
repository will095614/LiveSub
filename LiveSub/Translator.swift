import Foundation
import NaturalLanguage
import Translation

/// PiP 浮窗顯示模式：預設「只顯示譯文」，可切換回「原文＋譯文」。
enum SubtitleDisplayMode: String, CaseIterable, Identifiable, Sendable {
    static let storageKey = "subtitleDisplayMode"

    case translationOnly
    case originalAndTranslation

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .translationOnly:
            return "只顯示譯文"
        case .originalAndTranslation:
            return "原文＋譯文"
        }
    }
}

enum TranslatorStatusSeverity: Equatable, Sendable {
    case none
    case info
    case warning
}

/// 已定案（finalized）的單段字幕；支援在 Gemini 回傳後就地升級譯文。
struct CommittedSubtitle: Identifiable, Equatable, Sendable {
    let id: UUID
    let original: String
    var translated: String
    let languageCode: String
    var hasAppleTranslation: Bool
    var hasGeminiUpgrade: Bool
}

/// 裝置端中文繁簡判斷與轉換（使用重用的 NaturalLanguage 辨識器 + ICU StringTransform）。
@MainActor
enum ChineseScriptConverter {
    private static let hansToHant = StringTransform(rawValue: "Hans-Hant")
    private static let hantToHans = StringTransform(rawValue: "Hant-Hans")
    private static let recognizer = NLLanguageRecognizer()
    private static let constraints: [NLLanguage] = [.traditionalChinese, .simplifiedChinese]

    /// 中文句子轉繁體：若本身已是繁體中文則原樣保留，若為簡體則於裝置端轉為繁體。
    static func toTraditionalIfNeeded(_ text: String, recognizerLocaleID: String) -> String {
        guard !text.isEmpty else { return text }

        recognizer.reset()
        recognizer.languageConstraints = constraints
        recognizer.processString(text)
        let hypotheses = recognizer.languageHypotheses(withMaximum: 2)
        let tradProb = hypotheses[.traditionalChinese] ?? 0
        let simpProb = hypotheses[.simplifiedChinese] ?? 0

        let toSimp = text.applyingTransform(hantToHans, reverse: false) ?? text
        let toTrad = text.applyingTransform(hansToHant, reverse: false) ?? text

        let tradSpecificCount = differingCharacterCount(text, toSimp)
        let simpConvertibleCount = differingCharacterCount(text, toTrad)

        let lowerLocale = recognizerLocaleID.lowercased()
        if lowerLocale.hasPrefix("zh-tw") || lowerLocale.hasPrefix("zh-hant") {
            let clearlySimplified = simpProb >= 0.72
                && simpProb > tradProb + 0.25
                && simpConvertibleCount > tradSpecificCount
            return clearlySimplified ? toTrad : text
        }

        if tradSpecificCount > 0 && simpConvertibleCount == 0 {
            return text
        }
        if tradProb >= 0.72 && tradProb > simpProb + 0.25 && tradSpecificCount >= simpConvertibleCount {
            return text
        }
        return toTrad
    }

    static func toSimplifiedIfNeeded(_ text: String, recognizerLocaleID: String) -> String {
        guard !text.isEmpty else { return text }
        let lowerLocale = recognizerLocaleID.lowercased()
        if lowerLocale.hasPrefix("zh-cn") || lowerLocale.hasPrefix("zh-hans") {
            return text
        }
        return text.applyingTransform(hantToHans, reverse: false) ?? text
    }

    private static func differingCharacterCount(_ a: String, _ b: String) -> Int {
        var diffs = 0
        for (ca, cb) in zip(a, b) where ca != cb {
            diffs += 1
        }
        diffs += abs(a.count - b.count)
        return diffs
    }
}

/// 翻譯引擎：
/// - 支援即時串流局部翻譯（首段快速出字，後續 700ms 防抖／節流上限，新請求取代並取消未執行舊請求）
/// - 定案文字若與最新暫定翻譯原文完全相同，直接沿用譯文，避免重複呼叫裝置端翻譯
/// - 已定案（finalized）字幕保留顯示，不會被剛進來的 1 個新字覆蓋；進行中的局部譯文附加在後
/// - 支援多語「自動（英日韓）」與單語模式
/// - 啟用 Gemini 批次模式時，等待批次期間先顯示 Apple 暫定譯文，Gemini 回傳後就地替換
@MainActor
final class Translator: ObservableObject {
    @Published var displayMode: SubtitleDisplayMode
    @Published private(set) var committedSegments: [CommittedSubtitle] = []
    @Published var latestOriginal = ""
    @Published var latestTranslated = ""
    @Published var partialOriginal = ""
    @Published var partialTranslated = ""
    @Published var detectedLanguageCode = ""
    @Published var statusMessage = ""
    @Published private(set) var statusSeverity: TranslatorStatusSeverity = .none
    @Published private(set) var readyAppleLanguages: Set<String> = []

    // 本階段設定（由 SessionController 在開始時寫入）
    var geminiEnabled = false
    var geminiModel = GeminiTranslator.defaultModel
    var sourceName = "自動（英日韓）"
    var targetID = "zh-Hant"
    var targetName = "繁體中文"
    var isAutoDetectMode = true

    var isUsingGeminiActive: Bool { geminiActive }

    private struct AppleJob {
        let id: UUID
        let text: String
        let continuation: CheckedContinuation<Result<String, Error>, Never>
    }

    private final class AppleWorkerState {
        let workerID: UUID
        var isReady = false
        var preparationError: String?
        var jobs: [AppleJob] = []
        var signal: CheckedContinuation<Void, Never>?

        init(workerID: UUID) {
            self.workerID = workerID
        }
    }

    private struct QueuedFinalItem {
        let segmentID: UUID
        let text: String
        let languageCode: String
        let recognizerLocaleID: String
        let isProvisionalForGemini: Bool
    }

    private struct QueuedGeminiItem {
        let segmentID: UUID
        let text: String
        let languageCode: String
    }

    // 每個來源語種（"en" / "ja" / "zh" / "ko"）各自的 Apple Translation worker；
    // TranslationSession 嚴格只在 .translationTask 閉包存活期間使用，絕不外洩。
    private var appleWorkers: [String: AppleWorkerState] = [:]
    private var failedAppleLanguages: Set<String> = []
    private var isPreparingAppleSession = false
    private var preparationWaiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []

    // 序列化的翻譯狀態
    private var sessionGeneration: UInt64 = 0
    private var isSameLanguagePair = false
    private var cachedAPIKey: String?
    private var geminiSessionDisabled = false
    private var quotaCooldownUntil: Date?

    // 串流局部翻譯狀態
    // 分離 debounce token 與 dispatch token：排程中的防抖可被最新文字取代，
    // 但已送出執行中的暫定翻譯不會因 20ms 後又來一個新字就被白白丟棄，只有新一次派發或定案才會取代它。
    private var partialDebounceToken: UInt64 = 0
    private var partialDispatchToken: UInt64 = 0
    private var partialWindowStart: Date?
    private var partialDebounceTask: Task<Void, Never>?
    private var partialTranslateTask: Task<Void, Never>?
    private var partialLanguageCode = ""
    private var partialRecognizerLocaleID = ""
    private var lastPartialTranslatedSource = ""
    private var lastPartialTranslatedLanguage = ""

    private static let initialPartialDebounceInterval: TimeInterval = 0.35
    private static let steadyPartialDebounceInterval: TimeInterval = 0.70

    // Gemini 批次與 Apple 定案翻譯佇列
    private var pendingGemini: [QueuedGeminiItem] = []
    private var inFlightGeminiBatch: [QueuedGeminiItem] = []
    private var inFlightGeminiTask: Task<Void, Never>?
    private var flushTimerTask: Task<Void, Never>?
    private var forceNextGeminiFlush = false

    private var pendingAppleFinals: [QueuedFinalItem] = []
    private var appleDrainTask: Task<Void, Never>?
    private var recentOriginals: [String] = []

    // 管線診斷計數器（節流輸出至 AppLog.translation，不記錄原文或金鑰）
    private var partialTranslationsCount: UInt64 = 0
    private var finalAppleTranslationsCount: UInt64 = 0
    private var finalGeminiTranslationsCount: UInt64 = 0

    private static let maxRetainedCommitted = 8

    init() {
        let savedRaw = UserDefaults.standard.string(forKey: SubtitleDisplayMode.storageKey)
            ?? SubtitleDisplayMode.translationOnly.rawValue
        self.displayMode = SubtitleDisplayMode(rawValue: savedRaw) ?? .translationOnly
    }

    private var geminiActive: Bool {
        guard geminiEnabled, !geminiSessionDisabled, !isSameLanguagePair,
              let key = cachedAPIKey, !key.isEmpty else { return false }
        if let until = quotaCooldownUntil, Date() < until { return false }
        return true
    }

    func setStatus(_ message: String, severity: TranslatorStatusSeverity) {
        statusMessage = message
        statusSeverity = message.isEmpty ? .none : severity
    }

    func clearStatus() {
        statusMessage = ""
        statusSeverity = .none
    }

    // MARK: - Display Projection

    /// 目前應顯示的已定案字幕段（若最新一句很短則保留前一句，避免單字洗掉整句）。
    private var visibleCommittedSegments: [CommittedSubtitle] {
        var newest: CommittedSubtitle?
        var previous: CommittedSubtitle?
        for seg in committedSegments.reversed() where !seg.translated.isEmpty {
            if newest == nil {
                newest = seg
            } else {
                previous = seg
                break
            }
        }
        guard let newest else { return [] }

        if let previous {
            let newestUnits = Self.cjkEquivalentLength(newest.translated)
            let combinedUnits = Self.cjkEquivalentLength(previous.translated) + newestUnits
            if newestUnits < 10.0 && combinedUnits <= 44.0 {
                return [previous, newest]
            }
        }
        return [newest]
    }

    /// 進行中的局部譯文是否已有足夠篇幅獨立佔滿字幕區（達到後才退掉上一句定案文字）。
    private var shouldRetireCommittedForLongPartial: Bool {
        !partialTranslated.isEmpty && Self.cjkEquivalentLength(partialTranslated) >= 28.0
    }

    /// 浮窗顯示用：已定案譯文（保留至下一句有足夠內容或定案為止）。
    var displayFinalizedTranslation: String {
        guard !shouldRetireCommittedForLongPartial else { return "" }
        return visibleCommittedSegments.map(\.translated).joined(separator: " ")
    }

    /// 浮窗顯示用：進行中的串流暫定譯文（附加於已定案譯文之後，絕不以單字覆蓋已定案內容）。
    var displayProvisionalTranslation: String {
        partialTranslated
    }

    /// 浮窗顯示用：已定案原文。
    var displayFinalizedOriginal: String {
        guard !shouldRetireCommittedForLongPartial else { return "" }
        return visibleCommittedSegments.map(\.original).joined(separator: " ")
    }

    /// 浮窗顯示用：進行中的原文。
    var displayProvisionalOriginal: String {
        partialOriginal
    }

    var detectedLanguageDisplayName: String {
        switch detectedLanguageCode {
        case "zh": return "中文"
        case "en": return "English"
        case "ja": return "日本語"
        case "ko": return "한국어"
        default: return ""
        }
    }

    // MARK: - Apple Translation Session Worker Loop

    /// 檢查指定語種的 Apple Translation worker 是否曾因非取消錯誤退出而需要重啟（絕不誤傷尚在初始化中的 worker）。
    func needsWorkerRevival(for sourceKey: String) -> Bool {
        failedAppleLanguages.contains(sourceKey) && appleWorkers[sourceKey] == nil
    }

    /// 供 SwiftUI 的 `.translationTask` 呼叫，依來源語種 key（"en" / "ja" / "zh" / "ko"）在合法生命週期內持續服務裝置端翻譯。
    func runAppleTranslationLoop(
        for sourceKey: String,
        sourceLanguage: Locale.Language,
        targetLanguage: Locale.Language,
        using translationSession: TranslationSession
    ) async {
        let workerID = UUID()
        let worker = AppleWorkerState(workerID: workerID)

        // 若同語種已有舊 worker，先喚醒並讓舊迴圈自然結束
        if let previous = appleWorkers[sourceKey] {
            let orphaned = previous.jobs
            previous.jobs.removeAll()
            for job in orphaned {
                job.continuation.resume(returning: .failure(CancellationError()))
            }
            if let signal = previous.signal {
                previous.signal = nil
                signal.resume()
            }
        }

        appleWorkers[sourceKey] = worker
        failedAppleLanguages.remove(sourceKey)
        readyAppleLanguages.remove(sourceKey)

        defer {
            if appleWorkers[sourceKey]?.workerID == workerID {
                appleWorkers.removeValue(forKey: sourceKey)
                readyAppleLanguages.remove(sourceKey)
                if !Task.isCancelled && worker.preparationError != nil {
                    failedAppleLanguages.insert(sourceKey)
                }
                let orphaned = worker.jobs
                worker.jobs.removeAll()
                for job in orphaned {
                    job.continuation.resume(returning: .failure(CancellationError()))
                }
                if let signal = worker.signal {
                    worker.signal = nil
                    signal.resume()
                }
            }
        }

        // 先檢查裝置端語言包是否已安裝：
        // - 已安裝：不需排隊等待其他語種的下載視窗，立即就緒；即使在背景中 prepareTranslation 拋錯仍可直接 translate()。
        // - 未安裝但支援：序列化呼叫 prepareTranslation()，避免自動模式同時彈出英／日／韓下載視窗互相衝突。
        let availabilityStatus = await LanguageAvailability().status(from: sourceLanguage, to: targetLanguage)
        guard !Task.isCancelled, appleWorkers[sourceKey]?.workerID == workerID else { return }

        switch availabilityStatus {
        case .unsupported:
            worker.preparationError = "此語言對不支援裝置端翻譯"
            AppLog.translation.notice("Pipeline[translation]: Apple Translation unsupported (\(sourceKey, privacy: .public) -> \(targetLanguage.minimalIdentifier, privacy: .public))")
            return

        case .installed:
            do {
                try await translationSession.prepareTranslation()
            } catch is CancellationError {
                return
            } catch {
                AppLog.translation.info("Pipeline[translation]: prepareTranslation skipped for already-installed pack (\(sourceKey, privacy: .public)): \(error.localizedDescription, privacy: .public)")
            }

        case .supported:
            guard await acquireApplePreparationLock() else { return }
            do {
                defer { releaseApplePreparationLock() }
                guard !Task.isCancelled, appleWorkers[sourceKey]?.workerID == workerID else { return }
                try await translationSession.prepareTranslation()
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, appleWorkers[sourceKey]?.workerID == workerID else { return }
                worker.preparationError = error.localizedDescription
                AppLog.translation.notice("Pipeline[translation]: Apple Translation prepare failed (\(sourceKey, privacy: .public)): \(error.localizedDescription, privacy: .public)")
                return
            }

        @unknown default:
            guard await acquireApplePreparationLock() else { return }
            do {
                defer { releaseApplePreparationLock() }
                guard !Task.isCancelled, appleWorkers[sourceKey]?.workerID == workerID else { return }
                try await translationSession.prepareTranslation()
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, appleWorkers[sourceKey]?.workerID == workerID else { return }
                worker.preparationError = error.localizedDescription
                AppLog.translation.notice("Pipeline[translation]: Apple Translation prepare failed (\(sourceKey, privacy: .public)): \(error.localizedDescription, privacy: .public)")
                return
            }
        }

        guard !Task.isCancelled, appleWorkers[sourceKey]?.workerID == workerID else { return }
        worker.isReady = true
        readyAppleLanguages.insert(sourceKey)
        AppLog.translation.info("Pipeline[translation]: Apple Translation worker ready (\(sourceKey, privacy: .public) -> \(targetLanguage.minimalIdentifier, privacy: .public))")

        while !Task.isCancelled && appleWorkers[sourceKey]?.workerID == workerID {
            if !worker.jobs.isEmpty {
                let job = worker.jobs.removeFirst()
                do {
                    let response = try await translationSession.translate(job.text)
                    job.continuation.resume(returning: .success(response.targetText))
                } catch {
                    job.continuation.resume(returning: .failure(error))
                }
            } else {
                await withTaskCancellationHandler {
                    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                        guard !Task.isCancelled,
                              appleWorkers[sourceKey]?.workerID == workerID,
                              worker.jobs.isEmpty else {
                            cont.resume()
                            return
                        }
                        worker.signal = cont
                    }
                } onCancel: {
                    Task { @MainActor [weak self] in
                        self?.wakeAppleWorker(for: sourceKey)
                    }
                }
            }
        }
    }

    private func acquireApplePreparationLock() async -> Bool {
        guard !Task.isCancelled else { return false }
        if !isPreparingAppleSession {
            isPreparingAppleSession = true
            return true
        }
        let waiterID = UUID()
        let acquired: Bool = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                    return
                }
                if !isPreparingAppleSession {
                    isPreparingAppleSession = true
                    continuation.resume(returning: true)
                    return
                }
                preparationWaiters.append((id: waiterID, continuation: continuation))
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelPreparationWaiter(id: waiterID)
            }
        }
        if acquired && Task.isCancelled {
            releaseApplePreparationLock()
            return false
        }
        return acquired
    }

    private func releaseApplePreparationLock() {
        if !preparationWaiters.isEmpty {
            let next = preparationWaiters.removeFirst()
            next.continuation.resume(returning: true)
        } else {
            isPreparingAppleSession = false
        }
    }

    private func cancelPreparationWaiter(id: UUID) {
        guard let idx = preparationWaiters.firstIndex(where: { $0.id == id }) else { return }
        let removed = preparationWaiters.remove(at: idx)
        removed.continuation.resume(returning: false)
    }

    // MARK: - Session Lifecycle

    /// 開始新階段前重置前文與佇列，並從 Keychain 讀取 Gemini API key（絕不硬編碼或寫入日誌）。
    func beginSession(
        sourceName: String,
        targetID: String,
        targetName: String,
        isAutoDetect: Bool,
        isSameLanguage: Bool,
        geminiEnabled: Bool,
        geminiModel: String
    ) {
        sessionGeneration &+= 1
        resetPartialScheduling()

        flushTimerTask?.cancel()
        flushTimerTask = nil
        inFlightGeminiTask?.cancel()
        inFlightGeminiTask = nil
        appleDrainTask?.cancel()
        appleDrainTask = nil

        pendingGemini.removeAll()
        inFlightGeminiBatch.removeAll()
        pendingAppleFinals.removeAll()
        recentOriginals.removeAll()
        committedSegments.removeAll()
        forceNextGeminiFlush = false
        partialTranslationsCount = 0
        finalAppleTranslationsCount = 0
        finalGeminiTranslationsCount = 0

        latestOriginal = ""
        latestTranslated = ""
        partialOriginal = ""
        partialTranslated = ""
        partialLanguageCode = ""
        partialRecognizerLocaleID = ""
        lastPartialTranslatedSource = ""
        lastPartialTranslatedLanguage = ""
        detectedLanguageCode = ""
        clearStatus()

        self.sourceName = sourceName
        self.targetID = targetID
        self.targetName = targetName
        self.isAutoDetectMode = isAutoDetect
        self.isSameLanguagePair = isSameLanguage
        self.geminiEnabled = geminiEnabled
        self.geminiModel = GeminiTranslator.sanitizedModel(geminiModel)
        self.geminiSessionDisabled = false

        if let until = quotaCooldownUntil, Date() >= until {
            quotaCooldownUntil = nil
        }

        if geminiEnabled {
            switch KeychainStore.loadResult() {
            case .success(let key):
                self.cachedAPIKey = key
                if key == nil {
                    setStatus("Gemini 已開啟但尚未儲存 key，目前用裝置端翻譯", severity: .warning)
                }
            case .failure(let error):
                self.cachedAPIKey = nil
                setStatus("\(error.localizedDescription)，目前改用裝置端翻譯", severity: .warning)
            }
        } else {
            self.cachedAPIKey = nil
        }

        let readyList = readyAppleLanguages.sorted().joined(separator: ",")
        AppLog.translation.info("Pipeline[translation]: session begun (auto=\(isAutoDetect), target=\(targetID, privacy: .public), sameLang=\(isSameLanguage), geminiActive=\(self.geminiActive), readyWorkers=[\(readyList, privacy: .public)])")
    }

    // MARK: - Streaming Partial Translation

    /// 語音辨識產生即時 partial 時呼叫：
    /// - 不會清除已定案的字幕
    /// - 首段暫定譯文以較短防抖（350ms）快速出字，後續維持 700ms 防抖／節流上限
    func updatePartial(_ transcript: SpeechTranscript) {
        let trimmed = transcript.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        partialOriginal = trimmed
        partialLanguageCode = transcript.languageCode
        partialRecognizerLocaleID = transcript.recognizerLocaleID
        if transcript.isAutoDetected {
            detectedLanguageCode = transcript.languageCode
        }

        // 太短的 1 字局部辨識不急著翻譯，避免閃爍並保護已定案字幕
        guard Self.hasEnoughContentForPartial(trimmed, languageCode: transcript.languageCode) else {
            resetPartialScheduling()
            partialTranslated = ""
            lastPartialTranslatedSource = ""
            lastPartialTranslatedLanguage = ""
            syncLatestSummaryFields()
            return
        }

        // 同語言或單語中文繁簡直出：裝置端零延遲直接更新暫定譯文
        if let local = translateLocallyIfApplicable(
            trimmed,
            languageCode: transcript.languageCode,
            recognizerLocaleID: transcript.recognizerLocaleID
        ) {
            resetPartialScheduling()
            partialTranslated = local
            lastPartialTranslatedSource = trimmed
            lastPartialTranslatedLanguage = transcript.languageCode
            syncLatestSummaryFields()
            return
        }

        // 若文字與語種與剛完成翻譯的暫定結果相同，不重複排程翻譯
        if trimmed == lastPartialTranslatedSource
            && transcript.languageCode == lastPartialTranslatedLanguage
            && !partialTranslated.isEmpty {
            syncLatestSummaryFields()
            return
        }

        partialDebounceToken &+= 1
        let debounceToken = partialDebounceToken
        let sGen = sessionGeneration

        partialDebounceTask?.cancel()
        partialDebounceTask = nil

        let targetInterval = partialTranslated.isEmpty
            ? Self.initialPartialDebounceInterval
            : Self.steadyPartialDebounceInterval

        let now = Date()
        if partialWindowStart == nil {
            partialWindowStart = now
        }
        let elapsed = now.timeIntervalSince(partialWindowStart ?? now)

        if elapsed >= targetInterval {
            // 連續講話已滿節流上限：立刻翻譯最新 partial，避免純 trailing debounce 永遠不觸發
            partialWindowStart = nil
            dispatchPartialTranslation(
                text: trimmed,
                languageCode: transcript.languageCode,
                sessionGen: sGen
            )
        } else {
            let remaining = max(0.12, targetInterval - elapsed)
            let delayNs = UInt64(remaining * 1_000_000_000)
            partialDebounceTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: delayNs)
                guard !Task.isCancelled, let self,
                      self.sessionGeneration == sGen,
                      self.partialDebounceToken == debounceToken else { return }
                self.partialDebounceTask = nil
                self.partialWindowStart = nil
                self.dispatchPartialTranslation(
                    text: trimmed,
                    languageCode: transcript.languageCode,
                    sessionGen: sGen
                )
            }
        }
    }

    private func resetPartialScheduling() {
        partialDebounceToken &+= 1
        partialDispatchToken &+= 1
        partialDebounceTask?.cancel()
        partialDebounceTask = nil
        partialTranslateTask?.cancel()
        partialTranslateTask = nil
        partialWindowStart = nil
    }

    private func dispatchPartialTranslation(
        text: String,
        languageCode: String,
        sessionGen: UInt64
    ) {
        partialDispatchToken &+= 1
        let dispatchToken = partialDispatchToken
        partialTranslateTask?.cancel()
        partialTranslateTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let translated = try await self.appleTranslateSingle(text, sourceKey: languageCode)
                guard !Task.isCancelled,
                      self.sessionGeneration == sessionGen,
                      self.partialDispatchToken == dispatchToken else { return }
                self.partialTranslated = translated
                self.lastPartialTranslatedSource = text
                self.lastPartialTranslatedLanguage = languageCode
                self.partialTranslationsCount &+= 1
                if self.partialTranslationsCount == 1 || self.partialTranslationsCount % 15 == 0 {
                    AppLog.translation.info("Pipeline[translation]: partial output #\(self.partialTranslationsCount) (lang=\(languageCode, privacy: .public), outChars=\(translated.count))")
                }
                self.syncLatestSummaryFields()
            } catch is CancellationError {
                // 新請求取代舊暫定翻譯，正常取消
            } catch {
                if self.partialTranslationsCount == 0 {
                    AppLog.translation.notice("Pipeline[translation]: partial translate unavailable/failed (lang=\(languageCode, privacy: .public)): \(error.localizedDescription, privacy: .public)")
                }
            }
        }
    }

    // MARK: - Finalized Sentence Pipeline

    /// 依序排入辨識完成的句子（FIFO），若暫定譯文已完整對應最終文字則直接沿用，避免重複翻譯。
    func enqueueSentence(_ transcript: SpeechTranscript) {
        let trimmed = transcript.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if transcript.isAutoDetected {
            detectedLanguageCode = transcript.languageCode
        }

        // 停止進行中的 partial 排程；先記下既有暫定譯文，無縫銜接成定案段落避免瞬間空白閃爍。
        resetPartialScheduling()

        let exactPartialMatch = (lastPartialTranslatedSource == trimmed
            && lastPartialTranslatedLanguage == transcript.languageCode
            && !partialTranslated.isEmpty)
        let carriedProvisional = (partialLanguageCode == transcript.languageCode && !partialTranslated.isEmpty)
            ? partialTranslated
            : ""

        partialOriginal = ""
        partialTranslated = ""
        partialLanguageCode = ""
        partialRecognizerLocaleID = ""
        lastPartialTranslatedSource = ""
        lastPartialTranslatedLanguage = ""

        // 1. 同語言或單語中文繁簡轉換
        if let local = translateLocallyIfApplicable(
            trimmed,
            languageCode: transcript.languageCode,
            recognizerLocaleID: transcript.recognizerLocaleID
        ) {
            appendCommittedSegment(CommittedSubtitle(
                id: UUID(),
                original: trimmed,
                translated: local,
                languageCode: transcript.languageCode,
                hasAppleTranslation: true,
                hasGeminiUpgrade: true
            ))
            return
        }

        let segID = UUID()
        appendCommittedSegment(CommittedSubtitle(
            id: segID,
            original: trimmed,
            translated: carriedProvisional,
            languageCode: transcript.languageCode,
            hasAppleTranslation: exactPartialMatch,
            hasGeminiUpgrade: false
        ))

        if exactPartialMatch && !geminiEnabled && statusSeverity == .warning {
            clearStatus()
        }

        // 2. Gemini 批次模式：維持原有批次節奏；若尚未有完全匹配的 Apple 暫定譯文則立刻補上，待 Gemini 回傳後就地替換。
        if geminiActive {
            if !exactPartialMatch {
                pendingAppleFinals.append(QueuedFinalItem(
                    segmentID: segID,
                    text: trimmed,
                    languageCode: transcript.languageCode,
                    recognizerLocaleID: transcript.recognizerLocaleID,
                    isProvisionalForGemini: true
                ))
                drainAppleQueueIfNeeded()
            }

            pendingGemini.append(QueuedGeminiItem(
                segmentID: segID,
                text: trimmed,
                languageCode: transcript.languageCode
            ))
            if pendingGemini.count >= 4 {
                flushTimerTask?.cancel()
                flushTimerTask = nil
                startGeminiFlushIfNeeded()
            } else {
                scheduleFlushTimerIfNeeded()
            }
        } else {
            // 若剛從 Gemini 退回裝置端，把尚未送出的 Gemini 句子併入 Apple 佇列（避免重複翻譯）
            if !pendingGemini.isEmpty {
                flushTimerTask?.cancel()
                flushTimerTask = nil
                enqueueMissingAppleFinals(from: pendingGemini)
                pendingGemini.removeAll()
            }
            if !exactPartialMatch {
                pendingAppleFinals.append(QueuedFinalItem(
                    segmentID: segID,
                    text: trimmed,
                    languageCode: transcript.languageCode,
                    recognizerLocaleID: transcript.recognizerLocaleID,
                    isProvisionalForGemini: false
                ))
                drainAppleQueueIfNeeded()
            }
        }
    }

    /// 停止時把還沒翻完的句子與最後一句語音用裝置端翻完，避免字幕遺失或久等網路。
    func flushRemaining(finalSpeech: SpeechTranscript? = nil) async {
        let generation = sessionGeneration

        resetPartialScheduling()
        let savedPartialSource = lastPartialTranslatedSource
        let savedPartialLang = lastPartialTranslatedLanguage
        let savedPartialTranslation = partialTranslated

        partialOriginal = ""
        partialTranslated = ""
        partialLanguageCode = ""
        partialRecognizerLocaleID = ""
        lastPartialTranslatedSource = ""
        lastPartialTranslatedLanguage = ""

        flushTimerTask?.cancel()
        flushTimerTask = nil
        forceNextGeminiFlush = false

        let interruptedGemini = inFlightGeminiBatch
        inFlightGeminiBatch.removeAll()
        inFlightGeminiTask?.cancel()
        inFlightGeminiTask = nil
        cachedAPIKey = nil

        let remainingGemini = interruptedGemini + pendingGemini
        pendingGemini.removeAll()
        enqueueMissingAppleFinals(from: remainingGemini)

        if let finalSpeech {
            let trimmed = finalSpeech.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                if let local = translateLocallyIfApplicable(
                    trimmed,
                    languageCode: finalSpeech.languageCode,
                    recognizerLocaleID: finalSpeech.recognizerLocaleID
                ) {
                    appendCommittedSegment(CommittedSubtitle(
                        id: UUID(),
                        original: trimmed,
                        translated: local,
                        languageCode: finalSpeech.languageCode,
                        hasAppleTranslation: true,
                        hasGeminiUpgrade: true
                    ))
                } else if savedPartialSource == trimmed
                    && savedPartialLang == finalSpeech.languageCode
                    && !savedPartialTranslation.isEmpty {
                    appendCommittedSegment(CommittedSubtitle(
                        id: UUID(),
                        original: trimmed,
                        translated: savedPartialTranslation,
                        languageCode: finalSpeech.languageCode,
                        hasAppleTranslation: true,
                        hasGeminiUpgrade: false
                    ))
                } else {
                    let segID = UUID()
                    appendCommittedSegment(CommittedSubtitle(
                        id: segID,
                        original: trimmed,
                        translated: "",
                        languageCode: finalSpeech.languageCode,
                        hasAppleTranslation: false,
                        hasGeminiUpgrade: false
                    ))
                    pendingAppleFinals.append(QueuedFinalItem(
                        segmentID: segID,
                        text: trimmed,
                        languageCode: finalSpeech.languageCode,
                        recognizerLocaleID: finalSpeech.recognizerLocaleID,
                        isProvisionalForGemini: false
                    ))
                }
            }
        }

        await drainAppleQueueToCompletion(generation: generation)
    }

    /// 檢查語言對支援狀態；不支援時回傳說明文字，支援時回傳 nil。
    nonisolated static func unsupportedReason(source: Locale.Language, target: Locale.Language) async -> String? {
        let availability = LanguageAvailability()
        let status = await availability.status(from: source, to: target)
        switch status {
        case .installed, .supported:
            return nil
        case .unsupported:
            return "此語言對不支援裝置端翻譯（\(source.minimalIdentifier) → \(target.minimalIdentifier)）"
        @unknown default:
            return nil
        }
    }

    // MARK: - Local / Chinese Script Conversion

    private func translateLocallyIfApplicable(
        _ text: String,
        languageCode: String,
        recognizerLocaleID: String
    ) -> String? {
        if !isAutoDetectMode {
            if isSameLanguagePair {
                return text
            }
            // 單一語言 zh-CN 選擇轉繁體／簡體時，於裝置端直接處理繁簡轉換
            if languageCode == "zh" {
                if targetID == "zh-Hant" {
                    return ChineseScriptConverter.toTraditionalIfNeeded(text, recognizerLocaleID: recognizerLocaleID)
                }
                if targetID == "zh-Hans" {
                    return ChineseScriptConverter.toSimplifiedIfNeeded(text, recognizerLocaleID: recognizerLocaleID)
                }
            }
            return nil
        }

        // 自動（英日韓）模式：不使用中文繁簡轉換路徑；目標同語種直接原樣輸出。
        if languageCode == targetID {
            return text
        }
        return nil
    }

    // MARK: - Committed Segment Storage

    private func appendCommittedSegment(_ segment: CommittedSubtitle) {
        committedSegments.append(segment)
        if committedSegments.count > Self.maxRetainedCommitted {
            committedSegments.removeFirst(committedSegments.count - Self.maxRetainedCommitted)
        }
        syncLatestSummaryFields()
    }

    private func updateCommittedSegment(
        id: UUID,
        translated: String,
        markApple: Bool = false,
        markGemini: Bool = false
    ) {
        guard let idx = committedSegments.firstIndex(where: { $0.id == id }) else {
            return
        }
        if markApple && committedSegments[idx].hasGeminiUpgrade {
            // Gemini 高品質結果已先行抵達，不可被較晚回來的 Apple 暫定結果倒退覆蓋
            return
        }
        committedSegments[idx].translated = translated
        if markApple {
            committedSegments[idx].hasAppleTranslation = true
        }
        if markGemini {
            committedSegments[idx].hasGeminiUpgrade = true
        }
        syncLatestSummaryFields()
    }

    private func syncLatestSummaryFields() {
        let finalizedOrig = displayFinalizedOriginal
        let finalizedTrans = displayFinalizedTranslation

        if finalizedOrig.isEmpty {
            latestOriginal = partialOriginal
        } else if partialOriginal.isEmpty {
            latestOriginal = finalizedOrig
        } else {
            latestOriginal = finalizedOrig + "\n" + partialOriginal
        }

        if finalizedTrans.isEmpty {
            latestTranslated = partialTranslated
        } else if partialTranslated.isEmpty {
            latestTranslated = finalizedTrans
        } else {
            latestTranslated = finalizedTrans + "\n" + partialTranslated
        }
    }

    // MARK: - Gemini Batch Pipeline

    /// 僅在尚未排程時啟動 8 秒倒數，確保批次第 1 句最多等 8 秒就會送出（不會被後續句子無限重置）。
    private func scheduleFlushTimerIfNeeded() {
        guard flushTimerTask == nil else { return }
        let generation = sessionGeneration
        flushTimerTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard !Task.isCancelled, let self, self.sessionGeneration == generation else { return }
            self.flushTimerTask = nil
            self.forceNextGeminiFlush = true
            self.startGeminiFlushIfNeeded()
        }
    }

    private func startGeminiFlushIfNeeded() {
        guard inFlightGeminiTask == nil else { return }
        let generation = sessionGeneration

        inFlightGeminiTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.sessionGeneration == generation {
                    self.inFlightGeminiTask = nil
                }
            }

            while !Task.isCancelled, self.sessionGeneration == generation {
                guard !self.pendingGemini.isEmpty else { break }
                let shouldFlushNow = self.pendingGemini.count >= 4 || self.forceNextGeminiFlush || !self.geminiActive
                guard shouldFlushNow else {
                    self.scheduleFlushTimerIfNeeded()
                    break
                }

                self.forceNextGeminiFlush = false
                self.flushTimerTask?.cancel()
                self.flushTimerTask = nil

                let batchCount = min(self.pendingGemini.count, 8)
                let batch = Array(self.pendingGemini.prefix(batchCount))
                self.pendingGemini.removeFirst(batchCount)
                if !self.pendingGemini.isEmpty && self.pendingGemini.count < 4 {
                    self.scheduleFlushTimerIfNeeded()
                }

                guard self.geminiActive, let key = self.cachedAPIKey else {
                    await self.fallbackBatchToApple(batch, generation: generation)
                    continue
                }

                self.inFlightGeminiBatch = batch
                let batchSourceName = self.promptSourceName(for: batch)
                do {
                    let translated = try await GeminiTranslator(model: self.geminiModel)
                        .translateBatch(
                            sentences: batch.map(\.text),
                            context: self.recentOriginals,
                            sourceName: batchSourceName,
                            targetName: self.targetName,
                            apiKey: key
                        )
                    guard !Task.isCancelled, self.sessionGeneration == generation else { return }
                    self.inFlightGeminiBatch = []

                    // 逐句就地替換先前的 Apple 暫定譯文；解析不到的行若尚未有 Apple 譯文則以裝置端補上
                    for (i, t) in translated.enumerated() {
                        let item = batch[i]
                        if !t.isEmpty {
                            self.updateCommittedSegment(id: item.segmentID, translated: t, markGemini: true)
                        } else if let existing = self.committedSegments.first(where: { $0.id == item.segmentID }),
                                  existing.hasAppleTranslation, !existing.translated.isEmpty {
                            self.updateCommittedSegment(id: item.segmentID, translated: existing.translated, markGemini: true)
                        } else {
                            let fallback = (try? await self.appleTranslateSingle(item.text, sourceKey: item.languageCode)) ?? item.text
                            guard !Task.isCancelled, self.sessionGeneration == generation else { return }
                            self.updateCommittedSegment(id: item.segmentID, translated: fallback, markApple: true, markGemini: true)
                        }
                    }
                    guard !Task.isCancelled, self.sessionGeneration == generation else { return }

                    self.finalGeminiTranslationsCount &+= UInt64(batch.count)
                    AppLog.translation.info("Pipeline[translation]: Gemini batch output (batchSize=\(batch.count), totalGemini=\(self.finalGeminiTranslationsCount))")
                    self.clearStatus()
                    self.recentOriginals = Array((self.recentOriginals + batch.map(\.text)).suffix(3))
                } catch is CancellationError {
                    return
                } catch GeminiError.quotaExceeded(let retryAfter) {
                    guard self.sessionGeneration == generation else { return }
                    self.inFlightGeminiBatch = []
                    let cooldown = max(retryAfter ?? 600, 60)
                    self.quotaCooldownUntil = Date().addingTimeInterval(cooldown)
                    let minutes = max(1, Int(ceil(cooldown / 60)))
                    self.setStatus("Gemini 免費額度暫時用完，已自動退回裝置端翻譯（約 \(minutes) 分鐘後再試）", severity: .warning)
                    await self.fallbackBatchToApple(batch, generation: generation)
                } catch GeminiError.invalidAPIKey {
                    guard self.sessionGeneration == generation else { return }
                    self.inFlightGeminiBatch = []
                    self.geminiSessionDisabled = true
                    self.setStatus("Gemini API key 無效或無權限，已自動退回裝置端翻譯", severity: .warning)
                    await self.fallbackBatchToApple(batch, generation: generation)
                } catch GeminiError.invalidModel {
                    guard self.sessionGeneration == generation else { return }
                    self.inFlightGeminiBatch = []
                    self.geminiSessionDisabled = true
                    self.setStatus("Gemini 模型「\(self.geminiModel)」無效，已自動退回裝置端翻譯", severity: .warning)
                    await self.fallbackBatchToApple(batch, generation: generation)
                } catch {
                    guard !Task.isCancelled, self.sessionGeneration == generation else { return }
                    self.inFlightGeminiBatch = []
                    self.quotaCooldownUntil = Date().addingTimeInterval(60)
                    AppLog.translation.notice("Gemini batch fallback to on-device: \(error.localizedDescription, privacy: .public)")
                    self.setStatus("Gemini 連線失敗，已退回裝置端翻譯（1 分鐘後再試）", severity: .warning)
                    await self.fallbackBatchToApple(batch, generation: generation)
                }
            }
        }
    }

    private func promptSourceName(for batch: [QueuedGeminiItem]) -> String {
        guard isAutoDetectMode else { return sourceName }
        let distinct = Set(batch.map(\.languageCode))
        if distinct.count == 1, let code = distinct.first {
            switch code {
            case "en": return "英文"
            case "ja": return "日文"
            case "zh": return "中文"
            case "ko": return "韓文"
            default: return "外語"
            }
        }
        return "英／日／韓文"
    }

    private func enqueueMissingAppleFinals(from items: [QueuedGeminiItem]) {
        for item in items {
            guard let seg = committedSegments.first(where: { $0.id == item.segmentID }),
                  !seg.hasAppleTranslation,
                  !seg.hasGeminiUpgrade else {
                continue
            }
            let alreadyQueued = pendingAppleFinals.contains(where: { $0.segmentID == item.segmentID })
            if !alreadyQueued {
                pendingAppleFinals.append(QueuedFinalItem(
                    segmentID: item.segmentID,
                    text: item.text,
                    languageCode: item.languageCode,
                    recognizerLocaleID: item.languageCode,
                    isProvisionalForGemini: false
                ))
            }
        }
    }

    private func fallbackBatchToApple(_ batch: [QueuedGeminiItem], generation: UInt64) async {
        enqueueMissingAppleFinals(from: batch)
        await drainAppleQueueToCompletion(generation: generation)
    }

    // MARK: - Apple On-Device Pipeline

    private func wakeAppleWorker(for sourceKey: String) {
        guard let worker = appleWorkers[sourceKey], let signal = worker.signal else { return }
        worker.signal = nil
        signal.resume()
    }

    private func cancelAppleJob(id: UUID, sourceKey: String, workerID: UUID) {
        guard let worker = appleWorkers[sourceKey], worker.workerID == workerID,
              let idx = worker.jobs.firstIndex(where: { $0.id == id }) else {
            return
        }
        let job = worker.jobs.remove(at: idx)
        job.continuation.resume(returning: .failure(CancellationError()))
    }

    private func appleTranslateSingle(_ text: String, sourceKey: String) async throws -> String {
        guard !Task.isCancelled else { throw CancellationError() }
        guard let worker = appleWorkers[sourceKey], worker.isReady else {
            throw AppleTranslationUnavailableError(reason: appleWorkers[sourceKey]?.preparationError)
        }
        let workerID = worker.workerID
        let jobID = UUID()

        let result: Result<String, Error> = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: .failure(CancellationError()))
                    return
                }
                guard let currentWorker = appleWorkers[sourceKey],
                      currentWorker.workerID == workerID,
                      currentWorker.isReady else {
                    continuation.resume(returning: .failure(
                        AppleTranslationUnavailableError(reason: appleWorkers[sourceKey]?.preparationError)
                    ))
                    return
                }
                currentWorker.jobs.append(AppleJob(id: jobID, text: text, continuation: continuation))
                wakeAppleWorker(for: sourceKey)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelAppleJob(id: jobID, sourceKey: sourceKey, workerID: workerID)
            }
        }
        return try result.get()
    }

    private func drainAppleQueueIfNeeded() {
        guard appleDrainTask == nil, !pendingAppleFinals.isEmpty else { return }
        let generation = sessionGeneration

        appleDrainTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.sessionGeneration == generation {
                    self.appleDrainTask = nil
                }
            }

            while !Task.isCancelled, self.sessionGeneration == generation, !self.pendingAppleFinals.isEmpty {
                let item = self.pendingAppleFinals.removeFirst()
                await self.translateFinalWithApple(item, generation: generation)
            }
        }
    }

    private func drainAppleQueueToCompletion(generation: UInt64) async {
        drainAppleQueueIfNeeded()
        if let task = appleDrainTask, sessionGeneration == generation {
            await task.value
        }
    }

    private func translateFinalWithApple(_ item: QueuedFinalItem, generation: UInt64) async {
        guard sessionGeneration == generation else { return }
        if let seg = committedSegments.first(where: { $0.id == item.segmentID }), seg.hasGeminiUpgrade {
            return
        }

        do {
            let translated = try await appleTranslateSingle(item.text, sourceKey: item.languageCode)
            guard sessionGeneration == generation else { return }
            updateCommittedSegment(id: item.segmentID, translated: translated, markApple: true)
            finalAppleTranslationsCount &+= 1
            if finalAppleTranslationsCount == 1 || finalAppleTranslationsCount % 10 == 0 {
                AppLog.translation.info("Pipeline[translation]: Apple final output #\(self.finalAppleTranslationsCount) (lang=\(item.languageCode, privacy: .public), outChars=\(translated.count))")
            }
            if !geminiEnabled && statusSeverity == .warning {
                clearStatus()
            }
        } catch is CancellationError {
            return
        } catch let unavailable as AppleTranslationUnavailableError {
            guard sessionGeneration == generation else { return }
            // 若目前為 Gemini 模式的暫定預覽且 Apple 語言包未就緒，不以原文覆蓋畫面，靜待 Gemini 回傳
            if item.isProvisionalForGemini && geminiActive {
                return
            }
            updateCommittedSegment(id: item.segmentID, translated: item.text, markApple: false)
            if let reason = unavailable.reason, !reason.isEmpty {
                setStatus("裝置端翻譯尚未就緒：\(reason)", severity: .warning)
            } else {
                setStatus("翻譯尚未就緒（語言包下載中？）", severity: .warning)
            }
        } catch {
            guard sessionGeneration == generation else { return }
            if item.isProvisionalForGemini && geminiActive {
                return
            }
            updateCommittedSegment(id: item.segmentID, translated: item.text, markApple: false)
            AppLog.translation.notice("Apple Translation failed: \(error.localizedDescription, privacy: .public)")
            setStatus("翻譯失敗：\(error.localizedDescription)", severity: .warning)
        }
    }

    // MARK: - Helpers

    private static func hasEnoughContentForPartial(_ text: String, languageCode: String) -> Bool {
        let required: Int
        switch languageCode {
        case "zh", "ja", "ko":
            required = 2
        default:
            required = 3
        }
        var count = 0
        for ch in text where !ch.isWhitespace && !ch.isPunctuation {
            count += 1
            if count >= required { return true }
        }
        return false
    }

    /// 計算等效中文字數（1 個 CJK／假名／韓文 ≈ 1.0，1 個拉丁字母 ≈ 0.4），用於跨語系保留長度判斷。
    static func cjkEquivalentLength(_ text: String) -> Double {
        var score = 0.0
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0x4E00...0x9FFF).contains(v)
                || (0x3400...0x4DBF).contains(v)
                || (0x3040...0x30FF).contains(v)
                || (0xAC00...0xD7AF).contains(v) {
                score += 1.0
            } else if !scalar.properties.isWhitespace {
                score += 0.4
            }
        }
        return score
    }
}

private struct AppleTranslationUnavailableError: Error {
    let reason: String?
}
