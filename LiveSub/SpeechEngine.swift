import Foundation
import Speech
import AVFoundation
import NaturalLanguage

/// 語音辨識結果事件：攜帶文字、標準語言代碼與實際辨識器 locale。
struct SpeechTranscript: Equatable, Sendable {
    let text: String
    /// 標準翻譯路由代碼（"en" / "ja" / "zh" / "ko"）
    let languageCode: String
    /// 實際使用的 SFSpeechRecognizer locale identifier（如 "en-US" / "ja-JP" / "ko-KR" / "zh-CN"）
    let recognizerLocaleID: String
    /// 是否來自「自動（英日韓）」多語辨識模式
    let isAutoDetected: Bool
}

enum SpeechRecognitionMode: Equatable {
    case single(localeID: String, languageCode: String)
    case autoEnJaKo
}

/// 串流語音辨識：支援單一語言模式與「自動（英日韓）」多辨識器仲裁模式。
/// 所有內部狀態皆在專屬序列 queue 上存取，避免主執行緒、網路執行緒與辨識回呼之間的資料競爭。
final class SpeechEngine: NSObject, SFSpeechRecognizerDelegate {
    private enum AutoStrategy {
        /// 預設：英／日／韓三個辨識器同步接收同一串音訊，每句即時仲裁。
        case parallelAll
        /// 降級備援：若裝置不允許三個裝置端任務同時存活，自動改為主辨識器 + 低信心／無輸出時喚起挑戰者重放緩衝音訊。
        case primaryWithChallengers
    }

    private final class RecognizerSlot {
        let languageCode: String
        let localeID: String
        let recognizer: SFSpeechRecognizer

        var request: SFSpeechAudioBufferRecognitionRequest?
        var task: SFSpeechRecognitionTask?
        var taskGeneration: UInt64 = 0
        var currentText = ""
        var weightedConfidence: Float?
        var confidenceCoverage: Float = 0
        var isFinalizedForUtterance = false
        var lastUpdateTime = Date.distantPast
        var utteranceStartTime: Date?
        var consecutiveErrors = 0
        var isEnabledInStrategy = true
        var restartWorkItem: DispatchWorkItem?

        init(languageCode: String, localeID: String, recognizer: SFSpeechRecognizer) {
            self.languageCode = languageCode
            self.localeID = localeID
            self.recognizer = recognizer
        }

        func clearUtteranceState() {
            currentText = ""
            weightedConfidence = nil
            confidenceCoverage = 0
            isFinalizedForUtterance = false
            lastUpdateTime = .distantPast
            utteranceStartTime = nil
        }

        func cancelTask() {
            taskGeneration &+= 1
            restartWorkItem?.cancel()
            restartWorkItem = nil
            request?.endAudio()
            request = nil
            task?.cancel()
            task = nil
        }
    }

    private struct CandidateScore {
        let slot: RecognizerSlot
        let trimmedText: String
        let acousticConfidence: Float?
        let nlMatch: Double
        let scriptConsistency: Double
        let normalizedUnits: Double
        let totalScore: Double
    }

    private let mode: SpeechRecognitionMode
    private let slots: [RecognizerSlot]
    private let queue = DispatchQueue(label: "com.will095614.LiveSub.SpeechEngine", qos: .userInitiated)
    private let pcmFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 16000,
        channels: 1,
        interleaved: false
    )!

    // 以下狀態僅在 queue 上存取
    private var running = false
    private var utteranceStartTime: Date?
    private var lastPublishedPartial: SpeechTranscript?
    private var activeLanguageCode: String?
    private var autoStrategy: AutoStrategy = .parallelAll
    private var challengerErrorStreak = 0
    private var activeChallengerCode: String?
    private var nextChallengerCursor = 0
    private var speechActivitySince: Date?
    private var pcmRingChunks: [Data] = []
    private var pcmRingBytes = 0
    private static let maxRingBytes = 128_000 // ~4 秒 16kHz Int16 mono

    private var silenceTimer: DispatchSourceTimer?
    private var finalGraceWorkItem: DispatchWorkItem?

    var onPartial: ((SpeechTranscript) -> Void)?
    var onSentence: ((SpeechTranscript) -> Void)?
    var onError: ((String?) -> Void)?

    var supportsOnDevice: Bool {
        !slots.isEmpty && slots.allSatisfy { $0.recognizer.supportsOnDeviceRecognition }
    }

    var anySupportsOnDevice: Bool {
        slots.contains { $0.recognizer.supportsOnDeviceRecognition }
    }

    var isAutoDetectMode: Bool {
        if case .autoEnJaKo = mode { return true }
        return false
    }

    convenience init?(locale: Locale) {
        let langCode = Self.canonicalLanguageCode(for: locale.identifier)
        self.init(mode: .single(localeID: locale.identifier, languageCode: langCode))
    }

    init?(mode: SpeechRecognitionMode) {
        self.mode = mode
        var builtSlots: [RecognizerSlot] = []

        switch mode {
        case .single(let localeID, let languageCode):
            guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: localeID)) else {
                return nil
            }
            builtSlots.append(RecognizerSlot(languageCode: languageCode, localeID: localeID, recognizer: recognizer))

        case .autoEnJaKo:
            let specs: [(code: String, locale: Locale)] = [
                ("en", Locale(identifier: "en-US")),
                ("ja", Locale(identifier: "ja-JP")),
                ("ko", Locale(identifier: "ko-KR")),
            ]
            for spec in specs {
                if let recognizer = SFSpeechRecognizer(locale: spec.locale) {
                    builtSlots.append(RecognizerSlot(
                        languageCode: spec.code,
                        localeID: spec.locale.identifier,
                        recognizer: recognizer
                    ))
                }
            }
            guard !builtSlots.isEmpty else { return nil }
        }

        self.slots = builtSlots
        super.init()
        for slot in builtSlots {
            slot.recognizer.delegate = self
        }
    }

    deinit {
        for slot in slots {
            slot.recognizer.delegate = nil
            slot.cancelTask()
        }
        silenceTimer?.cancel()
        finalGraceWorkItem?.cancel()
    }

    static func requestAuthorization() async -> Bool {
        await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { status in
                cont.resume(returning: status == .authorized)
            }
        }
    }

    func start() {
        queue.async { [weak self] in
            guard let self, !self.running else { return }
            self.running = true
            self.utteranceStartTime = nil
            self.lastPublishedPartial = nil
            self.autoStrategy = .parallelAll
            self.challengerErrorStreak = 0
            self.activeChallengerCode = nil
            self.speechActivitySince = nil
            self.pcmRingChunks.removeAll()
            self.pcmRingBytes = 0

            if case .single(_, let code) = self.mode {
                self.activeLanguageCode = code
            } else {
                self.activeLanguageCode = nil
            }

            for slot in self.slots {
                slot.consecutiveErrors = 0
                slot.isEnabledInStrategy = true
                slot.clearUtteranceState()
            }

            self.startSilenceTimerOnQueue()
            self.restartAllActiveSlotsOnQueue()
        }
    }

    /// 停止語音辨識並同步回傳尚未送出的最後一句（若有），確保停止時不遺漏最後字幕。
    @discardableResult
    func stop() -> SpeechTranscript? {
        queue.sync {
            guard running else { return nil }
            running = false

            silenceTimer?.cancel()
            silenceTimer = nil
            finalGraceWorkItem?.cancel()
            finalGraceWorkItem = nil

            let remaining = selectWinningTranscriptOnQueue(isFinal: true)

            utteranceStartTime = nil
            lastPublishedPartial = nil
            speechActivitySince = nil
            pcmRingChunks.removeAll()
            pcmRingBytes = 0

            for slot in slots {
                slot.cancelTask()
                slot.clearUtteranceState()
            }

            return remaining
        }
    }

    /// 音訊路徑變更或系統中斷結束時呼叫：結算目前累積文字並重新建立辨識任務。
    func handleAudioRouteOrInterruptionChange() {
        queue.async { [weak self] in
            guard let self, self.running else { return }
            self.finishUtteranceOnQueue()
        }
    }

    func appendPCM16(_ data: Data) {
        let frameCount = data.count / 2
        guard frameCount > 0 else { return }

        queue.async { [weak self] in
            guard let self, self.running else { return }

            if self.isAutoDetectMode {
                self.appendToRingBufferOnQueue(data)
            }

            let activeSlots = self.slots.filter { $0.isEnabledInStrategy && $0.request != nil }
            guard !activeSlots.isEmpty else { return }

            // 先把 PCM16 轉成一次 Float32，同時估算能量（降級模式偵測語音活躍用）
            var floats = [Float](repeating: 0, count: frameCount)
            var sumSquares: Float = 0
            data.withUnsafeBytes { raw in
                for i in 0..<frameCount {
                    let sample = raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)
                    let value = Float(sample) / 32768.0
                    floats[i] = value
                    sumSquares += value * value
                }
            }

            if self.isAutoDetectMode && self.autoStrategy == .primaryWithChallengers {
                let rms = sqrt(sumSquares / Float(frameCount))
                self.handleSpeechEnergyInDegradedModeOnQueue(rms: rms)
            }

            for slot in activeSlots {
                guard let request = slot.request,
                      let buffer = AVAudioPCMBuffer(
                          pcmFormat: self.pcmFormat,
                          frameCapacity: AVAudioFrameCount(frameCount)
                      ),
                      let dst = buffer.floatChannelData?[0] else { continue }
                buffer.frameLength = AVAudioFrameCount(frameCount)
                floats.withUnsafeBufferPointer { src in
                    if let base = src.baseAddress {
                        memcpy(dst, base, frameCount * MemoryLayout<Float>.size)
                    }
                }
                request.append(buffer)
            }
        }
    }

    // MARK: - SFSpeechRecognizerDelegate

    func speechRecognizer(_ speechRecognizer: SFSpeechRecognizer, availabilityDidChange available: Bool) {
        queue.async { [weak self] in
            guard let self, self.running else { return }
            guard let slot = self.slots.first(where: { $0.recognizer === speechRecognizer }) else { return }

            if available {
                slot.consecutiveErrors = 0
                if self.slots.contains(where: { $0.recognizer.isAvailable }) {
                    self.onError?(nil)
                }
                if slot.isEnabledInStrategy && slot.task == nil {
                    self.startTaskOnQueue(for: slot)
                }
            } else {
                let anyAvailable = self.slots.contains { $0.isEnabledInStrategy && $0.recognizer.isAvailable }
                if !anyAvailable {
                    self.onError?("語音辨識服務暫時無法使用，等待恢復…")
                }
            }
        }
    }

    // MARK: - Ring Buffer & Graceful Degradation (queue)

    private func appendToRingBufferOnQueue(_ data: Data) {
        pcmRingChunks.append(data)
        pcmRingBytes += data.count
        while pcmRingBytes > Self.maxRingBytes, !pcmRingChunks.isEmpty {
            let removed = pcmRingChunks.removeFirst()
            pcmRingBytes -= removed.count
        }
    }

    private func replayRingBufferOnQueue(to slot: RecognizerSlot, maxSeconds: Double = 2.5) {
        guard let request = slot.request, !pcmRingChunks.isEmpty else { return }
        let maxBytes = Int(maxSeconds * 16000.0 * 2.0)
        var selected: [Data] = []
        var total = 0
        for chunk in pcmRingChunks.reversed() {
            selected.append(chunk)
            total += chunk.count
            if total >= maxBytes { break }
        }
        for chunk in selected.reversed() {
            let frameCount = chunk.count / 2
            guard frameCount > 0,
                  let buffer = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: AVAudioFrameCount(frameCount)),
                  let dst = buffer.floatChannelData?[0] else { continue }
            buffer.frameLength = AVAudioFrameCount(frameCount)
            chunk.withUnsafeBytes { raw in
                for i in 0..<frameCount {
                    let sample = raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)
                    dst[i] = Float(sample) / 32768.0
                }
            }
            request.append(buffer)
        }
    }

    private func degradeToPrimaryWithChallengersOnQueue(healthySlot: RecognizerSlot) {
        guard isAutoDetectMode, autoStrategy == .parallelAll, slots.count > 1 else { return }
        autoStrategy = .primaryWithChallengers
        if activeLanguageCode == nil {
            activeLanguageCode = healthySlot.languageCode
        }
        let primaryCode = activeLanguageCode ?? healthySlot.languageCode
        activeChallengerCode = nil
        for slot in slots {
            let keep = (slot.languageCode == primaryCode)
            slot.isEnabledInStrategy = keep
            if !keep {
                slot.cancelTask()
                slot.clearUtteranceState()
            }
        }
    }

    private func handleSpeechEnergyInDegradedModeOnQueue(rms: Float) {
        let now = Date()
        if rms >= 0.015 {
            if speechActivitySince == nil {
                speechActivitySince = now
            }
        } else {
            speechActivitySince = nil
            return
        }

        guard let primaryCode = activeLanguageCode ?? slots.first?.languageCode,
              let primarySlot = slots.first(where: { $0.languageCode == primaryCode }) else { return }

        let primarySilent = primarySlot.currentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (speechActivitySince.map { now.timeIntervalSince($0) >= 1.2 } ?? false)
        let primaryWeak: Bool = {
            let trimmed = primarySlot.currentText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return false }
            if let conf = primarySlot.weightedConfidence, conf < 0.52 {
                return true
            }
            let nl = Self.languageValidationScore(text: trimmed, expectedLanguage: primarySlot.languageCode)
            return nl.nlMatch < 0.45
        }()

        if (primarySilent || primaryWeak) && activeChallengerCode == nil {
            activateNextChallengerOnQueue(excluding: primaryCode)
        }
    }

    private func activateNextChallengerOnQueue(excluding primaryCode: String) {
        let candidates = slots.filter { $0.languageCode != primaryCode }
        guard !candidates.isEmpty else { return }
        let idx = nextChallengerCursor % candidates.count
        nextChallengerCursor &+= 1
        let challenger = candidates[idx]
        activeChallengerCode = challenger.languageCode
        challenger.isEnabledInStrategy = true
        challenger.clearUtteranceState()
        startTaskOnQueue(for: challenger)
        replayRingBufferOnQueue(to: challenger)
    }

    // MARK: - Timers & Segmentation (queue)

    private func startSilenceTimerOnQueue() {
        silenceTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.25, repeating: 0.25)
        timer.setEventHandler { [weak self] in
            self?.checkSegmentationTimeoutOnQueue()
        }
        timer.resume()
        silenceTimer = timer
    }

    private func checkSegmentationTimeoutOnQueue() {
        guard running else { return }
        let nonEmptySlots = slots.filter { !$0.currentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !nonEmptySlots.isEmpty else { return }

        guard let leading = selectWinningCandidateOnQueue(isFinal: false) else { return }
        let trimmed = leading.trimmedText
        guard !trimmed.isEmpty else { return }

        let now = Date()
        let mostRecentUpdate = nonEmptySlots.map(\.lastUpdateTime).max() ?? leading.slot.lastUpdateTime
        let silence = now.timeIntervalSince(mostRecentUpdate)
        let startRef = utteranceStartTime ?? leading.slot.utteranceStartTime ?? now
        let duration = now.timeIntervalSince(startRef)

        let tinyFragment = Self.isTinyFragment(trimmed, languageCode: leading.slot.languageCode)

        // Item 5：避免把 1~2 字猶豫碎片直接切成獨立句子；正常句子於靜音停頓後結算。
        let normalPause = tinyFragment ? (silence >= 2.0) : (silence >= 1.35)
        let sentenceEndPause = trimmed.count >= 12
            && Self.endsWithTerminalPunctuation(trimmed)
            && silence >= 0.75

        // Item 7：連續講話無停頓時，約每 6~8 秒或約每 40 字強制分段輸出。
        let softContinuousFlush = (duration >= 6.0 || trimmed.count >= 40)
            && trimmed.count >= 6
            && silence >= 0.25
        let hardContinuousFlush = (duration >= 7.5 && trimmed.count >= 6)
            || trimmed.count >= 52

        if normalPause || sentenceEndPause || softContinuousFlush || hardContinuousFlush {
            finishUtteranceOnQueue()
        }
    }

    // MARK: - Task Lifecycle (queue)

    private func restartAllActiveSlotsOnQueue() {
        guard running else { return }
        finalGraceWorkItem?.cancel()
        finalGraceWorkItem = nil
        utteranceStartTime = nil
        lastPublishedPartial = nil
        speechActivitySince = nil

        if isAutoDetectMode && autoStrategy == .primaryWithChallengers {
            let primaryCode = activeLanguageCode ?? slots.first?.languageCode
            activeChallengerCode = nil
            for slot in slots {
                slot.isEnabledInStrategy = (slot.languageCode == primaryCode)
                slot.cancelTask()
                slot.clearUtteranceState()
                if slot.isEnabledInStrategy {
                    startTaskOnQueue(for: slot)
                }
            }
        } else {
            for slot in slots {
                slot.isEnabledInStrategy = true
                slot.cancelTask()
                slot.clearUtteranceState()
                startTaskOnQueue(for: slot)
            }
        }
    }

    private func startTaskOnQueue(for slot: RecognizerSlot) {
        guard running, slot.isEnabledInStrategy else { return }
        slot.cancelTask()
        slot.clearUtteranceState()

        guard slot.recognizer.isAvailable else {
            let anyAvailable = slots.contains { $0.isEnabledInStrategy && $0.recognizer.isAvailable }
            if !anyAvailable {
                onError?("語音辨識服務暫時無法使用，等待恢復…")
            }
            scheduleSlotRestartOnQueue(slot, after: 2.0)
            return
        }

        let generation = slot.taskGeneration
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.requiresOnDeviceRecognition = slot.recognizer.supportsOnDeviceRecognition
        req.addsPunctuation = true
        slot.request = req

        slot.task = slot.recognizer.recognitionTask(with: req) { [weak self, weak slot] result, error in
            self?.queue.async { [weak self, weak slot] in
                guard let self, let slot, self.running, slot.taskGeneration == generation else { return }

                if let result {
                    self.handleRecognitionResultOnQueue(result, for: slot)
                }
                if let error {
                    self.handleRecognitionErrorOnQueue(error, for: slot)
                }
            }
        }
    }

    private func handleRecognitionResultOnQueue(_ result: SFSpeechRecognitionResult, for slot: RecognizerSlot) {
        let transcription = result.bestTranscription
        let text = transcription.formattedString

        // iOS 17/18 在 isFinal 時偶爾回傳空字串，保留上一筆非空 partial 避免漏句。
        if !text.isEmpty {
            if slot.consecutiveErrors > 0 {
                slot.consecutiveErrors = 0
                if slots.allSatisfy({ $0.consecutiveErrors == 0 }) {
                    onError?(nil)
                }
            }
            if isAutoDetectMode && slot.languageCode != activeLanguageCode {
                challengerErrorStreak = 0
            }

            let now = Date()
            if utteranceStartTime == nil {
                utteranceStartTime = now
            }
            if slot.utteranceStartTime == nil {
                slot.utteranceStartTime = now
            }

            let (weightedConf, coverage) = Self.extractConfidenceStats(from: transcription)
            let changed = (text != slot.currentText) || (weightedConf != slot.weightedConfidence)
            slot.currentText = text
            slot.weightedConfidence = weightedConf
            slot.confidenceCoverage = coverage
            if changed {
                slot.lastUpdateTime = now
            }
            if isAutoDetectMode && autoStrategy == .primaryWithChallengers {
                speechActivitySince = nil
            }
        }

        if result.isFinal {
            slot.isFinalizedForUtterance = true
            if !isAutoDetectMode {
                finishUtteranceOnQueue()
                return
            }

            let activeSlots = slots.filter { $0.isEnabledInStrategy && $0.task != nil }
            let allFinalized = !activeSlots.isEmpty && activeSlots.allSatisfy { $0.isFinalizedForUtterance }
            if allFinalized {
                finishUtteranceOnQueue()
            } else if finalGraceWorkItem == nil {
                // 等待其他辨識器短暫收斂（0.25s），讓整句只做一次統一仲裁、避免重複吐句。
                let item = DispatchWorkItem { [weak self] in
                    self?.finishUtteranceOnQueue()
                }
                finalGraceWorkItem = item
                queue.asyncAfter(deadline: .now() + 0.25, execute: item)
            }
            return
        }

        if let partial = selectWinningTranscriptOnQueue(isFinal: false), partial != lastPublishedPartial {
            lastPublishedPartial = partial
            onPartial?(partial)
        }
    }

    private func finishUtteranceOnQueue() {
        finalGraceWorkItem?.cancel()
        finalGraceWorkItem = nil

        if let winner = selectWinningTranscriptOnQueue(isFinal: true) {
            if isAutoDetectMode {
                activeLanguageCode = winner.languageCode
            }
            onSentence?(winner)
        }

        restartAllActiveSlotsOnQueue()
    }

    private func handleRecognitionErrorOnQueue(_ error: Error, for slot: RecognizerSlot) {
        if !isAutoDetectMode {
            // 單一語言模式：與既有邏輯一致，中斷前先沖出已辨識的句子
            let flushed = slot.currentText.trimmingCharacters(in: .whitespacesAndNewlines)
            slot.clearUtteranceState()
            utteranceStartTime = nil
            lastPublishedPartial = nil
            if !flushed.isEmpty {
                onSentence?(SpeechTranscript(
                    text: flushed,
                    languageCode: slot.languageCode,
                    recognizerLocaleID: slot.localeID,
                    isAutoDetected: false
                ))
            }

            slot.cancelTask()

            if Self.isBenignTimeoutOrSilenceError(error) {
                slot.consecutiveErrors = 0
                scheduleSlotRestartOnQueue(slot, after: 0.3)
                return
            }

            slot.consecutiveErrors += 1
            let delay = min(0.5 * pow(2.0, Double(slot.consecutiveErrors - 1)), 5.0)
            if slot.consecutiveErrors >= 2 {
                onError?("語音辨識發生錯誤，重試中：\(error.localizedDescription)")
            }
            scheduleSlotRestartOnQueue(slot, after: delay)
            return
        }

        // 自動偵測模式：單一辨識器失敗時不直接中斷其他健康的辨識器
        slot.cancelTask()

        if Self.isBenignTimeoutOrSilenceError(error) {
            slot.consecutiveErrors = 0
            if slot.isEnabledInStrategy {
                scheduleSlotRestartOnQueue(slot, after: 0.3)
            }
            return
        }

        slot.consecutiveErrors += 1

        // 若三路並行反覆觸發並發錯誤、而其他辨識器運作正常，自動降級為「主辨識器 + 按需挑戰者」
        if autoStrategy == .parallelAll {
            let healthyOthers = slots.filter { $0 !== slot && $0.consecutiveErrors == 0 && $0.task != nil }
            if let healthy = healthyOthers.first {
                challengerErrorStreak += 1
                if challengerErrorStreak >= 4 {
                    degradeToPrimaryWithChallengersOnQueue(healthySlot: healthy)
                    return
                }
            }
        } else if slot.languageCode == activeChallengerCode {
            activeChallengerCode = nil
            slot.isEnabledInStrategy = false
            return
        }

        let allFailing = slots.filter(\.isEnabledInStrategy).allSatisfy { $0.consecutiveErrors >= 2 }
        if allFailing {
            onError?("語音辨識發生錯誤，重試中：\(error.localizedDescription)")
        }

        let delay = min(0.5 * pow(2.0, Double(slot.consecutiveErrors - 1)), 5.0)
        if slot.isEnabledInStrategy {
            scheduleSlotRestartOnQueue(slot, after: delay)
        }
    }

    private func scheduleSlotRestartOnQueue(_ slot: RecognizerSlot, after delay: TimeInterval) {
        guard running, slot.isEnabledInStrategy else { return }
        slot.restartWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self, weak slot] in
            guard let self, let slot else { return }
            self.startTaskOnQueue(for: slot)
        }
        slot.restartWorkItem = item
        queue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    // MARK: - Multi-Recognizer Arbitration & Hysteresis (queue)

    private func selectWinningTranscriptOnQueue(isFinal: Bool) -> SpeechTranscript? {
        guard let winner = selectWinningCandidateOnQueue(isFinal: isFinal) else { return nil }
        return SpeechTranscript(
            text: winner.trimmedText,
            languageCode: winner.slot.languageCode,
            recognizerLocaleID: winner.slot.localeID,
            isAutoDetected: isAutoDetectMode
        )
    }

    private func selectWinningCandidateOnQueue(isFinal: Bool) -> CandidateScore? {
        if !isAutoDetectMode {
            guard let slot = slots.first else { return nil }
            let trimmed = slot.currentText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return CandidateScore(
                slot: slot,
                trimmedText: trimmed,
                acousticConfidence: slot.weightedConfidence,
                nlMatch: 1.0,
                scriptConsistency: 1.0,
                normalizedUnits: Self.normalizedContentUnits(trimmed),
                totalScore: 1.0
            )
        }

        let activeNonEmpty = slots.compactMap { slot -> (RecognizerSlot, String)? in
            let trimmed = slot.currentText.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : (slot, trimmed)
        }
        guard !activeNonEmpty.isEmpty else { return nil }

        let now = Date()
        let freshestTime = activeNonEmpty.map { $0.0.lastUpdateTime }.max() ?? now
        let maxUnits = max(1.0, activeNonEmpty.map { Self.normalizedContentUnits($0.1) }.max() ?? 1.0)

        let scored: [CandidateScore] = activeNonEmpty.map { slot, trimmed in
            let units = Self.normalizedContentUnits(trimmed)
            let relativeRichness = min(1.0, units / maxUnits)
            let validation = Self.languageValidationScore(text: trimmed, expectedLanguage: slot.languageCode)
            let confidence = slot.weightedConfidence

            var score: Double
            if let conf = confidence {
                // 辨識信心為主（0.65），NaturalLanguage 語種驗證為輔（0.25），內容完整度（0.10）
                score = 0.65 * Double(conf) + 0.25 * validation.nlMatch + 0.10 * relativeRichness
            } else {
                // Partial 早期常無 segment confidence（皆為 0），改以 NL 驗證 + 文字系統一致性 + 完整度評估
                score = 0.65 * validation.nlMatch + 0.25 * validation.scriptConsistency + 0.10 * relativeRichness
            }

            // 明顯與目標語種腳本衝突（例如韓文或日文辨識器吐出整段純英文，或跨語系文字混入）時扣分
            if validation.scriptConsistency < 0.35 {
                score -= 0.18
            }

            // 若該辨識器已停滯超過 1.8 秒，而其他辨識器仍在持續更新且字數明顯較長，給予停滯懲罰
            if freshestTime.timeIntervalSince(slot.lastUpdateTime) > 1.8 && relativeRichness < 0.65 {
                score -= 0.15
            }

            return CandidateScore(
                slot: slot,
                trimmedText: trimmed,
                acousticConfidence: confidence,
                nlMatch: validation.nlMatch,
                scriptConsistency: validation.scriptConsistency,
                normalizedUnits: units,
                totalScore: score
            )
        }

        guard let bestOverall = scored.max(by: { $0.totalScore < $1.totalScore }) else { return nil }

        // 尚未鎖定語言（Session 首句）：挑最高分，等文字夠長或結算時再鎖定 activeLanguageCode
        guard let incumbentCode = activeLanguageCode else {
            if isFinal || bestOverall.normalizedUnits >= 6.0 {
                if bestOverall.nlMatch >= 0.55 || isFinal {
                    activeLanguageCode = bestOverall.slot.languageCode
                }
            }
            return bestOverall
        }

        let incumbent = scored.first { $0.slot.languageCode == incumbentCode }
        let bestChallenger = scored
            .filter { $0.slot.languageCode != incumbentCode }
            .max { $0.totalScore < $1.totalScore }

        // 若目前鎖定語言本句完全沒辨識出文字，挑戰者需具備足夠長度與語種驗證才允許切換
        guard let inc = incumbent else {
            guard let challenger = bestChallenger else { return nil }
            if isFinal {
                activeLanguageCode = challenger.slot.languageCode
                return challenger
            }
            let minUnits = 7.0
            let confOK = challenger.acousticConfidence.map { $0 >= 0.35 } ?? true
            if challenger.normalizedUnits >= minUnits && challenger.nlMatch >= 0.60 && confOK {
                activeLanguageCode = challenger.slot.languageCode
                return challenger
            }
            // 尚未達到切語門檻前，暫不急著切語鎖定，但仍可顯示挑戰者 partial（避免空白）
            return challenger.normalizedUnits >= 4.0 ? challenger : nil
        }

        guard let challenger = bestChallenger else {
            return inc
        }

        // Hysteresis（遲滯門檻）：必須明顯勝出才切換語言，防止辨識器之間來回閃爍。
        let scoreMargin = isFinal ? 0.10 : 0.14
        let confidenceMargin: Float = isFinal ? 0.06 : 0.08
        let minChallengerNL = isFinal ? 0.50 : 0.58
        let minChallengerUnits = isFinal ? 4.0 : 6.5

        var shouldSwitch = false
        if challenger.normalizedUnits >= minChallengerUnits && challenger.nlMatch >= minChallengerNL {
            if let challConf = challenger.acousticConfidence, let incConf = inc.acousticConfidence {
                // 雙方皆有真實辨識信心：要求信心差距與綜合分數同時達標
                if (challConf - incConf) >= confidenceMargin
                    && (challenger.totalScore - inc.totalScore) >= scoreMargin {
                    shouldSwitch = true
                }
            } else if let challConf = challenger.acousticConfidence, inc.acousticConfidence == nil {
                // 挑戰者已有穩定高信心，而現任無信心且分數明顯落後
                if challConf >= 0.72 && (challenger.totalScore - inc.totalScore) >= (scoreMargin + 0.04) {
                    shouldSwitch = true
                }
            } else if challenger.acousticConfidence == nil && inc.acousticConfidence == nil {
                // Partial 早期兩邊都還沒有 segment confidence：僅在現任明顯語種不符、挑戰者高度吻合且完整時才切換
                if isFinal {
                    if (challenger.totalScore - inc.totalScore) >= scoreMargin {
                        shouldSwitch = true
                    }
                } else if inc.nlMatch < 0.35
                    && challenger.nlMatch >= 0.80
                    && challenger.normalizedUnits >= max(8.0, inc.normalizedUnits * 1.25) {
                    shouldSwitch = true
                }
            }
        }

        if shouldSwitch {
            activeLanguageCode = challenger.slot.languageCode
            return challenger
        }
        return inc
    }

    // MARK: - Scoring & Linguistic Helpers

    private static func extractConfidenceStats(from transcription: SFTranscription) -> (weighted: Float?, coverage: Float) {
        let segments = transcription.segments
        guard !segments.isEmpty else { return (nil, 0) }

        var weightedSum: Float = 0
        var totalWeight: Float = 0
        var confidentCount = 0

        for seg in segments where seg.confidence > 0 {
            let weight = Float(max(1, seg.substring.count))
            weightedSum += seg.confidence * weight
            totalWeight += weight
            confidentCount += 1
        }

        let coverage = Float(confidentCount) / Float(segments.count)
        guard totalWeight > 0 else { return (nil, 0) }
        return (weightedSum / totalWeight, coverage)
    }

    private static func languageValidationScore(
        text: String,
        expectedLanguage: String
    ) -> (nlMatch: Double, scriptConsistency: Double) {
        let script = analyzeScript(text)
        let recognizer = NLLanguageRecognizer()
        recognizer.languageConstraints = [.english, .japanese, .korean]
        recognizer.processString(text)
        let hypotheses = recognizer.languageHypotheses(withMaximum: 3)

        let enProb = hypotheses[.english] ?? 0
        let jaProb = hypotheses[.japanese] ?? 0
        let koProb = hypotheses[.korean] ?? 0

        switch expectedLanguage {
        case "ja":
            var consistency: Double
            if script.hangulCount > 0 {
                consistency = 0.10
            } else if script.kanaCount > 0 {
                // 含平假名／片假名為極強日文特徵
                consistency = min(1.0, 0.78 + 0.22 * script.kanaRatio)
            } else if script.hanCount > 0 && script.latinCount == 0 {
                // 純漢字詞組（自動模式不含中文，日文漢字詞為合理日文輸出）
                consistency = 0.70
            } else if script.latinCount > 0 && script.hanCount == 0 {
                consistency = 0.15
            } else {
                consistency = 0.40
            }
            let boostedNL: Double
            if script.hangulCount > 0 {
                boostedNL = min(jaProb, 0.15)
            } else if script.kanaCount > 0 {
                boostedNL = max(jaProb, 0.72)
            } else if script.hanCount >= 2 && script.latinCount == 0 {
                boostedNL = max(jaProb, 0.65)
            } else {
                boostedNL = jaProb
            }
            return (boostedNL, consistency)

        case "ko":
            var consistency: Double
            if script.kanaCount > 0 {
                consistency = 0.10
            } else if script.hangulCount > 0 {
                // 含韓文諺文（Hangul）為極強韓文特徵
                consistency = min(1.0, 0.78 + 0.22 * script.hangulRatio)
            } else if script.latinCount > 0 {
                consistency = 0.15
            } else if script.hanCount > 0 {
                consistency = 0.25
            } else {
                consistency = 0.35
            }
            let boostedNL: Double
            if script.kanaCount > 0 {
                boostedNL = min(koProb, 0.15)
            } else if script.hangulCount > 0 {
                boostedNL = max(koProb, 0.72)
            } else {
                boostedNL = koProb
            }
            return (boostedNL, consistency)

        case "en":
            var consistency: Double
            if script.kanaCount > 0 || script.hanCount > 0 || script.hangulCount > 0 {
                consistency = max(0.10, script.latinRatio)
            } else if script.latinCount > 0 {
                consistency = 0.95
            } else {
                consistency = 0.35
            }
            let boostedNL = (script.latinCount >= 3 && script.hanCount == 0 && script.kanaCount == 0 && script.hangulCount == 0)
                ? max(enProb, 0.58)
                : enProb
            return (boostedNL, consistency)

        default:
            return (1.0, 1.0)
        }
    }

    private struct ScriptProfile {
        let hanCount: Int
        let kanaCount: Int
        let hangulCount: Int
        let latinCount: Int
        let totalLetters: Int

        var hanRatio: Double { totalLetters > 0 ? Double(hanCount) / Double(totalLetters) : 0 }
        var kanaRatio: Double { totalLetters > 0 ? Double(kanaCount) / Double(totalLetters) : 0 }
        var hangulRatio: Double { totalLetters > 0 ? Double(hangulCount) / Double(totalLetters) : 0 }
        var latinRatio: Double { totalLetters > 0 ? Double(latinCount) / Double(totalLetters) : 0 }
    }

    private static func analyzeScript(_ text: String) -> ScriptProfile {
        var han = 0
        var kana = 0
        var hangul = 0
        var latin = 0
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0x3040...0x309F).contains(v) || (0x30A0...0x30FF).contains(v) || (0xFF66...0xFF9F).contains(v) {
                kana += 1
            } else if (0xAC00...0xD7AF).contains(v)
                || (0x1100...0x11FF).contains(v)
                || (0x3130...0x318F).contains(v)
                || (0xA960...0xA97F).contains(v)
                || (0xD7B0...0xD7FF).contains(v) {
                hangul += 1
            } else if (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) || (0xF900...0xFAFF).contains(v) {
                han += 1
            } else if (0x0041...0x005A).contains(v) || (0x0061...0x007A).contains(v) {
                latin += 1
            }
        }
        return ScriptProfile(
            hanCount: han,
            kanaCount: kana,
            hangulCount: hangul,
            latinCount: latin,
            totalLetters: han + kana + hangul + latin
        )
    }

    /// 跨語系長度正規化：1 個漢字／假名約等於 3.2 個拉丁字母、1 個韓文音節約等於 2.6 個拉丁字母，避免英文因字元數多而佔優勢。
    private static func normalizedContentUnits(_ text: String) -> Double {
        let script = analyzeScript(text)
        let cjk = Double(script.hanCount + script.kanaCount)
        let hangul = Double(script.hangulCount)
        let latin = Double(script.latinCount)
        let other = Double(max(0, text.filter { !$0.isWhitespace && !$0.isPunctuation }.count - script.totalLetters))
        return cjk * 3.2 + hangul * 2.6 + latin + other
    }

    private static func isTinyFragment(_ text: String, languageCode: String) -> Bool {
        if endsWithTerminalPunctuation(text) {
            return false
        }
        let compact = text.filter { !$0.isWhitespace && !$0.isPunctuation }
        switch languageCode {
        case "zh", "ja", "ko":
            return compact.count <= 2
        default:
            return compact.count <= 4
        }
    }

    private static func canonicalLanguageCode(for localeID: String) -> String {
        let lower = localeID.lowercased()
        if lower.hasPrefix("zh") { return "zh" }
        if lower.hasPrefix("ja") { return "ja" }
        if lower.hasPrefix("ko") { return "ko" }
        return "en"
    }

    private static func endsWithTerminalPunctuation(_ text: String) -> Bool {
        guard let last = text.last else { return false }
        return last == "." || last == "!" || last == "?" || last == "。" || last == "！" || last == "？"
    }

    private static func isBenignTimeoutOrSilenceError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == "kAFAssistantErrorDomain" {
            // 203: Retry, 209: Session timeout, 216: Cancelled, 1110: No speech detected
            return nsError.code == 203 || nsError.code == 209 || nsError.code == 216 || nsError.code == 1110
        }
        if nsError.domain == "kLSRErrorDomain" && nsError.code == 301 {
            // Recognition request was cancelled
            return true
        }
        return false
    }
}
