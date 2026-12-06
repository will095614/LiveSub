import Foundation
import Speech
import AVFoundation

/// 串流語音辨識：裝置端辨識，靜音 1.2 秒判定一句結束，逐句重啟任務維持品質。
/// 所有內部狀態皆在專屬序列 queue 上存取，避免主執行緒、網路執行緒與辨識回呼之間的資料競爭。
final class SpeechEngine: NSObject, SFSpeechRecognizerDelegate {
    private let recognizer: SFSpeechRecognizer
    private let queue = DispatchQueue(label: "com.will095614.LiveSub.SpeechEngine", qos: .userInitiated)
    private let pcmFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 16000,
        channels: 1,
        interleaved: false
    )!

    // 以下狀態僅在 queue 上存取
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var taskGeneration: UInt64 = 0
    private var running = false
    private var currentText = ""
    private var lastPartialTime = Date()
    private var utteranceStartTime: Date?
    private var consecutiveErrors = 0
    private var silenceTimer: DispatchSourceTimer?
    private var restartWorkItem: DispatchWorkItem?

    var onPartial: ((String) -> Void)?
    var onSentence: ((String) -> Void)?
    var onError: ((String?) -> Void)?

    var supportsOnDevice: Bool { recognizer.supportsOnDeviceRecognition }

    init?(locale: Locale) {
        guard let recognizer = SFSpeechRecognizer(locale: locale) else { return nil }
        self.recognizer = recognizer
        super.init()
        recognizer.delegate = self
    }

    deinit {
        recognizer.delegate = nil
        silenceTimer?.cancel()
        restartWorkItem?.cancel()
        request?.endAudio()
        task?.cancel()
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
            self.consecutiveErrors = 0
            self.startSilenceTimerOnQueue()
            self.restartTaskOnQueue()
        }
    }

    /// 停止語音辨識並同步回傳尚未送出的最後一句（若有），確保停止時不遺漏最後字幕。
    @discardableResult
    func stop() -> String? {
        queue.sync {
            guard running else { return nil }
            running = false
            taskGeneration &+= 1

            silenceTimer?.cancel()
            silenceTimer = nil
            restartWorkItem?.cancel()
            restartWorkItem = nil

            let remaining = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
            currentText = ""
            utteranceStartTime = nil

            request?.endAudio()
            request = nil
            task?.cancel()
            task = nil

            return remaining.isEmpty ? nil : remaining
        }
    }

    /// 音訊路徑變更或系統中斷結束時呼叫：結算目前累積文字並重新建立辨識任務。
    func handleAudioRouteOrInterruptionChange() {
        queue.async { [weak self] in
            guard let self, self.running else { return }
            self.finishSentenceOnQueue()
        }
    }

    func appendPCM16(_ data: Data) {
        let frameCount = data.count / 2
        guard frameCount > 0 else { return }

        queue.async { [weak self] in
            guard let self, self.running, let request = self.request else { return }
            guard let buffer = AVAudioPCMBuffer(
                pcmFormat: self.pcmFormat,
                frameCapacity: AVAudioFrameCount(frameCount)
            ) else { return }
            buffer.frameLength = AVAudioFrameCount(frameCount)
            guard let floats = buffer.floatChannelData?[0] else { return }
            data.withUnsafeBytes { raw in
                for i in 0..<frameCount {
                    let sample = raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)
                    floats[i] = Float(sample) / 32768.0
                }
            }
            request.append(buffer)
        }
    }

    // MARK: - SFSpeechRecognizerDelegate

    func speechRecognizer(_ speechRecognizer: SFSpeechRecognizer, availabilityDidChange available: Bool) {
        queue.async { [weak self] in
            guard let self, self.running else { return }
            if available {
                self.consecutiveErrors = 0
                self.onError?(nil)
                if self.task == nil {
                    self.restartTaskOnQueue()
                }
            } else {
                self.onError?("語音辨識服務暫時無法使用，等待恢復…")
            }
        }
    }

    // MARK: - Private (queue)

    private func startSilenceTimerOnQueue() {
        silenceTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.3, repeating: 0.3)
        timer.setEventHandler { [weak self] in
            self?.checkSilenceTimeoutOnQueue()
        }
        timer.resume()
        silenceTimer = timer
    }

    private func checkSilenceTimeoutOnQueue() {
        guard running, !currentText.isEmpty else { return }
        let now = Date()
        let silence = now.timeIntervalSince(lastPartialTime)
        let duration = utteranceStartTime.map { now.timeIntervalSince($0) } ?? 0
        let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)

        let normalPause = silence >= 1.2
        let sentenceEndPause = trimmed.count >= 8 && Self.endsWithTerminalPunctuation(trimmed) && silence >= 0.55
        let longUtteranceCut = (duration >= 8.0 && silence >= 0.4) || duration >= 12.0

        if normalPause || sentenceEndPause || longUtteranceCut {
            finishSentenceOnQueue()
        }
    }

    private func restartTaskOnQueue() {
        guard running else { return }
        restartWorkItem?.cancel()
        restartWorkItem = nil

        taskGeneration &+= 1
        let generation = taskGeneration

        request?.endAudio()
        request = nil
        task?.cancel()
        task = nil
        currentText = ""
        utteranceStartTime = nil

        guard recognizer.isAvailable else {
            onError?("語音辨識服務暫時無法使用，等待恢復…")
            scheduleRestartOnQueue(after: 2.0)
            return
        }

        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
        req.addsPunctuation = true
        request = req

        task = recognizer.recognitionTask(with: req) { [weak self] result, error in
            self?.queue.async { [weak self] in
                guard let self, self.running, self.taskGeneration == generation else { return }

                if let result {
                    let text = result.bestTranscription.formattedString
                    // iOS 17/18 在 isFinal 時偶爾回傳空字串，保留上一筆非空 partial 避免漏句
                    if !text.isEmpty {
                        if self.consecutiveErrors > 0 {
                            self.consecutiveErrors = 0
                            self.onError?(nil)
                        }
                        if self.currentText.isEmpty {
                            self.utteranceStartTime = Date()
                        }
                        if text != self.currentText {
                            self.currentText = text
                            self.lastPartialTime = Date()
                            self.onPartial?(text)
                        }
                    }
                    if result.isFinal {
                        self.finishSentenceOnQueue()
                        return
                    }
                }

                if let error {
                    self.handleRecognitionErrorOnQueue(error)
                }
            }
        }
    }

    private func finishSentenceOnQueue() {
        let text = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        currentText = ""
        utteranceStartTime = nil
        if !text.isEmpty {
            onSentence?(text)
        }
        restartTaskOnQueue()
    }

    private func handleRecognitionErrorOnQueue(_ error: Error) {
        // 錯誤中斷前先把已辨識到的部分句子送出，避免超時重啟時遺失字幕
        let flushed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        currentText = ""
        utteranceStartTime = nil
        if !flushed.isEmpty {
            onSentence?(flushed)
        }

        taskGeneration &+= 1
        request?.endAudio()
        request = nil
        task?.cancel()
        task = nil

        if Self.isBenignTimeoutOrSilenceError(error) {
            consecutiveErrors = 0
            scheduleRestartOnQueue(after: 0.3)
            return
        }

        consecutiveErrors += 1
        let delay = min(0.5 * pow(2.0, Double(consecutiveErrors - 1)), 5.0)
        if consecutiveErrors >= 2 {
            onError?("語音辨識發生錯誤，重試中：\(error.localizedDescription)")
        }
        scheduleRestartOnQueue(after: delay)
    }

    private func scheduleRestartOnQueue(after delay: TimeInterval) {
        guard running else { return }
        restartWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.restartTaskOnQueue()
        }
        restartWorkItem = item
        queue.asyncAfter(deadline: .now() + delay, execute: item)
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
