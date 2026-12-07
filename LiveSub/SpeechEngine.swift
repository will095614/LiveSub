import Accelerate
import AVFoundation
import Foundation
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

/// 串流語音辨識：支援單一語言模式與「自動（英日韓）」三狀態自適應仲裁模式（undecided / steady / probing）。
/// 所有內部狀態皆在專屬序列 queue 上存取，避免主執行緒、網路執行緒與辨識回呼之間的資料競爭。
final class SpeechEngine: NSObject, SFSpeechRecognizerDelegate {
    private enum AutoArbitrationState: Equatable {
        /// 尚未建立穩定語言：並行（或依並發上限順序探測）三路辨識，待達建立門檻才進入 steady。
        case undecided
        /// 穩態單路：僅執行現任語言 1 路任務（大幅降 CPU／電量），同步錄製帶時間戳與 RMS 的環形緩衝區並監控健康度。
        case steady(incumbent: String)
        /// 離線切片探測中：從環形緩衝區切出本句音訊送挑戰者並立刻 `endAudio()` 取得真實 `isFinal` 信心。
        case probing(incumbent: String?, probeID: UInt64)

        var logLabel: String {
            switch self {
            case .undecided:
                return "undecided"
            case .steady(let inc):
                return "steady(\(inc))"
            case .probing(let inc, let id):
                return "probing(\(inc ?? "none")#\(id))"
            }
        }
    }

    private struct PCMChunk {
        let data: Data
        let timestamp: CFAbsoluteTime
        let duration: TimeInterval
        let rms: Float
    }

    private struct ConfidenceStats {
        let confidence: Float?
        let scoredRatio: Float
        let lowConfDurationRatio: Float
    }

    private final class RecognizerSlot {
        let languageCode: String
        let localeID: String
        let recognizer: SFSpeechRecognizer

        var request: SFSpeechAudioBufferRecognitionRequest?
        var task: SFSpeechRecognitionTask?
        var taskGeneration: UInt64 = 0
        var currentText = ""
        var metrics: LinguisticMetrics = .empty
        var weightedConfidence: Float?
        var scoredSegmentRatio: Float = 0
        var lowConfDurationRatio: Float = 0
        var stabilityTracker = PartialStabilityTracker()
        var isFinalizedForUtterance = false
        var isEndingAudio = false
        var isProbeTask = false
        var lastUpdateTime = Date.distantPast
        var lastUpdateMono: CFAbsoluteTime = 0
        var lastTextGrowthMono: CFAbsoluteTime = 0
        var lastGrowthCharCount = 0
        var utteranceStartTime: Date?
        var lowConfSinceMono: CFAbsoluteTime?
        var pureKatakanaSinceMono: CFAbsoluteTime?
        var consecutiveErrors = 0
        var isEnabledInStrategy = true
        var needsStartOnAudio = false
        var restartWorkItem: DispatchWorkItem?

        init(languageCode: String, localeID: String, recognizer: SFSpeechRecognizer) {
            self.languageCode = languageCode
            self.localeID = localeID
            self.recognizer = recognizer
        }

        var trimmedText: String { metrics.trimmedText }
        var normalizedUnits: Double { metrics.normalizedUnits }
        var scriptValidity: Double { metrics.scriptValidity }
        var scriptProfile: ScriptProfile { metrics.scriptProfile }
        var isTinyFragment: Bool { metrics.isTinyFragment }
        var endsWithTerminalPunctuation: Bool { metrics.endsWithTerminalPunctuation }
        var partialStability: Double { stabilityTracker.stability }
        var partialUpdateCount: Int { stabilityTracker.updateCount }

        var effectiveLinguisticQuality: Double {
            metrics.effectiveLinguisticQuality(
                languageCode: languageCode,
                acousticConf: weightedConfidence.map(Double.init)
            )
        }

        func clearUtteranceState() {
            currentText = ""
            metrics = .empty
            weightedConfidence = nil
            scoredSegmentRatio = 0
            lowConfDurationRatio = 0
            stabilityTracker.reset()
            isFinalizedForUtterance = false
            isEndingAudio = false
            lastUpdateTime = .distantPast
            lastUpdateMono = 0
            lastTextGrowthMono = 0
            lastGrowthCharCount = 0
            utteranceStartTime = nil
            lowConfSinceMono = nil
            pureKatakanaSinceMono = nil
        }

        func cancelTask() {
            taskGeneration &+= 1
            restartWorkItem?.cancel()
            restartWorkItem = nil
            needsStartOnAudio = false
            isEndingAudio = false
            isProbeTask = false
            request?.endAudio()
            request = nil
            task?.cancel()
            task = nil
        }

        func makeSnapshot(
            now: Date,
            overrideStability: Double? = nil,
            forceFinal: Bool? = nil
        ) -> CandidateSnapshot? {
            let trimmed = metrics.trimmedText
            guard !trimmed.isEmpty else { return nil }
            let updateAge: TimeInterval = (lastUpdateTime == .distantPast)
                ? 999.0
                : max(0.0, now.timeIntervalSince(lastUpdateTime))
            return CandidateSnapshot(
                languageCode: languageCode,
                localeID: localeID,
                text: trimmed,
                metrics: metrics,
                acousticConf: weightedConfidence.map(Double.init),
                scoredSegmentRatio: Double(scoredSegmentRatio),
                lowConfDurationRatio: Double(lowConfDurationRatio),
                partialStability: overrideStability ?? stabilityTracker.stability,
                lastUpdateAge: updateAge,
                isFinal: forceFinal ?? isFinalizedForUtterance,
                supportsOnDevice: recognizer.supportsOnDeviceRecognition
            )
        }
    }

    private final class ProbeSession {
        let id: UInt64
        let incumbentCode: String?
        let trigger: String
        let isPostUtterance: Bool
        let isUndecidedSequentialProbe: Bool
        let usesShadowProbeRateLimit: Bool
        let clipStart: CFAbsoluteTime
        let clipEnd: CFAbsoluteTime
        let utteranceSpeechDuration: TimeInterval
        let utteranceAge: TimeInterval
        let speechActiveInLast2s: TimeInterval
        let pausedLiveCode: String?
        var preservedSnapshots: [String: CandidateSnapshot]
        var liveFinalizedDuringProbe = false
        var liveFinalizedMono: CFAbsoluteTime = 0

        var pendingQueue: [String]
        var runningCodes: Set<String> = []
        var probeSnapshots: [String: CandidateSnapshot] = [:]
        var timeoutWorkItem: DispatchWorkItem?

        init(
            id: UInt64,
            incumbentCode: String?,
            trigger: String,
            isPostUtterance: Bool,
            isUndecidedSequentialProbe: Bool,
            usesShadowProbeRateLimit: Bool,
            clipStart: CFAbsoluteTime,
            clipEnd: CFAbsoluteTime,
            utteranceSpeechDuration: TimeInterval,
            utteranceAge: TimeInterval,
            speechActiveInLast2s: TimeInterval,
            pausedLiveCode: String?,
            preservedSnapshots: [String: CandidateSnapshot],
            pendingQueue: [String]
        ) {
            self.id = id
            self.incumbentCode = incumbentCode
            self.trigger = trigger
            self.isPostUtterance = isPostUtterance
            self.isUndecidedSequentialProbe = isUndecidedSequentialProbe
            self.usesShadowProbeRateLimit = usesShadowProbeRateLimit
            self.clipStart = clipStart
            self.clipEnd = clipEnd
            self.utteranceSpeechDuration = utteranceSpeechDuration
            self.utteranceAge = utteranceAge
            self.speechActiveInLast2s = speechActiveInLast2s
            self.pausedLiveCode = pausedLiveCode
            self.preservedSnapshots = preservedSnapshots
            self.pendingQueue = pendingQueue
        }
    }

    private static let sampleRate: Double = 16_000.0
    private static let maxRingBytes = 160_000 // ~5 秒 16kHz Int16 mono
    private static let recentAudioThreshold: TimeInterval = 3.0
    private static let heartbeatIntervalSeconds: CFAbsoluteTime = 10.0
    private static let pcmScaleFactor: Float = 1.0 / 32768.0
    private static let speechRMSThreshold: Float = 0.015

    // 生命週期與健康度閾值（對應設計文件 c.1 & c.3）
    private static let onDeviceFinalGraceSeconds: TimeInterval = 0.28
    private static let serverFinalGraceSeconds: TimeInterval = 0.85
    private static let onDeviceProbeTimeoutSeconds: TimeInterval = 0.70
    private static let serverProbeTimeoutSeconds: TimeInterval = 1.40
    private static let probeCooldownSeconds: CFAbsoluteTime = 3.0
    private static let shadowProbeIntervalSeconds: CFAbsoluteTime = 6.0
    private static let healthCheckThrottleSeconds: CFAbsoluteTime = 0.25
    private static let concurrentErrorStepDownThreshold = 3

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
    private let linguisticScorer = LinguisticScorer()
    private var running = false
    private var broadcastActive = false
    private var lastAudioReceivedTime = Date.distantPast
    private var utteranceStartTime: Date?
    private var utteranceAudioStartTime: CFAbsoluteTime?
    private var utteranceSpeechDuration: TimeInterval = 0
    private var lastSpeechActiveMono: CFAbsoluteTime = 0
    private var lastPublishedPartial: SpeechTranscript?
    private var activeLanguageCode: String?
    private var lockedUtteranceLanguageCode: String?
    private var stoppedLosingSlotsEarly = false

    // 三狀態自適應仲裁與動態並發上限
    private var arbState: AutoArbitrationState = .undecided
    private var maxConcurrentTasks = 3
    private var concurrentErrorStreak = 0
    private var lastProbeFinishedMono: CFAbsoluteTime = 0
    private var lastShadowProbeMono: CFAbsoluteTime = 0
    private var lastHealthCheckMono: CFAbsoluteTime = 0
    private var needsPostSwitchConfirmation = false
    private var undecidedProbeLaunchedForUtterance = false
    private var nextProbeID: UInt64 = 1
    private var activeProbe: ProbeSession?

    // endAudio() 結算狀態
    private var isFinalizingUtterance = false
    private var finalizationStartMono: CFAbsoluteTime = 0
    private var finalizationReason = ""
    private var isContinuousFlushFinalization = false

    // 管線診斷計數器（僅於 queue 上存取，節流輸出至 AppLog.speech）
    private var pcmBuffersAppended: UInt64 = 0
    private var partialsEmitted: UInt64 = 0
    private var sentencesEmitted: UInt64 = 0
    private var lastPipelineHeartbeat: CFAbsoluteTime = 0

    // O(1) 均攤帶時間戳與 RMS 的環形緩衝區（供切片重放探測與連續分段零遺漏補送）
    private var pcmRingChunks: [PCMChunk] = []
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
        activeProbe?.timeoutWorkItem?.cancel()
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
            self.utteranceAudioStartTime = nil
            self.utteranceSpeechDuration = 0
            self.lastSpeechActiveMono = 0
            self.lastPublishedPartial = nil
            self.lockedUtteranceLanguageCode = nil
            self.stoppedLosingSlotsEarly = false
            self.arbState = .undecided
            self.maxConcurrentTasks = min(3, max(1, self.slots.count))
            self.concurrentErrorStreak = 0
            self.lastProbeFinishedMono = 0
            self.lastShadowProbeMono = 0
            self.lastHealthCheckMono = 0
            self.needsPostSwitchConfirmation = false
            self.undecidedProbeLaunchedForUtterance = false
            self.cancelActiveProbeOnQueue()
            self.isFinalizingUtterance = false
            self.finalizationStartMono = 0
            self.finalizationReason = ""
            self.isContinuousFlushFinalization = false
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
                self.arbState = .steady(incumbent: code)
            } else {
                self.activeLanguageCode = nil
                self.arbState = .undecided
            }

            for slot in self.slots {
                slot.consecutiveErrors = 0
                slot.isEnabledInStrategy = true
                slot.clearUtteranceState()
            }

            let slotSummary = self.slots
                .map { "\($0.localeID)(onDevice=\($0.recognizer.supportsOnDeviceRecognition),avail=\($0.recognizer.isAvailable))" }
                .joined(separator: ",")
            AppLog.speech.info("Pipeline[speech]: started (auto=\(self.isAutoDetectMode), maxConc=\(self.maxConcurrentTasks), slots=[\(slotSummary, privacy: .public)])")
            self.startSlotsForCurrentStateOnQueue(replaySince: nil)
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
            cancelActiveProbeOnQueue()
            isFinalizingUtterance = false

            let remaining = selectFinalTranscriptForStopOnQueue()

            utteranceStartTime = nil
            utteranceAudioStartTime = nil
            utteranceSpeechDuration = 0
            lastSpeechActiveMono = 0
            lastPublishedPartial = nil
            lockedUtteranceLanguageCode = nil
            stoppedLosingSlotsEarly = false
            clearRingBufferOnQueue()

            for slot in slots {
                slot.cancelTask()
                slot.clearUtteranceState()
            }

            onPartial = nil
            onSentence = nil
            onError = nil

            AppLog.speech.info("Pipeline[speech]: stopped (pcmBuffers=\(self.pcmBuffersAppended), partials=\(self.partialsEmitted), sentences=\(self.sentencesEmitted), state=\(self.arbState.logLabel, privacy: .public), maxConc=\(self.maxConcurrentTasks))")
            return remaining
        }
    }

    /// 廣播 socket 連線建立或斷線時通知：連線時預熱待機中的辨識任務以縮短首句延遲。
    func setBroadcastConnected(_ connected: Bool) {
        queue.async { [weak self] in
            guard let self, self.running else { return }
            self.broadcastActive = connected
            AppLog.speech.info("Pipeline[speech]: broadcastConnected=\(connected)")
            if connected && !self.isFinalizingUtterance && self.activeProbe == nil {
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

    /// 系統 Media Services 重設時呼叫：立刻結算現有字幕並重建辨識任務。
    func resetAfterMediaServicesReset() {
        queue.async { [weak self] in
            guard let self, self.running else { return }
            AppLog.speech.notice("Pipeline[speech]: rebuilding speech tasks after media services reset")
            self.cancelActiveProbeOnQueue()
            self.commitFinalizedUtteranceOnQueue(reason: "media_reset", allowPostProbe: false)
        }
    }

    func appendPCM16(_ data: Data) {
        let frameCount = data.count / 2
        guard frameCount > 0 else { return }

        queue.async { [weak self] in
            guard let self, self.running else { return }
            let nowDate = Date()
            let nowMono = CFAbsoluteTimeGetCurrent()
            let duration = Double(frameCount) / Self.sampleRate
            self.lastAudioReceivedTime = nowDate

            var firstBuffer: AVAudioPCMBuffer?
            var firstFloatPtr: UnsafeMutablePointer<Float>?
            var rms: Float = 0

            if self.isAutoDetectMode {
                if let buffer = self.makePCMBuffer(from: data, frameCount: frameCount),
                   let dst = buffer.floatChannelData?[0] {
                    firstBuffer = buffer
                    firstFloatPtr = dst
                    withExtendedLifetime(buffer) {
                        vDSP_rmsqv(dst, 1, &rms, vDSP_Length(frameCount))
                    }
                }
                self.appendToRingBufferOnQueue(PCMChunk(
                    data: data,
                    timestamp: nowMono,
                    duration: duration,
                    rms: rms
                ))
                self.updateSpeechActivityOnQueue(nowMono: nowMono, duration: duration, rms: rms)
            } else if self.isFinalizingUtterance {
                // 單語模式僅於 endAudio() 結算視窗內暫存音訊，供連續講話切句後零遺漏補送
                self.appendToRingBufferOnQueue(PCMChunk(
                    data: data,
                    timestamp: nowMono,
                    duration: duration,
                    rms: 0
                ))
            }

            // 結算中或離線探測期間不喚醒新 live 任務；平時若有啟用中的 slot 待命則立刻喚醒
            if !self.isFinalizingUtterance && self.activeProbe == nil {
                self.wakeIdleSlotsOnQueue()
            }

            var fedSlots = 0
            if !self.isFinalizingUtterance {
                for slot in self.slots where slot.isEnabledInStrategy && !slot.isProbeTask && !slot.isEndingAudio {
                    guard let request = slot.request else { continue }

                    if let baseBuffer = firstBuffer, let srcFloatPtr = firstFloatPtr {
                        if fedSlots == 0 {
                            request.append(baseBuffer)
                            fedSlots += 1
                        } else {
                            // 第二、三個並行 slot：從已轉換的 Float32 緩衝區直接 memcpy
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
                        }
                    } else {
                        guard let buffer = self.makePCMBuffer(from: data, frameCount: frameCount),
                              let dst = buffer.floatChannelData?[0] else { return }
                        firstBuffer = buffer
                        firstFloatPtr = dst
                        request.append(buffer)
                        fedSlots += 1
                    }
                }
            }

            self.pcmBuffersAppended &+= 1
            if self.pcmBuffersAppended == 1 {
                self.lastPipelineHeartbeat = nowMono
                AppLog.speech.info("Pipeline[speech]: first PCM buffer appended (frames=\(frameCount), fedSlots=\(fedSlots), state=\(self.arbState.logLabel, privacy: .public))")
            } else if nowMono - self.lastPipelineHeartbeat >= Self.heartbeatIntervalSeconds {
                self.lastPipelineHeartbeat = nowMono
                let activeLang = self.activeLanguageCode ?? "none"
                AppLog.speech.info("Pipeline[speech]: flowing (pcmBuffers=\(self.pcmBuffersAppended), fedSlots=\(fedSlots), partials=\(self.partialsEmitted), sentences=\(self.sentencesEmitted), lang=\(activeLang, privacy: .public), state=\(self.arbState.logLabel, privacy: .public), maxConc=\(self.maxConcurrentTasks))")
            }

            // 節流觸發句中健康度檢查（穩態）或並發降載後的未定狀態離線探測
            if self.isAutoDetectMode && !self.isFinalizingUtterance && self.activeProbe == nil {
                if nowMono - self.lastHealthCheckMono >= Self.healthCheckThrottleSeconds {
                    self.lastHealthCheckMono = nowMono
                    self.evaluateMidSentenceTriggersOnQueue(nowMono: nowMono)
                }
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
                if slot.isEnabledInStrategy && !slot.isProbeTask && slot.task == nil && !self.isFinalizingUtterance && self.activeProbe == nil {
                    if self.broadcastActive || self.hasRecentAudioOnQueue() {
                        self.startLiveTaskOnQueue(for: slot)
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

    // MARK: - SIMD Audio Conversion, Ring Buffer & Speech Energy (queue)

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

    private func appendToRingBufferOnQueue(_ chunk: PCMChunk) {
        pcmRingChunks.append(chunk)
        pcmRingBytes += chunk.data.count
        while pcmRingBytes > Self.maxRingBytes, pcmRingHead < pcmRingChunks.count {
            pcmRingBytes -= pcmRingChunks[pcmRingHead].data.count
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

    private func updateSpeechActivityOnQueue(nowMono: CFAbsoluteTime, duration: TimeInterval, rms: Float) {
        guard !isFinalizingUtterance else { return }
        if rms >= Self.speechRMSThreshold {
            lastSpeechActiveMono = nowMono
            if utteranceAudioStartTime == nil {
                // 保留 150ms 前置起音，避免重放切片切掉句首子音
                utteranceAudioStartTime = max(0, nowMono - duration - 0.15)
            }
            utteranceSpeechDuration += duration
        } else if !hasAnyLiveSlotTextOnQueue()
            && activeProbe == nil
            && utteranceAudioStartTime != nil
            && (nowMono - lastSpeechActiveMono) >= 1.5 {
            // 無文字輸出且安靜超過 1.5s：清除純 BGM 雜訊累積的語音時長
            utteranceAudioStartTime = nil
            utteranceSpeechDuration = 0
        }
    }

    private func speechActiveInLast2sOnQueue(nowMono: CFAbsoluteTime) -> TimeInterval {
        guard pcmRingHead < pcmRingChunks.count else { return 0 }
        let cutoff = nowMono - 2.0
        var active: TimeInterval = 0
        var i = pcmRingChunks.count - 1
        while i >= pcmRingHead {
            let chunk = pcmRingChunks[i]
            if chunk.timestamp < cutoff { break }
            if chunk.rms >= Self.speechRMSThreshold {
                active += chunk.duration
            }
            i -= 1
        }
        return active
    }

    private func speechStatsSinceOnQueue(_ since: CFAbsoluteTime) -> (firstSpeechStart: CFAbsoluteTime?, speechDuration: TimeInterval, hasAnyChunk: Bool) {
        guard pcmRingHead < pcmRingChunks.count else { return (nil, 0, false) }
        var firstStart: CFAbsoluteTime?
        var speechDur: TimeInterval = 0
        var anyChunk = false
        for idx in pcmRingHead..<pcmRingChunks.count {
            let chunk = pcmRingChunks[idx]
            guard chunk.timestamp > since else { continue }
            anyChunk = true
            if chunk.rms >= Self.speechRMSThreshold {
                if firstStart == nil {
                    firstStart = max(since, chunk.timestamp - chunk.duration - 0.10)
                }
                speechDur += chunk.duration
            }
        }
        return (firstStart, speechDur, anyChunk)
    }

    /// 精準切片重放本句環形緩衝區音訊（修正舊版盲目重放 2.5s 夾帶上一句之問題）。
    /// - Returns: 實際送出的區塊數。
    @discardableResult
    private func replayRingBufferOnQueue(
        to slot: RecognizerSlot,
        since startTime: CFAbsoluteTime,
        until endTime: CFAbsoluteTime? = nil,
        maxSeconds: Double = 3.0,
        endAudioAfterReplay: Bool = false
    ) -> Int {
        guard let request = slot.request else { return 0 }
        let upperBound = endTime ?? CFAbsoluteTimeGetCurrent()
        let lowerBound = max(startTime, upperBound - maxSeconds)
        var appended = 0

        if pcmRingHead < pcmRingChunks.count {
            for idx in pcmRingHead..<pcmRingChunks.count {
                let chunk = pcmRingChunks[idx]
                if chunk.timestamp < lowerBound { continue }
                if chunk.timestamp > upperBound { break }
                let frameCount = chunk.data.count / 2
                if let buffer = makePCMBuffer(from: chunk.data, frameCount: frameCount) {
                    request.append(buffer)
                    appended += 1
                }
            }
        }

        if endAudioAfterReplay {
            slot.isEndingAudio = true
            request.endAudio()
        }
        return appended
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
        guard !isFinalizingUtterance else { return }
        if activeProbe != nil {
            // 離線探測進行中，等待探測完成後再判斷靜音分段
            return
        }

        var mostRecentUpdate = Date.distantPast
        var hasAnyText = false
        for slot in slots where !slot.isProbeTask && !slot.trimmedText.isEmpty {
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

        let leadingSlot: RecognizerSlot?
        let leadingText: String
        if !isAutoDetectMode {
            leadingSlot = slots.first
            leadingText = leadingSlot?.trimmedText ?? ""
        } else {
            let decision = evaluateLiveDecisionOnQueue(isFinal: false, now: now)
            if let winner = decision.winner,
               let matchedSlot = slots.first(where: { $0.languageCode == winner.languageCode }) {
                leadingSlot = matchedSlot
                leadingText = winner.text
            } else {
                // 未定暖機保留視窗（undecided_hold）期間若靜音已達門檻，仍正常進入結算避免短句殘留
                if silence >= 1.50 {
                    beginFinalizeUtteranceOnQueue(reason: "hold_silence", isContinuousFlush: false)
                }
                return
            }
        }

        guard let slot = leadingSlot, !leadingText.isEmpty else { return }

        let startRef = utteranceStartTime ?? slot.utteranceStartTime ?? now
        let duration = now.timeIntervalSince(startRef)
        let tinyFragment = slot.isTinyFragment
        let charCount = leadingText.count

        let normalPause = tinyFragment ? (silence >= 2.0) : (silence >= 1.35)
        let sentenceEndPause = charCount >= 12
            && slot.endsWithTerminalPunctuation
            && silence >= 0.75

        let softContinuousFlush = (duration >= 6.0 || charCount >= 40)
            && charCount >= 6
            && silence >= 0.25
        let hardContinuousFlush = (duration >= 7.5 && charCount >= 6)
            || charCount >= 52

        if normalPause || sentenceEndPause || softContinuousFlush || hardContinuousFlush {
            let isContinuous = (softContinuousFlush || hardContinuousFlush) && !normalPause && !sentenceEndPause
            let reason = normalPause ? "silence"
                : (sentenceEndPause ? "punct_pause"
                    : (softContinuousFlush ? "soft_flush" : "hard_flush"))
            beginFinalizeUtteranceOnQueue(reason: reason, isContinuousFlush: isContinuous)
        }
    }

    // MARK: - Task Lifecycle & Concurrency Cap (queue)

    private func hasRecentAudioOnQueue() -> Bool {
        Date().timeIntervalSince(lastAudioReceivedTime) < Self.recentAudioThreshold
    }

    private func hasAnyLiveSlotTextOnQueue() -> Bool {
        slots.contains { !$0.isProbeTask && !$0.trimmedText.isEmpty }
    }

    private func activeTaskCountOnQueue() -> Int {
        slots.reduce(0) { $0 + ($1.task != nil ? 1 : 0) }
    }

    private func wakeIdleSlotsOnQueue() {
        guard !isFinalizingUtterance, activeProbe == nil else { return }
        for slot in slots where slot.isEnabledInStrategy && !slot.isProbeTask && slot.task == nil && (slot.needsStartOnAudio || slot.restartWorkItem == nil) {
            if isAutoDetectMode && activeTaskCountOnQueue() >= maxConcurrentTasks {
                break
            }
            slot.needsStartOnAudio = false
            startLiveTaskOnQueue(for: slot)
        }
    }

    private func ensureHealthyAfterRouteChangeOnQueue() {
        guard !isFinalizingUtterance, activeProbe == nil else { return }
        for slot in slots where slot.isEnabledInStrategy && !slot.isProbeTask && slot.task == nil && slot.restartWorkItem == nil {
            if isAutoDetectMode && activeTaskCountOnQueue() >= maxConcurrentTasks {
                break
            }
            if broadcastActive || hasRecentAudioOnQueue() {
                slot.needsStartOnAudio = false
                startLiveTaskOnQueue(for: slot)
            } else {
                slot.needsStartOnAudio = true
            }
        }
    }

    /// 依當前 `arbState` 與 `maxConcurrentTasks` 啟用對應的 live slot，並視需要補送結算視窗內的新音訊。
    private func startSlotsForCurrentStateOnQueue(replaySince: CFAbsoluteTime?, forceReplay: Bool = false) {
        guard running else { return }
        stopSilenceTimerOnQueue()
        finalGraceWorkItem?.cancel()
        finalGraceWorkItem = nil
        isFinalizingUtterance = false
        isContinuousFlushFinalization = false
        finalizationReason = ""
        utteranceStartTime = nil
        lastPublishedPartial = nil
        lockedUtteranceLanguageCode = nil
        stoppedLosingSlotsEarly = false
        undecidedProbeLaunchedForUtterance = false

        let buffered: (firstSpeechStart: CFAbsoluteTime?, speechDuration: TimeInterval, hasAnyChunk: Bool)
        if let since = replaySince {
            buffered = speechStatsSinceOnQueue(since)
            utteranceAudioStartTime = buffered.firstSpeechStart
            utteranceSpeechDuration = buffered.speechDuration
        } else {
            buffered = (nil, 0, false)
            utteranceAudioStartTime = nil
            utteranceSpeechDuration = 0
        }
        let shouldReplayBuffered = buffered.hasAnyChunk && (forceReplay || buffered.speechDuration > 0)

        let enabledCodes: Set<String>
        if !isAutoDetectMode {
            enabledCodes = Set(slots.map(\.languageCode))
        } else {
            switch arbState {
            case .steady(let incumbent):
                enabledCodes = [incumbent]
            case .undecided:
                if maxConcurrentTasks >= slots.count {
                    enabledCodes = Set(slots.map(\.languageCode))
                } else {
                    // 並發上限 < 3：僅執行 1 路健康 live slot 並依賴順序離線切片探測，不偏袒英文
                    let chosen = selectSingleUndecidedLiveSlotOnQueue()
                    enabledCodes = chosen.map { [$0.languageCode] } ?? []
                }
            case .probing(let incumbent, _):
                if let incumbent {
                    enabledCodes = [incumbent]
                } else {
                    let chosen = selectSingleUndecidedLiveSlotOnQueue()
                    enabledCodes = chosen.map { [$0.languageCode] } ?? []
                }
            }
        }

        for slot in slots {
            slot.cancelTask()
            slot.clearUtteranceState()
            let enable = enabledCodes.contains(slot.languageCode)
            slot.isEnabledInStrategy = enable
            if enable {
                startLiveTaskOnQueue(for: slot)
                if let since = replaySince, shouldReplayBuffered {
                    replayRingBufferOnQueue(
                        to: slot,
                        since: since,
                        until: nil,
                        maxSeconds: 2.0,
                        endAudioAfterReplay: false
                    )
                }
            }
        }
    }

    private func selectSingleUndecidedLiveSlotOnQueue() -> RecognizerSlot? {
        // 優先選擇健康且支援裝置端的最後一個候選（避免預設偏袒首槽 en）
        if let preferred = slots.reversed().first(where: { $0.consecutiveErrors == 0 && $0.recognizer.isAvailable && $0.recognizer.supportsOnDeviceRecognition }) {
            return preferred
        }
        if let healthy = slots.reversed().first(where: { $0.consecutiveErrors == 0 && $0.recognizer.isAvailable }) {
            return healthy
        }
        return slots.last ?? slots.first
    }

    private func startLiveTaskOnQueue(for slot: RecognizerSlot) {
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
        slot.isProbeTask = false
        slot.isEndingAudio = false

        slot.task = slot.recognizer.recognitionTask(with: req) { [weak self, weak slot] result, error in
            self?.queue.async { [weak self, weak slot] in
                guard let self, let slot, self.running, slot.taskGeneration == generation else { return }

                if let result {
                    self.handleLiveRecognitionResultOnQueue(result, for: slot)
                }
                if let error {
                    guard self.running, slot.taskGeneration == generation else { return }
                    self.handleLiveRecognitionErrorOnQueue(error, for: slot)
                }
            }
        }
    }

    // MARK: - Live Recognition Callbacks (queue)

    private func handleLiveRecognitionResultOnQueue(_ result: SFSpeechRecognitionResult, for slot: RecognizerSlot) {
        let transcription = result.bestTranscription
        let text = transcription.formattedString
        let now = Date()
        let nowMono = CFAbsoluteTimeGetCurrent()

        // iOS 17/18 在 isFinal 時偶爾回傳空字串，保留上一筆非空 partial 避免漏句。
        if !text.isEmpty {
            if slot.consecutiveErrors > 0 {
                slot.consecutiveErrors = 0
                if slots.allSatisfy({ $0.consecutiveErrors == 0 }) {
                    onError?(nil)
                }
            }
            if isAutoDetectMode && activeTaskCountOnQueue() >= maxConcurrentTasks {
                concurrentErrorStreak = 0
            }

            if utteranceStartTime == nil {
                utteranceStartTime = now
            }
            if utteranceAudioStartTime == nil {
                utteranceAudioStartTime = max(0, nowMono - 0.50)
            }
            if slot.utteranceStartTime == nil {
                slot.utteranceStartTime = now
            }

            let confStats = Self.extractConfidenceStats(from: transcription, isFinal: result.isFinal)
            let textChanged = (text != slot.currentText)
            let confChanged = (confStats.confidence != slot.weightedConfidence)

            if textChanged {
                let prevCompact = slot.metrics.scriptProfile.compactCharCount
                slot.currentText = text
                if isAutoDetectMode {
                    slot.metrics = linguisticScorer.analyze(text: text, expectedLanguage: slot.languageCode)
                    slot.stabilityTracker.recordPartial(text, languageCode: slot.languageCode)
                } else {
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    let script = ScriptProfile.analyze(trimmed)
                    let endsTerm = LinguisticScorer.endsWithTerminalPunctuation(trimmed)
                    let tiny = LinguisticScorer.isTinyFragment(
                        compactCount: script.compactCharCount,
                        endsWithTerminal: endsTerm,
                        languageCode: slot.languageCode
                    )
                    slot.metrics = LinguisticMetrics(
                        trimmedText: trimmed,
                        scriptProfile: script,
                        scriptValidity: 1.0,
                        linguisticQuality: 1.0,
                        normalizedUnits: Double(script.compactCharCount),
                        isTinyFragment: tiny,
                        endsWithTerminalPunctuation: endsTerm,
                        isPureFiller: false
                    )
                }

                let newCompact = slot.metrics.scriptProfile.compactCharCount
                if newCompact > slot.lastGrowthCharCount || (newCompact > prevCompact) {
                    slot.lastGrowthCharCount = max(slot.lastGrowthCharCount, newCompact)
                    slot.lastTextGrowthMono = nowMono
                } else if slot.lastTextGrowthMono == 0 {
                    slot.lastTextGrowthMono = nowMono
                }

                // 追蹤日文純片假名持續時長（句中健康度觸發條件）
                if slot.languageCode == "ja" && slot.scriptProfile.isPureKatakana {
                    if slot.pureKatakanaSinceMono == nil {
                        slot.pureKatakanaSinceMono = nowMono
                    }
                } else {
                    slot.pureKatakanaSinceMono = nil
                }
            }

            slot.weightedConfidence = confStats.confidence
            slot.scoredSegmentRatio = confStats.scoredRatio
            slot.lowConfDurationRatio = confStats.lowConfDurationRatio

            if let conf = confStats.confidence, conf < 0.48 {
                if slot.lowConfSinceMono == nil {
                    slot.lowConfSinceMono = nowMono
                }
            } else {
                slot.lowConfSinceMono = nil
            }

            if textChanged || confChanged {
                slot.lastUpdateTime = now
                slot.lastUpdateMono = nowMono
            }
            if !slot.trimmedText.isEmpty && !isFinalizingUtterance {
                ensureSilenceTimerRunningOnQueue()
            }
        }

        if result.isFinal {
            slot.isFinalizedForUtterance = true
            if !isAutoDetectMode {
                commitFinalizedUtteranceOnQueue(reason: "single_final", allowPostProbe: false)
                return
            }

            // 若句中離線探測正進行中，保留此 live 槽位的 isFinal 快照並交由 finishProbeOnQueue 統一收尾，避免競態打斷探測
            if let probe = activeProbe {
                if let snap = slot.makeSnapshot(now: now, forceFinal: true) {
                    probe.preservedSnapshots[slot.languageCode] = snap
                }
                probe.liveFinalizedDuringProbe = true
                probe.liveFinalizedMono = nowMono
                return
            }

            let liveSlots = slots.filter { $0.isEnabledInStrategy && !$0.isProbeTask && $0.task != nil }
            let allFinalized = !liveSlots.isEmpty && liveSlots.allSatisfy(\.isFinalizedForUtterance)

            if allFinalized {
                commitFinalizedUtteranceOnQueue(
                    reason: isFinalizingUtterance ? finalizationReason : "all_final",
                    allowPostProbe: true
                )
            } else if !isFinalizingUtterance {
                // 某一路已自然回報 isFinal：立刻對其餘作用中 live 槽位送出 endAudio() 並等待 280ms/850ms 收斂
                beginFinalizeUtteranceOnQueue(reason: "slot_final", isContinuousFlush: false)
            }
            return
        }

        // 若正在 endAudio() 結算中，不再發佈新 partial
        guard !isFinalizingUtterance else { return }

        if !isAutoDetectMode {
            let trimmed = slot.trimmedText
            guard !trimmed.isEmpty else { return }
            let partial = SpeechTranscript(
                text: trimmed,
                languageCode: slot.languageCode,
                recognizerLocaleID: slot.localeID,
                isAutoDetected: false
            )
            emitPartialIfChangedOnQueue(partial)
            return
        }

        // 自動模式：依狀態處理 partial 與句中健康度
        switch arbState {
        case .steady(let incumbent):
            guard slot.languageCode == incumbent else { return }
            let trimmed = slot.trimmedText
            if !trimmed.isEmpty {
                let partial = SpeechTranscript(
                    text: trimmed,
                    languageCode: slot.languageCode,
                    recognizerLocaleID: slot.localeID,
                    isAutoDetected: true
                )
                emitPartialIfChangedOnQueue(partial)
            }
            evaluateMidSentenceTriggersOnQueue(nowMono: nowMono)

        case .undecided:
            let decision = evaluateLiveDecisionOnQueue(isFinal: false, now: now)
            if decision.shouldLockUtterance, let winner = decision.winner {
                let pendingSilentServerSlot = slots.contains {
                    $0.languageCode != winner.languageCode
                        && $0.isEnabledInStrategy
                        && !$0.recognizer.supportsOnDeviceRecognition
                        && $0.trimmedText.isEmpty
                }
                if !pendingSilentServerSlot {
                    let wasUnlocked = (lockedUtteranceLanguageCode == nil)
                    lockedUtteranceLanguageCode = winner.languageCode
                    if decision.shouldStopLosingSlots && wasUnlocked {
                        stopLosingSlotsAfterLockOnQueue(winnerCode: winner.languageCode)
                        logArbitrationOnQueue(
                            event: "lock",
                            decision: decision,
                            speechDuration: utteranceSpeechDuration
                        )
                    }
                }
            }
            if let winner = decision.winner {
                emitPartialIfChangedOnQueue(SpeechTranscript(
                    text: winner.text,
                    languageCode: winner.languageCode,
                    recognizerLocaleID: winner.localeID,
                    isAutoDetected: true
                ))
            }
            evaluateMidSentenceTriggersOnQueue(nowMono: nowMono)

        case .probing:
            // 離線探測期間維持既有畫面，不閃爍切換
            break
        }
    }

    private func emitPartialIfChangedOnQueue(_ partial: SpeechTranscript) {
        guard partial != lastPublishedPartial else { return }
        lastPublishedPartial = partial
        partialsEmitted &+= 1
        if partialsEmitted == 1 {
            AppLog.speech.info("Pipeline[speech]: first partial emitted (lang=\(partial.languageCode, privacy: .public), chars=\(partial.text.count))")
        }
        onPartial?(partial)
    }

    private func stopLosingSlotsAfterLockOnQueue(winnerCode: String) {
        var stoppedAny = false
        for slot in slots where slot.languageCode != winnerCode && !slot.isProbeTask {
            if slot.task != nil || slot.isEnabledInStrategy {
                slot.isEnabledInStrategy = false
                slot.cancelTask()
                // 保留其鎖定前的 metrics 快照（不清除），供結算遙測與 isFinal 覆寫檢查參考
                stoppedAny = true
            }
        }
        if stoppedAny {
            stoppedLosingSlotsEarly = true
        }
    }

    // MARK: - Two-Stage Utterance Finalization: beginFinalize -> commitFinalized (queue)

    /// 階段一：呼叫 `request.endAudio()` 並啟動 `280ms`（全裝置端）或 `850ms`（含伺服器槽位）寬限期，
    /// 讓 iOS 送出真實 `isFinal` 聲學信心，同時將寬限期內抵達的新音訊保留於環形緩衝區避免漏字。
    private func beginFinalizeUtteranceOnQueue(reason: String, isContinuousFlush: Bool) {
        guard running, !isFinalizingUtterance else { return }
        stopSilenceTimerOnQueue()
        finalGraceWorkItem?.cancel()
        finalGraceWorkItem = nil

        isFinalizingUtterance = true
        finalizationStartMono = CFAbsoluteTimeGetCurrent()
        finalizationReason = reason
        isContinuousFlushFinalization = isContinuousFlush

        let activeLiveSlots = slots.filter { $0.isEnabledInStrategy && !$0.isProbeTask && $0.task != nil }
        let unfinalized = activeLiveSlots.filter { !$0.isFinalizedForUtterance }

        if unfinalized.isEmpty {
            commitFinalizedUtteranceOnQueue(reason: reason, allowPostProbe: true)
            return
        }

        var anyServerSlot = false
        for slot in unfinalized {
            if !slot.recognizer.supportsOnDeviceRecognition {
                anyServerSlot = true
            }
            slot.isEndingAudio = true
            slot.request?.endAudio()
        }

        let grace = anyServerSlot ? Self.serverFinalGraceSeconds : Self.onDeviceFinalGraceSeconds
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.running, self.isFinalizingUtterance else { return }
            self.commitFinalizedUtteranceOnQueue(reason: "\(reason)_grace", allowPostProbe: true)
        }
        finalGraceWorkItem = work
        queue.asyncAfter(deadline: .now() + grace, execute: work)
    }

    /// 階段二：結算本句（使用 `isFinal` 聲學信心評分）、檢查是否需發動句末離線探測、送出 `onSentence` 並切換狀態。
    private func commitFinalizedUtteranceOnQueue(reason: String, allowPostProbe: Bool) {
        stopSilenceTimerOnQueue()
        finalGraceWorkItem?.cancel()
        finalGraceWorkItem = nil
        isFinalizingUtterance = false

        let now = Date()
        let nowMono = CFAbsoluteTimeGetCurrent()
        let clipEnd = finalizationStartMono > 0 ? finalizationStartMono : nowMono
        let replayCutTime: CFAbsoluteTime? = (finalizationStartMono > 0) ? finalizationStartMono : nil
        let wasContinuousFlush = isContinuousFlushFinalization

        // 單一語言模式：直接送出並重啟（連續分段切句時補送寬限期內音訊）
        if !isAutoDetectMode {
            if let slot = slots.first, !slot.trimmedText.isEmpty {
                let transcript = SpeechTranscript(
                    text: slot.trimmedText,
                    languageCode: slot.languageCode,
                    recognizerLocaleID: slot.localeID,
                    isAutoDetected: false
                )
                emitSentenceOnQueue(transcript)
            }
            startSlotsForCurrentStateOnQueue(replaySince: replayCutTime, forceReplay: wasContinuousFlush)
            return
        }

        let decision = evaluateLiveDecisionOnQueue(isFinal: true, now: now)
        let speechDur = utteranceSpeechDuration
        let uttAge = utteranceStartTime.map { now.timeIntervalSince($0) } ?? speechDur
        let speechIn2s = speechActiveInLast2sOnQueue(nowMono: clipEnd)

        // 若處於 steady(incumbent)，先檢查句末健康度升級條件（是否需發動句末離線探測）
        if allowPostProbe, case .steady(let incumbent) = arbState {
            // 純雜訊／BGM 抑制：不輸出、不探測、留在現任語言
            if decision.reason == "noise_suppressed" {
                logArbitrationOnQueue(event: "final", decision: decision, speechDuration: speechDur)
                startSlotsForCurrentStateOnQueue(replaySince: replayCutTime)
                return
            }

            if let escalation = checkEndOfUtteranceEscalationOnQueue(
                incumbent: incumbent,
                decision: decision,
                speechDuration: speechDur,
                nowMono: nowMono
            ) {
                let preserved = makePreservedSnapshotsOnQueue(now: now, forceFinal: true)
                // 先釋放已完成之 live 槽位，釋出全部並發額度給離線探測
                for slot in slots where !slot.isProbeTask {
                    slot.cancelTask()
                    slot.clearUtteranceState()
                }
                let challengers = slots.filter { $0.languageCode != incumbent }.map(\.languageCode)
                if !challengers.isEmpty {
                    let clipStart = max(utteranceAudioStartTime ?? (clipEnd - 2.5), clipEnd - 3.0)
                    startProbeOnQueue(
                        incumbentCode: incumbent,
                        targets: challengers,
                        trigger: escalation.trigger,
                        isPostUtterance: true,
                        isUndecidedSequentialProbe: false,
                        usesShadowProbeRateLimit: escalation.isShadowProbe,
                        clipStart: clipStart,
                        clipEnd: clipEnd,
                        utteranceSpeechDuration: speechDur,
                        utteranceAge: uttAge,
                        speechActiveInLast2s: speechIn2s,
                        preservedSnapshots: preserved
                    )
                    return
                }
            }
        }

        // 若處於 undecided 且並發上限 < 3 尚未探測其餘槽位，或提前鎖定後結算時發現鎖定槽位不健康：補跑句末離線探測
        if allowPostProbe, case .undecided = arbState, decision.reason != "noise_suppressed" {
            let needsUndecidedProbe: Bool = {
                if maxConcurrentTasks < slots.count && !undecidedProbeLaunchedForUtterance && speechDur >= 0.80 {
                    return true
                }
                if stoppedLosingSlotsEarly,
                   let winner = decision.winner,
                   !ArbitrationPolicy.isHealthy(winner) {
                    return true
                }
                return false
            }()

            if needsUndecidedProbe {
                let activeCodes = Set(slots.filter { $0.isEnabledInStrategy && !$0.trimmedText.isEmpty }.map(\.languageCode))
                let unprobed = slots.filter { !activeCodes.contains($0.languageCode) }.map(\.languageCode)
                if !unprobed.isEmpty {
                    undecidedProbeLaunchedForUtterance = true
                    lockedUtteranceLanguageCode = nil
                    let preserved = makePreservedSnapshotsOnQueue(now: now, forceFinal: true)
                    for slot in slots where !slot.isProbeTask {
                        slot.cancelTask()
                        slot.clearUtteranceState()
                    }
                    let clipStart = max(utteranceAudioStartTime ?? (clipEnd - 2.5), clipEnd - 3.0)
                    startProbeOnQueue(
                        incumbentCode: nil,
                        targets: unprobed,
                        trigger: stoppedLosingSlotsEarly ? "undecided_lock_unhealthy" : "undecided_seq_eou",
                        isPostUtterance: true,
                        isUndecidedSequentialProbe: true,
                        usesShadowProbeRateLimit: false,
                        clipStart: clipStart,
                        clipEnd: clipEnd,
                        utteranceSpeechDuration: speechDur,
                        utteranceAge: uttAge,
                        speechActiveInLast2s: speechIn2s,
                        preservedSnapshots: preserved
                    )
                    return
                }
            }
        }

        // 正常提交結算結果與狀態轉移
        logArbitrationOnQueue(event: "final", decision: decision, speechDuration: speechDur, extraNote: reason)
        applyFinalDecisionAndRestartOnQueue(decision: decision, replaySince: replayCutTime, forceReplay: wasContinuousFlush)
    }

    private func applyFinalDecisionAndRestartOnQueue(
        decision: ArbitrationDecision,
        replaySince: CFAbsoluteTime?,
        forceReplay: Bool = false
    ) {
        if let winner = decision.winner {
            emitSentenceOnQueue(SpeechTranscript(
                text: winner.text,
                languageCode: winner.languageCode,
                recognizerLocaleID: winner.localeID,
                isAutoDetected: true
            ))
        }

        switch decision.activeLanguageUpdate {
        case .establish(let lang):
            activeLanguageCode = lang
            arbState = .steady(incumbent: lang)
            needsPostSwitchConfirmation = false
            logArbitrationOnQueue(
                event: "switch",
                decision: decision,
                speechDuration: utteranceSpeechDuration,
                extraNote: "establish->\(lang)"
            )
        case .switchTo(let lang):
            let old = activeLanguageCode ?? "none"
            activeLanguageCode = lang
            arbState = .steady(incumbent: lang)
            needsPostSwitchConfirmation = true
            logArbitrationOnQueue(
                event: "switch",
                decision: decision,
                speechDuration: utteranceSpeechDuration,
                extraNote: "\(old)->\(lang)"
            )
        case .unchanged:
            if case .steady(let inc) = arbState,
               needsPostSwitchConfirmation,
               let winner = decision.winner,
               winner.languageCode == inc,
               ArbitrationPolicy.isHealthy(winner) {
                needsPostSwitchConfirmation = false
            }
        }

        startSlotsForCurrentStateOnQueue(replaySince: replaySince, forceReplay: forceReplay)
    }

    private func emitSentenceOnQueue(_ transcript: SpeechTranscript) {
        sentencesEmitted &+= 1
        if sentencesEmitted == 1 || sentencesEmitted % 10 == 0 {
            AppLog.speech.info("Pipeline[speech]: sentence emitted #\(self.sentencesEmitted) (lang=\(transcript.languageCode, privacy: .public), chars=\(transcript.text.count))")
        }
        onSentence?(transcript)
    }

    // MARK: - Health Evaluation & Escalation Triggers (queue)

    /// 檢查穩態句中 5 項健康度觸發，以及低並發 `undecided` 的句中離線探測。
    private func evaluateMidSentenceTriggersOnQueue(nowMono: CFAbsoluteTime) {
        guard isAutoDetectMode, !isFinalizingUtterance, activeProbe == nil else { return }

        // 低並發（maxConcurrentTasks < 3）的 undecided 模式：講滿 1.8s 後主動對其餘 2 路做離線探測
        if case .undecided = arbState {
            guard maxConcurrentTasks < slots.count,
                  !undecidedProbeLaunchedForUtterance,
                  utteranceSpeechDuration >= 1.80 else { return }
            let liveCodes = Set(slots.filter { $0.isEnabledInStrategy && !$0.isProbeTask }.map(\.languageCode))
            let targets = slots.filter { !liveCodes.contains($0.languageCode) }.map(\.languageCode)
            guard !targets.isEmpty else { return }

            undecidedProbeLaunchedForUtterance = true
            let now = Date()
            let clipStart = max(utteranceAudioStartTime ?? (nowMono - 2.5), nowMono - 3.0)
            let uttAge = utteranceStartTime.map { now.timeIntervalSince($0) } ?? utteranceSpeechDuration
            let speechIn2s = speechActiveInLast2sOnQueue(nowMono: nowMono)
            let preserved = makePreservedSnapshotsOnQueue(now: now, forceFinal: false)

            startProbeOnQueue(
                incumbentCode: nil,
                targets: targets,
                trigger: "undecided_seq_mid",
                isPostUtterance: false,
                isUndecidedSequentialProbe: true,
                usesShadowProbeRateLimit: false,
                clipStart: clipStart,
                clipEnd: nowMono,
                utteranceSpeechDuration: utteranceSpeechDuration,
                utteranceAge: uttAge,
                speechActiveInLast2s: speechIn2s,
                preservedSnapshots: preserved
            )
            return
        }

        // 穩態句中健康檢查（需已累積 >= 1.2s 實際語音，且未在 3.0s 探測冷卻期內）
        guard case .steady(let incumbent) = arbState else { return }
        guard utteranceSpeechDuration >= 1.20 else { return }
        guard (nowMono - lastProbeFinishedMono) >= Self.probeCooldownSeconds else { return }
        guard let incSlot = slots.first(where: { $0.languageCode == incumbent }) else { return }

        let speechIn2s = speechActiveInLast2sOnQueue(nowMono: nowMono)
        var trigger: String?

        // 1. 有語音能量但現任無輸出或停滯 >= 1.5s
        if incSlot.trimmedText.isEmpty {
            trigger = "mid_silent_stall"
        } else if incSlot.lastTextGrowthMono > 0
            && (nowMono - incSlot.lastTextGrowthMono) >= 1.50
            && speechIn2s >= 1.0 {
            trigger = "mid_growth_stall"
        }

        // 2. 腳本不合（scriptValidity < 0.50，或日文連續 >= 1.2s 輸出純片假名）
        if trigger == nil && !incSlot.trimmedText.isEmpty {
            if incSlot.scriptValidity < 0.50 {
                trigger = "mid_script_mismatch"
            } else if incSlot.languageCode == "ja",
                      incSlot.scriptProfile.isPureKatakana,
                      let since = incSlot.pureKatakanaSinceMono,
                      (nowMono - since) >= 1.20 {
                trigger = "mid_ja_pure_katakana"
            }
        }

        // 3. 詞彙沙拉／低語言合理性
        if trigger == nil
            && incSlot.normalizedUnits >= 8.0
            && incSlot.effectiveLinguisticQuality < 0.52 {
            trigger = "mid_low_lq"
        }

        // 4. 高局部改寫震盪（backtrack churn）
        if trigger == nil
            && incSlot.partialUpdateCount >= 4
            && incSlot.partialStability < 0.62 {
            trigger = "mid_churn"
        }

        // 5. 滾動聲學信心崩潰（僅在該 iOS 版本於 partial 回報非 nil 信心時觸發）
        if trigger == nil,
           incSlot.weightedConfidence != nil,
           let since = incSlot.lowConfSinceMono,
           (nowMono - since) >= 1.0 {
            trigger = "mid_low_conf"
        }

        guard let firedTrigger = trigger else { return }

        let challengers = slots.filter { $0.languageCode != incumbent }.map(\.languageCode)
        guard !challengers.isEmpty else { return }

        let now = Date()
        let clipStart = max(utteranceAudioStartTime ?? (nowMono - 2.5), nowMono - 3.0)
        let uttAge = utteranceStartTime.map { now.timeIntervalSince($0) } ?? utteranceSpeechDuration
        let preserved = makePreservedSnapshotsOnQueue(now: now, forceFinal: false)

        startProbeOnQueue(
            incumbentCode: incumbent,
            targets: challengers,
            trigger: firedTrigger,
            isPostUtterance: false,
            isUndecidedSequentialProbe: false,
            usesShadowProbeRateLimit: false,
            clipStart: clipStart,
            clipEnd: nowMono,
            utteranceSpeechDuration: utteranceSpeechDuration,
            utteranceAge: uttAge,
            speechActiveInLast2s: speechIn2s,
            preservedSnapshots: preserved
        )
    }

    private func checkEndOfUtteranceEscalationOnQueue(
        incumbent: String,
        decision: ArbitrationDecision,
        speechDuration: TimeInterval,
        nowMono: CFAbsoluteTime
    ) -> (trigger: String, isShadowProbe: Bool)? {
        guard (nowMono - lastProbeFinishedMono) >= Self.probeCooldownSeconds else { return nil }
        guard let incSlot = slots.first(where: { $0.languageCode == incumbent }) else { return nil }

        // 現任整句無字但期間有明顯語音能量
        guard let incScore = decision.scoredCandidates.first(where: { $0.languageCode == incumbent }) else {
            if speechDuration >= 1.0 {
                return ("eou_inc_empty", false)
            }
            return nil
        }

        // 避免對極短正常反饋（例如 0.4s "네"）浪費探測，但腳本嚴重衝突（如韓文槽出拉丁）仍探測
        guard speechDuration >= 0.80 || incScore.scriptValidity < 0.50 else { return nil }

        // 切換後的確認句：若現任不健康，立刻複查
        if needsPostSwitchConfirmation && !ArbitrationPolicy.isHealthy(incScore) {
            return ("eou_confirm_unhealthy", false)
        }

        // 條件 1：總分或語言合理性不足
        if incScore.totalScore < 0.60 || incScore.effectiveLinguisticQuality < 0.56 {
            return ("eou_low_score", false)
        }

        // 條件 2：有真實聲學信心但偏低或低信心片段佔比過高
        if let conf = incScore.acousticConf,
           conf < 0.58 || incSlot.lowConfDurationRatio > 0.45 {
            return ("eou_low_conf", false)
        }

        // 條件 3（安全網）：若該裝置連 isFinal 也回報 acousticConf == nil，語言合理性或穩定度略低時每 6s 至多發動一次影子探測
        if incScore.acousticConf == nil
            && (incScore.effectiveLinguisticQuality < 0.72 || incSlot.partialStability < 0.78)
            && (nowMono - lastShadowProbeMono) >= Self.shadowProbeIntervalSeconds {
            return ("eou_shadow_nil_conf", true)
        }

        return nil
    }

    // MARK: - Offline Ring-Buffer Probing State Machine (queue)

    private func startProbeOnQueue(
        incumbentCode: String?,
        targets: [String],
        trigger: String,
        isPostUtterance: Bool,
        isUndecidedSequentialProbe: Bool,
        usesShadowProbeRateLimit: Bool,
        clipStart: CFAbsoluteTime,
        clipEnd: CFAbsoluteTime,
        utteranceSpeechDuration: TimeInterval,
        utteranceAge: TimeInterval,
        speechActiveInLast2s: TimeInterval,
        preservedSnapshots: [String: CandidateSnapshot]
    ) {
        guard running, !targets.isEmpty else { return }
        cancelActiveProbeOnQueue()

        let probeID = nextProbeID
        nextProbeID &+= 1

        // 若為句中探測且並發上限為 1：先暫停 live 槽位以遵守 maxConcurrentTasks == 1，探測結束後再恢復並補送音訊
        var pausedLiveCode: String?
        if !isPostUtterance && maxConcurrentTasks <= 1 {
            if let liveSlot = slots.first(where: { $0.isEnabledInStrategy && !$0.isProbeTask && $0.task != nil }) {
                pausedLiveCode = liveSlot.languageCode
                liveSlot.cancelTask()
            }
        }

        let session = ProbeSession(
            id: probeID,
            incumbentCode: incumbentCode,
            trigger: trigger,
            isPostUtterance: isPostUtterance,
            isUndecidedSequentialProbe: isUndecidedSequentialProbe,
            usesShadowProbeRateLimit: usesShadowProbeRateLimit,
            clipStart: clipStart,
            clipEnd: clipEnd,
            utteranceSpeechDuration: utteranceSpeechDuration,
            utteranceAge: utteranceAge,
            speechActiveInLast2s: speechActiveInLast2s,
            pausedLiveCode: pausedLiveCode,
            preservedSnapshots: preservedSnapshots,
            pendingQueue: targets
        )
        activeProbe = session
        arbState = .probing(incumbent: incumbentCode, probeID: probeID)

        let existingScored = ArbitrationPolicy.scoreCandidates(
            Array(preservedSnapshots.values),
            speechActiveInLast2s: speechActiveInLast2s
        )
        let escapeDecision = ArbitrationDecision(
            winner: existingScored.first,
            shouldLockUtterance: false,
            shouldStopLosingSlots: false,
            activeLanguageUpdate: .unchanged,
            reason: trigger,
            scoredCandidates: existingScored
        )
        logArbitrationOnQueue(
            event: "escape",
            decision: escapeDecision,
            speechDuration: utteranceSpeechDuration,
            extraNote: "targets=\(targets.joined(separator: ","))"
        )

        launchNextProbeTasksOnQueue(session)
    }

    private func launchNextProbeTasksOnQueue(_ session: ProbeSession) {
        guard running, activeProbe === session else { return }

        let liveRunningCount = slots.reduce(0) { count, slot in
            count + ((!slot.isProbeTask && slot.task != nil) ? 1 : 0)
        }
        let maxProbeBudget = max(1, maxConcurrentTasks - liveRunningCount)

        while session.runningCodes.count < maxProbeBudget, !session.pendingQueue.isEmpty {
            let code = session.pendingQueue.removeFirst()
            guard let slot = slots.first(where: { $0.languageCode == code }),
                  slot.recognizer.isAvailable else {
                continue
            }

            slot.cancelTask()
            slot.clearUtteranceState()
            slot.isProbeTask = true
            let generation = slot.taskGeneration

            let req = SFSpeechAudioBufferRecognitionRequest()
            req.shouldReportPartialResults = true
            req.requiresOnDeviceRecognition = slot.recognizer.supportsOnDeviceRecognition
            req.addsPunctuation = true
            slot.request = req

            session.runningCodes.insert(code)
            let probeID = session.id

            slot.task = slot.recognizer.recognitionTask(with: req) { [weak self, weak slot] result, error in
                self?.queue.async { [weak self, weak slot] in
                    guard let self, let slot, self.running, slot.taskGeneration == generation else { return }
                    guard let active = self.activeProbe, active.id == probeID else { return }
                    self.handleProbeCallbackOnQueue(
                        session: active,
                        slot: slot,
                        result: result,
                        error: error
                    )
                }
            }

            let replayed = replayRingBufferOnQueue(
                to: slot,
                since: session.clipStart,
                until: session.clipEnd,
                maxSeconds: 3.0,
                endAudioAfterReplay: true
            )
            if replayed == 0 {
                // 環形緩衝區無對應切片：直接結束該探測槽位
                slot.cancelTask()
                slot.clearUtteranceState()
                session.runningCodes.remove(code)
            }
        }

        if session.runningCodes.isEmpty && session.pendingQueue.isEmpty {
            finishProbeOnQueue(session)
            return
        }

        armProbeTimeoutOnQueue(session)
    }

    private func armProbeTimeoutOnQueue(_ session: ProbeSession) {
        session.timeoutWorkItem?.cancel()
        let anyServer = session.runningCodes.contains { code in
            guard let slot = slots.first(where: { $0.languageCode == code }) else { return false }
            return !slot.recognizer.supportsOnDeviceRecognition
        }
        let timeout = anyServer ? Self.serverProbeTimeoutSeconds : Self.onDeviceProbeTimeoutSeconds
        let probeID = session.id
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.running, let active = self.activeProbe, active.id == probeID else { return }
            self.handleProbeBatchTimeoutOnQueue(active)
        }
        session.timeoutWorkItem = item
        queue.asyncAfter(deadline: .now() + timeout, execute: item)
    }

    private func handleProbeCallbackOnQueue(
        session: ProbeSession,
        slot: RecognizerSlot,
        result: SFSpeechRecognitionResult?,
        error: Error?
    ) {
        let now = Date()
        if let result {
            let text = result.bestTranscription.formattedString
            if !text.isEmpty {
                slot.currentText = text
                slot.metrics = linguisticScorer.analyze(text: text, expectedLanguage: slot.languageCode)
                let confStats = Self.extractConfidenceStats(from: result.bestTranscription, isFinal: result.isFinal)
                slot.weightedConfidence = confStats.confidence
                slot.scoredSegmentRatio = confStats.scoredRatio
                slot.lowConfDurationRatio = confStats.lowConfDurationRatio
                slot.lastUpdateTime = now
                slot.lastUpdateMono = CFAbsoluteTimeGetCurrent()
            }
            if result.isFinal {
                slot.isFinalizedForUtterance = true
                if let snap = slot.makeSnapshot(
                    now: now,
                    overrideStability: PartialStabilityTracker.defaultStability,
                    forceFinal: true
                ) {
                    session.probeSnapshots[slot.languageCode] = snap
                }
                completeSingleProbeSlotOnQueue(session: session, slot: slot)
                return
            }
        }

        if let error {
            // 離線探測對非該語種音訊常見 1110（No speech detected）：屬正常空結果，不計入並發錯誤
            if !Self.isBenignTimeoutOrSilenceError(error) {
                AppLog.speech.notice("Probe slot error (\(slot.localeID, privacy: .public)): \(error.localizedDescription, privacy: .public)")
                if activeTaskCountOnQueue() > 1 {
                    recordConcurrentErrorOnQueue()
                }
            }
            if let snap = slot.makeSnapshot(
                now: now,
                overrideStability: PartialStabilityTracker.defaultStability,
                forceFinal: false
            ) {
                session.probeSnapshots[slot.languageCode] = snap
            }
            completeSingleProbeSlotOnQueue(session: session, slot: slot)
        }
    }

    private func handleProbeBatchTimeoutOnQueue(_ session: ProbeSession) {
        let now = Date()
        let timedOutCodes = Array(session.runningCodes)
        for code in timedOutCodes {
            guard let slot = slots.first(where: { $0.languageCode == code }) else {
                session.runningCodes.remove(code)
                continue
            }
            if let snap = slot.makeSnapshot(
                now: now,
                overrideStability: PartialStabilityTracker.defaultStability,
                forceFinal: slot.isFinalizedForUtterance
            ) {
                session.probeSnapshots[code] = snap
            }
            slot.cancelTask()
            slot.clearUtteranceState()
            session.runningCodes.remove(code)
        }
        launchNextProbeTasksOnQueue(session)
    }

    private func completeSingleProbeSlotOnQueue(session: ProbeSession, slot: RecognizerSlot) {
        slot.cancelTask()
        slot.clearUtteranceState()
        session.runningCodes.remove(slot.languageCode)

        if session.runningCodes.isEmpty {
            session.timeoutWorkItem?.cancel()
            session.timeoutWorkItem = nil
            launchNextProbeTasksOnQueue(session)
        }
    }

    private func finishProbeOnQueue(_ session: ProbeSession) {
        guard running, activeProbe === session else { return }
        session.timeoutWorkItem?.cancel()
        session.timeoutWorkItem = nil
        activeProbe = nil

        let now = Date()
        let nowMono = CFAbsoluteTimeGetCurrent()

        // 組合比較候選：若句中探測期間現任仍持續存活，優先取其最新快照；否則取探測前保留快照
        var combined: [String: CandidateSnapshot] = session.preservedSnapshots
        if !session.isPostUtterance {
            for slot in slots where slot.isEnabledInStrategy && !slot.isProbeTask && slot.task != nil {
                if let fresh = slot.makeSnapshot(now: now) {
                    combined[slot.languageCode] = fresh
                }
            }
        }
        for (code, snap) in session.probeSnapshots {
            combined[code] = snap
        }

        let treatAsFinal = session.isPostUtterance || session.liveFinalizedDuringProbe
        let context = ArbitrationContext(
            isFinal: treatAsFinal,
            activeLanguageCode: session.isUndecidedSequentialProbe ? nil : session.incumbentCode,
            lockedUtteranceLanguageCode: nil,
            utteranceAge: session.utteranceAge,
            speechDuration: session.utteranceSpeechDuration,
            speechActiveInLast2s: session.speechActiveInLast2s,
            isProbeEvaluation: true
        )
        let decision = ArbitrationPolicy.decide(
            candidates: Array(combined.values),
            context: context
        )

        logArbitrationOnQueue(
            event: "probe",
            decision: decision,
            speechDuration: session.utteranceSpeechDuration,
            extraNote: "trig=\(session.trigger)"
        )

        if session.usesShadowProbeRateLimit {
            lastShadowProbeMono = nowMono
        }

        // 狀況 A：句末探測（或句中探測期間現任槽位恰好完成 isFinal 結算）
        if treatAsFinal {
            if case .switchTo = decision.activeLanguageUpdate {
                // 切換語言時由 applyFinalDecisionAndRestartOnQueue 轉入新 steady
            } else if case .establish = decision.activeLanguageUpdate {
                // 建立語言時由 applyFinalDecisionAndRestartOnQueue 轉入新 steady
            } else if let inc = session.incumbentCode {
                // 現任守住：套用 3.0s 探測冷卻防止雜訊反覆探測
                lastProbeFinishedMono = nowMono
                arbState = .steady(incumbent: inc)
            } else {
                arbState = .undecided
            }
            let cutTime = session.liveFinalizedDuringProbe ? session.liveFinalizedMono : session.clipEnd
            applyFinalDecisionAndRestartOnQueue(decision: decision, replaySince: cutTime)
            return
        }

        // 狀況 B：undecided 句中順序探測（maxConcurrentTasks < 3）
        if session.isUndecidedSequentialProbe {
            arbState = .undecided
            if let winner = decision.winner {
                if decision.shouldLockUtterance {
                    lockedUtteranceLanguageCode = winner.languageCode
                    logArbitrationOnQueue(
                        event: "lock",
                        decision: decision,
                        speechDuration: session.utteranceSpeechDuration
                    )
                }
                let liveSlot = slots.first(where: { $0.isEnabledInStrategy && !$0.isProbeTask })
                if liveSlot?.languageCode != winner.languageCode || liveSlot?.task == nil || session.pausedLiveCode != nil {
                    switchLiveSlotMidSentenceOnQueue(
                        to: winner.languageCode,
                        probeWinner: winner,
                        clipStart: session.clipStart,
                        clipEnd: session.clipEnd,
                        nowMono: nowMono
                    )
                } else {
                    emitPartialIfChangedOnQueue(SpeechTranscript(
                        text: winner.text,
                        languageCode: winner.languageCode,
                        recognizerLocaleID: winner.localeID,
                        isAutoDetected: true
                    ))
                }
            } else if let resumeCode = session.pausedLiveCode
                        ?? slots.first(where: { $0.isEnabledInStrategy && !$0.isProbeTask && $0.task == nil })?.languageCode {
                resumePausedLiveSlotOnQueue(code: resumeCode, since: session.clipEnd)
            }
            return
        }

        // 狀況 C：steady 句中逃生探測
        guard let incumbent = session.incumbentCode else {
            arbState = .undecided
            startSlotsForCurrentStateOnQueue(replaySince: session.clipEnd)
            return
        }

        if case .switchTo(let newLang) = decision.activeLanguageUpdate, let winner = decision.winner {
            activeLanguageCode = newLang
            arbState = .steady(incumbent: newLang)
            needsPostSwitchConfirmation = true
            lockedUtteranceLanguageCode = nil
            logArbitrationOnQueue(
                event: "switch",
                decision: decision,
                speechDuration: session.utteranceSpeechDuration,
                extraNote: "\(incumbent)->\(newLang)_mid"
            )
            switchLiveSlotMidSentenceOnQueue(
                to: newLang,
                probeWinner: winner,
                clipStart: session.clipStart,
                clipEnd: session.clipEnd,
                nowMono: nowMono
            )
        } else {
            // 現任守住：回到 steady(incumbent) 並套用 3.0s 探測冷卻；若期間現任任務暫停或中斷則立刻恢復並補送音訊
            lastProbeFinishedMono = nowMono
            arbState = .steady(incumbent: incumbent)
            let incNeedsResume = session.pausedLiveCode != nil
                || (slots.first(where: { $0.languageCode == incumbent })?.task == nil)
            if incNeedsResume {
                resumePausedLiveSlotOnQueue(code: incumbent, since: session.clipEnd)
            }
        }
    }

    private func switchLiveSlotMidSentenceOnQueue(
        to targetCode: String,
        probeWinner: ScoredCandidate,
        clipStart: CFAbsoluteTime,
        clipEnd: CFAbsoluteTime,
        nowMono: CFAbsoluteTime
    ) {
        // 先立刻發佈探測勝出者的 partial 讓字幕零延遲切換
        emitPartialIfChangedOnQueue(SpeechTranscript(
            text: probeWinner.text,
            languageCode: probeWinner.languageCode,
            recognizerLocaleID: probeWinner.localeID,
            isAutoDetected: true
        ))

        let elapsedSinceClipStart = nowMono - clipStart
        if elapsedSinceClipStart > 4.0 {
            // 本句已超過環形緩衝區精準重放長度：先把探測結果送出成句，再從 clipEnd 接續辨識不漏字
            emitSentenceOnQueue(SpeechTranscript(
                text: probeWinner.text,
                languageCode: probeWinner.languageCode,
                recognizerLocaleID: probeWinner.localeID,
                isAutoDetected: true
            ))
            startSlotsForCurrentStateOnQueue(replaySince: clipEnd)
            return
        }

        // 取消所有舊槽位，改啟用新勝出槽位並從 clipStart 重放完整本句，使本句自然完整收尾
        for slot in slots {
            slot.cancelTask()
            slot.clearUtteranceState()
            slot.isEnabledInStrategy = (slot.languageCode == targetCode)
        }
        if let targetSlot = slots.first(where: { $0.languageCode == targetCode }) {
            startLiveTaskOnQueue(for: targetSlot)
            replayRingBufferOnQueue(
                to: targetSlot,
                since: clipStart,
                until: nil,
                maxSeconds: 4.0,
                endAudioAfterReplay: false
            )
            ensureSilenceTimerRunningOnQueue()
        }
    }

    private func resumePausedLiveSlotOnQueue(code: String, since: CFAbsoluteTime) {
        guard let slot = slots.first(where: { $0.languageCode == code }) else { return }
        slot.isEnabledInStrategy = true
        if slot.task == nil {
            startLiveTaskOnQueue(for: slot)
            replayRingBufferOnQueue(
                to: slot,
                since: since,
                until: nil,
                maxSeconds: 2.0,
                endAudioAfterReplay: false
            )
        }
    }

    private func cancelActiveProbeOnQueue() {
        guard let probe = activeProbe else { return }
        probe.timeoutWorkItem?.cancel()
        probe.timeoutWorkItem = nil
        for code in probe.runningCodes {
            if let slot = slots.first(where: { $0.languageCode == code && $0.isProbeTask }) {
                slot.cancelTask()
                slot.clearUtteranceState()
            }
        }
        activeProbe = nil
    }

    // MARK: - Error Handling & Dynamic Concurrency Cap (queue)

    private func handleLiveRecognitionErrorOnQueue(_ error: Error, for slot: RecognizerSlot) {
        if !isAutoDetectMode {
            let flushed = slot.trimmedText
            slot.clearUtteranceState()
            stopSilenceTimerOnQueue()
            finalGraceWorkItem?.cancel()
            finalGraceWorkItem = nil
            isFinalizingUtterance = false
            utteranceStartTime = nil
            lastPublishedPartial = nil
            if !flushed.isEmpty {
                emitSentenceOnQueue(SpeechTranscript(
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

        // 自動模式：若正在 endAudio() 結算中且此槽位結束報錯，視同該槽位結算完成
        let wasEndingForFinal = isFinalizingUtterance && slot.isEndingAudio
        slot.cancelTask()
        if wasEndingForFinal {
            slot.isFinalizedForUtterance = true
            let remaining = slots.filter { $0.isEnabledInStrategy && !$0.isProbeTask && $0.task != nil && !$0.isFinalizedForUtterance }
            if remaining.isEmpty {
                commitFinalizedUtteranceOnQueue(reason: "\(finalizationReason)_err", allowPostProbe: true)
            }
            return
        }

        if Self.isBenignTimeoutOrSilenceError(error) {
            slot.consecutiveErrors = 0
            if slot.isEnabledInStrategy && !isFinalizingUtterance && activeProbe == nil {
                if hasRecentAudioOnQueue() {
                    scheduleSlotRestartOnQueue(slot, after: 0.15)
                } else {
                    slot.needsStartOnAudio = true
                }
            }
            return
        }

        slot.consecutiveErrors += 1
        AppLog.speech.notice("Auto speech slot error (\(slot.localeID, privacy: .public), streak=\(slot.consecutiveErrors), maxConc=\(self.maxConcurrentTasks)): \(error.localizedDescription, privacy: .public)")

        // 若多任務並發錯誤持續發生、而其他辨識器健康存活：動態調降 maxConcurrentTasks（3 -> 2 -> 1），改走順序離線探測而不死鎖
        if slots.contains(where: { $0 !== slot && $0.consecutiveErrors == 0 && $0.task != nil }) {
            recordConcurrentErrorOnQueue()
        }

        let enabledSlots = slots.filter { $0.isEnabledInStrategy && !$0.isProbeTask }
        if !enabledSlots.isEmpty && enabledSlots.allSatisfy({ $0.consecutiveErrors >= 2 }) {
            onError?("語音辨識發生錯誤，重試中：\(error.localizedDescription)")
        }

        let delay = min(0.5 * pow(2.0, Double(slot.consecutiveErrors - 1)), 5.0)
        if slot.isEnabledInStrategy && !isFinalizingUtterance && activeProbe == nil {
            scheduleSlotRestartOnQueue(slot, after: delay)
        }
    }

    private func recordConcurrentErrorOnQueue() {
        guard maxConcurrentTasks > 1 else { return }
        concurrentErrorStreak += 1
        guard concurrentErrorStreak >= Self.concurrentErrorStepDownThreshold else { return }

        concurrentErrorStreak = 0
        maxConcurrentTasks = max(1, maxConcurrentTasks - 1)
        AppLog.speech.notice("Arb[conc]: state=\(self.arbState.logLabel, privacy: .public) maxConc=\(self.maxConcurrentTasks) reason=concurrent_error_stepdown")

        // 立刻落實新的並發上限：undecided 降為 1 路 live + 順序離線探測，避免繼續觸發系統限流
        if case .undecided = arbState, activeProbe == nil {
            let keepSlot = slots.reversed().first(where: { $0.consecutiveErrors == 0 && $0.task != nil })
                ?? selectSingleUndecidedLiveSlotOnQueue()
            if let keep = keepSlot {
                for s in slots where s !== keep && !s.isProbeTask {
                    s.isEnabledInStrategy = false
                    s.cancelTask()
                }
                keep.isEnabledInStrategy = true
            }
        }
    }

    private func scheduleSlotRestartOnQueue(_ slot: RecognizerSlot, after delay: TimeInterval) {
        guard running, slot.isEnabledInStrategy, !slot.isProbeTask else { return }
        slot.restartWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self, weak slot] in
            guard let self, let slot, self.running, !self.isFinalizingUtterance, self.activeProbe == nil else { return }
            if self.isAutoDetectMode && self.activeTaskCountOnQueue() >= self.maxConcurrentTasks {
                return
            }
            self.startLiveTaskOnQueue(for: slot)
        }
        slot.restartWorkItem = item
        queue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    // MARK: - LanguageArbitrator Integration & Structured Telemetry (queue)

    private func makePreservedSnapshotsOnQueue(now: Date, forceFinal: Bool) -> [String: CandidateSnapshot] {
        var map: [String: CandidateSnapshot] = [:]
        for slot in slots where !slot.isProbeTask {
            if let snap = slot.makeSnapshot(now: now, forceFinal: forceFinal ? true : nil) {
                map[slot.languageCode] = snap
            }
        }
        return map
    }

    private func evaluateLiveDecisionOnQueue(isFinal: Bool, now: Date) -> ArbitrationDecision {
        let nowMono = CFAbsoluteTimeGetCurrent()
        let snapshots = slots.compactMap { slot -> CandidateSnapshot? in
            guard !slot.isProbeTask else { return nil }
            return slot.makeSnapshot(now: now)
        }
        let uttAge = utteranceStartTime.map { now.timeIntervalSince($0) } ?? 0
        let context = ArbitrationContext(
            isFinal: isFinal,
            activeLanguageCode: activeLanguageCode,
            lockedUtteranceLanguageCode: lockedUtteranceLanguageCode,
            utteranceAge: uttAge,
            speechDuration: utteranceSpeechDuration,
            speechActiveInLast2s: speechActiveInLast2sOnQueue(nowMono: nowMono),
            isProbeEvaluation: false
        )
        return ArbitrationPolicy.decide(candidates: snapshots, context: context)
    }

    private func selectFinalTranscriptForStopOnQueue() -> SpeechTranscript? {
        if !isAutoDetectMode {
            guard let slot = slots.first, !slot.trimmedText.isEmpty else { return nil }
            return SpeechTranscript(
                text: slot.trimmedText,
                languageCode: slot.languageCode,
                recognizerLocaleID: slot.localeID,
                isAutoDetected: false
            )
        }
        let decision = evaluateLiveDecisionOnQueue(isFinal: true, now: Date())
        guard let winner = decision.winner else { return nil }
        return SpeechTranscript(
            text: winner.text,
            languageCode: winner.languageCode,
            recognizerLocaleID: winner.localeID,
            isAutoDetected: true
        )
    }

    private func logArbitrationOnQueue(
        event: String,
        decision: ArbitrationDecision,
        speechDuration: TimeInterval,
        extraNote: String? = nil
    ) {
        let stateLabel = arbState.logLabel
        let incLabel = activeLanguageCode ?? "none"
        let winLabel = decision.winner?.languageCode ?? "none"
        let durStr = String(format: "%.2f", speechDuration)
        let reasonStr = extraNote.map { "\(decision.reason)(\($0))" } ?? decision.reason
        let breakdown = ArbitrationPolicy.formatTelemetryBreakdown(decision.scoredCandidates)
        let snippets = ArbitrationPolicy.formatPrivateSnippets(decision.scoredCandidates)

        #if DEBUG
        AppLog.speech.info("Arb[\(event, privacy: .public)]: state=\(stateLabel, privacy: .public) maxConc=\(self.maxConcurrentTasks) speechDur=\(durStr, privacy: .public)s inc=\(incLabel, privacy: .public) win=\(winLabel, privacy: .public) reason=\(reasonStr, privacy: .public) | \(breakdown, privacy: .public) | snip=\(snippets, privacy: .private)")
        #else
        if snippets.isEmpty {
            AppLog.speech.info("Arb[\(event, privacy: .public)]: state=\(stateLabel, privacy: .public) maxConc=\(self.maxConcurrentTasks) speechDur=\(durStr, privacy: .public)s inc=\(incLabel, privacy: .public) win=\(winLabel, privacy: .public) reason=\(reasonStr, privacy: .public) | \(breakdown, privacy: .public)")
        } else {
            AppLog.speech.info("Arb[\(event, privacy: .public)]: state=\(stateLabel, privacy: .public) maxConc=\(self.maxConcurrentTasks) speechDur=\(durStr, privacy: .public)s inc=\(incLabel, privacy: .public) win=\(winLabel, privacy: .public) reason=\(reasonStr, privacy: .public) | \(breakdown, privacy: .public) | snip=\(snippets, privacy: .private)")
        }
        #endif
    }

    // MARK: - Static Helpers

    /// 以分段時長（`max(0.05, seg.duration)`，退回字元數）加權計算聲學信心，並回傳可信分段佔比與低信心時長佔比。
    /// 僅於 `isFinal == true` 或 `scoredRatio >= 0.60` 時採用；否則回傳 `nil` 以觸發權重正規化公式。
    private static func extractConfidenceStats(
        from transcription: SFTranscription,
        isFinal: Bool
    ) -> ConfidenceStats {
        let segments = transcription.segments
        guard !segments.isEmpty else {
            return ConfidenceStats(confidence: nil, scoredRatio: 0, lowConfDurationRatio: 0)
        }

        var weightedSum: Float = 0
        var scoredWeight: Float = 0
        var totalWeight: Float = 0
        var lowConfWeight: Float = 0

        for seg in segments {
            let weight: Float = seg.duration > 0
                ? max(0.05, Float(seg.duration))
                : Float(max(1, seg.substring.count))
            totalWeight += weight
            if seg.confidence > 0 {
                scoredWeight += weight
                weightedSum += seg.confidence * weight
                if seg.confidence < 0.40 {
                    lowConfWeight += weight
                }
            }
        }

        let scoredRatio = totalWeight > 0 ? scoredWeight / totalWeight : 0
        let lowConfRatio = totalWeight > 0 ? lowConfWeight / totalWeight : 0
        let confidence: Float?
        if scoredWeight > 0 && (isFinal || scoredRatio >= 0.60) {
            confidence = weightedSum / scoredWeight
        } else {
            confidence = nil
        }

        return ConfidenceStats(
            confidence: confidence,
            scoredRatio: scoredRatio,
            lowConfDurationRatio: lowConfRatio
        )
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
