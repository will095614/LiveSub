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
        var scriptPrior: Double = 1.0
        var scriptProfile: ScriptProfile = .empty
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
            scriptPrior = 1.0
            scriptProfile = .empty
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
        let scriptPrior: Double
        let normalizedUnits: Double
        let totalScore: Double
    }

    private struct ScriptProfile {
        static let empty = ScriptProfile(
            hanCount: 0,
            hiraganaCount: 0,
            katakanaCount: 0,
            hangulSyllableCount: 0,
            hangulJamoCount: 0,
            latinCount: 0,
            wordCount: 0,
            totalLetters: 0,
            compactCharCount: 0
        )

        let hanCount: Int
        let hiraganaCount: Int
        let katakanaCount: Int
        let hangulSyllableCount: Int
        let hangulJamoCount: Int
        let latinCount: Int
        let wordCount: Int
        let totalLetters: Int
        let compactCharCount: Int

        var kanaCount: Int { hiraganaCount + katakanaCount }
        var hangulCount: Int { hangulSyllableCount + hangulJamoCount }
        var kanaRatio: Double { totalLetters > 0 ? Double(kanaCount) / Double(totalLetters) : 0 }
        var hangulRatio: Double { totalLetters > 0 ? Double(hangulCount) / Double(totalLetters) : 0 }
        var latinRatio: Double { totalLetters > 0 ? Double(latinCount) / Double(totalLetters) : 0 }
    }

    private static let maxRingBytes = 128_000 // ~4 秒 16kHz Int16 mono
    private static let recentAudioThreshold: TimeInterval = 3.0
    private static let heartbeatIntervalSeconds: CFAbsoluteTime = 10.0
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
    private var broadcastActive = false
    private var lastAudioReceivedTime = Date.distantPast
    private var utteranceStartTime: Date?
    private var lastPublishedPartial: SpeechTranscript?
    private var activeLanguageCode: String?
    /// 單句鎖定語言：該句一旦達到鎖定門檻即鎖定至整句結束，避免句中跳動；每句結算後重設。
    private var lockedUtteranceLanguageCode: String?
    private var autoStrategy: AutoStrategy = .parallelAll
    private var challengerErrorStreak = 0
    private var activeChallengerCode: String?
    private var nextChallengerCursor = 0
    private var speechActivitySince: Date?

    // 管線診斷計數器（僅於 queue 上存取，節流輸出至 AppLog.speech）
    private var pcmBuffersAppended: UInt64 = 0
    private var partialsEmitted: UInt64 = 0
    private var sentencesEmitted: UInt64 = 0
    private var lastPipelineHeartbeat: CFAbsoluteTime = 0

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
            self.broadcastActive = false
            self.lastAudioReceivedTime = .distantPast
            self.utteranceStartTime = nil
            self.lastPublishedPartial = nil
            self.lockedUtteranceLanguageCode = nil
            self.autoStrategy = .parallelAll
            self.challengerErrorStreak = 0
            self.activeChallengerCode = nil
            self.speechActivitySince = nil
            self.pcmBuffersAppended = 0
            self.partialsEmitted = 0
            self.sentencesEmitted = 0
            self.lastPipelineHeartbeat = 0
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

            let slotSummary = self.slots
                .map { "\($0.localeID)(onDevice=\($0.recognizer.supportsOnDeviceRecognition),avail=\($0.recognizer.isAvailable))" }
                .joined(separator: ",")
            AppLog.speech.info("Pipeline[speech]: started (auto=\(self.isAutoDetectMode), slots=[\(slotSummary, privacy: .public)])")
            self.restartAllActiveSlotsOnQueue()
        }
    }

    /// 停止語音辨識並同步回傳尚未送出的最後一句（若有），確保停止時不遺漏最後字幕。
    @discardableResult
    func stop() -> SpeechTranscript? {
        queue.sync {
            guard running else { return nil }
            running = false
            broadcastActive = false

            stopSilenceTimerOnQueue()
            finalGraceWorkItem?.cancel()
            finalGraceWorkItem = nil

            let remaining = selectWinningTranscriptOnQueue(isFinal: true)

            utteranceStartTime = nil
            lastPublishedPartial = nil
            lockedUtteranceLanguageCode = nil
            speechActivitySince = nil
            clearRingBufferOnQueue()

            for slot in slots {
                slot.cancelTask()
                slot.clearUtteranceState()
            }

            onPartial = nil
            onSentence = nil
            onError = nil

            AppLog.speech.info("Pipeline[speech]: stopped (pcmBuffers=\(self.pcmBuffersAppended), partials=\(self.partialsEmitted), sentences=\(self.sentencesEmitted))")
            return remaining
        }
    }

    /// 廣播 socket 連線建立或斷線時通知：連線時預熱待機中的辨識任務以縮短首句延遲。
    func setBroadcastConnected(_ connected: Bool) {
        queue.async { [weak self] in
            guard let self, self.running else { return }
            self.broadcastActive = connected
            AppLog.speech.info("Pipeline[speech]: broadcastConnected=\(connected)")
            if connected {
                self.wakeIdleSlotsOnQueue()
            }
        }
    }

    /// 音訊路徑變更（如插拔耳機／藍牙切換）或音訊中斷結束後：不拆掉健康中的辨識任務，只補救已中斷的 slot。
    func ensureHealthyAfterRouteChange() {
        queue.async { [weak self] in
            guard let self, self.running else { return }
            self.ensureHealthyAfterRouteChangeOnQueue()
        }
    }

    /// 系統 Media Services 重設時呼叫：結算並完整重建所有辨識任務。
    func resetAfterMediaServicesReset() {
        queue.async { [weak self] in
            guard let self, self.running else { return }
            AppLog.speech.notice("Pipeline[speech]: rebuilding speech tasks after media services reset")
            self.finishUtteranceOnQueue()
        }
    }

    func appendPCM16(_ data: Data) {
        let frameCount = data.count / 2
        guard frameCount > 0 else { return }

        queue.async { [weak self] in
            guard let self, self.running else { return }
            self.lastAudioReceivedTime = Date()

            if self.isAutoDetectMode {
                self.appendToRingBufferOnQueue(data)
            }

            // 若有啟用中的 slot 因靜音逾時或先前異常而無作用中任務，在音訊抵達時立即喚醒，不漏語音。
            self.wakeIdleSlotsOnQueue()

            var firstBuffer: AVAudioPCMBuffer?
            var firstFloatPtr: UnsafeMutablePointer<Float>?
            var fedSlots = 0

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
                    fedSlots += 1
                } else {
                    guard let buffer = self.makePCMBuffer(from: data, frameCount: frameCount),
                          let dst = buffer.floatChannelData?[0] else { return }
                    firstBuffer = buffer
                    firstFloatPtr = dst
                    request.append(buffer)
                    fedSlots += 1
                }
            }

            self.pcmBuffersAppended &+= 1
            let nowMono = CFAbsoluteTimeGetCurrent()
            if self.pcmBuffersAppended == 1 {
                self.lastPipelineHeartbeat = nowMono
                AppLog.speech.info("Pipeline[speech]: first PCM buffer appended (frames=\(frameCount), fedSlots=\(fedSlots))")
            } else if nowMono - self.lastPipelineHeartbeat >= Self.heartbeatIntervalSeconds {
                self.lastPipelineHeartbeat = nowMono
                let activeLang = self.activeLanguageCode ?? "none"
                AppLog.speech.info("Pipeline[speech]: flowing (pcmBuffers=\(self.pcmBuffersAppended), fedSlots=\(fedSlots), partials=\(self.partialsEmitted), sentences=\(self.sentencesEmitted), lang=\(activeLang, privacy: .public))")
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
                if slot.isEnabledInStrategy && slot.task == nil {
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
            return primarySlot.scriptPrior < 0.45 || primarySlot.nlMatch < 0.45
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

        let now = Date()
        let silence = now.timeIntervalSince(mostRecentUpdate)

        guard let leading = selectWinningCandidateOnQueue(isFinal: false) else {
            // 初期精準暖機視窗尚未發佈 partial 時，若靜音已達結算門檻仍應結算短句，避免殘留卡住。
            if silence >= 1.60 {
                finishUtteranceOnQueue()
            }
            return
        }
        let trimmed = leading.trimmedText
        guard !trimmed.isEmpty else { return }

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
        for slot in slots where slot.isEnabledInStrategy && slot.task == nil && (slot.needsStartOnAudio || slot.restartWorkItem == nil) {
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
        guard running else { return }
        stopSilenceTimerOnQueue()
        finalGraceWorkItem?.cancel()
        finalGraceWorkItem = nil
        utteranceStartTime = nil
        lastPublishedPartial = nil
        lockedUtteranceLanguageCode = nil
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
                    // 若 result.isFinal 已結算並重建新一輪辨識任務，不得讓舊任務的收尾 error 取消新任務。
                    guard self.running, slot.taskGeneration == generation else { return }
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
                // 正確性優先：等待其他辨識器收斂（0.45s）以取得完整文字與真實聲學信心，再做整句仲裁。
                let item = DispatchWorkItem { [weak self] in
                    self?.finishUtteranceOnQueue()
                }
                finalGraceWorkItem = item
                queue.asyncAfter(deadline: .now() + 0.45, execute: item)
            }
            return
        }

        if let partial = selectWinningTranscriptOnQueue(isFinal: false), partial != lastPublishedPartial {
            lastPublishedPartial = partial
            partialsEmitted &+= 1
            if partialsEmitted == 1 {
                AppLog.speech.info("Pipeline[speech]: first partial emitted (lang=\(partial.languageCode, privacy: .public), chars=\(partial.text.count))")
            }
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
            sentencesEmitted &+= 1
            if sentencesEmitted == 1 || sentencesEmitted % 10 == 0 {
                AppLog.speech.info("Pipeline[speech]: sentence emitted #\(self.sentencesEmitted) (lang=\(winner.languageCode, privacy: .public), chars=\(winner.text.count))")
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
            guard let slot = slots.first, !slot.trimmedText.isEmpty else { return nil }
            return CandidateScore(
                slot: slot,
                trimmedText: slot.trimmedText,
                acousticConfidence: slot.weightedConfidence,
                nlMatch: 1.0,
                scriptPrior: 1.0,
                normalizedUnits: slot.normalizedUnits,
                totalScore: 1.0
            )
        }

        var freshestTime = Date.distantPast
        var maxUnits = 1.0
        var nonEmptySlots: [RecognizerSlot] = []
        nonEmptySlots.reserveCapacity(slots.count)
        var anyHasAcousticConfidence = false

        for slot in slots where !slot.trimmedText.isEmpty {
            nonEmptySlots.append(slot)
            if slot.lastUpdateTime > freshestTime {
                freshestTime = slot.lastUpdateTime
            }
            if slot.normalizedUnits > maxUnits {
                maxUnits = slot.normalizedUnits
            }
            if slot.weightedConfidence != nil {
                anyHasAcousticConfidence = true
            }
        }
        guard !nonEmptySlots.isEmpty else { return nil }

        // 跨辨識器文字系統先驗（Script Prior）：
        // 若日／韓辨識器也輸出純拉丁字母，代表音訊高度可能是英文；
        // 若日文出現假名、韓文出現韓文字母，對應語言獲得明確腳本先驗支持。
        let nonEnglishLatinEvidenceCount = nonEmptySlots.filter { slot in
            slot.languageCode != "en"
                && slot.scriptProfile.latinCount >= 3
                && slot.scriptProfile.latinRatio >= 0.72
                && slot.scriptProfile.kanaCount == 0
                && slot.scriptProfile.hangulCount == 0
        }.count
        let enSlot = nonEmptySlots.first { $0.languageCode == "en" }
        let enWeakOrEmpty = (enSlot == nil)
            || ((enSlot?.normalizedUnits ?? 0) < 5.0 && (enSlot?.nlMatch ?? 0) < 0.55)

        // 統一計分尺度：避免無 acoustic confidence 的 slot 因改用較高基準公式而反超有真實信心的辨識器。
        let neutralAcousticPrior: Double = anyHasAcousticConfidence ? 0.54 : 0.65

        var scored: [CandidateScore] = []
        scored.reserveCapacity(nonEmptySlots.count)

        for slot in nonEmptySlots {
            let units = slot.normalizedUnits
            let relativeRichness = min(1.0, units / maxUnits)
            let confidence = slot.weightedConfidence
            let effectiveAcoustic = confidence.map { Double($0) } ?? neutralAcousticPrior

            var crossSlotScriptBonus = 0.0
            switch slot.languageCode {
            case "en":
                if slot.scriptPrior >= 0.80 && nonEnglishLatinEvidenceCount > 0 {
                    crossSlotScriptBonus = min(0.14, 0.09 * Double(nonEnglishLatinEvidenceCount))
                }
            case "ja":
                if slot.scriptProfile.hiraganaCount > 0 && enWeakOrEmpty {
                    crossSlotScriptBonus = 0.05
                }
            case "ko":
                if slot.scriptProfile.hangulSyllableCount > 0 && enWeakOrEmpty {
                    crossSlotScriptBonus = 0.05
                }
            default:
                break
            }

            var score = 0.40 * effectiveAcoustic
                + 0.30 * slot.scriptPrior
                + 0.18 * slot.nlMatch
                + 0.12 * relativeRichness
                + crossSlotScriptBonus

            // 明顯與目標語種腳本衝突（例如日／韓辨識器輸出純拉丁，或英文辨識器夾雜假名／韓文）時強力扣分
            if slot.scriptPrior < 0.35 {
                score -= 0.20
            }

            // 若該辨識器已停滯超過 1.8 秒，而其他辨識器仍在持續輸出且字數明顯較長，給予停滯懲罰
            if freshestTime.timeIntervalSince(slot.lastUpdateTime) > 1.8 && relativeRichness < 0.65 {
                score -= 0.15
            }

            scored.append(CandidateScore(
                slot: slot,
                trimmedText: slot.trimmedText,
                acousticConfidence: confidence,
                nlMatch: slot.nlMatch,
                scriptPrior: slot.scriptPrior,
                normalizedUnits: units,
                totalScore: score
            ))
        }

        let sortedCandidates = scored.sorted { $0.totalScore > $1.totalScore }
        guard let bestOverall = sortedCandidates.first else { return nil }
        let runnerUp = sortedCandidates.count >= 2 ? sortedCandidates[1] : nil

        let now = Date()
        let utteranceAge = utteranceStartTime.map { now.timeIntervalSince($0) } ?? 0

        // 1. Per-sentence lock-in（單句鎖定）：本句一旦鎖定語言，句中不再來回跳動。
        if let lockedCode = lockedUtteranceLanguageCode,
           let lockedCandidate = scored.first(where: { $0.slot.languageCode == lockedCode }) {
            if !isFinal {
                return lockedCandidate
            }
            // 結算時僅在鎖定語言出現嚴重腳本矛盾且挑戰者以懸殊差距勝出時才解除鎖定。
            if lockedCandidate.scriptPrior < 0.25,
               bestOverall.slot.languageCode != lockedCode,
               bestOverall.scriptPrior >= 0.80,
               (bestOverall.totalScore - lockedCandidate.totalScore) >= 0.25 {
                lockedUtteranceLanguageCode = bestOverall.slot.languageCode
                activeLanguageCode = bestOverall.slot.languageCode
                return bestOverall
            }
            activeLanguageCode = lockedCode
            return lockedCandidate
        }

        // 2. Session 首句（尚未建立黏著語言）：正確性優先，短暫暖機待多路辨識器回應後再決定並鎖定。
        guard let incumbentCode = activeLanguageCode else {
            if !isFinal {
                let enoughConsensus = (nonEmptySlots.count >= 2 && utteranceAge >= 0.35)
                    || utteranceAge >= 0.65
                    || (bestOverall.normalizedUnits >= 14.0 && bestOverall.scriptPrior >= 0.85)
                guard enoughConsensus else { return nil }
            }

            let marginOverSecond = runnerUp.map { bestOverall.totalScore - $0.totalScore } ?? 1.0
            if isFinal {
                activeLanguageCode = bestOverall.slot.languageCode
                lockedUtteranceLanguageCode = bestOverall.slot.languageCode
            } else if bestOverall.normalizedUnits >= 11.0
                && bestOverall.scriptPrior >= 0.75
                && bestOverall.nlMatch >= 0.62
                && (marginOverSecond >= 0.08 || (nonEmptySlots.count == 1 && utteranceAge >= 0.75)) {
                activeLanguageCode = bestOverall.slot.languageCode
                lockedUtteranceLanguageCode = bestOverall.slot.languageCode
            }
            return bestOverall
        }

        let incumbent = scored.first { $0.slot.languageCode == incumbentCode }
        let bestChallenger = sortedCandidates.first { $0.slot.languageCode != incumbentCode }

        // 3. 現任黏著語言本句尚未產生文字：等待暖機與足夠證據，避免搶先閃現錯誤語種。
        guard let inc = incumbent else {
            guard let challenger = bestChallenger else { return nil }
            if isFinal {
                activeLanguageCode = challenger.slot.languageCode
                lockedUtteranceLanguageCode = challenger.slot.languageCode
                return challenger
            }
            let confOK = challenger.acousticConfidence.map { $0 >= 0.45 } ?? true
            if utteranceAge >= 0.65
                && challenger.normalizedUnits >= 9.0
                && challenger.scriptPrior >= 0.75
                && challenger.nlMatch >= 0.62
                && confOK {
                lockedUtteranceLanguageCode = challenger.slot.languageCode
                if challenger.normalizedUnits >= 12.0 {
                    activeLanguageCode = challenger.slot.languageCode
                }
                return challenger
            }
            return nil
        }

        guard let challenger = bestChallenger else {
            if isFinal || (inc.normalizedUnits >= 10.0 && inc.scriptPrior >= 0.70 && inc.nlMatch >= 0.55 && utteranceAge >= 0.50) {
                lockedUtteranceLanguageCode = inc.slot.languageCode
            }
            return inc
        }

        // 4. Sticky switching（黏著切換）：現任語言保留整句，除非挑戰者以明確差距勝出（正確性優先於切換速度）。
        let scoreMargin = isFinal ? 0.14 : 0.18
        let confidenceMargin: Float = isFinal ? 0.08 : 0.10
        let minChallengerNL = isFinal ? 0.55 : 0.62
        let minChallengerScript = isFinal ? 0.72 : 0.75
        let minChallengerUnits = isFinal ? 6.0 : 9.0
        let scoreDiff = challenger.totalScore - inc.totalScore

        var shouldSwitch = false
        if challenger.normalizedUnits >= minChallengerUnits
            && challenger.scriptPrior >= minChallengerScript
            && challenger.nlMatch >= minChallengerNL {
            if let challConf = challenger.acousticConfidence, let incConf = inc.acousticConfidence {
                // 雙方皆有真實聲學信心：信心差距與綜合分數須同時明確勝出
                if challConf >= 0.55
                    && (challConf - incConf) >= confidenceMargin
                    && scoreDiff >= scoreMargin {
                    shouldSwitch = true
                }
            } else if let challConf = challenger.acousticConfidence, inc.acousticConfidence == nil {
                // 僅挑戰者已有穩定高聲學信心且綜合分數大幅領先
                if challConf >= 0.75 && scoreDiff >= (scoreMargin + 0.04) {
                    shouldSwitch = true
                }
            } else if challenger.acousticConfidence == nil, let incConf = inc.acousticConfidence {
                // 僅現任有真實信心：除非現任信心極低或腳本矛盾，否則不於 partial 階段切換
                if isFinal {
                    if scoreDiff >= (scoreMargin + 0.06) && (incConf < 0.50 || inc.scriptPrior < 0.35) {
                        shouldSwitch = true
                    }
                } else if (incConf < 0.40 || inc.scriptPrior < 0.30)
                    && scoreDiff >= (scoreMargin + 0.08)
                    && challenger.scriptPrior >= 0.85 {
                    shouldSwitch = true
                }
            } else {
                // 兩邊皆尚無聲學信心：要求明確腳本／語種優勢與充足長度
                if isFinal {
                    if scoreDiff >= scoreMargin
                        && (inc.scriptPrior < 0.55
                            || inc.nlMatch < 0.55
                            || challenger.normalizedUnits >= max(8.0, inc.normalizedUnits * 1.35)) {
                        shouldSwitch = true
                    }
                } else if utteranceAge >= 0.65
                    && challenger.scriptPrior >= 0.82
                    && challenger.nlMatch >= 0.72
                    && challenger.normalizedUnits >= max(10.0, inc.normalizedUnits * 1.40)
                    && (inc.scriptPrior < 0.45 || inc.nlMatch < 0.45 || scoreDiff >= 0.24) {
                    shouldSwitch = true
                }
            }
        }

        if shouldSwitch {
            lockedUtteranceLanguageCode = challenger.slot.languageCode
            if isFinal || challenger.normalizedUnits >= 12.0 {
                activeLanguageCode = challenger.slot.languageCode
            }
            return challenger
        }

        // 現任守住本句：達到成熟門檻後即鎖定本句語言，防止句中雜訊干擾。
        if isFinal
            || (inc.normalizedUnits >= 10.0
                && inc.scriptPrior >= 0.70
                && inc.nlMatch >= 0.55
                && utteranceAge >= 0.50
                && scoreDiff <= 0.04) {
            lockedUtteranceLanguageCode = inc.slot.languageCode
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
            slot.scriptPrior = 1.0
            slot.scriptProfile = .empty
            slot.isTinyFragment = false
            slot.endsWithTerminalPunctuation = false
            return
        }

        let script = Self.analyzeScript(trimmed)
        slot.scriptProfile = script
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
        slot.normalizedUnits = cjk * 2.5 + hangul * 2.2 + latin + other

        if isAutoDetectMode {
            let validation = languageValidationScoreOnQueue(
                text: trimmed,
                script: script,
                expectedLanguage: slot.languageCode
            )
            slot.nlMatch = validation.nlMatch
            slot.scriptPrior = validation.scriptPrior
        } else {
            slot.nlMatch = 1.0
            slot.scriptPrior = 1.0
        }
    }

    private func languageValidationScoreOnQueue(
        text: String,
        script: ScriptProfile,
        expectedLanguage: String
    ) -> (nlMatch: Double, scriptPrior: Double) {
        // 先做無限制語種偵測（可有效識別英文辨識器對日／韓發音幻覺出的羅馬拼音／偽英文），再做英日韓三語限制偵測。
        nlRecognizer.reset()
        nlRecognizer.languageConstraints = []
        nlRecognizer.processString(text)
        let unconstrained = nlRecognizer.languageHypotheses(withMaximum: 5)

        nlRecognizer.reset()
        nlRecognizer.languageConstraints = Self.autoLanguageConstraints
        nlRecognizer.processString(text)
        let constrained = nlRecognizer.languageHypotheses(withMaximum: 3)

        let unEn = unconstrained[.english] ?? 0
        let unJa = unconstrained[.japanese] ?? 0
        let unKo = unconstrained[.korean] ?? 0
        let cEn = constrained[.english] ?? 0
        let cJa = constrained[.japanese] ?? 0
        let cKo = constrained[.korean] ?? 0

        switch expectedLanguage {
        case "ja":
            let scriptPrior: Double
            if script.hangulCount > 0 {
                scriptPrior = 0.05
            } else if script.hiraganaCount > 0 {
                let jpRatio = Double(script.kanaCount + script.hanCount) / Double(max(1, script.totalLetters))
                scriptPrior = min(1.0, 0.88 + 0.12 * jpRatio)
            } else if script.katakanaCount > 0 {
                if script.hanCount > 0 {
                    scriptPrior = 0.86
                } else if script.latinCount == 0 {
                    scriptPrior = 0.78
                } else {
                    scriptPrior = 0.62
                }
            } else if script.hanCount > 0 && script.latinCount == 0 {
                scriptPrior = 0.62
            } else if script.latinCount > 0 && script.kanaCount == 0 && script.hanCount == 0 {
                scriptPrior = 0.06
            } else {
                scriptPrior = 0.30
            }

            let blendedJa = 0.60 * unJa + 0.40 * cJa
            let nlMatch: Double
            if script.hangulCount > 0 || (script.latinCount > 0 && script.kanaCount == 0 && script.hanCount == 0) {
                nlMatch = min(blendedJa, 0.12)
            } else if script.hiraganaCount > 0 {
                nlMatch = max(blendedJa, 0.78)
            } else if script.katakanaCount > 0 && script.latinCount == 0 {
                nlMatch = max(blendedJa, 0.68)
            } else if script.hanCount >= 2 && script.latinCount == 0 {
                nlMatch = max(blendedJa, 0.62)
            } else {
                nlMatch = blendedJa
            }
            return (nlMatch, scriptPrior)

        case "ko":
            let scriptPrior: Double
            if script.kanaCount > 0 {
                scriptPrior = 0.05
            } else if script.hangulSyllableCount > 0 {
                if script.hangulSyllableCount >= 2 {
                    scriptPrior = min(1.0, 0.86 + 0.14 * script.hangulRatio)
                } else {
                    scriptPrior = min(0.88, 0.74 + 0.14 * script.hangulRatio)
                }
            } else if script.hangulJamoCount > 0 {
                scriptPrior = 0.38
            } else if script.latinCount > 0 && script.hangulCount == 0 {
                scriptPrior = 0.06
            } else if script.hanCount > 0 && script.hangulCount == 0 {
                scriptPrior = 0.15
            } else {
                scriptPrior = 0.30
            }

            let blendedKo = 0.60 * unKo + 0.40 * cKo
            let nlMatch: Double
            if script.kanaCount > 0 || (script.latinCount > 0 && script.hangulCount == 0) {
                nlMatch = min(blendedKo, 0.12)
            } else if script.hangulSyllableCount > 0 {
                nlMatch = max(blendedKo, 0.78)
            } else {
                nlMatch = blendedKo
            }
            return (nlMatch, scriptPrior)

        case "en":
            let scriptPrior: Double
            if script.kanaCount > 0 || script.hanCount > 0 || script.hangulCount > 0 {
                scriptPrior = max(0.06, script.latinRatio * 0.35)
            } else if script.latinCount > 0 {
                scriptPrior = (script.latinCount >= 4 && script.wordCount >= 2) ? 0.95 : 0.90
            } else {
                scriptPrior = 0.30
            }

            let blendedEn = script.latinCount >= 6
                ? (0.70 * unEn + 0.30 * cEn)
                : (0.50 * unEn + 0.50 * cEn)
            let nlMatch: Double
            if script.kanaCount > 0 || script.hangulCount > 0 || script.hanCount > 0 {
                nlMatch = min(blendedEn, 0.25)
            } else if script.latinCount >= 3 && unEn >= 0.45 {
                nlMatch = max(blendedEn, 0.62)
            } else {
                nlMatch = blendedEn
            }
            return (nlMatch, scriptPrior)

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
        var hiragana = 0
        var katakana = 0
        var hangulSyllable = 0
        var hangulJamo = 0
        var latin = 0
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0x3040...0x309F).contains(v) {
                hiragana += 1
            } else if (0x30A0...0x30FF).contains(v) || (0xFF66...0xFF9F).contains(v) {
                katakana += 1
            } else if (0xAC00...0xD7AF).contains(v) {
                hangulSyllable += 1
            } else if (0x1100...0x11FF).contains(v)
                || (0x3130...0x318F).contains(v)
                || (0xA960...0xA97F).contains(v)
                || (0xD7B0...0xD7FF).contains(v) {
                hangulJamo += 1
            } else if (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) || (0xF900...0xFAFF).contains(v) {
                han += 1
            } else if (0x0041...0x005A).contains(v) || (0x0061...0x007A).contains(v) {
                latin += 1
            }
        }
        var compact = 0
        var inWord = false
        var words = 0
        for ch in text {
            if ch.isWhitespace || ch.isPunctuation {
                inWord = false
            } else {
                compact += 1
                if !inWord {
                    inWord = true
                    words += 1
                }
            }
        }
        return ScriptProfile(
            hanCount: han,
            hiraganaCount: hiragana,
            katakanaCount: katakana,
            hangulSyllableCount: hangulSyllable,
            hangulJamoCount: hangulJamo,
            latinCount: latin,
            wordCount: words,
            totalLetters: han + hiragana + katakana + hangulSyllable + hangulJamo + latin,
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
