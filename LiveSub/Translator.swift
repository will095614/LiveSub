import Foundation
import Translation

/// 翻譯引擎：預設 Apple 裝置端即時翻譯；啟用 Gemini 模式後改批次送雲端（品質優先），
/// 撞到免費額度（429）或連線失敗時自動退回裝置端，不中斷字幕。
@MainActor
final class Translator: ObservableObject {
    @Published var session: TranslationSession?
    @Published var latestOriginal = ""
    @Published var latestTranslated = ""
    @Published var partialOriginal = ""
    @Published var statusMessage = ""

    // Gemini 模式設定（由 ContentView 在開始時寫入）
    var geminiEnabled = false
    var geminiModel = "gemini-3.5-flash-lite"
    var sourceName = "English"
    var targetName = "繁體中文"

    private var pending: [String] = []
    private var recentOriginals: [String] = []
    private var flushTask: Task<Void, Never>?
    private var quotaCooldownUntil: Date?

    private var geminiActive: Bool {
        guard geminiEnabled, KeychainStore.load() != nil else { return false }
        if let until = quotaCooldownUntil, Date() < until { return false }
        return true
    }

    func translateSentence(_ text: String) async {
        if geminiActive {
            pending.append(text)
            scheduleFlush()
            if pending.count >= 4 { await flushGemini() }
        } else {
            await translateWithApple(text)
        }
    }

    /// 停止時把還沒送出的句子用裝置端翻完，避免字幕遺失。
    func flushRemaining() async {
        flushTask?.cancel()
        let rest = pending
        pending = []
        for s in rest { await translateWithApple(s) }
    }

    private func scheduleFlush() {
        flushTask?.cancel()
        flushTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard !Task.isCancelled else { return }
            await self?.flushGemini()
        }
    }

    private func flushGemini() async {
        guard !pending.isEmpty else { return }
        let batch = pending
        pending = []
        guard let key = KeychainStore.load() else {
            for s in batch { await translateWithApple(s) }
            return
        }
        do {
            let translated = try await GeminiTranslator(model: geminiModel)
                .translateBatch(sentences: batch, context: recentOriginals, sourceName: sourceName, targetName: targetName, apiKey: key)
            // 解析失敗（空字串）的句子退回裝置端補上
            var filled: [String] = []
            for (i, t) in translated.enumerated() {
                if t.isEmpty {
                    filled.append(await appleTranslation(batch[i]) ?? batch[i])
                } else {
                    filled.append(t)
                }
            }
            latestOriginal = batch.joined(separator: " ")
            latestTranslated = filled.joined(separator: " ")
            statusMessage = ""
            recentOriginals = Array((recentOriginals + batch).suffix(3))
        } catch GeminiError.quotaExceeded {
            quotaCooldownUntil = Date().addingTimeInterval(600)
            statusMessage = "Gemini 免費額度暫時用完，已自動退回裝置端翻譯（10 分鐘後再試）"
            for s in batch { await translateWithApple(s) }
        } catch {
            quotaCooldownUntil = Date().addingTimeInterval(60)
            statusMessage = "Gemini 連線失敗，已退回裝置端翻譯（1 分鐘後再試）"
            for s in batch { await translateWithApple(s) }
        }
    }

    private func appleTranslation(_ text: String) async -> String? {
        guard let session else { return nil }
        return try? await session.translate(text).targetText
    }

    private func translateWithApple(_ text: String) async {
        latestOriginal = text
        guard let session else {
            latestTranslated = text
            statusMessage = "翻譯尚未就緒（語言包下載中？）"
            return
        }
        do {
            let response = try await session.translate(text)
            latestTranslated = response.targetText
            if !geminiEnabled { statusMessage = "" }
        } catch {
            latestTranslated = text
            statusMessage = "翻譯失敗：\(error.localizedDescription)"
        }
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
}
