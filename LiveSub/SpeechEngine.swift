import Accelerate
import AVFoundation
import Foundation
import NaturalLanguage
import Speech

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

enum SpeechRecognitionMode: Equatable, Sendable {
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
        var trimmedText = ""
        var weightedConfidence: Float?
        var normalizedUnits: Double = 0
        var nlMatch: Double = 1.0
        var scriptConsistency: Double = 1.0
        var isTinyFragment = false
        var endsWithTerminalPunctuation = false
        var isFinalizedForUtterance = false
        var lastUpdateTime = Date.distantPast
        var utteranceStartTime: Date?
        var consecutiveErrors = 0
        var isEnabledInStrategy = true
        var needsStartOnAudio = false
        var restartWorkItem: DispatchWorkItem?

        init(languageCode: String, localeID: String, recognizer: SFSpeechRecognizer) {
            self.languageCode = languageCode
            self.localeID = localeID
            self.recognizer = recognizer
        }

        func clearUtteranceState() {
            currentText = ""
            trimmedText = ""
            weightedConfidence = nil
            normalizedUnits = 0
            nlMatch = 1.0
            scriptConsistency = 1.0
            isTinyFragment = false
            endsWithTerminalPunctuation = false
            isFinalizedForUtterance = false
            lastUpdateTime = .distantPast
            utteranceStartTime = nil
        }

        func cancelTask() {
            taskGeneration &+= 1
            restartWorkItem?.cancel()
            restartWorkItem = nil
            needsStartOnAudio = false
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

    private struct ScriptProfile {
        let hanCount: Int
        let kanaCount: Int
        let hangulCount: Int
        let latinCount: Int
        let totalLetters: Int
        let compactCharCount: Int

        var kanaRatio: Double { totalLetters > 0 ? Double(kanaCount) / Double(totalLetters) : 0 }
        var hangulRatio: Double { totalLetters > 0 ? Double(hangulCount) / Double(totalLetters) : 0 }
        var latinRatio: Double { totalLetters > 0 ? Double(latinCount) / Double(totalLetters) : 0 }
    }

    private static let maxRingBytes = 128_000 // ~4 秒 16kHz Int16 mono
    private static let recentAudioThreshold: TimeInterval = 3.0
    private static let pcmScaleFactor: Float = 1.0 / 32768.0
    private static let autoLanguageConstraints: [NLLanguage] = [.english, .japanese, .korean]

    private let mode: SpeechRecognitionMode
    private let slots: [RecognizerSlot]
    private let queue = DispatchQueue(label: "com.will095614.LiveSub.SpeechEngine", qos: .userInitiated)
    private let pcmFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 16000,
        channels: 1,
        interleaved: false
    )!

    // 僅在 queue 上存取
    private let nlRecognizer = NLLanguageRecognizer()
    private var running = false
    private var isInterrupted = false
    private var broadcastActive = false
    private var lastAudioReceivedTime = Date.distantPast
    private var utteranceStartTime: Date?
    private var lastPublishedPartial: SpeechTranscript?
    private var activeLanguageCode: String?
    private var autoStrategy: AutoStrategy = .parallelAll
    private var challengerErrorStreak = 0
    private var activeChallengerCode: String?
    private var nextChallengerCursor = 0
    private var speechActivitySince: Date?

    // O(1) 均攤環形緩衝區（降級模式重放用）
    private var pcmRingChunks: [Data] = []
    private var pcmRingHead = 0
    private var pcmRingBytes = 0

    // 按需啟動的靜音分段計時器：僅在有進行中字幕時運作，靜音／待機期間零喚醒
    private var silenceTimer: DispatchSourceTimer?
    private var finalGraceWorkItem: DispatchWorkItem?

    private var onPartial: ((SpeechTranscript) -> Void)?
    private var onSentence: ((SpeechTranscript) -> Void)?
    private var onError: ((String?) -> Void)?

    var supportsOnDevice: Bool {
        !slots.isEmpty && slots.allSatisfy { $0.recognizer.supportsOnDeviceRecognition }
    }

    var isAutoDetectMode: Bool {
        if case .autoEnJaKo = mode { return true }
        return false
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

    func start(
        onPartial: @escaping (SpeechTranscript) -> Void,
        onSentence: @escaping (SpeechTranscript) -> Void,
        onError: @escaping (String?) -> Void
    ) {
        queue.async { [weak self] in
            guard let self, !self.running else { return }
            self.running = true
            self.isInterrupted = false
            self.broadcastActive = false
            self.lastAudioReceivedTime = .distantPast
            self.utteranceStartTime = nil
            self.lastPublishedPartial = nil
            self.autoStrategy = .parallelAll
            self.challengerErrorStreak = 0
            self.activeChallengerCode = nil
            self.speechActivitySince = nil
            self.clearRingBufferOnQueue()

            self.onPartial = onPartial
            self.onSentence = onSentence
            self.onError = onError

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

            AppLog.speech.info("SpeechEngine started (auto=\(self.isAutoDetectMode), slots=\(self.slots.count))")
            self.restartAllActiveSlotsOnQueue()
        }
    }

    /// 停止語音辨識並同步回傳尚未送出的最後一句（若有），確保停止時不遺漏最後字幕。
    @discardableResult
    func stop() -> SpeechTranscript? {
        queue.sync {
            guard running else { return nil }
            running = false
            isInterrupted = false
            broadcastActive = false

            stopSilenceTimerOnQueue()
            finalGraceWorkItem?.cancel()
            finalGraceWorkItem = nil

            let remaining = selectWinningTranscriptOnQueue(isFinal: true)

            utteranceStartTime = nil
            lastPublishedPartial = nil
            speechActivitySince = nil
            clearRingBufferOnQueue()

            for slot in slots {
                slot.cancelTask()
                slot.clearUtteranceState()
            }

            onPartial = nil
            onSentence = nil
            onError = nil

            AppLog.speech.info("SpeechEngine stopped")
            return remaining
        }
    }

    /// 廣播 socket 連線建立或斷線時通知：連線時預熱待機中的辨識任務以縮短首句延遲。
    func setBroadcastConnected(_ connected: Bool) {
        queue.async { [weak self] in
            guard let self, self.running else { return }
            self.broadcastActive = connected
            if connected && !self.isInterrupted {
                self.wakeIdleSlotsOnQueue()
            }
        }
    }

    /// 系統音訊中斷開始（例如來電、Siri）：先結算目前累積文字並暫停辨識，避免中斷期間無謂重試。
    func pauseForInterruption() {
        queue.async { [weak self] in
            guard let self, self.running, !self.isInterrupted else { return }
            self.isInterrupted = true
            self.stopSilenceTimerOnQueue()
            self.finalGraceWorkItem?.cancel()
            self.finalGraceWorkItem = nil

            if let winner = self.selectWinningTranscriptOnQueue(isFinal: true) {
                if self.isAutoDetectMode {
                    self.activeLanguageCode = winner.languageCode
                }
                self.onSentence?(winner)
            }
            self.utteranceStartTime = nil
            self.lastPublishedPartial = nil
            self.speechActivitySince = nil
            for slot in self.slots {
                slot.cancelTask()
                slot.clearUtteranceState()
                if slot.isEnabledInStrategy {
                    slot.needsStartOnAudio = true
                }
            }
            AppLog.speech.info("SpeechEngine paused for audio interruption")
        }
    }

    /// 系統音訊中斷結束：恢復辨識器狀態（若廣播仍連線則立刻啟動，否則待下筆音訊到達即啟動）。
    func resumeAfterInterruption() {
        queue.async { [weak self] in
            guard let self, self.running else { return }
            guard self.isInterrupted else {
                self.ensureHealthyAfterRouteChangeOnQueue()
                return
            }
            self.isInterrupted = false
            AppLog.speech.info("SpeechEngine resuming after audio interruption")
            if self.broadcastActive {
                self.restartAllActiveSlotsOnQueue()
            } else {
                for slot in self.slots where slot.isEnabledInStrategy {
                    slot.needsStartOnAudio = true
                }
            }
        }
    }

    /// 音訊路徑變更（如插拔耳機／藍牙切換）：不拆掉健康中的辨識任務，只補救已中斷的 slot。
    func ensureHealthyAfterRouteChange() {
        queue.async { [weak self] in
            guard let self, self.running, !self.isInterrupted else { return }
            self.ensureHealthyAfterRouteChangeOnQueue()
        }
    }

    /// 系統 Media Services 重設時呼叫：結算並完整重建所有辨識任務。
    func resetAfterMediaServicesReset() {
        queue.async { [weak self] in
            guard let self, self.running else { return }
            self.isInterrupted = false
            AppLog.speech.notice("Rebuilding speech tasks after media services reset")
            self.finishUtteranceOnQueue()
        }
    }

    func appendPCM16(_ data: Data) {
        let frameCount = data.count / 2
        guard frameCount > 0 else { return }

        queue.async { [weak self] in
            guard let self, self.running, !self.isInterrupted else { return }
            self.lastAudioReceivedTime = Date()

            if self.isAutoDetectMode {
                self.appendToRingBufferOnQueue(data)
            }

            // 若有啟用中的 slot 因靜音逾時進入待機，在第一筆音訊抵達時立即喚醒，不漏首段語音
            self.wakeIdleSlotsOnQueue()

            var firstBuffer: AVAudioPCMBuffer?
            var firstFloatPtr: UnsafeMutablePointer<Float>?

            for slot in self.slots where slot.isEnabledInStrategy {
                guard let request = slot.request else { continue }

                if let baseBuffer = firstBuffer, let srcFloatPtr = firstFloatPtr {
                    // 第二、三個並行 slot：直接從第一個轉換完成的 Float32 緩衝區 memcpy，省去重複型別轉換與陣列配置
                    guard let buffer = AVAudioPCMBuffer(
                        pcmFormat: self.pcmFormat,
                        frameCapacity: AVAudioFrameCount(frameCount)
                    ),
                          let dst = buffer.floatChannelData?[0] else { continue }
                    buffer.frameLength = AVAudioFrameCount(frameCount)
                    withExtendedLifetime(baseBuffer) {
                        _ = memcpy(dst, srcFloatPtr, frameCount * MemoryLayout<Float>.size)
                    }
                    request.append(buffer)
                } else {
                    guard let buffer = self.makePCMBuffer(from: data, frameCount: frameCount),
                          let dst = buffer.floatChannelData?[0] else { return }
                    firstBuffer = buffer
                    firstFloatPtr = dst
                    request.append(buffer)
                }
            }

            // 僅在降級模式才計算 RMS 語音能量，避免正常模式下對每個樣本做額外運算
            if let firstBuffer, let floatPtr = firstFloatPtr,
               self.isAutoDetectMode && self.autoStrategy == .primaryWithChallengers {
                var rms: Float = 0
                withExtendedLifetime(firstBuffer) {
                    vDSP_rmsqv(floatPtr, 1, &rms, vDSP_Length(frameCount))
                }
                self.handleSpeechEnergyInDegradedModeOnQueue(rms: rms)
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
                if slot.isEnabledInStrategy && slot.task == nil && !self.isInterrupted {
                    if self.broadcastActive || self.hasRecentAudioOnQueue() {
                        self.startTaskOnQueue(for: slot)
                    } else {
                        slot.needsStartOnAudio = true
                    }
                }
            } else {
                let anyAvailable = self.slots.contains { $0.isEnabledInStrategy && $0.recognizer.isAvailable }
                if !anyAvailable {
                    AppLog.speech.notice("All speech recognizers temporarily unavailable")
                    self.onError?("語音辨識服務暫時無法使用，等待恢復…")
                }
            }
        }
    }

    // MARK: - SIMD Audio Conversion & Ring Buffer (queue)

    private func makePCMBuffer(from data: Data, frameCount: Int) -> AVAudioPCMBuffer? {
        guard frameCount > 0,
              let buffer = AVAudioPCMBuffer(
                pcmFormat: pcmFormat,
                frameCapacity: AVAudioFrameCount(frameCount)
              ),
              let dst = buffer.floatChannelData?[0] else {
            return nil
        }
        buffer.frameLength = AVAudioFrameCount(frameCount)

        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            if Int(bitPattern: base) % MemoryLayout<Int16>.alignment == 0 {
                let int16Ptr = base.assumingMemoryBound(to: Int16.self)
                var scale = Self.pcmScaleFactor
                vDSP_vflt16(int16Ptr, 1, dst, 1, vDSP_Length(frameCount))
                vDSP_vsmul(dst, 1, &scale, dst, 1, vDSP_Length(frameCount))
            } else {
                for i in 0..<frameCount {
                    let sample = raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)
                    dst[i] = Float(sample) * Self.pcmScaleFactor
                }
            }
        }
        return buffer
    }

    private func appendToRingBufferOnQueue(_ data: Data) {
        pcmRingChunks.append(data)
        pcmRingBytes += data.count
        while pcmRingBytes > Self.maxRingBytes, pcmRingHead < pcmRingChunks.count {
            pcmRingBytes -= pcmRingChunks[pcmRingHead].count
            pcmRingHead += 1
        }
        if pcmRingHead >= 64 && pcmRingHead * 2 >= pcmRingChunks.count {
            pcmRingChunks.removeFirst(pcmRingHead)
            pcmRingHead = 0
        }
    }

    private func clearRingBufferOnQueue() {
        pcmRingChunks.removeAll(keepingCapacity: false)
        pcmRingHead = 0
        pcmRingBytes = 0
    }

    private func replayRingBufferOnQueue(to slot: RecognizerSlot, maxSeconds: Double = 2.5) {
        guard let request = slot.request, pcmRingHead < pcmRingChunks.count else { return }
        let maxBytes = Int(maxSeconds * 16000.0 * 2.0)
        var startIndex = pcmRingChunks.count
        var total = 0
        var i = pcmRingChunks.count - 1
        while i >= pcmRingHead {
            total += pcmRingChunks[i].count
            startIndex = i
            if total >= maxBytes { break }
            i -= 1
        }
        for idx in startIndex..<pcmRingChunks.count {
            let chunk = pcmRingChunks[idx]
            let frameCount = chunk.count / 2
            if let buffer = makePCMBuffer(from: chunk, frameCount: frameCount) {
                request.append(buffer)
            }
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
        AppLog.speech.notice("Degrading auto-detect speech to primaryWithChallengers (primary=\(primaryCode, privacy: .public))")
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

        let primarySilent = primarySlot.trimmedText.isEmpty
            && (speechActivitySince.map { now.timeIntervalSince($0) >= 1.2 } ?? false)
        let primaryWeak: Bool = {
            guard !primarySlot.trimmedText.isEmpty else { return false }
            if let conf = primarySlot.weightedConfidence, conf < 0.52 {
                return true
            }
            return primarySlot.nlMatch < 0.45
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

    // MARK: - Demand-Driven Silence Timer & Segmentation (queue)

    private func ensureSilenceTimerRunningOnQueue() {
        guard running, silenceTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.25, repeating: 0.25)
        timer.setEventHandler { [weak self] in
            self?.checkSegmentationTimeoutOnQueue()
        }
        timer.resume()
        silenceTimer = timer
    }

    private func stopSilenceTimerOnQueue() {
        silenceTimer?.cancel()
        silenceTimer = nil
    }

    private func checkSegmentationTimeoutOnQueue() {
        guard running else {
            stopSilenceTimerOnQueue()
            return
        }

        var mostRecentUpdate = Date.distantPast
        var hasAnyText = false
        for slot in slots where !slot.trimmedText.isEmpty {
            hasAnyText = true
            if slot.lastUpdateTime > mostRecentUpdate {
                mostRecentUpdate = slot.lastUpdateTime
            }
        }
        guard hasAnyText else {
            stopSilenceTimerOnQueue()
            return
        }

        guard let leading = selectWinningCandidateOnQueue(isFinal: false) else { return }
        let trimmed = leading.trimmedText
        guard !trimmed.isEmpty else { return }

        let now = Date()
        let silence = now.timeIntervalSince(mostRecentUpdate)
        let startRef = utteranceStartTime ?? leading.slot.utteranceStartTime ?? now
        let duration = now.timeIntervalSince(startRef)

        let tinyFragment = leading.slot.isTinyFragment
        let charCount = trimmed.count

        // 避免把 1~2 字猶豫碎片直接切成獨立句子；正常句子於靜音停頓後結算。
        let normalPause = tinyFragment ? (silence >= 2.0) : (silence >= 1.35)
        let sentenceEndPause = charCount >= 12
            && leading.slot.endsWithTerminalPunctuation
            && silence >= 0.75

        // 連續講話無停頓時，約每 6~8 秒或約每 40 字強制分段輸出。
        let softContinuousFlush = (duration >= 6.0 || charCount >= 40)
            && charCount >= 6
            && silence >= 0.25
        let hardContinuousFlush = (duration >= 7.5 && charCount >= 6)
            || charCount >= 52

        if normalPause || sentenceEndPause || softContinuousFlush || hardContinuousFlush {
            finishUtteranceOnQueue()
        }
    }

    // MARK: - Task Lifecycle (queue)

    private func hasRecentAudioOnQueue() -> Bool {
        Date().timeIntervalSince(lastAudioReceivedTime) < Self.recentAudioThreshold
    }

    private func wakeIdleSlotsOnQueue() {
        for slot in slots where slot.isEnabledInStrategy && slot.needsStartOnAudio && slot.task == nil {
            slot.needsStartOnAudio = false
            startTaskOnQueue(for: slot)
        }
    }

    private func ensureHealthyAfterRouteChangeOnQueue() {
        for slot in slots where slot.isEnabledInStrategy && slot.task == nil && slot.restartWorkItem == nil {
            if broadcastActive || hasRecentAudioOnQueue() {
                slot.needsStartOnAudio = false
                startTaskOnQueue(for: slot)
            } else {
                slot.needsStartOnAudio = true
            }
        }
    }

    private func restartAllActiveSlotsOnQueue() {
        guard running, !isInterrupted else { return }
        stopSilenceTimerOnQueue()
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
        guard running, !isInterrupted, slot.isEnabledInStrategy else { return }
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

            let weightedConf = Self.extractWeightedConfidence(from: transcription)
            let textChanged = (text != slot.currentText)
            let confChanged = (weightedConf != slot.weightedConfidence)

            if textChanged {
                slot.currentText = text
                updateCachedLinguisticMetricsOnQueue(for: slot, rawText: text)
            }
            slot.weightedConfidence = weightedConf
            if textChanged || confChanged {
                slot.lastUpdateTime = now
            }
            if !slot.trimmedText.isEmpty {
                ensureSilenceTimerRunningOnQueue()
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

            var activeCount = 0
            var allFinalized = true
            for s in slots where s.isEnabledInStrategy && s.task != nil {
                activeCount += 1
                if !s.isFinalizedForUtterance {
                    allFinalized = false
                }
            }
            if activeCount > 0 && allFinalized {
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
        stopSilenceTimerOnQueue()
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
            // 單一語言模式：中斷前先沖出已辨識的句子
            let flushed = slot.trimmedText
            slot.clearUtteranceState()
            stopSilenceTimerOnQueue()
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
                if hasRecentAudioOnQueue() {
                    scheduleSlotRestartOnQueue(slot, after: 0.15)
                } else {
                    // 無音訊時不空轉重啟，等下一筆 PCM 抵達時立刻啟動
                    slot.needsStartOnAudio = true
                }
                return
            }

            slot.consecutiveErrors += 1
            let delay = min(0.5 * pow(2.0, Double(slot.consecutiveErrors - 1)), 5.0)
            AppLog.speech.notice("Speech recognition error (\(slot.localeID, privacy: .public), streak=\(slot.consecutiveErrors)): \(error.localizedDescription, privacy: .public)")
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
                if hasRecentAudioOnQueue() {
                    scheduleSlotRestartOnQueue(slot, after: 0.15)
                } else {
                    slot.needsStartOnAudio = true
                }
            }
            return
        }

        slot.consecutiveErrors += 1
        AppLog.speech.notice("Auto speech slot error (\(slot.localeID, privacy: .public), streak=\(slot.consecutiveErrors)): \(error.localizedDescription, privacy: .public)")

        // 若三路並行反覆觸發並發錯誤、而其他辨識器運作正常，自動降級為「主辨識器 + 按需挑戰者」
        if autoStrategy == .parallelAll {
            if let healthy = slots.first(where: { $0 !== slot && $0.consecutiveErrors == 0 && $0.task != nil }) {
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

        let enabledSlots = slots.filter(\.isEnabledInStrategy)
        if !enabledSlots.isEmpty && enabledSlots.allSatisfy({ $0.consecutiveErrors >= 2 }) {
            onError?("語音辨識發生錯誤，重試中：\(error.localizedDescription)")
        }

        let delay = min(0.5 * pow(2.0, Double(slot.consecutiveErrors - 1)), 5.0)
        if slot.isEnabledInStrategy {
            scheduleSlotRestartOnQueue(slot, after: delay)
        }
    }

    private func scheduleSlotRestartOnQueue(_ slot: RecognizerSlot, after delay: TimeInterval) {
        guard running, !isInterrupted, slot.isEnabledInStrategy else { return }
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
            guard let slot = slots.first, !slot.trimmedText.isEmpty else { return nil }
            return CandidateScore(
                slot: slot,
                trimmedText: slot.trimmedText,
                acousticConfidence: slot.weightedConfidence,
                nlMatch: 1.0,
                scriptConsistency: 1.0,
                normalizedUnits: slot.normalizedUnits,
                totalScore: 1.0
            )
        }

        var freshestTime = Date.distantPast
        var maxUnits = 1.0
        var nonEmptyCount = 0

        for slot in slots where !slot.trimmedText.isEmpty {
            nonEmptyCount += 1
            if slot.lastUpdateTime > freshestTime {
                freshestTime = slot.lastUpdateTime
            }
            if slot.normalizedUnits > maxUnits {
                maxUnits = slot.normalizedUnits
            }
        }
        guard nonEmptyCount > 0 else { return nil }

        var scored: [CandidateScore] = []
        scored.reserveCapacity(nonEmptyCount)

        for slot in slots where !slot.trimmedText.isEmpty {
            let units = slot.normalizedUnits
            let relativeRichness = min(1.0, units / maxUnits)
            let confidence = slot.weightedConfidence

            var score: Double
            if let conf = confidence {
                // 辨識信心為主（0.65），NaturalLanguage 語種驗證為輔（0.25），內容完整度（0.10）
                score = 0.65 * Double(conf) + 0.25 * slot.nlMatch + 0.10 * relativeRichness
            } else {
                // Partial 早期常無 segment confidence（皆為 0），改以 NL 驗證 + 文字系統一致性 + 完整度評估
                score = 0.65 * slot.nlMatch + 0.25 * slot.scriptConsistency + 0.10 * relativeRichness
            }

            // 明顯與目標語種腳本衝突（例如韓文或日文辨識器吐出整段純英文，或跨語系文字混入）時扣分
            if slot.scriptConsistency < 0.35 {
                score -= 0.18
            }

            // 若該辨識器已停滯超過 1.8 秒，而其他辨識器仍在持續更新且字數明顯較長，給予停滯懲罰
            if freshestTime.timeIntervalSince(slot.lastUpdateTime) > 1.8 && relativeRichness < 0.65 {
                score -= 0.15
            }

            scored.append(CandidateScore(
                slot: slot,
                trimmedText: slot.trimmedText,
                acousticConfidence: confidence,
                nlMatch: slot.nlMatch,
                scriptConsistency: slot.scriptConsistency,
                normalizedUnits: units,
                totalScore: score
            ))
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

    // MARK: - Cached Linguistic & Script Metrics (queue)

    private func updateCachedLinguisticMetricsOnQueue(for slot: RecognizerSlot, rawText: String) {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        slot.trimmedText = trimmed
        guard !trimmed.isEmpty else {
            slot.normalizedUnits = 0
            slot.nlMatch = 1.0
            slot.scriptConsistency = 1.0
            slot.isTinyFragment = false
            slot.endsWithTerminalPunctuation = false
            return
        }

        let script = Self.analyzeScript(trimmed)
        let endsTerminal = Self.endsWithTerminalPunctuation(trimmed)
        slot.endsWithTerminalPunctuation = endsTerminal
        slot.isTinyFragment = Self.isTinyFragment(
            compactCount: script.compactCharCount,
            endsWithTerminal: endsTerminal,
            languageCode: slot.languageCode
        )

        let cjk = Double(script.hanCount + script.kanaCount)
        let hangul = Double(script.hangulCount)
        let latin = Double(script.latinCount)
        let other = Double(max(0, script.compactCharCount - script.totalLetters))
        slot.normalizedUnits = cjk * 3.2 + hangul * 2.6 + latin + other

        if isAutoDetectMode {
            let validation = languageValidationScoreOnQueue(
                text: trimmed,
                script: script,
                expectedLanguage: slot.languageCode
            )
            slot.nlMatch = validation.nlMatch
            slot.scriptConsistency = validation.scriptConsistency
        } else {
            slot.nlMatch = 1.0
            slot.scriptConsistency = 1.0
        }
    }

    private func languageValidationScoreOnQueue(
        text: String,
        script: ScriptProfile,
        expectedLanguage: String
    ) -> (nlMatch: Double, scriptConsistency: Double) {
        nlRecognizer.reset()
        nlRecognizer.languageConstraints = Self.autoLanguageConstraints
        nlRecognizer.processString(text)
        let hypotheses = nlRecognizer.languageHypotheses(withMaximum: 3)

        let enProb = hypotheses[.english] ?? 0
        let jaProb = hypotheses[.japanese] ?? 0
        let koProb = hypotheses[.korean] ?? 0

        switch expectedLanguage {
        case "ja":
            let consistency: Double
            if script.hangulCount > 0 {
                consistency = 0.10
            } else if script.kanaCount > 0 {
                consistency = min(1.0, 0.78 + 0.22 * script.kanaRatio)
            } else if script.hanCount > 0 && script.latinCount == 0 {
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
            let consistency: Double
            if script.kanaCount > 0 {
                consistency = 0.10
            } else if script.hangulCount > 0 {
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
            let consistency: Double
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

    // MARK: - Static Helpers

    private static func extractWeightedConfidence(from transcription: SFTranscription) -> Float? {
        let segments = transcription.segments
        guard !segments.isEmpty else { return nil }

        var weightedSum: Float = 0
        var totalWeight: Float = 0

        for seg in segments where seg.confidence > 0 {
            let weight = Float(max(1, seg.substring.count))
            weightedSum += seg.confidence * weight
            totalWeight += weight
        }

        guard totalWeight > 0 else { return nil }
        return weightedSum / totalWeight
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
        var compact = 0
        for ch in text where !ch.isWhitespace && !ch.isPunctuation {
            compact += 1
        }
        return ScriptProfile(
            hanCount: han,
            kanaCount: kana,
            hangulCount: hangul,
            latinCount: latin,
            totalLetters: han + kana + hangul + latin,
            compactCharCount: compact
        )
    }

    private static func isTinyFragment(compactCount: Int, endsWithTerminal: Bool, languageCode: String) -> Bool {
        if endsWithTerminal {
            return false
        }
        switch languageCode {
        case "zh", "ja", "ko":
            return compactCount <= 2
        default:
            return compactCount <= 4
        }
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
