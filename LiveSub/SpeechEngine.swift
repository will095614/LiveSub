import Speech
import AVFoundation

/// 串流語音辨識：裝置端辨識，靜音 1.2 秒判定一句結束，逐句重啟任務維持品質。
final class SpeechEngine {
    private let recognizer: SFSpeechRecognizer
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var lastPartialTime = Date()
    private var currentText = ""
    private var silenceTimer: Timer?
    private var running = false

    var onPartial: ((String) -> Void)?
    var onSentence: ((String) -> Void)?

    var supportsOnDevice: Bool { recognizer.supportsOnDeviceRecognition }

    init?(locale: Locale) {
        guard let recognizer = SFSpeechRecognizer(locale: locale) else { return nil }
        self.recognizer = recognizer
    }

    static func requestAuthorization() async -> Bool {
        await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { status in
                cont.resume(returning: status == .authorized)
            }
        }
    }

    func start() {
        running = true
        restartTask()
        silenceTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in
            guard let self, self.running else { return }
            if !self.currentText.isEmpty, Date().timeIntervalSince(self.lastPartialTime) > 1.2 {
                self.finishSentence()
            }
        }
    }

    func stop() {
        running = false
        silenceTimer?.invalidate()
        silenceTimer = nil
        task?.cancel()
        request?.endAudio()
    }

    func appendPCM16(_ data: Data) {
        guard running, let request else { return }
        let frameCount = data.count / 2
        guard frameCount > 0,
              let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)) else { return }
        buffer.frameLength = AVAudioFrameCount(frameCount)
        data.withUnsafeBytes { raw in
            let int16s = raw.bindMemory(to: Int16.self)
            let floats = buffer.floatChannelData![0]
            for i in 0..<frameCount { floats[i] = Float(int16s[i]) / 32768.0 }
        }
        request.append(buffer)
    }

    private func restartTask() {
        guard running else { return }
        task?.cancel()
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
        request = req
        currentText = ""
        task = recognizer.recognitionTask(with: req) { [weak self] result, error in
            guard let self, self.running else { return }
            if let result {
                let text = result.bestTranscription.formattedString
                self.currentText = text
                self.lastPartialTime = Date()
                self.onPartial?(text)
                if result.isFinal { self.finishSentence() }
            } else if error != nil {
                self.restartTask()
            }
        }
    }

    private func finishSentence() {
        let text = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        currentText = ""
        if !text.isEmpty { onSentence?(text) }
        restartTask()
    }
}
