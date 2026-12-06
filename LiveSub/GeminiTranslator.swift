import Foundation
import Security

/// Gemini API 金鑰存 Keychain，不寫進程式碼、不進 repo。
enum KeychainStore {
    private static let service = "com.will095614.LiveSub"
    private static let account = "gemini-api-key"

    static func save(_ value: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(add as CFDictionary, nil)
    }

    static func load() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func delete() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

enum GeminiError: Error {
    case quotaExceeded
    case http(Int)
    case badResponse
}

/// Gemini 批次翻譯：多句打包一次請求（省免費額度），帶前文當上下文，品質優先。
struct GeminiTranslator {
    var model: String = "gemini-3.5-flash-lite"

    func translateBatch(sentences: [String], context: [String], sourceName: String, targetName: String, apiKey: String) async throws -> [String] {
        var prompt = "你是即時字幕翻譯。把下面編號的\(sourceName)句子逐句翻成\(targetName)，口語自然、保留語氣。只輸出譯文，每句一行，格式「編號. 譯文」，不要任何說明。\n"
        if !context.isEmpty {
            prompt += "前文（僅供理解上下文，不要翻譯）：\n" + context.joined(separator: "\n") + "\n"
        }
        prompt += "待翻譯：\n"
        for (i, s) in sentences.enumerated() { prompt += "\(i + 1). \(s)\n" }

        let body: [String: Any] = [
            "contents": [["parts": [["text": prompt]]]],
            "generationConfig": ["temperature": 0.2],
        ]
        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(model):generateContent") else {
            throw GeminiError.badResponse
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.timeoutInterval = 20

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw GeminiError.badResponse }
        if http.statusCode == 429 { throw GeminiError.quotaExceeded }
        guard http.statusCode == 200 else { throw GeminiError.http(http.statusCode) }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let candidates = json["candidates"] as? [[String: Any]],
              let content = candidates.first?["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]] else { throw GeminiError.badResponse }
        let text = parts.compactMap { $0["text"] as? String }.joined()
        return Self.parseNumbered(text, expected: sentences.count)
    }

    /// 解析「1. 譯文」逐行輸出；解析不到的行以空字串佔位，呼叫端再退回裝置端翻譯補上。
    static func parseNumbered(_ text: String, expected: Int) -> [String] {
        var result = [String](repeating: "", count: expected)
        for rawLine in text.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard let dot = line.firstIndex(of: ".") ?? line.firstIndex(of: "、") else { continue }
            let numPart = line[..<dot].trimmingCharacters(in: .whitespaces)
            guard let n = Int(numPart), n >= 1, n <= expected else { continue }
            result[n - 1] = line[line.index(after: dot)...].trimmingCharacters(in: .whitespaces)
        }
        return result
    }
}
