import Foundation
import NaturalLanguage

// MARK: - Script Profile

/// 文字系統分布分析結果（純值型別，便於單元測試與跨槽位仲裁）。
struct ScriptProfile: Equatable, Sendable {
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

    /// 是否為純片假名（含片假名且無平假名、無漢字），常見於日文辨識器對英文／韓文的音譯。
    var isPureKatakana: Bool {
        katakanaCount > 0 && hiraganaCount == 0 && hanCount == 0
    }

    /// 是否為純漢字（含漢字且無假名、無拉丁字母、無韓文），在 `{en, ja, ko}` 中唯獨日文合法。
    var isKanjiOnly: Bool {
        hanCount > 0 && kanaCount == 0 && latinCount == 0 && hangulCount == 0
    }

    static func analyze(_ text: String) -> ScriptProfile {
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
            } else if (0x4E00...0x9FFF).contains(v)
                || (0x3400...0x4DBF).contains(v)
                || (0xF900...0xFAFF).contains(v) {
                han += 1
            } else if (0x0041...0x005A).contains(v)
                || (0x0061...0x007A).contains(v)
                || ((0x00C0...0x00FF).contains(v) && v != 0x00D7 && v != 0x00F7) {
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
}

// MARK: - Linguistic Evaluation & Snapshots

/// 單一候選文字經 `LinguisticScorer` 分析後的快取指標。
struct LinguisticMetrics: Equatable, Sendable {
    static let empty = LinguisticMetrics(
        trimmedText: "",
        scriptProfile: .empty,
        scriptValidity: 0.30,
        linguisticQuality: 0.0,
        normalizedUnits: 0.0,
        isTinyFragment: false,
        endsWithTerminalPunctuation: false,
        isPureFiller: false
    )

    let trimmedText: String
    let scriptProfile: ScriptProfile
    let scriptValidity: Double
    /// 基礎語言合理性分數（未套用純片假名高聲學信心例外上限前之值）。
    let linguisticQuality: Double
    let normalizedUnits: Double
    let isTinyFragment: Bool
    let endsWithTerminalPunctuation: Bool
    let isPureFiller: Bool

    /// 乘法腳本閘門：`0.25 + 0.75 * scriptValidity`（僅懲罰錯字體，不給予英文額外加分）。
    var scriptGate: Double {
        0.25 + 0.75 * scriptValidity
    }

    /// 考量日文純片假名上限（無高聲學信心時上限 0.55）後的有效語言合理性。
    func effectiveLinguisticQuality(languageCode: String, acousticConf: Double?) -> Double {
        if languageCode == "ja" && scriptProfile.isPureKatakana {
            if (acousticConf ?? 0.0) < 0.80 {
                return min(linguisticQuality, 0.55)
            }
        }
        return linguisticQuality
    }
}

/// 送入 `ArbitrationPolicy` 的單一語言候選快照（完全不依賴 `SFSpeechRecognizer`）。
struct CandidateSnapshot: Equatable, Sendable {
    let languageCode: String
    let localeID: String
    let text: String
    let metrics: LinguisticMetrics
    /// 經時長加權與可信比例過濾後的聲學信心（nil 表示無法取得可信信心）。
    let acousticConf: Double?
    /// 具備 `confidence > 0` 的分段權重佔比（供遙測與除錯觀察）。
    let scoredSegmentRatio: Double
    /// 結算時 `0 < confidence < 0.40` 的分段時長佔比。
    let lowConfDurationRatio: Double
    /// 局部前綴穩定度（滾動 EWMA；單次離線探測預設 0.80）。
    let partialStability: Double
    /// 距離現在多久前更新（秒；越小代表越新鮮）。
    let lastUpdateAge: TimeInterval
    let isFinal: Bool
    let supportsOnDevice: Bool
}

/// 單一候選經計分後的詳細分解（同時供決策與 `Arb[...]` 結構化遙測使用）。
struct ScoredCandidate: Equatable, Sendable {
    let snapshot: CandidateSnapshot
    let effectiveLinguisticQuality: Double
    let scriptGate: Double
    let relativeYield: Double
    let rawScore: Double
    let crossBonus: Double
    let stallPenalty: Double
    let lowConfPenalty: Double
    let totalScore: Double

    var languageCode: String { snapshot.languageCode }
    var localeID: String { snapshot.localeID }
    var text: String { snapshot.text }
    var acousticConf: Double? { snapshot.acousticConf }
    var scriptValidity: Double { snapshot.metrics.scriptValidity }
    var normalizedUnits: Double { snapshot.metrics.normalizedUnits }
    var partialStability: Double { snapshot.partialStability }
}

/// 仲裁決策上下文。
struct ArbitrationContext: Equatable, Sendable {
    let isFinal: Bool
    let activeLanguageCode: String?
    let lockedUtteranceLanguageCode: String?
    let utteranceAge: TimeInterval
    let speechDuration: TimeInterval
    let speechActiveInLast2s: TimeInterval
    let isProbeEvaluation: Bool

    init(
        isFinal: Bool,
        activeLanguageCode: String?,
        lockedUtteranceLanguageCode: String?,
        utteranceAge: TimeInterval,
        speechDuration: TimeInterval,
        speechActiveInLast2s: TimeInterval = 0,
        isProbeEvaluation: Bool = false
    ) {
        self.isFinal = isFinal
        self.activeLanguageCode = activeLanguageCode
        self.lockedUtteranceLanguageCode = lockedUtteranceLanguageCode
        self.utteranceAge = utteranceAge
        self.speechDuration = speechDuration
        self.speechActiveInLast2s = speechActiveInLast2s
        self.isProbeEvaluation = isProbeEvaluation
    }
}

enum ActiveLanguageUpdate: Equatable, Sendable {
    case unchanged
    case establish(String)
    case switchTo(String)

    var targetLanguageCode: String? {
        switch self {
        case .unchanged: return nil
        case .establish(let code), .switchTo(let code): return code
        }
    }
}

/// 仲裁決策結果。
struct ArbitrationDecision: Equatable, Sendable {
    let winner: ScoredCandidate?
    let shouldLockUtterance: Bool
    let shouldStopLosingSlots: Bool
    let activeLanguageUpdate: ActiveLanguageUpdate
    let reason: String
    let scoredCandidates: [ScoredCandidate]
}

// MARK: - Partial Stability Helper

/// 追蹤串流 partial 前綴保留率（扣除尾部 2 字或 1 詞，避免日文漢字轉換與韓文組字被誤判為震盪）。
struct PartialStabilityTracker: Equatable, Sendable {
    static let defaultStability: Double = 0.80
    static let ewmaAlpha: Double = 0.35

    private(set) var stability: Double = PartialStabilityTracker.defaultStability
    private(set) var updateCount: Int = 0
    private(set) var previousCoreText: String = ""

    mutating func reset() {
        stability = Self.defaultStability
        updateCount = 0
        previousCoreText = ""
    }

    @discardableResult
    mutating func recordPartial(_ text: String, languageCode: String) -> Double {
        updateCount += 1
        let normalizedFull = Self.normalizeFull(text, languageCode: languageCode)
        if !previousCoreText.isEmpty {
            let retention = Self.prefixRetention(priorCore: previousCoreText, currentFull: normalizedFull)
            stability = (1.0 - Self.ewmaAlpha) * stability + Self.ewmaAlpha * retention
        }
        let nextCore = Self.extractCore(text, languageCode: languageCode)
        if !nextCore.isEmpty {
            previousCoreText = nextCore
        }
        return stability
    }

    static func normalizeFull(_ text: String, languageCode: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if languageCode == "en" {
            return trimmed
                .lowercased()
                .split(whereSeparator: { $0.isWhitespace })
                .joined(separator: " ")
        }
        return String(trimmed.filter { !$0.isWhitespace })
    }

    static func extractCore(_ text: String, languageCode: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if languageCode == "en" {
            let words = trimmed.lowercased().split(whereSeparator: { $0.isWhitespace })
            guard words.count >= 2 else { return "" }
            return words.dropLast().joined(separator: " ")
        }
        let compact = Array(trimmed.filter { !$0.isWhitespace })
        guard compact.count >= 4 else { return "" }
        return String(compact.dropLast(2))
    }

    static func prefixRetention(priorCore: String, currentFull: String) -> Double {
        let a = Array(priorCore)
        guard !a.isEmpty else { return 1.0 }
        let b = Array(currentFull)
        let limit = min(a.count, b.count)
        var common = 0
        while common < limit && a[common] == b[common] {
            common += 1
        }
        return Double(common) / Double(a.count)
    }
}

// MARK: - Linguistic Scorer

/// 持有可重用 `NLLanguageRecognizer` 與 `NLTagger` 的語言合理性評分器。
/// 非執行緒安全：請僅於單一序列佇列（例如 `SpeechEngine.queue`）或獨立測試實例上存取。
final class LinguisticScorer {
    private static let autoLanguageConstraints: [NLLanguage] = [.english, .japanese, .korean]

    /// 英文口語填充詞／語氣詞（BGM 或非英語發音幻覺最常產生）。
    private static let enFillerWords: Set<String> = [
        "oh", "ah", "uh", "um", "hm", "hmm", "huh", "ha",
        "yeah", "yep", "nah", "hey", "yo", "whoa", "ooh",
        "mm", "mhm", "eh",
    ]

    /// 允許拉長母音／重複字元仍判定為填充詞的詞幹集合。
    private static let enElongatableFillers: Set<String> = [
        "oh", "ah", "uh", "um", "hm", "mm", "eh", "ha", "yo",
    ]

    /// 英文純助動詞與功能副詞（不計入實義內容詞 `contentWordRatio`）。
    private static let enAuxAndFunctionAdverbs: Set<String> = [
        "be", "am", "is", "are", "was", "were", "been", "being",
        "do", "does", "did", "done",
        "have", "has", "had",
        "can", "could", "will", "would", "shall", "should", "may", "might", "must",
        "not", "so", "too", "very", "just", "well", "then", "also", "even",
        "only", "still", "here", "there", "now", "up", "out", "off", "in", "on", "down", "away",
    ]

    /// 英文極高頻單音節輕動詞（常出現於 `en-US` 對韓／日語的幻覺串如 "I know you say oh come in"，給予降權）。
    private static let enLightVerbs: Set<String> = [
        "know", "knew", "say", "said", "see", "saw", "come", "came",
        "go", "going", "gonna", "wanna", "get", "got", "let", "put", "make", "made", "take", "took",
    ]

    /// 英文懸空收尾詞（句子停在冠詞／介系詞／連接詞／助動詞／填充詞上時扣分）。
    private static let enDanglingTailWords: Set<String> = [
        "the", "a", "an", "to", "of", "for", "with", "from", "at", "by",
        "and", "or", "but", "if", "because", "while",
        "my", "your", "our", "their", "his", "her", "its",
        "is", "are", "was", "were", "am", "be", "have", "has", "had",
        "can", "will", "would", "could", "should", "that", "this", "these", "those",
    ]

    /// 韓文多字節常見助詞與語尾。
    private static let koMultiCharEndings: [String] = [
        "습니다", "입니다", "합니다", "됩니다", "세요", "어요", "아요",
        "해요", "예요", "이에요", "에서", "으로", "하고", "는데", "지만",
        "니다", "까요", "나요", "네요", "군요", "거든요", "잖아요",
        "부터", "까지", "처럼", "보다", "한테", "에게", "께서", "이랑",
    ]

    /// 韓文單字節助詞與語尾（僅於 ≥2 音節的語節檢查，避免單音節雜訊如 "아 어 이 오" 誤判為合法文法）。
    private static let koSingleCharEndings: Set<Character> = [
        "은", "는", "이", "가", "을", "를", "에", "의", "도", "만", "로",
        "고", "서", "면", "요", "다", "까", "죠", "네", "지", "어", "아",
    ]

    /// 韓文純語氣／猶豫雜訊詞（不包含 "네" 等正常短回應）。
    private static let koHesitationFillers: Set<String> = [
        "아", "어", "음", "으", "에", "오", "우", "하", "허", "흐",
        "아아", "어어", "음음", "으음", "에에", "오오",
    ]

    /// 日文常見語尾與功能片段。
    private static let jaMultiCharGrammar: [String] = [
        "ます", "です", "ない", "てる", "した", "から", "けど",
        "って", "ので", "かも", "だよ", "だね", "ません", "でした",
        "ている", "ました", "ですね", "ですよ", "かな", "ましょう",
    ]

    /// 日文單假名助詞／助動詞。
    private static let jaSingleParticles: Set<Character> = [
        "は", "が", "を", "に", "で", "の", "と", "て", "た",
    ]

    /// 日文純猶豫／嘆詞雜訊。
    private static let jaHesitationFillers: Set<String> = [
        "あ", "あー", "え", "えー", "えっと", "あの", "あのー",
        "うーん", "お", "おー", "はー", "ふーん", "ん", "んー",
    ]

    private let nlRecognizer = NLLanguageRecognizer()
    private let lexicalTagger = NLTagger(tagSchemes: [.lexicalClass])

    func analyze(text rawText: String, expectedLanguage: String) -> LinguisticMetrics {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .empty }

        let script = ScriptProfile.analyze(trimmed)
        let endsTerminal = Self.endsWithTerminalPunctuation(trimmed)
        let tinyFragment = Self.isTinyFragment(
            compactCount: script.compactCharCount,
            endsWithTerminal: endsTerminal,
            languageCode: expectedLanguage
        )

        let latinStats = Self.analyzeEnglishWords(trimmed)
        let otherCompact = max(0, script.compactCharCount - script.totalLetters)
        let normalizedUnits = Double(script.hanCount) * 3.2
            + Double(script.kanaCount) * 2.0
            + Double(script.hangulSyllableCount) * 3.0
            + Double(script.hangulJamoCount) * 0.5
            + Double(latinStats.nonFillerLatinChars) * 1.0
            + Double(latinStats.fillerLatinChars) * 0.25
            + Double(otherCompact) * 0.5

        let scriptValidity = Self.computeScriptValidity(script: script, expectedLanguage: expectedLanguage)

        let (unconstrained, constrained) = detectLanguages(trimmed)
        let (quality, isPureFiller) = computeLinguisticQuality(
            text: trimmed,
            script: script,
            latinStats: latinStats,
            expectedLanguage: expectedLanguage,
            unconstrained: unconstrained,
            constrained: constrained
        )

        return LinguisticMetrics(
            trimmedText: trimmed,
            scriptProfile: script,
            scriptValidity: scriptValidity,
            linguisticQuality: quality,
            normalizedUnits: normalizedUnits,
            isTinyFragment: tinyFragment,
            endsWithTerminalPunctuation: endsTerminal,
            isPureFiller: isPureFiller
        )
    }

    // MARK: - Script Validity

    static func computeScriptValidity(script: ScriptProfile, expectedLanguage: String) -> Double {
        switch expectedLanguage {
        case "en":
            if script.kanaCount > 0 || script.hanCount > 0 || script.hangulCount > 0 {
                return max(0.08, script.latinRatio * 0.35)
            }
            if script.latinCount > 0 {
                return 1.0
            }
            return 0.30

        case "ko":
            if script.kanaCount > 0 {
                return 0.08
            }
            if script.hangulSyllableCount >= 2 {
                return min(1.0, 0.90 + 0.10 * script.hangulRatio)
            }
            if script.hangulSyllableCount == 1 {
                return 0.80
            }
            if script.hangulJamoCount > 0 {
                return 0.30
            }
            if script.latinCount > 0 {
                return 0.08
            }
            if script.hanCount > 0 {
                return 0.15
            }
            return 0.30

        case "ja":
            if script.hangulCount > 0 {
                return 0.08
            }
            if script.hiraganaCount > 0 {
                return 1.0
            }
            if script.hanCount >= 2 && script.kanaCount == 0 && script.latinCount == 0 {
                return 0.85
            }
            if script.hanCount == 1 && script.kanaCount == 0 && script.latinCount == 0 {
                return 0.72
            }
            if script.hanCount > 0 && script.katakanaCount > 0 {
                return 0.85
            }
            if script.hanCount > 0 && script.latinCount > 0 {
                return 0.75
            }
            if script.katakanaCount > 0 && script.hiraganaCount == 0 && script.hanCount == 0 {
                return script.latinCount == 0 ? 0.52 : 0.45
            }
            if script.latinCount > 0 {
                return 0.08
            }
            return 0.30

        default:
            return 1.0
        }
    }

    // MARK: - Language Hypotheses

    private func detectLanguages(_ text: String) -> (unconstrained: [NLLanguage: Double], constrained: [NLLanguage: Double]) {
        nlRecognizer.reset()
        nlRecognizer.languageConstraints = []
        nlRecognizer.processString(text)
        let unconstrained = nlRecognizer.languageHypotheses(withMaximum: 5)

        nlRecognizer.reset()
        nlRecognizer.languageConstraints = Self.autoLanguageConstraints
        nlRecognizer.processString(text)
        let constrained = nlRecognizer.languageHypotheses(withMaximum: 3)

        return (unconstrained, constrained)
    }

    // MARK: - Per-Language Linguistic Quality

    private func computeLinguisticQuality(
        text: String,
        script: ScriptProfile,
        latinStats: EnglishWordStats,
        expectedLanguage: String,
        unconstrained: [NLLanguage: Double],
        constrained: [NLLanguage: Double]
    ) -> (quality: Double, isPureFiller: Bool) {
        let unEn = unconstrained[.english] ?? 0
        let unJa = unconstrained[.japanese] ?? 0
        let unKo = unconstrained[.korean] ?? 0
        let cJa = constrained[.japanese] ?? 0
        let cKo = constrained[.korean] ?? 0

        switch expectedLanguage {
        case "en":
            return scoreEnglish(text: text, script: script, stats: latinStats, unEn: unEn)

        case "ko":
            return scoreKorean(text: text, script: script, unKo: unKo, cKo: cKo)

        case "ja":
            return scoreJapanese(text: text, script: script, unJa: unJa, cJa: cJa)

        default:
            return (1.0, false)
        }
    }

    private func scoreEnglish(
        text: String,
        script: ScriptProfile,
        stats: EnglishWordStats,
        unEn: Double
    ) -> (quality: Double, isPureFiller: Bool) {
        if script.kanaCount > 0 || script.hangulCount > 0 || script.hanCount > 0 {
            return (min(0.25, unEn * 0.25), false)
        }
        guard stats.totalWords > 0 else {
            return (0.30, false)
        }

        let fillerRatio = Double(stats.fillerWords) / Double(stats.totalWords)
        let shortWordRatio = Double(stats.shortWords) / Double(stats.totalWords)
        let avgWordLen = Double(stats.totalLatinLetters) / Double(stats.totalWords)
        let avgWordLenScore = Self.clamp((avgWordLen - 2.2) / 2.3, min: 0.0, max: 1.0)
        let isPureFiller = stats.fillerWords == stats.totalWords

        let contentWordRatio = computeEnglishContentWordRatio(text: text)
        let contentScore = Self.clamp(contentWordRatio / 0.45, min: 0.0, max: 1.0)

        let repPenalty = stats.repetitionPenalty
        let danglingTailPenalty = stats.danglingTailPenalty
        let structureScore = Self.clamp(
            1.0
                - 0.90 * fillerRatio
                - 0.60 * max(0.0, shortWordRatio - 0.30)
                - repPenalty
                - danglingTailPenalty,
            min: 0.0,
            max: 1.0
        )

        var quality = 0.30 * unEn
            + 0.35 * contentScore
            + 0.20 * structureScore
            + 0.15 * avgWordLenScore

        // 若為拉丁字母羅馬拼音（例如 "annyong haseyo"），無限制語言偵測極低時壓低分數，避免未知詞被標為名詞而誤得高分
        if script.latinCount >= 6 && unEn < 0.25 {
            quality = min(quality, 0.48)
        }
        if isPureFiller {
            quality = min(quality, 0.35)
        }
        return (Self.clamp(quality, min: 0.0, max: 1.0), isPureFiller)
    }

    private func computeEnglishContentWordRatio(text: String) -> Double {
        lexicalTagger.string = text
        let fullRange = text.startIndex..<text.endIndex
        lexicalTagger.setLanguage(.english, range: fullRange)

        var totalTokens = 0
        var weightedContent = 0.0

        lexicalTagger.enumerateTags(
            in: fullRange,
            unit: .word,
            scheme: .lexicalClass,
            options: [.omitWhitespace, .omitPunctuation, .omitOther]
        ) { tag, tokenRange in
            let token = String(text[tokenRange])
            let lower = token.lowercased()
            let letterCount = Self.latinLetterCount(in: lower)
            guard letterCount > 0 else { return true }
            totalTokens += 1

            guard letterCount >= 3,
                  !Self.isEnglishFiller(lower),
                  !Self.enAuxAndFunctionAdverbs.contains(lower) else {
                return true
            }

            if let tag {
                switch tag {
                case .noun, .adjective:
                    weightedContent += 1.0
                case .verb:
                    if Self.enLightVerbs.contains(lower) {
                        weightedContent += 0.35
                    } else {
                        weightedContent += 1.0
                    }
                case .adverb:
                    weightedContent += 1.0
                default:
                    break
                }
            }
            return true
        }

        guard totalTokens > 0 else { return 0.0 }
        return weightedContent / Double(totalTokens)
    }

    private func scoreKorean(
        text: String,
        script: ScriptProfile,
        unKo: Double,
        cKo: Double
    ) -> (quality: Double, isPureFiller: Bool) {
        if script.kanaCount > 0 {
            return (0.10, false)
        }
        if script.hangulCount == 0 {
            if script.latinCount > 0 || script.hanCount > 0 {
                return (0.15, false)
            }
            return (0.30, false)
        }
        if script.hangulSyllableCount == 0 {
            // 純子母音 Jamo
            return (0.30, false)
        }

        var nlKo = 0.55 * unKo + 0.45 * cKo
        if unKo == 0 && cKo == 0 && script.hangulSyllableCount > 0 && script.hangulRatio >= 0.99 {
            // 極短單音節純韓文（如「네」）若 NLLanguageRecognizer 無回傳假設，依唯一韓文音節腳本給中性偏高先驗
            nlKo = 0.85
        }

        let rawWords = text.split(whereSeparator: { $0.isWhitespace })
        var hangulWordCount = 0
        var totalSyllablesInHangulWords = 0
        var hasGrammarEnding = false
        var hesitationWordCount = 0

        for rawWord in rawWords {
            let cleaned = Self.stripEdgePunctuation(String(rawWord))
            guard !cleaned.isEmpty else { continue }
            let syllableCount = Self.hangulSyllableCount(in: cleaned)
            guard syllableCount > 0 else { continue }

            hangulWordCount += 1
            totalSyllablesInHangulWords += syllableCount

            if Self.koHesitationFillers.contains(cleaned) {
                hesitationWordCount += 1
            }

            if !hasGrammarEnding {
                if Self.koMultiCharEndings.contains(where: { cleaned.hasSuffix($0) && syllableCount >= $0.count }) {
                    hasGrammarEnding = true
                } else if syllableCount >= 2, let last = cleaned.last, Self.koSingleCharEndings.contains(last) {
                    hasGrammarEnding = true
                }
            }
        }

        let avgHangulPerWord = hangulWordCount > 0
            ? Double(totalSyllablesInHangulWords) / Double(hangulWordCount)
            : 1.0
        let eojeolScore = Self.clamp((avgHangulPerWord - 1.0) / 1.5, min: 0.0, max: 1.0)

        let grammarScore: Double
        if hasGrammarEnding {
            grammarScore = 0.95
        } else if script.hangulSyllableCount < 4 {
            grammarScore = 0.65
        } else if script.hangulSyllableCount >= 8 && rawWords.count <= 1 {
            grammarScore = 0.40
        } else {
            grammarScore = 0.62
        }

        let hesitationRatio = hangulWordCount > 0
            ? Double(hesitationWordCount) / Double(hangulWordCount)
            : 0.0
        let fillerPenalty = hesitationRatio >= 0.50 ? (hesitationRatio - 0.35) * 0.55 : 0.0
        let isPureFiller = hangulWordCount > 0 && hesitationWordCount == hangulWordCount

        var quality = 0.35 * nlKo + 0.35 * eojeolScore + 0.30 * grammarScore - fillerPenalty
        if isPureFiller {
            quality = min(quality, 0.35)
        }
        return (Self.clamp(quality, min: 0.0, max: 1.0), isPureFiller)
    }

    private func scoreJapanese(
        text: String,
        script: ScriptProfile,
        unJa: Double,
        cJa: Double
    ) -> (quality: Double, isPureFiller: Bool) {
        if script.hangulCount > 0 {
            return (0.10, false)
        }
        if script.latinCount > 0 && script.kanaCount == 0 && script.hanCount == 0 {
            return (0.12, false)
        }
        if script.totalLetters == 0 {
            return (0.30, false)
        }

        let compact = Self.stripEdgePunctuation(String(text.filter { !$0.isWhitespace }))
        if Self.jaHesitationFillers.contains(compact) {
            return (0.32, true)
        }

        // 純漢字（如「放送開始」「大丈夫」「東京」）：忽略把漢字誤判為中文的 unJa，改採受限 cJa。
        if script.isKanjiOnly {
            let effectiveCJa = max(cJa, script.hanCount >= 2 ? 0.82 : 0.70)
            let quality = 0.55 * effectiveCJa + 0.45 * 0.72
            return (Self.clamp(quality, min: 0.0, max: 1.0), false)
        }

        var nlJa = 0.55 * unJa + 0.45 * cJa
        if unJa == 0 && cJa == 0 && script.hiraganaCount > 0 && (script.kanaCount + script.hanCount) == script.totalLetters {
            nlJa = 0.85
        }

        // 純片假名（未套用高聲學信心上限前先算基礎值；effectiveLinguisticQuality 會依 acousticConf 決定是否封頂 0.55）。
        if script.isPureKatakana {
            let lenFactor = Self.clamp(Double(script.katakanaCount) / 6.0, min: 0.45, max: 0.85)
            let base = 0.55 * max(nlJa, cJa * 0.85) + 0.45 * lenFactor
            return (Self.clamp(base, min: 0.0, max: 0.82), false)
        }

        // 含平假名或漢字+片假名之正常日文
        let scriptMixScore: Double
        if script.hiraganaCount > 0 && script.hanCount > 0 {
            scriptMixScore = 1.0
        } else if script.hiraganaCount > 0 && script.katakanaCount > 0 {
            scriptMixScore = 0.92
        } else if script.hanCount > 0 && script.katakanaCount > 0 {
            scriptMixScore = 0.85
        } else if script.hiraganaCount >= 4 {
            scriptMixScore = 0.82
        } else {
            scriptMixScore = 0.72
        }

        let hasMultiGrammar = Self.jaMultiCharGrammar.contains { text.contains($0) }
        let hasParticle = script.hiraganaCount >= 2 && text.contains { Self.jaSingleParticles.contains($0) }
        let grammarScore: Double
        if hasMultiGrammar || hasParticle {
            grammarScore = 0.95
        } else if (script.hiraganaCount + script.hanCount) <= 4 {
            grammarScore = 0.68
        } else {
            grammarScore = 0.55
        }

        let quality = 0.40 * nlJa + 0.35 * scriptMixScore + 0.25 * grammarScore
        return (Self.clamp(quality, min: 0.0, max: 1.0), false)
    }

    // MARK: - Word & Text Helpers

    private struct EnglishWordStats {
        let totalWords: Int
        let fillerWords: Int
        let shortWords: Int
        let totalLatinLetters: Int
        let fillerLatinChars: Int
        let nonFillerLatinChars: Int
        let repetitionPenalty: Double
        let danglingTailPenalty: Double
    }

    private static func analyzeEnglishWords(_ text: String) -> EnglishWordStats {
        var words: [String] = []
        var current = ""

        for ch in text {
            if isLatinLetter(ch) || (ch == "'" && !current.isEmpty) {
                current.append(ch)
            } else if !current.isEmpty {
                let cleaned = current.trimmingCharacters(in: CharacterSet(charactersIn: "'")).lowercased()
                if !cleaned.isEmpty {
                    words.append(cleaned)
                }
                current.removeAll(keepingCapacity: true)
            }
        }
        if !current.isEmpty {
            let cleaned = current.trimmingCharacters(in: CharacterSet(charactersIn: "'")).lowercased()
            if !cleaned.isEmpty {
                words.append(cleaned)
            }
        }

        guard !words.isEmpty else {
            return EnglishWordStats(
                totalWords: 0,
                fillerWords: 0,
                shortWords: 0,
                totalLatinLetters: 0,
                fillerLatinChars: 0,
                nonFillerLatinChars: 0,
                repetitionPenalty: 0,
                danglingTailPenalty: 0
            )
        }

        var fillerWords = 0
        var shortWords = 0
        var totalLatin = 0
        var fillerLatin = 0
        var nonFillerLatin = 0
        var consecutiveRepeats = 0

        for i in 0..<words.count {
            let w = words[i]
            let letterLen = latinLetterCount(in: w)
            totalLatin += letterLen
            if letterLen <= 2 {
                shortWords += 1
            }
            if isEnglishFiller(w) {
                fillerWords += 1
                fillerLatin += letterLen
            } else {
                nonFillerLatin += letterLen
            }
            if i > 0 && words[i] == words[i - 1] {
                consecutiveRepeats += 1
            }
        }

        var repPenalty = 0.0
        if words.count >= 2 && consecutiveRepeats > 0 {
            repPenalty += 0.50 * Double(consecutiveRepeats) / Double(words.count - 1)
        }
        if words.count >= 5 {
            let uniqueRatio = Double(Set(words).count) / Double(words.count)
            if uniqueRatio < 0.55 {
                repPenalty += (0.55 - uniqueRatio) * 0.80
            }
        }
        repPenalty = min(0.45, repPenalty)

        var danglingTailPenalty = 0.0
        if words.count >= 3, let last = words.last {
            if enDanglingTailWords.contains(last) || isEnglishFiller(last) {
                danglingTailPenalty = 0.18
            }
        }

        return EnglishWordStats(
            totalWords: words.count,
            fillerWords: fillerWords,
            shortWords: shortWords,
            totalLatinLetters: totalLatin,
            fillerLatinChars: fillerLatin,
            nonFillerLatinChars: nonFillerLatin,
            repetitionPenalty: repPenalty,
            danglingTailPenalty: danglingTailPenalty
        )
    }

    static func isEnglishFiller(_ lowerWord: String) -> Bool {
        if enFillerWords.contains(lowerWord) {
            return true
        }
        // 處理拉長音（如 "ohh", "aah", "umm", "hmmm", "mmm"）
        var collapsed = ""
        var prev: Character?
        for ch in lowerWord {
            if ch != prev {
                collapsed.append(ch)
                prev = ch
            }
        }
        if enElongatableFillers.contains(collapsed) {
            return true
        }
        if collapsed == "m" && lowerWord.count >= 2 {
            return true
        }
        return false
    }

    private static func isLatinLetter(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else {
            return false
        }
        let v = scalar.value
        return (0x0041...0x005A).contains(v)
            || (0x0061...0x007A).contains(v)
            || ((0x00C0...0x00FF).contains(v) && v != 0x00D7 && v != 0x00F7)
    }

    private static func latinLetterCount(in text: String) -> Int {
        var count = 0
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0x0041...0x005A).contains(v)
                || (0x0061...0x007A).contains(v)
                || ((0x00C0...0x00FF).contains(v) && v != 0x00D7 && v != 0x00F7) {
                count += 1
            }
        }
        return count
    }

    private static func hangulSyllableCount(in text: String) -> Int {
        var count = 0
        for scalar in text.unicodeScalars {
            if (0xAC00...0xD7AF).contains(scalar.value) {
                count += 1
            }
        }
        return count
    }

    private static func stripEdgePunctuation(_ word: String) -> String {
        word.trimmingCharacters(in: .punctuationCharacters.union(.symbols))
    }

    static func isTinyFragment(compactCount: Int, endsWithTerminal: Bool, languageCode: String) -> Bool {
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

    static func endsWithTerminalPunctuation(_ text: String) -> Bool {
        guard let last = text.last else { return false }
        return last == "." || last == "!" || last == "?" || last == "。" || last == "！" || last == "？"
    }

    static func clamp(_ value: Double, min lower: Double, max upper: Double) -> Double {
        Swift.min(upper, Swift.max(lower, value))
    }
}

// MARK: - Arbitration Policy

/// 實作權重正規化計分、條件式黏著切換（`Q_healthy`）、短句保護、`isFinal` 鎖定覆寫與 BGM 雜訊抑制。
enum ArbitrationPolicy {
    // 健康現任門檻（Q_healthy）
    static let healthyMinTotalScore: Double = 0.64
    static let healthyMinLinguisticQuality: Double = 0.60
    static let healthyMinAcousticConf: Double = 0.58

    // 切換領先門檻
    static let healthySwitchMarginFinal: Double = 0.15
    static let healthySwitchMarginMid: Double = 0.20
    static let unhealthySwitchMarginFinal: Double = 0.03
    static let unhealthySwitchMarginMid: Double = 0.06
    static let unhealthyMinChallengerScore: Double = 0.56
    static let collapsedMinChallengerScore: Double = 0.52

    // undecided 鎖定與建立門檻
    static let undecidedHoldMinSpeech: TimeInterval = 0.80
    static let undecidedHoldMinWall: TimeInterval = 1.20
    static let undecidedLockMinSpeech: TimeInterval = 1.60
    static let undecidedLockMinWall: TimeInterval = 2.20
    static let undecidedLockMinScore: Double = 0.68
    static let undecidedLockMinMargin: Double = 0.16
    static let undecidedLockMinLQ: Double = 0.65

    static let establishMinSpeech: TimeInterval = 1.20
    static let establishMinUnits: Double = 8.0
    static let establishMinScore: Double = 0.62
    static let establishMinLQ: Double = 0.58
    static let establishMinMargin: Double = 0.10

    // isFinal 鎖定覆寫門檻
    static let finalLockOverrideMinMargin: Double = 0.10

    // 短句保護
    static let shortUtteranceMinSpeech: TimeInterval = 1.20
    static let shortUtteranceMinUnits: Double = 8.0

    // 雜訊／BGM 抑制
    static let noiseSuppressMaxScore: Double = 0.42
    static let noiseSuppressMaxConf: Double = 0.28

    static func isHealthy(_ candidate: ScoredCandidate) -> Bool {
        candidate.totalScore >= healthyMinTotalScore
            && candidate.effectiveLinguisticQuality >= healthyMinLinguisticQuality
            && (candidate.acousticConf ?? 0.70) >= healthyMinAcousticConf
            && candidate.scriptValidity >= 0.50
    }

    static func isSeverelyCollapsed(_ candidate: ScoredCandidate) -> Bool {
        candidate.effectiveLinguisticQuality < 0.42 || candidate.scriptValidity < 0.30
    }

    static func isShortUtterance(speechDuration: TimeInterval, units: Double) -> Bool {
        speechDuration < shortUtteranceMinSpeech || units < shortUtteranceMinUnits
    }

    /// 對一組候選快照執行權重正規化計分，並依 `totalScore` 降冪排序。
    static func scoreCandidates(
        _ candidates: [CandidateSnapshot],
        speechActiveInLast2s: TimeInterval
    ) -> [ScoredCandidate] {
        guard !candidates.isEmpty else { return [] }

        let maxUnits = candidates.map(\.metrics.normalizedUnits).max() ?? 0.0
        let minUpdateAge = candidates.map(\.lastUpdateAge).min() ?? 0.0

        let nonEnglishPureLatinCount = candidates.filter { c in
            c.languageCode != "en"
                && c.metrics.scriptProfile.latinCount >= 5
                && c.metrics.scriptProfile.latinRatio >= 0.85
                && c.metrics.scriptProfile.kanaCount == 0
                && c.metrics.scriptProfile.hangulCount == 0
        }.count

        let allHaveAcoustic = candidates.allSatisfy { $0.acousticConf != nil }
        let noneHaveAcoustic = candidates.allSatisfy { $0.acousticConf == nil }
        let isAsymmetric = !allHaveAcoustic && !noneHaveAcoustic

        var scored: [ScoredCandidate] = []
        scored.reserveCapacity(candidates.count)

        for candidate in candidates {
            let units = candidate.metrics.normalizedUnits
            let relativeYield = min(1.0, units / max(6.0, maxUnits))
            let lq = candidate.metrics.effectiveLinguisticQuality(
                languageCode: candidate.languageCode,
                acousticConf: candidate.acousticConf
            )
            let stability = LinguisticScorer.clamp(candidate.partialStability, min: 0.0, max: 1.0)
            let scriptGate = candidate.metrics.scriptGate

            let raw: Double
            if allHaveAcoustic, let conf = candidate.acousticConf {
                raw = 0.42 * conf + 0.33 * lq + 0.13 * stability + 0.12 * relativeYield
            } else if noneHaveAcoustic {
                raw = 0.52 * lq + 0.26 * stability + 0.22 * relativeYield
            } else {
                // 非對稱（部分候選有聲學信心、部分為 nil）：先用無信心公式取得基準，再對有信心者套用有界調整 [-0.10, +0.08]
                let base = 0.52 * lq + 0.26 * stability + 0.22 * relativeYield
                if isAsymmetric, let conf = candidate.acousticConf {
                    let adj = LinguisticScorer.clamp((conf - 0.65) * 0.25, min: -0.10, max: 0.08)
                    raw = LinguisticScorer.clamp(base + adj, min: 0.0, max: 1.0)
                } else {
                    raw = base
                }
            }

            let crossBonus: Double
            if candidate.languageCode == "en"
                && nonEnglishPureLatinCount > 0
                && lq >= 0.58
                && candidate.metrics.scriptValidity >= 0.80 {
                crossBonus = nonEnglishPureLatinCount >= 2 ? 0.12 : 0.08
            } else {
                crossBonus = 0.0
            }

            let stallAgeDelta = candidate.lastUpdateAge - minUpdateAge
            let stallPenalty: Double = (speechActiveInLast2s >= 1.0
                && stallAgeDelta > 1.5
                && relativeYield < 0.65) ? 0.15 : 0.0

            let lowConfPenalty: Double = (candidate.isFinal
                && candidate.acousticConf != nil
                && candidate.lowConfDurationRatio > 0.40) ? 0.08 : 0.0

            let total = max(0.0, raw * scriptGate + crossBonus - stallPenalty - lowConfPenalty)

            scored.append(ScoredCandidate(
                snapshot: candidate,
                effectiveLinguisticQuality: lq,
                scriptGate: scriptGate,
                relativeYield: relativeYield,
                rawScore: raw,
                crossBonus: crossBonus,
                stallPenalty: stallPenalty,
                lowConfPenalty: lowConfPenalty,
                totalScore: total
            ))
        }

        return scored.sorted { lhs, rhs in
            if abs(lhs.totalScore - rhs.totalScore) > 1e-9 {
                return lhs.totalScore > rhs.totalScore
            }
            if abs(lhs.effectiveLinguisticQuality - rhs.effectiveLinguisticQuality) > 1e-9 {
                return lhs.effectiveLinguisticQuality > rhs.effectiveLinguisticQuality
            }
            return lhs.normalizedUnits > rhs.normalizedUnits
        }
    }

    /// 根據當前上下文與候選快照做出完整仲裁決策。
    static func decide(
        candidates: [CandidateSnapshot],
        context: ArbitrationContext
    ) -> ArbitrationDecision {
        let scored = scoreCandidates(candidates, speechActiveInLast2s: context.speechActiveInLast2s)
        guard let best = scored.first else {
            return ArbitrationDecision(
                winner: nil,
                shouldLockUtterance: false,
                shouldStopLosingSlots: false,
                activeLanguageUpdate: .unchanged,
                reason: "empty",
                scoredCandidates: []
            )
        }

        let runnerUp = scored.count >= 2 ? scored[1] : nil
        let marginOverSecond = runnerUp.map { best.totalScore - $0.totalScore } ?? 1.0

        // 0. 結算時雜訊／BGM／純語氣填充抑制
        if context.isFinal {
            let allNoise = scored.allSatisfy { c in
                let lowScoreOrConf = (c.totalScore < noiseSuppressMaxScore)
                    || (c.acousticConf != nil && c.acousticConf! < noiseSuppressMaxConf)
                let tinyOrFiller = (c.normalizedUnits < shortUtteranceMinUnits)
                    || c.snapshot.metrics.isPureFiller
                    || c.effectiveLinguisticQuality <= 0.35
                return lowScoreOrConf && tinyOrFiller
            }
            if allNoise {
                return ArbitrationDecision(
                    winner: nil,
                    shouldLockUtterance: false,
                    shouldStopLosingSlots: false,
                    activeLanguageUpdate: .unchanged,
                    reason: "noise_suppressed",
                    scoredCandidates: scored
                )
            }
        }

        // 1. 單句鎖定（含修復後的 isFinal 鎖定覆寫逃生門）
        if let lockedCode = context.lockedUtteranceLanguageCode,
           let locked = scored.first(where: { $0.languageCode == lockedCode }) {
            if !context.isFinal && !context.isProbeEvaluation {
                return ArbitrationDecision(
                    winner: locked,
                    shouldLockUtterance: true,
                    shouldStopLosingSlots: false,
                    activeLanguageUpdate: .unchanged,
                    reason: "locked_hold",
                    scoredCandidates: scored
                )
            }

            if !isHealthy(locked),
               let challenger = scored.first(where: { $0.languageCode != lockedCode }) {
                let minChallengerScore = isSeverelyCollapsed(locked)
                    ? collapsedMinChallengerScore
                    : unhealthyMinChallengerScore
                let diff = challenger.totalScore - locked.totalScore
                if diff >= finalLockOverrideMinMargin
                    && challenger.totalScore >= minChallengerScore
                    && challenger.scriptValidity >= 0.50 {
                    let shortGuard = isShortUtterance(
                        speechDuration: context.speechDuration,
                        units: challenger.normalizedUnits
                    )
                    let allowUpdate = !shortGuard || locked.scriptValidity < 0.30
                    let update: ActiveLanguageUpdate = allowUpdate
                        ? (context.activeLanguageCode == nil
                            ? .establish(challenger.languageCode)
                            : .switchTo(challenger.languageCode))
                        : .unchanged
                    return ArbitrationDecision(
                        winner: challenger,
                        shouldLockUtterance: true,
                        shouldStopLosingSlots: false,
                        activeLanguageUpdate: update,
                        reason: allowUpdate ? "final_lock_override" : "final_lock_override_short",
                        scoredCandidates: scored
                    )
                }
            }

            // 鎖定語言勝出：若原本在 undecided，結算時依建立門檻決定是否轉入 steady
            var update: ActiveLanguageUpdate = .unchanged
            if context.isFinal && context.activeLanguageCode == nil {
                let lockedRunnerUp = scored.first(where: { $0.languageCode != lockedCode })
                let lockedMargin = lockedRunnerUp.map { locked.totalScore - $0.totalScore } ?? 1.0
                if meetsEstablishmentGate(
                    candidate: locked,
                    margin: lockedMargin,
                    speechDuration: context.speechDuration,
                    utteranceAge: context.utteranceAge
                ) {
                    update = .establish(locked.languageCode)
                }
            }
            return ArbitrationDecision(
                winner: locked,
                shouldLockUtterance: true,
                shouldStopLosingSlots: false,
                activeLanguageUpdate: update,
                reason: update == .unchanged ? "locked_final" : "locked_establish",
                scoredCandidates: scored
            )
        }

        // 2. 未定狀態（undecided：activeLanguageCode == nil）
        guard let incumbentCode = context.activeLanguageCode else {
            if !context.isFinal && !context.isProbeEvaluation {
                if context.speechDuration < undecidedHoldMinSpeech && context.utteranceAge < undecidedHoldMinWall {
                    return ArbitrationDecision(
                        winner: nil,
                        shouldLockUtterance: false,
                        shouldStopLosingSlots: false,
                        activeLanguageUpdate: .unchanged,
                        reason: "undecided_hold",
                        scoredCandidates: scored
                    )
                }
                if best.totalScore < noiseSuppressMaxScore && (best.snapshot.metrics.isPureFiller || best.effectiveLinguisticQuality <= 0.35) {
                    return ArbitrationDecision(
                        winner: nil,
                        shouldLockUtterance: false,
                        shouldStopLosingSlots: false,
                        activeLanguageUpdate: .unchanged,
                        reason: "undecided_noise_hold",
                        scoredCandidates: scored
                    )
                }

                let readyToLock = (context.speechDuration >= undecidedLockMinSpeech || context.utteranceAge >= undecidedLockMinWall)
                    && best.totalScore >= undecidedLockMinScore
                    && marginOverSecond >= undecidedLockMinMargin
                    && best.effectiveLinguisticQuality >= undecidedLockMinLQ
                    && best.normalizedUnits >= establishMinUnits
                return ArbitrationDecision(
                    winner: best,
                    shouldLockUtterance: readyToLock,
                    shouldStopLosingSlots: readyToLock,
                    activeLanguageUpdate: .unchanged,
                    reason: readyToLock ? "undecided_lock" : "undecided_partial",
                    scoredCandidates: scored
                )
            }

            let canEstablish = meetsEstablishmentGate(
                candidate: best,
                margin: marginOverSecond,
                speechDuration: context.speechDuration,
                utteranceAge: context.utteranceAge
            )
            return ArbitrationDecision(
                winner: best,
                shouldLockUtterance: canEstablish,
                shouldStopLosingSlots: canEstablish,
                activeLanguageUpdate: canEstablish ? .establish(best.languageCode) : .unchanged,
                reason: canEstablish ? "undecided_establish" : "undecided_stay",
                scoredCandidates: scored
            )
        }

        let incumbent = scored.first { $0.languageCode == incumbentCode }
        let bestChallenger = scored.first { $0.languageCode != incumbentCode }

        // 3. 現任語言在本句完全無輸出
        guard let inc = incumbent else {
            guard let chall = bestChallenger else {
                return ArbitrationDecision(
                    winner: nil,
                    shouldLockUtterance: false,
                    shouldStopLosingSlots: false,
                    activeLanguageUpdate: .unchanged,
                    reason: "inc_missing",
                    scoredCandidates: scored
                )
            }

            if context.isFinal || context.isProbeEvaluation {
                let strongEnough = chall.totalScore >= collapsedMinChallengerScore
                    && chall.effectiveLinguisticQuality >= 0.52
                    && chall.scriptValidity >= 0.50
                let allowFlip = strongEnough
                    && (!isShortUtterance(speechDuration: context.speechDuration, units: chall.normalizedUnits)
                        || (context.speechDuration >= 1.0 && chall.normalizedUnits >= 6.0))
                return ArbitrationDecision(
                    winner: chall,
                    shouldLockUtterance: strongEnough,
                    shouldStopLosingSlots: false,
                    activeLanguageUpdate: allowFlip ? .switchTo(chall.languageCode) : .unchanged,
                    reason: allowFlip ? "inc_silent_switch" : (strongEnough ? "inc_silent_short" : "inc_silent_weak"),
                    scoredCandidates: scored
                )
            }

            if context.utteranceAge >= 0.80
                && chall.totalScore >= 0.62
                && chall.effectiveLinguisticQuality >= 0.58
                && chall.normalizedUnits >= establishMinUnits {
                return ArbitrationDecision(
                    winner: chall,
                    shouldLockUtterance: false,
                    shouldStopLosingSlots: false,
                    activeLanguageUpdate: .unchanged,
                    reason: "inc_silent_partial",
                    scoredCandidates: scored
                )
            }
            return ArbitrationDecision(
                winner: nil,
                shouldLockUtterance: false,
                shouldStopLosingSlots: false,
                activeLanguageUpdate: .unchanged,
                reason: "inc_silent_wait",
                scoredCandidates: scored
            )
        }

        // 4. 僅現任語言有輸出（steady 單路正常路徑）
        guard let chall = bestChallenger else {
            return ArbitrationDecision(
                winner: inc,
                shouldLockUtterance: context.isFinal,
                shouldStopLosingSlots: false,
                activeLanguageUpdate: .unchanged,
                reason: context.isFinal ? "inc_only_final" : "inc_only_partial",
                scoredCandidates: scored
            )
        }

        // 5. 現任與挑戰者皆有輸出：條件式黏著切換（Conditional Stickiness）
        let incHealthy = isHealthy(inc)
        let incCollapsed = isSeverelyCollapsed(inc)
        let scoreDiff = chall.totalScore - inc.totalScore

        let shouldSwitch: Bool
        let switchReasonBase: String
        if incCollapsed {
            shouldSwitch = scoreDiff >= 0.0
                && chall.totalScore >= collapsedMinChallengerScore
                && chall.scriptValidity >= 0.50
            switchReasonBase = "switch_inc_collapsed"
        } else if !incHealthy {
            let reqMargin = context.isFinal ? unhealthySwitchMarginFinal : unhealthySwitchMarginMid
            shouldSwitch = scoreDiff >= reqMargin
                && chall.totalScore >= unhealthyMinChallengerScore
                && chall.scriptValidity >= 0.50
            switchReasonBase = "switch_inc_unhealthy"
        } else {
            let reqMargin = context.isFinal ? healthySwitchMarginFinal : healthySwitchMarginMid
            shouldSwitch = scoreDiff >= reqMargin
                && chall.totalScore >= 0.62
                && chall.effectiveLinguisticQuality >= 0.58
                && chall.scriptValidity >= 0.70
            switchReasonBase = "switch_healthy_margin"
        }

        if shouldSwitch {
            let isShort = isShortUtterance(
                speechDuration: context.speechDuration,
                units: chall.normalizedUnits
            )
            let allowFlip = !isShort || inc.scriptValidity < 0.30
            let canCommitActive = allowFlip && (context.isFinal || context.isProbeEvaluation || chall.normalizedUnits >= 10.0)
            return ArbitrationDecision(
                winner: chall,
                shouldLockUtterance: context.isFinal || context.isProbeEvaluation,
                shouldStopLosingSlots: false,
                activeLanguageUpdate: canCommitActive ? .switchTo(chall.languageCode) : .unchanged,
                reason: canCommitActive ? switchReasonBase : "\(switchReasonBase)_short",
                scoredCandidates: scored
            )
        }

        let incLeadsCleanly = incHealthy
            && (context.speechDuration >= undecidedLockMinSpeech || context.utteranceAge >= undecidedLockMinWall)
            && (inc.totalScore - chall.totalScore) >= 0.10
        return ArbitrationDecision(
            winner: inc,
            shouldLockUtterance: context.isFinal || incLeadsCleanly,
            shouldStopLosingSlots: false,
            activeLanguageUpdate: .unchanged,
            reason: incHealthy ? "keep_healthy" : "keep_unhealthy_no_better",
            scoredCandidates: scored
        )
    }

    private static func meetsEstablishmentGate(
        candidate: ScoredCandidate,
        margin: Double,
        speechDuration: TimeInterval,
        utteranceAge: TimeInterval
    ) -> Bool {
        let sufficientSpeech = speechDuration >= establishMinSpeech
            || (utteranceAge >= 1.80 && candidate.normalizedUnits >= 20.0 && candidate.effectiveLinguisticQuality >= 0.75)
        return sufficientSpeech
            && candidate.normalizedUnits >= establishMinUnits
            && candidate.totalScore >= establishMinScore
            && candidate.effectiveLinguisticQuality >= establishMinLQ
            && margin >= establishMinMargin
    }

    // MARK: - Structured Telemetry Formatting

    /// 產生單行精簡仲裁遙測（所有數值為公開資訊，不含原文內容）。
    static func formatTelemetryBreakdown(_ scored: [ScoredCandidate]) -> String {
        scored.map { c in
            let onDev = c.snapshot.supportsOnDevice ? "T" : "F"
            let units = Int(c.normalizedUnits.rounded())
            let confStr = c.acousticConf.map { fmt2($0) } ?? "nil"
            let srStr = fmt2(c.snapshot.scoredSegmentRatio)
            let lqStr = fmt2(c.effectiveLinguisticQuality)
            let stStr = fmt2(c.partialStability)
            let sgStr = fmt2(c.scriptGate)
            let totStr = fmt2(c.totalScore)
            return "\(c.languageCode)(onDev=\(onDev),u=\(units),conf=\(confStr),sr=\(srStr),lq=\(lqStr),st=\(stStr),sg=\(sgStr),tot=\(totStr))"
        }.joined(separator: " ")
    }

    private static func fmt2(_ value: Double) -> String {
        String(format: "%.2f", value)
    }

    /// 產生截斷至 24 字元的原文摘要（僅供 `.private` 或 `#if DEBUG` 除錯遙測使用）。
    static func formatPrivateSnippets(_ scored: [ScoredCandidate]) -> String {
        scored.map { c in
            let clean = c.text.replacingOccurrences(of: "\n", with: " ")
            let prefix = clean.count > 24 ? String(clean.prefix(24)) + "…" : clean
            return "\(c.languageCode)=\"\(prefix)\""
        }.joined(separator: " ")
    }
}
