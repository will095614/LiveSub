import XCTest

final class LanguageArbitratorTests: XCTestCase {
    private var scorer: LinguisticScorer!

    override func setUp() {
        super.setUp()
        scorer = LinguisticScorer()
    }

    override func tearDown() {
        scorer = nil
        super.tearDown()
    }

    private func makeSnapshot(
        lang: String,
        text: String,
        conf: Double? = nil,
        scoredRatio: Double = 0.0,
        lowConfRatio: Double = 0.0,
        stability: Double = 0.80,
        updateAge: TimeInterval = 0.1,
        isFinal: Bool = true,
        onDevice: Bool = true
    ) -> CandidateSnapshot {
        let locale: String
        switch lang {
        case "en": locale = "en-US"
        case "ja": locale = "ja-JP"
        case "ko": locale = "ko-KR"
        default: locale = lang
        }
        let metrics = scorer.analyze(text: text, expectedLanguage: lang)
        return CandidateSnapshot(
            languageCode: lang,
            localeID: locale,
            text: metrics.trimmedText,
            metrics: metrics,
            acousticConf: conf,
            scoredSegmentRatio: conf != nil ? max(scoredRatio, 1.0) : scoredRatio,
            lowConfDurationRatio: lowConfRatio,
            partialStability: stability,
            lastUpdateAge: updateAge,
            isFinal: isFinal,
            supportsOnDevice: onDevice
        )
    }

    // MARK: - Reported Bug: Korean Speech vs. English Word-Salad Hallucination

    func testKoreanBeatsEnglishWordSaladWithoutAcousticConfidence() throws {
        let en = makeSnapshot(
            lang: "en",
            text: "I know you say oh come in",
            conf: nil,
            stability: 0.55,
            isFinal: true
        )
        let ko = makeSnapshot(
            lang: "ko",
            text: "안녕하세요 오늘 방송 시작합니다",
            conf: nil,
            stability: 0.92,
            isFinal: true
        )

        let decision = ArbitrationPolicy.decide(
            candidates: [en, ko],
            context: ArbitrationContext(
                isFinal: true,
                activeLanguageCode: "en",
                lockedUtteranceLanguageCode: nil,
                utteranceAge: 2.4,
                speechDuration: 2.1,
                speechActiveInLast2s: 1.8
            )
        )

        let scoredEn = try XCTUnwrap(decision.scoredCandidates.first { $0.languageCode == "en" })
        let scoredKo = try XCTUnwrap(decision.scoredCandidates.first { $0.languageCode == "ko" })

        XCTAssertFalse(ArbitrationPolicy.isHealthy(scoredEn), "English word-salad must fail Q_healthy (lq=\(scoredEn.effectiveLinguisticQuality), tot=\(scoredEn.totalScore))")
        XCTAssertTrue(ArbitrationPolicy.isHealthy(scoredKo), "Real Korean must pass Q_healthy (lq=\(scoredKo.effectiveLinguisticQuality), tot=\(scoredKo.totalScore))")
        XCTAssertGreaterThan(scoredKo.totalScore - scoredEn.totalScore, 0.25)
        XCTAssertEqual(decision.winner?.languageCode, "ko")
        XCTAssertEqual(decision.activeLanguageUpdate, .switchTo("ko"))
    }

    func testKoreanBeatsEnglishWordSaladWithAcousticConfidence() throws {
        let en = makeSnapshot(
            lang: "en",
            text: "I know you say oh come in",
            conf: 0.52,
            stability: 0.55,
            isFinal: true
        )
        let ko = makeSnapshot(
            lang: "ko",
            text: "안녕하세요 오늘 방송 시작합니다",
            conf: 0.88,
            stability: 0.92,
            isFinal: true
        )

        let decision = ArbitrationPolicy.decide(
            candidates: [en, ko],
            context: ArbitrationContext(
                isFinal: true,
                activeLanguageCode: "en",
                lockedUtteranceLanguageCode: nil,
                utteranceAge: 2.4,
                speechDuration: 2.1
            )
        )

        let scoredEn = try XCTUnwrap(decision.scoredCandidates.first { $0.languageCode == "en" })
        let scoredKo = try XCTUnwrap(decision.scoredCandidates.first { $0.languageCode == "ko" })
        XCTAssertGreaterThan(scoredKo.totalScore - scoredEn.totalScore, 0.30)
        XCTAssertEqual(decision.winner?.languageCode, "ko")
        XCTAssertEqual(decision.activeLanguageUpdate, .switchTo("ko"))
    }

    func testRealEnglishStaysHealthyAndBeatsWeakChallengers() throws {
        let en = makeSnapshot(
            lang: "en",
            text: "Welcome back to the channel everyone today we are playing a new game",
            conf: nil,
            stability: 0.92,
            isFinal: true
        )
        let ko = makeSnapshot(
            lang: "ko",
            text: "아 어 이 오",
            conf: nil,
            stability: 0.50,
            isFinal: true
        )
        let ja = makeSnapshot(
            lang: "ja",
            text: "ウェルカムバックトゥザチャンネル",
            conf: nil,
            stability: 0.65,
            isFinal: true
        )

        let decision = ArbitrationPolicy.decide(
            candidates: [en, ko, ja],
            context: ArbitrationContext(
                isFinal: true,
                activeLanguageCode: "en",
                lockedUtteranceLanguageCode: nil,
                utteranceAge: 3.0,
                speechDuration: 2.6
            )
        )

        let scoredEn = try XCTUnwrap(decision.scoredCandidates.first { $0.languageCode == "en" })
        XCTAssertTrue(ArbitrationPolicy.isHealthy(scoredEn))
        XCTAssertEqual(decision.winner?.languageCode, "en")
        XCTAssertEqual(decision.activeLanguageUpdate, .unchanged)
    }

    // MARK: - Cold Start & Intro BGM Protection

    func testColdStartBGMFillersSuppressedAndNeverLockEnglish() {
        for filler in ["oh", "oh yeah", "ah mm", "uh huh"] {
            let en = makeSnapshot(lang: "en", text: filler, conf: nil, stability: 0.80, isFinal: true)
            XCTAssertTrue(en.metrics.isPureFiller, "\(filler) should be detected as pure filler")
            XCTAssertLessThanOrEqual(en.metrics.linguisticQuality, 0.35)

            let decision = ArbitrationPolicy.decide(
                candidates: [en],
                context: ArbitrationContext(
                    isFinal: true,
                    activeLanguageCode: nil,
                    lockedUtteranceLanguageCode: nil,
                    utteranceAge: 1.5,
                    speechDuration: 0.4
                )
            )
            XCTAssertNil(decision.winner, "BGM filler '\(filler)' must be suppressed")
            XCTAssertEqual(decision.reason, "noise_suppressed")
            XCTAssertEqual(decision.activeLanguageUpdate, .unchanged)
        }
    }

    func testColdStartUndecidedHoldLockAndEstablishKorean() {
        let en = makeSnapshot(lang: "en", text: "I know you say oh", conf: nil, stability: 0.55, isFinal: false)
        let ko = makeSnapshot(lang: "ko", text: "안녕하세요 오늘 방송 시작합니다", conf: nil, stability: 0.90, isFinal: false)

        // 0.4s: hold partial emission to avoid flashing early garbage
        let holdDecision = ArbitrationPolicy.decide(
            candidates: [en, ko],
            context: ArbitrationContext(
                isFinal: false,
                activeLanguageCode: nil,
                lockedUtteranceLanguageCode: nil,
                utteranceAge: 0.5,
                speechDuration: 0.4
            )
        )
        XCTAssertNil(holdDecision.winner)
        XCTAssertEqual(holdDecision.reason, "undecided_hold")

        // 1.7s: decisive lead locks ko and stops losing slots
        let lockDecision = ArbitrationPolicy.decide(
            candidates: [en, ko],
            context: ArbitrationContext(
                isFinal: false,
                activeLanguageCode: nil,
                lockedUtteranceLanguageCode: nil,
                utteranceAge: 1.9,
                speechDuration: 1.7
            )
        )
        XCTAssertEqual(lockDecision.winner?.languageCode, "ko")
        XCTAssertTrue(lockDecision.shouldLockUtterance)
        XCTAssertTrue(lockDecision.shouldStopLosingSlots)
        XCTAssertEqual(lockDecision.activeLanguageUpdate, .unchanged)

        // Final: establishes steady(ko)
        let finalDecision = ArbitrationPolicy.decide(
            candidates: [
                makeSnapshot(lang: "en", text: "I know you say oh", conf: 0.48, stability: 0.55, isFinal: true),
                makeSnapshot(lang: "ko", text: "안녕하세요 오늘 방송 시작합니다", conf: 0.90, stability: 0.90, isFinal: true),
            ],
            context: ArbitrationContext(
                isFinal: true,
                activeLanguageCode: nil,
                lockedUtteranceLanguageCode: "ko",
                utteranceAge: 2.6,
                speechDuration: 2.2
            )
        )
        XCTAssertEqual(finalDecision.winner?.languageCode, "ko")
        XCTAssertEqual(finalDecision.activeLanguageUpdate, .establish("ko"))
    }

    // MARK: - Intra-Sentence Code-Switching & Short-Utterance Guard

    func testIntraSentenceKoreanCodeSwitchingStaysKorean() throws {
        let ko = makeSnapshot(
            lang: "ko",
            text: "오늘 YouTube 방송에서 iPhone이랑 FPS 테스트합니다",
            conf: nil,
            stability: 0.90,
            isFinal: true
        )
        let en = makeSnapshot(
            lang: "en",
            text: "YouTube iPhone FPS test",
            conf: nil,
            stability: 0.72,
            isFinal: true
        )

        XCTAssertGreaterThanOrEqual(ko.metrics.scriptValidity, 0.90)

        let decision = ArbitrationPolicy.decide(
            candidates: [ko, en],
            context: ArbitrationContext(
                isFinal: true,
                activeLanguageCode: "ko",
                lockedUtteranceLanguageCode: nil,
                utteranceAge: 2.5,
                speechDuration: 2.2
            )
        )

        let scoredEn = try XCTUnwrap(decision.scoredCandidates.first { $0.languageCode == "en" })
        let scoredKo = try XCTUnwrap(decision.scoredCandidates.first { $0.languageCode == "ko" })
        XCTAssertEqual(scoredEn.crossBonus, 0.0, "Mixed Hangul+Latin in ko must NOT grant crossBonus to en")
        XCTAssertTrue(ArbitrationPolicy.isHealthy(scoredKo))
        XCTAssertEqual(decision.winner?.languageCode, "ko")
        XCTAssertEqual(decision.activeLanguageUpdate, .unchanged)
    }

    func testShortUtterancesDisplayWithoutFlippingActiveLanguage() {
        // Short Korean "네" during English stream
        let koShort = makeSnapshot(lang: "ko", text: "네", conf: nil, stability: 0.80, isFinal: true)
        let decisionKo = ArbitrationPolicy.decide(
            candidates: [koShort],
            context: ArbitrationContext(
                isFinal: true,
                activeLanguageCode: "en",
                lockedUtteranceLanguageCode: nil,
                utteranceAge: 0.5,
                speechDuration: 0.4
            )
        )
        XCTAssertEqual(decisionKo.winner?.languageCode, "ko")
        XCTAssertEqual(decisionKo.activeLanguageUpdate, .unchanged, "Short utterance must not flip activeLanguageCode")

        // Short English "Okay" during Korean stream
        let enShort = makeSnapshot(lang: "en", text: "Okay", conf: nil, stability: 0.80, isFinal: true)
        let decisionEn = ArbitrationPolicy.decide(
            candidates: [enShort],
            context: ArbitrationContext(
                isFinal: true,
                activeLanguageCode: "ko",
                lockedUtteranceLanguageCode: nil,
                utteranceAge: 0.6,
                speechDuration: 0.5
            )
        )
        XCTAssertEqual(decisionEn.winner?.languageCode, "en")
        XCTAssertEqual(decisionEn.activeLanguageUpdate, .unchanged)
    }

    // MARK: - Japanese Kanji-Only & Pure Katakana Discount

    func testJapaneseKanjiOnlyRecognizedAsJapanese() throws {
        for phrase in ["放送開始", "大丈夫", "東京"] {
            let ja = makeSnapshot(lang: "ja", text: phrase, conf: nil, stability: 0.85, isFinal: true)
            XCTAssertTrue(ja.metrics.scriptProfile.isKanjiOnly)
            XCTAssertEqual(ja.metrics.scriptValidity, 0.85, accuracy: 0.001)
            XCTAssertGreaterThanOrEqual(ja.metrics.linguisticQuality, 0.75)

            let ko = makeSnapshot(lang: "ko", text: phrase, conf: nil, stability: 0.80, isFinal: true)
            let decision = ArbitrationPolicy.decide(
                candidates: [ja, ko],
                context: ArbitrationContext(
                    isFinal: true,
                    activeLanguageCode: nil,
                    lockedUtteranceLanguageCode: nil,
                    utteranceAge: 1.5,
                    speechDuration: 1.3
                )
            )
            XCTAssertEqual(decision.winner?.languageCode, "ja", "Kanji-only '\(phrase)' must win as ja")
            let scoredJa = try XCTUnwrap(decision.scoredCandidates.first { $0.languageCode == "ja" })
            XCTAssertTrue(ArbitrationPolicy.isHealthy(scoredJa))
        }
    }

    func testJapanesePureKatakanaDiscountedAgainstRealEnglish() {
        let jaKatakanaNoConf = makeSnapshot(
            lang: "ja",
            text: "アイノウホワットユーアーセイイング",
            conf: nil,
            stability: 0.75,
            isFinal: true
        )
        XCTAssertTrue(jaKatakanaNoConf.metrics.scriptProfile.isPureKatakana)
        XCTAssertEqual(jaKatakanaNoConf.metrics.scriptValidity, 0.52, accuracy: 0.001)
        XCTAssertLessThanOrEqual(
            jaKatakanaNoConf.metrics.effectiveLinguisticQuality(languageCode: "ja", acousticConf: nil),
            0.55
        )
        // High acousticConf >= 0.80 lifts pure Katakana cap
        XCTAssertGreaterThan(
            jaKatakanaNoConf.metrics.effectiveLinguisticQuality(languageCode: "ja", acousticConf: 0.88),
            0.55
        )

        let en = makeSnapshot(
            lang: "en",
            text: "I think this new video game looks really amazing",
            conf: nil,
            stability: 0.90,
            isFinal: true
        )
        let decision = ArbitrationPolicy.decide(
            candidates: [jaKatakanaNoConf, en],
            context: ArbitrationContext(
                isFinal: true,
                activeLanguageCode: "ja",
                lockedUtteranceLanguageCode: nil,
                utteranceAge: 2.6,
                speechDuration: 2.2
            )
        )
        XCTAssertEqual(decision.winner?.languageCode, "en")
        XCTAssertEqual(decision.activeLanguageUpdate, .switchTo("en"))
    }

    // MARK: - 3-Way Transitions & Final Lock Override

    func testThreeWayTransitionsKoJaEnKo() {
        // ko -> ja
        let koWeak = makeSnapshot(lang: "ko", text: "kyo wa", conf: 0.35, stability: 0.50, isFinal: true)
        let jaGood = makeSnapshot(lang: "ja", text: "今日は配信を見てくれてありがとう", conf: 0.90, stability: 0.92, isFinal: true)
        let d1 = ArbitrationPolicy.decide(
            candidates: [koWeak, jaGood],
            context: ArbitrationContext(isFinal: true, activeLanguageCode: "ko", lockedUtteranceLanguageCode: nil, utteranceAge: 2.5, speechDuration: 2.0)
        )
        XCTAssertEqual(d1.activeLanguageUpdate, .switchTo("ja"))

        // ja -> en
        let jaWeak = makeSnapshot(lang: "ja", text: "ウェルカムトゥマイチャンネル", conf: 0.45, stability: 0.55, isFinal: true)
        let enGood = makeSnapshot(lang: "en", text: "Welcome to my channel everyone", conf: 0.90, stability: 0.92, isFinal: true)
        let d2 = ArbitrationPolicy.decide(
            candidates: [jaWeak, enGood],
            context: ArbitrationContext(isFinal: true, activeLanguageCode: "ja", lockedUtteranceLanguageCode: nil, utteranceAge: 2.4, speechDuration: 2.0)
        )
        XCTAssertEqual(d2.activeLanguageUpdate, .switchTo("en"))

        // en -> ko
        let enWeak = makeSnapshot(lang: "en", text: "I know you say oh", conf: 0.48, stability: 0.52, isFinal: true)
        let koGood = makeSnapshot(lang: "ko", text: "안녕하세요 반갑습니다 여러분", conf: 0.91, stability: 0.93, isFinal: true)
        let d3 = ArbitrationPolicy.decide(
            candidates: [enWeak, koGood],
            context: ArbitrationContext(isFinal: true, activeLanguageCode: "en", lockedUtteranceLanguageCode: nil, utteranceAge: 2.4, speechDuration: 2.0)
        )
        XCTAssertEqual(d3.activeLanguageUpdate, .switchTo("ko"))
    }

    func testFinalLockOverrideEscapesUnhealthyLockedEnglish() {
        let enLocked = makeSnapshot(lang: "en", text: "I know you say oh", conf: 0.50, stability: 0.55, isFinal: true)
        let koChall = makeSnapshot(lang: "ko", text: "안녕하세요 오늘 방송 시작합니다", conf: 0.89, stability: 0.92, isFinal: true)

        // Partial still respects per-sentence lock
        let partialDecision = ArbitrationPolicy.decide(
            candidates: [enLocked, koChall],
            context: ArbitrationContext(
                isFinal: false,
                activeLanguageCode: "en",
                lockedUtteranceLanguageCode: "en",
                utteranceAge: 1.8,
                speechDuration: 1.6
            )
        )
        XCTAssertEqual(partialDecision.winner?.languageCode, "en")
        XCTAssertEqual(partialDecision.reason, "locked_hold")

        // Final overrides unhealthy lock even though en output valid Latin script!
        let finalDecision = ArbitrationPolicy.decide(
            candidates: [enLocked, koChall],
            context: ArbitrationContext(
                isFinal: true,
                activeLanguageCode: "en",
                lockedUtteranceLanguageCode: "en",
                utteranceAge: 2.5,
                speechDuration: 2.1
            )
        )
        XCTAssertEqual(finalDecision.winner?.languageCode, "ko")
        XCTAssertEqual(finalDecision.reason, "final_lock_override")
        XCTAssertEqual(finalDecision.activeLanguageUpdate, .switchTo("ko"))
    }

    // MARK: - Cross Bonus, Asymmetric Confidence, Low-Conf Penalty & Stability

    func testCrossBonusAndLowConfidencePenaltyAndAsymmetricConfidence() throws {
        let en = makeSnapshot(
            lang: "en",
            text: "Welcome to the live stream today",
            conf: nil,
            stability: 0.88,
            isFinal: true
        )
        let koLatin = makeSnapshot(
            lang: "ko",
            text: "Welcome to the live",
            conf: 0.35,
            lowConfRatio: 0.60,
            stability: 0.70,
            isFinal: true
        )

        let scored = ArbitrationPolicy.scoreCandidates([en, koLatin], speechActiveInLast2s: 1.5)
        let sEn = try XCTUnwrap(scored.first { $0.languageCode == "en" })
        let sKo = try XCTUnwrap(scored.first { $0.languageCode == "ko" })

        XCTAssertEqual(sEn.crossBonus, 0.08, accuracy: 0.001)
        XCTAssertEqual(sKo.lowConfPenalty, 0.08, accuracy: 0.001)
        XCTAssertGreaterThan(sEn.totalScore, sKo.totalScore + 0.40)
    }

    func testPartialStabilityTrackerDistinguishesGrowthFromChurn() {
        var jaTracker = PartialStabilityTracker()
        jaTracker.recordPartial("今日は", languageCode: "ja")
        jaTracker.recordPartial("今日は配信を", languageCode: "ja")
        jaTracker.recordPartial("今日は配信を見て", languageCode: "ja")
        jaTracker.recordPartial("今日は配信を見てくれて", languageCode: "ja")
        jaTracker.recordPartial("今日は配信を見てくれてありがとう", languageCode: "ja")
        XCTAssertGreaterThanOrEqual(jaTracker.stability, 0.80)

        var enChurn = PartialStabilityTracker()
        enChurn.recordPartial("I know you say", languageCode: "en")
        enChurn.recordPartial("Oh no he came", languageCode: "en")
        enChurn.recordPartial("See what I did", languageCode: "en")
        enChurn.recordPartial("You go in on", languageCode: "en")
        enChurn.recordPartial("Ah we got the", languageCode: "en")
        XCTAssertLessThan(enChurn.stability, 0.62)
    }

    func testRomanizedKoreanInEnglishSlotPenalized() {
        let enRoman = makeSnapshot(lang: "en", text: "Annyong haseyo kamsahamnida", conf: nil, stability: 0.70, isFinal: true)
        let koReal = makeSnapshot(lang: "ko", text: "안녕하세요 감사합니다", conf: nil, stability: 0.90, isFinal: true)

        let decision = ArbitrationPolicy.decide(
            candidates: [enRoman, koReal],
            context: ArbitrationContext(
                isFinal: true,
                activeLanguageCode: "en",
                lockedUtteranceLanguageCode: nil,
                utteranceAge: 2.2,
                speechDuration: 1.9
            )
        )
        XCTAssertEqual(decision.winner?.languageCode, "ko")
        XCTAssertEqual(decision.activeLanguageUpdate, .switchTo("ko"))
    }
}
