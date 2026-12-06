import Foundation
import Security

enum KeychainError: LocalizedError, Equatable, Sendable {
    case emptyValue
    case invalidData
    case verificationFailed
    case osStatus(operation: String, status: OSStatus)

    var errorDescription: String? {
        switch self {
        case .emptyValue:
            return "API key 不可為空。"
        case .invalidData:
            return "Keychain 讀取到的資料格式無效。"
        case .verificationFailed:
            return "Keychain 寫入後驗證失敗，未能讀回相符的 key。"
        case .osStatus(let operation, let status):
            let detail = SecCopyErrorMessageString(status, nil).map { $0 as String } ?? "未知錯誤"
            return "Keychain \(operation)失敗（OSStatus \(status)：\(detail)）"
        }
    }
}

/// Gemini API 金鑰存 Keychain，不寫進程式碼、不進 repo、不寫入日誌。
enum KeychainStore {
    private static let service = "com.will095614.LiveSub"
    private static let account = "gemini-api-key"

    private static var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    @discardableResult
    static func save(_ value: String) -> Result<Void, KeychainError> {
        guard !value.isEmpty else { return .failure(.emptyValue) }

        let data = Data(value.utf8)
        let query = baseQuery
        let attributesToUpdate: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]

        // 先嘗試就地更新，避免先刪後寫在寫入失敗時把既有 key 清掉。
        var status = SecItemUpdate(query as CFDictionary, attributesToUpdate as CFDictionary)
        if status == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(addQuery as CFDictionary, nil)
            if status == errSecDuplicateItem {
                status = SecItemUpdate(query as CFDictionary, attributesToUpdate as CFDictionary)
            }
            guard status == errSecSuccess else {
                return .failure(.osStatus(operation: "寫入", status: status))
            }
        } else if status != errSecSuccess {
            return .failure(.osStatus(operation: "更新", status: status))
        }

        // 寫入後立刻讀回驗證，確保已持久化且目前進程可讀取。
        switch loadResult() {
        case .success(let stored) where stored == value:
            return .success(())
        case .success:
            return .failure(.verificationFailed)
        case .failure(let error):
            return .failure(error)
        }
    }

    static func loadResult() -> Result<String?, KeychainError> {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return .success(nil)
        }
        guard status == errSecSuccess else {
            return .failure(.osStatus(operation: "讀取", status: status))
        }
        guard let data = item as? Data,
              let key = String(data: data, encoding: .utf8),
              !key.isEmpty else {
            return .failure(.invalidData)
        }
        return .success(key)
    }

    @discardableResult
    static func delete() -> Result<Void, KeychainError> {
        let status = SecItemDelete(baseQuery as CFDictionary)
        if status == errSecSuccess || status == errSecItemNotFound {
            return .success(())
        }
        return .failure(.osStatus(operation: "清除", status: status))
    }
}

enum GeminiError: LocalizedError, Sendable {
    case quotaExceeded(retryAfter: TimeInterval?)
    case invalidAPIKey(String?)
    case invalidModel(String?)
    case http(Int, String?)
    case badResponse

    var errorDescription: String? {
        switch self {
        case .quotaExceeded:
            return "Gemini 免費額度已達上限"
        case .invalidAPIKey(let detail):
            return detail ?? "Gemini API key 無效或無權限"
        case .invalidModel(let detail):
            return detail ?? "Gemini 模型名稱無效"
        case .http(let code, let detail):
            return detail.map { "HTTP \(code)：\($0)" } ?? "HTTP \(code)"
        case .badResponse:
            return "Gemini 回應格式異常"
        }
    }
}

enum GeminiModelOption: String, CaseIterable, Identifiable, Sendable {
    case flashLite35 = "gemini-3.5-flash-lite"
    case flashLite31 = "gemini-3.1-flash-lite"
    case custom = "custom"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .flashLite35:
            return "gemini-3.5-flash-lite"
        case .flashLite31:
            return "gemini-3.1-flash-lite"
        case .custom:
            return "自訂"
        }
    }

    static func resolveEffectiveModel(selectionRaw: String, customModel: String) -> String {
        let option = GeminiModelOption(rawValue: selectionRaw) ?? .flashLite35
        switch option {
        case .flashLite35:
            return GeminiModelOption.flashLite35.rawValue
        case .flashLite31:
            return GeminiModelOption.flashLite31.rawValue
        case .custom:
            return GeminiTranslator.sanitizedModel(customModel)
        }
    }
}

/// Gemini 批次翻譯：多句打包一次請求（省免費額度），帶前文當上下文，品質優先。
struct GeminiTranslator: Sendable {
    static let defaultModel = GeminiModelOption.flashLite35.rawValue

    private static let numberedSeparators: Set<Character> = [".", "．", "、", ")", "）", ":", "："]

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 20
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    private struct GenerateContentRequest: Encodable {
        struct Content: Encodable {
            struct Part: Encodable {
                let text: String
            }
            let parts: [Part]
        }
        struct GenerationConfig: Encodable {
            let temperature: Double
        }
        let contents: [Content]
        let generationConfig: GenerationConfig
    }

    private struct GenerateContentResponse: Decodable {
        struct Candidate: Decodable {
            struct Content: Decodable {
                struct Part: Decodable {
                    let text: String?
                    let thought: Bool?
                }
                let parts: [Part]?
            }
            let content: Content?
        }
        let candidates: [Candidate]?
    }

    private struct APIErrorResponse: Decodable {
        struct ErrorDetail: Decodable {
            let message: String?
        }
        let error: ErrorDetail?
    }

    var model: String = GeminiTranslator.defaultModel

    static func sanitizedModel(_ raw: String) -> String {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("models/") {
            cleaned.removeFirst("models/".count)
        }
        return cleaned.isEmpty ? defaultModel : cleaned
    }

    func translateBatch(
        sentences: [String],
        context: [String],
        sourceName: String,
        targetName: String,
        apiKey: String
    ) async throws -> [String] {
        guard !sentences.isEmpty else { return [] }

        var prompt = "你是即時字幕翻譯。把下面編號的\(sourceName)句子逐句翻成\(targetName)，口語自然、保留語氣。只輸出譯文，每句一行，格式「編號. 譯文」，不要任何說明。\n"
        if !context.isEmpty {
            prompt += "前文（僅供理解上下文，不要翻譯）：\n"
            for line in context {
                prompt += line.replacingOccurrences(of: "\n", with: " ") + "\n"
            }
        }
        prompt += "待翻譯：\n"
        for (i, s) in sentences.enumerated() {
            let singleLine = s.replacingOccurrences(of: "\n", with: " ")
            prompt += "\(i + 1). \(singleLine)\n"
        }

        let cleanModel = Self.sanitizedModel(model)
        guard let encodedModel = cleanModel.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(encodedModel):generateContent") else {
            throw GeminiError.invalidModel("無法解析模型名稱：\(cleanModel)")
        }

        let payload = GenerateContentRequest(
            contents: [.init(parts: [.init(text: prompt)])],
            generationConfig: .init(temperature: 0.2)
        )
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        request.httpBody = try JSONEncoder().encode(payload)
        request.timeoutInterval = 15

        let (data, response) = try await Self.session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw GeminiError.badResponse }

        if http.statusCode == 429 {
            let retryAfter = http.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
            AppLog.translation.notice("Gemini batch rate-limited (HTTP 429, model=\(cleanModel, privacy: .public))")
            throw GeminiError.quotaExceeded(retryAfter: retryAfter)
        }
        if http.statusCode != 200 {
            let detail = Self.extractErrorMessage(from: data)
            AppLog.translation.notice("Gemini batch HTTP \(http.statusCode) (model=\(cleanModel, privacy: .public))")
            switch http.statusCode {
            case 401, 403:
                throw GeminiError.invalidAPIKey(detail)
            case 404:
                throw GeminiError.invalidModel(detail)
            case 400 where detail?.localizedCaseInsensitiveContains("api key") == true:
                throw GeminiError.invalidAPIKey(detail)
            default:
                throw GeminiError.http(http.statusCode, detail)
            }
        }

        let decoded: GenerateContentResponse
        do {
            decoded = try JSONDecoder().decode(GenerateContentResponse.self, from: data)
        } catch {
            throw GeminiError.badResponse
        }

        guard let parts = decoded.candidates?.first?.content?.parts else {
            throw GeminiError.badResponse
        }

        // 過濾思考模型可能附帶的 thought part，只保留正式輸出文字
        let text = parts
            .filter { $0.thought != true }
            .compactMap(\.text)
            .joined()
        return Self.parseNumbered(text, expected: sentences.count)
    }

    private static func extractErrorMessage(from data: Data) -> String? {
        guard let decoded = try? JSONDecoder().decode(APIErrorResponse.self, from: data),
              let message = decoded.error?.message,
              !message.isEmpty else {
            return nil
        }
        return message
    }

    /// 解析「1. 譯文」逐行輸出；解析不到的行以空字串佔位，呼叫端再退回裝置端翻譯補上。
    static func parseNumbered(_ text: String, expected: Int) -> [String] {
        guard expected > 0 else { return [] }
        var result = [String](repeating: "", count: expected)
        var nonEmptyLines: [String] = []

        for rawLine in text.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            nonEmptyLines.append(trimmed)

            // 允許模型偶爾加上粗體或括號前綴（例如 "**1.** 譯文"、"[1] 譯文"）
            var idx = trimmed.startIndex
            while idx < trimmed.endIndex && (trimmed[idx] == "*" || trimmed[idx] == "_" || trimmed[idx] == "[") {
                idx = trimmed.index(after: idx)
            }
            let numStart = idx
            while idx < trimmed.endIndex && trimmed[idx].isASCII && trimmed[idx].isNumber {
                idx = trimmed.index(after: idx)
            }
            guard idx > numStart, let n = Int(trimmed[numStart..<idx]), n >= 1, n <= expected else {
                continue
            }
            while idx < trimmed.endIndex && (trimmed[idx] == "]" || trimmed[idx] == "*" || trimmed[idx] == "_") {
                idx = trimmed.index(after: idx)
            }
            guard idx < trimmed.endIndex, Self.numberedSeparators.contains(trimmed[idx]) else {
                continue
            }
            idx = trimmed.index(after: idx)
            while idx < trimmed.endIndex && (trimmed[idx] == "*" || trimmed[idx] == "_") {
                idx = trimmed.index(after: idx)
            }
            let translated = trimmed[idx...].trimmingCharacters(in: .whitespaces)
            if !translated.isEmpty {
                result[n - 1] = translated
            }
        }

        // 單句批次時，若模型直接輸出譯文未加「1. 」，仍採用該行避免浪費請求
        if expected == 1, result[0].isEmpty, nonEmptyLines.count == 1 {
            result[0] = nonEmptyLines[0]
        }

        return result
    }
}
