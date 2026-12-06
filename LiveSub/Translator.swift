import Foundation
import Translation

/// 翻譯引擎：預設 Apple 裝置端即時翻譯；啟用 Gemini 模式後改批次送雲端（品質優先），
/// 撞到免費額度（429）或連線失敗時自動退回裝置端，不中斷字幕。
@MainActor
final class Translator: ObservableObject {
    @Published var latestOriginal = ""
    @Published var latestTranslated = ""
    @Published var partialOriginal = ""
    @Published var statusMessage = ""
    @Published private(set) var isAppleReady = false

    // Gemini 模式設定（由 SessionController 在開始時寫入）
    var geminiEnabled = false
    var geminiModel = GeminiTranslator.defaultModel
    var sourceName = "English"
    var targetName = "繁體中文"

    private struct AppleJob {
        let text: String
        let continuation: CheckedContinuation<Result<String, Error>, Never>
    }

    // Apple TranslationSession 必須嚴格在 .translationTask 閉包存活期間內使用，不可存成屬性外洩。
    private var appleJobs: [AppleJob] = []
    private var appleSignal: CheckedContinuation<Void, Never>?
    private var appleWorkerID: UUID?
    private var applePreparationError: String?

    // 序列化的翻譯狀態
    private var sessionGeneration: UInt64 = 0
    private var isSameLanguagePair = false
    private var cachedAPIKey: String?
    private var geminiSessionDisabled = false
    private var quotaCooldownUntil: Date?

    private var pendingGemini: [String] = []
    private var inFlightGeminiBatch: [String] = []
    private var inFlightGeminiTask: Task<Void, Never>?
    private var flushTimerTask: Task<Void, Never>?
    private var forceNextGeminiFlush = false

    private var pendingApple: [String] = []
    private var appleDrainTask: Task<Void, Never>?
    private var recentOriginals: [String] = []

    private var geminiActive: Bool {
        guard geminiEnabled, !geminiSessionDisabled, !isSameLanguagePair,
              let key = cachedAPIKey, !key.isEmpty else { return false }
        if let until = quotaCooldownUntil, Date() < until { return false }
        return true
    }

    /// 供 SwiftUI 的 `.translationTask` 呼叫，在合法生命週期內持續處理裝置端翻譯請求。
    func runAppleTranslationLoop(using translationSession: TranslationSession) async {
        let workerID = UUID()
        appleWorkerID = workerID
        applePreparationError = nil
        isAppleReady = false
        wakeAppleWorker()

        defer {
            if appleWorkerID == workerID {
                appleWorkerID = nil
                isAppleReady = false
                let orphaned = appleJobs
                appleJobs.removeAll()
                for job in orphaned {
                    job.continuation.resume(returning: .failure(CancellationError()))
                }
                if let signal = appleSignal {
                    appleSignal = nil
                    signal.resume()
                }
            }
        }

        do {
            try await translationSession.prepareTranslation()
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, appleWorkerID == workerID else { return }
            applePreparationError = error.localizedDescription
            return
        }

        guard !Task.isCancelled, appleWorkerID == workerID else { return }
        isAppleReady = true

        while !Task.isCancelled && appleWorkerID == workerID {
            if !appleJobs.isEmpty {
                let job = appleJobs.removeFirst()
                do {
                    let response = try await translationSession.translate(job.text)
                    job.continuation.resume(returning: .success(response.targetText))
                } catch {
                    job.continuation.resume(returning: .failure(error))
                }
            } else {
                await withTaskCancellationHandler {
                    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                        guard !Task.isCancelled, appleWorkerID == workerID, appleJobs.isEmpty else {
                            cont.resume()
                            return
                        }
                        appleSignal = cont
                    }
                } onCancel: {
                    Task { @MainActor [weak self] in
                        self?.wakeAppleWorker()
                    }
                }
            }
        }
    }

    /// 開始新階段前重置前文與佇列，並從 Keychain 讀取 Gemini API key（絕不硬編碼）。
    func beginSession(
        sourceName: String,
        targetName: String,
        isSameLanguage: Bool,
        geminiEnabled: Bool,
        geminiModel: String
    ) {
        sessionGeneration &+= 1

        flushTimerTask?.cancel()
        flushTimerTask = nil
        inFlightGeminiTask?.cancel()
        inFlightGeminiTask = nil
        appleDrainTask?.cancel()
        appleDrainTask = nil

        pendingGemini.removeAll()
        inFlightGeminiBatch.removeAll()
        pendingApple.removeAll()
        recentOriginals.removeAll()
        forceNextGeminiFlush = false

        latestOriginal = ""
        latestTranslated = ""
        partialOriginal = ""
        statusMessage = ""

        self.sourceName = sourceName
        self.targetName = targetName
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
                    statusMessage = "Gemini 已開啟但尚未儲存 key，目前用裝置端翻譯"
                }
            case .failure(let error):
                self.cachedAPIKey = nil
                statusMessage = "\(error.localizedDescription)，目前改用裝置端翻譯"
            }
        } else {
            self.cachedAPIKey = nil
        }
    }

    /// 依序排入辨識完成的句子（FIFO），保證不會因併發請求導致字幕倒退或覆蓋。
    func enqueueSentence(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        partialOriginal = ""

        if isSameLanguagePair {
            latestOriginal = trimmed
            latestTranslated = trimmed
            return
        }

        if geminiActive {
            pendingGemini.append(trimmed)
            if pendingGemini.count >= 4 {
                flushTimerTask?.cancel()
                flushTimerTask = nil
                startGeminiFlushIfNeeded()
            } else {
                scheduleFlushTimerIfNeeded()
            }
        } else {
            if !pendingGemini.isEmpty {
                flushTimerTask?.cancel()
                flushTimerTask = nil
                pendingApple.append(contentsOf: pendingGemini)
                pendingGemini.removeAll()
            }
            pendingApple.append(trimmed)
            drainAppleQueueIfNeeded()
        }
    }

    /// 停止時把還沒送出（以及送出中尚未回傳）的句子與最後一句語音用裝置端翻完，避免字幕遺失或久等網路。
    func flushRemaining(finalSpeech: String? = nil) async {
        let generation = sessionGeneration

        flushTimerTask?.cancel()
        flushTimerTask = nil
        forceNextGeminiFlush = false

        let interruptedGemini = inFlightGeminiBatch
        inFlightGeminiBatch.removeAll()
        inFlightGeminiTask?.cancel()
        inFlightGeminiTask = nil
        cachedAPIKey = nil

        var remaining = interruptedGemini + pendingGemini
        pendingGemini.removeAll()

        if let finalSpeech {
            let trimmed = finalSpeech.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                remaining.append(trimmed)
            }
        }
        partialOriginal = ""

        if isSameLanguagePair {
            if let last = remaining.last {
                latestOriginal = last
                latestTranslated = last
            }
            return
        }

        if !remaining.isEmpty {
            pendingApple.append(contentsOf: remaining)
        }
        await drainAppleQueueToCompletion(generation: generation)
    }

    /// 檢查語言對支援狀態；不支援時回傳說明文字，支援時回傳 nil。
    static func unsupportedReason(source: Locale.Language, target: Locale.Language) async -> String? {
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
                do {
                    let translated = try await GeminiTranslator(model: self.geminiModel)
                        .translateBatch(
                            sentences: batch,
                            context: self.recentOriginals,
                            sourceName: self.sourceName,
                            targetName: self.targetName,
                            apiKey: key
                        )
                    guard !Task.isCancelled, self.sessionGeneration == generation else { return }
                    self.inFlightGeminiBatch = []

                    // 解析失敗（空字串）的句子退回裝置端補上
                    var filled: [String] = []
                    filled.reserveCapacity(batch.count)
                    for (i, t) in translated.enumerated() {
                        if t.isEmpty {
                            let fallback = (try? await self.appleTranslateSingle(batch[i])) ?? batch[i]
                            filled.append(fallback)
                        } else {
                            filled.append(t)
                        }
                    }
                    guard !Task.isCancelled, self.sessionGeneration == generation else { return }

                    self.latestOriginal = batch.joined(separator: " ")
                    self.latestTranslated = filled.joined(separator: " ")
                    self.statusMessage = ""
                    self.recentOriginals = Array((self.recentOriginals + batch).suffix(3))
                } catch is CancellationError {
                    return
                } catch GeminiError.quotaExceeded(let retryAfter) {
                    guard self.sessionGeneration == generation else { return }
                    self.inFlightGeminiBatch = []
                    let cooldown = max(retryAfter ?? 600, 60)
                    self.quotaCooldownUntil = Date().addingTimeInterval(cooldown)
                    let minutes = max(1, Int(ceil(cooldown / 60)))
                    self.statusMessage = "Gemini 免費額度暫時用完，已自動退回裝置端翻譯（約 \(minutes) 分鐘後再試）"
                    await self.fallbackBatchToApple(batch, generation: generation)
                } catch GeminiError.invalidAPIKey {
                    guard self.sessionGeneration == generation else { return }
                    self.inFlightGeminiBatch = []
                    self.geminiSessionDisabled = true
                    self.statusMessage = "Gemini API key 無效或無權限，已自動退回裝置端翻譯"
                    await self.fallbackBatchToApple(batch, generation: generation)
                } catch GeminiError.invalidModel {
                    guard self.sessionGeneration == generation else { return }
                    self.inFlightGeminiBatch = []
                    self.geminiSessionDisabled = true
                    self.statusMessage = "Gemini 模型「\(self.geminiModel)」無效，已自動退回裝置端翻譯"
                    await self.fallbackBatchToApple(batch, generation: generation)
                } catch {
                    guard !Task.isCancelled, self.sessionGeneration == generation else { return }
                    self.inFlightGeminiBatch = []
                    self.quotaCooldownUntil = Date().addingTimeInterval(60)
                    self.statusMessage = "Gemini 連線失敗，已退回裝置端翻譯（1 分鐘後再試）"
                    await self.fallbackBatchToApple(batch, generation: generation)
                }
            }
        }
    }

    private func fallbackBatchToApple(_ batch: [String], generation: UInt64) async {
        pendingApple.append(contentsOf: batch)
        await drainAppleQueueToCompletion(generation: generation)
    }

    // MARK: - Apple On-Device Pipeline

    private func wakeAppleWorker() {
        guard let signal = appleSignal else { return }
        appleSignal = nil
        signal.resume()
    }

    private func appleTranslateSingle(_ text: String) async throws -> String {
        guard appleWorkerID != nil, isAppleReady else {
            throw AppleTranslationUnavailableError(reason: applePreparationError)
        }
        let result: Result<String, Error> = await withCheckedContinuation { continuation in
            appleJobs.append(AppleJob(text: text, continuation: continuation))
            wakeAppleWorker()
        }
        return try result.get()
    }

    private func drainAppleQueueIfNeeded() {
        guard appleDrainTask == nil, !pendingApple.isEmpty else { return }
        let generation = sessionGeneration

        appleDrainTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.sessionGeneration == generation {
                    self.appleDrainTask = nil
                }
            }

            while !Task.isCancelled, self.sessionGeneration == generation, !self.pendingApple.isEmpty {
                let text = self.pendingApple.removeFirst()
                await self.translateSingleWithApple(text, generation: generation)
            }
        }
    }

    private func drainAppleQueueToCompletion(generation: UInt64) async {
        drainAppleQueueIfNeeded()
        if let task = appleDrainTask, sessionGeneration == generation {
            await task.value
        }
    }

    private func translateSingleWithApple(_ text: String, generation: UInt64) async {
        guard sessionGeneration == generation else { return }
        latestOriginal = text

        do {
            let translated = try await appleTranslateSingle(text)
            guard sessionGeneration == generation else { return }
            latestTranslated = translated
            if !geminiEnabled {
                statusMessage = ""
            }
        } catch is CancellationError {
            return
        } catch let unavailable as AppleTranslationUnavailableError {
            guard sessionGeneration == generation else { return }
            latestTranslated = text
            if let reason = unavailable.reason, !reason.isEmpty {
                statusMessage = "裝置端翻譯尚未就緒：\(reason)"
            } else {
                statusMessage = "翻譯尚未就緒（語言包下載中？）"
            }
        } catch {
            guard sessionGeneration == generation else { return }
            latestTranslated = text
            statusMessage = "翻譯失敗：\(error.localizedDescription)"
        }
    }
}

private struct AppleTranslationUnavailableError: Error {
    let reason: String?
}
