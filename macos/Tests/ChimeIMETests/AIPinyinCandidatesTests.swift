import AppKit
import Foundation
import XCTest

@testable import ChimeIME

final class AIPinyinCandidatesTests: XCTestCase {
    // MARK: - Fixtures / helpers

    private func makeConfig(
        minChars: UInt32 = 6,
        delayMs: UInt32 = 300
    ) -> LLMConfigDTO {
        var config = LLMConfigDTO.default
        config.enabled = true
        config.auto_pinyin = true
        config.auto_pinyin_min_chars = minChars
        config.auto_pinyin_delay_ms = delayMs
        config.api_key = "test-key"
        return config
    }

    private func makeInput(
        raw: String = "",
        pinyin: String = "",
        scheme: String = "full",
        partialPrefix: String = "",
        terminal: String = "complete",
        complete: Bool = true,
        letters: UInt32 = 0,
        tokens: UInt32 = 0,
        shorthand: Bool = false,
        shorthandTokens: UInt32 = 0,
        mixed: Bool = false,
        likelyEnglish: Bool = false,
        hasCJK: Bool = true,
        fuzzyEnabled: [String] = [],
        tokensList: [AIInputTokenDTO] = [],
        hints: [AICandidateHintDTO] = []
    ) -> AIPinyinInputDTO {
        AIPinyinInputDTO(
            version: 1,
            scheme: scheme,
            raw: raw,
            partial_prefix: partialPrefix,
            pinyin: pinyin,
            terminal: terminal,
            complete: complete,
            pinyin_letters: letters,
            token_count: tokens,
            shorthand: shorthand,
            shorthand_tokens: shorthandTokens,
            mixed: mixed,
            likely_english: likelyEnglish,
            has_cjk_candidate: hasCJK,
            fuzzy_enabled: fuzzyEnabled,
            tokens: tokensList,
            hints: hints
        )
    }

    private func hint(
        _ text: String,
        kind: String = "Phrase",
        rank: UInt8 = 1,
        consumedFull: Bool = true,
        fuzzy: Bool = false
    ) -> AICandidateHintDTO {
        AICandidateHintDTO(
            text: text,
            kind: kind,
            rank: rank,
            consumed_full: consumedFull,
            fuzzy: fuzzy
        )
    }

    private func structuredEligible(
        _ input: AIPinyinInputDTO,
        config: LLMConfigDTO? = nil,
        loaded: Bool = true,
        inlineEnglish: Bool = false,
        secure: Bool = false,
        marked: Bool = true
    ) -> Bool {
        AIWholeSentencePolicy.shouldSchedule(
            input: input,
            config: config ?? makeConfig(),
            isLoaded: loaded,
            isInlineEnglish: inlineEnglish,
            secureInput: secure,
            hasMarkedPreedit: marked
        )
    }

    private func trackerWithCandidates(
        _ candidates: [String],
        requestID: UInt64 = 1
    ) -> AIWholeSentenceTracker {
        var tracker = AIWholeSentenceTracker()
        let generation = tracker.beginDebounce().generation
        XCTAssertTrue(tracker.beginRequest(generation: generation))
        XCTAssertTrue(tracker.registerRequestID(requestID, generation: generation))
        let data = try! JSONSerialization.data(withJSONObject: ["candidates": candidates])
        let text = String(data: data, encoding: .utf8)!
        let outcome = tracker.receiveFinal(
            generation: generation,
            requestID: requestID,
            status: AIWholeSentenceStreamEvent.statusOK,
            text: text
        )
        if case .suggested = outcome {
            // Expected setup for cycle/select tests.
        } else {
            XCTFail("expected suggested outcome, got \(outcome)")
        }
        return tracker
    }

    // MARK: - AIPinyinInputDTO (compatibility / encoding / fallback)

    func testAIPinyinInputDTODecodesLegacyAndPartialJSONWithDefaults() throws {
        let legacy = try JSONDecoder().decode(
            AIPinyinInputDTO.self,
            from: Data("{}".utf8)
        )
        XCTAssertEqual(legacy.version, 1)
        XCTAssertEqual(legacy.scheme, "full")
        XCTAssertEqual(legacy.raw, "")
        XCTAssertEqual(legacy.partial_prefix, "")
        XCTAssertEqual(legacy.pinyin, "")
        XCTAssertEqual(legacy.terminal, "complete")
        XCTAssertEqual(legacy.complete, true)
        XCTAssertEqual(legacy.pinyin_letters, 0)
        XCTAssertEqual(legacy.token_count, 0)
        XCTAssertEqual(legacy.shorthand, false)
        XCTAssertEqual(legacy.shorthand_tokens, 0)
        XCTAssertEqual(legacy.mixed, false)
        XCTAssertEqual(legacy.likely_english, false)
        XCTAssertEqual(legacy.has_cjk_candidate, false)
        XCTAssertEqual(legacy.fuzzy_enabled, [])
        XCTAssertEqual(legacy.tokens, [])
        XCTAssertEqual(legacy.hints, [])

        let partialJSON = """
            {
              "raw": "ul'p",
              "pinyin": "shuang'p",
              "terminal": "trailing_initial",
              "complete": false,
              "pinyin_letters": 3,
              "token_count": 2,
              "shorthand": true,
              "shorthand_tokens": 1,
              "has_cjk_candidate": true,
              "fuzzy_enabled": ["z_zh", "an_ang"],
              "tokens": [{}],
              "hints": [{}]
            }
            """
        let partial = try JSONDecoder().decode(
            AIPinyinInputDTO.self,
            from: Data(partialJSON.utf8)
        )
        XCTAssertEqual(partial.raw, "ul'p")
        XCTAssertEqual(partial.pinyin, "shuang'p")
        XCTAssertEqual(partial.terminal, "trailing_initial")
        XCTAssertEqual(partial.complete, false)
        XCTAssertEqual(partial.pinyin_letters, 3)
        XCTAssertEqual(partial.token_count, 2)
        XCTAssertEqual(partial.shorthand, true)
        XCTAssertEqual(partial.shorthand_tokens, 1)
        XCTAssertEqual(partial.has_cjk_candidate, true)
        XCTAssertEqual(partial.fuzzy_enabled, ["z_zh", "an_ang"])
        XCTAssertEqual(partial.scheme, "full")
        XCTAssertEqual(partial.partial_prefix, "")

        let token = try XCTUnwrap(partial.tokens.first)
        XCTAssertEqual(token.raw, "")
        XCTAssertEqual(token.pinyin, "")
        XCTAssertEqual(token.kind, "")
        XCTAssertEqual(token.is_english, false)
        XCTAssertEqual(token.initial_only, false)

        let hint = try XCTUnwrap(partial.hints.first)
        XCTAssertEqual(hint.text, "")
        XCTAssertEqual(hint.kind, "")
        XCTAssertEqual(hint.rank, 0)
        XCTAssertEqual(hint.consumed_full, false)
        XCTAssertEqual(hint.fuzzy, false)
    }

    func testAIPinyinInputDTOEncodesSnakeCaseAndRoundTrips() throws {
        let input = AIPinyinInputDTO(
            version: 1,
            scheme: "xiaohe",
            raw: "ul'p",
            partial_prefix: "今天",
            pinyin: "shuang'p",
            terminal: "trailing_initial",
            complete: false,
            pinyin_letters: 3,
            token_count: 2,
            shorthand: true,
            shorthand_tokens: 1,
            mixed: false,
            likely_english: false,
            has_cjk_candidate: true,
            fuzzy_enabled: ["z_zh", "ue_ve"],
            tokens: [
                AIInputTokenDTO(
                    raw: "ul",
                    pinyin: "shuang",
                    kind: "pinyin",
                    is_english: false,
                    initial_only: false
                ),
                AIInputTokenDTO(
                    raw: "p",
                    pinyin: "p",
                    kind: "initial",
                    is_english: false,
                    initial_only: true
                ),
            ],
            hints: [
                AICandidateHintDTO(
                    text: "双拼",
                    kind: "Fuzzy",
                    rank: 1,
                    consumed_full: true,
                    fuzzy: true
                )
            ]
        )

        let data = try JSONEncoder().encode(input)
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        let expectedKeys: Set<String> = [
            "version", "scheme", "raw", "partial_prefix", "pinyin", "terminal",
            "complete", "pinyin_letters", "token_count", "shorthand",
            "shorthand_tokens", "mixed", "likely_english", "has_cjk_candidate",
            "fuzzy_enabled", "tokens", "hints",
        ]
        XCTAssertEqual(Set(object.keys), expectedKeys)
        XCTAssertEqual(object["partial_prefix"] as? String, "今天")
        XCTAssertEqual(object["pinyin_letters"] as? Int, 3)
        XCTAssertEqual(object["shorthand_tokens"] as? Int, 1)
        XCTAssertEqual(object["terminal"] as? String, "trailing_initial")
        let tokensObject = try XCTUnwrap(object["tokens"] as? [[String: Any]])
        XCTAssertEqual(tokensObject.count, 2)
        XCTAssertEqual(tokensObject[1]["initial_only"] as? Bool, true)
        let hintsObject = try XCTUnwrap(object["hints"] as? [[String: Any]])
        XCTAssertEqual(hintsObject.first?["consumed_full"] as? Bool, true)
        XCTAssertEqual(hintsObject.first?["kind"] as? String, "Fuzzy")

        let decoded = try JSONDecoder().decode(AIPinyinInputDTO.self, from: data)
        XCTAssertEqual(decoded, input)

        let encodedString = try XCTUnwrap(input.encodedJSONString())
        XCTAssertEqual(encodedString, input.encodedJSONString())
        XCTAssertFalse(encodedString.contains("partialPrefix"))
        let roundTripped = try JSONDecoder().decode(
            AIPinyinInputDTO.self,
            from: Data(encodedString.utf8)
        )
        XCTAssertEqual(roundTripped, input)
    }

    func testAIPinyinInputDTOFallbackMetadata() {
        let full = AIPinyinInputDTO.fallback(
            preedit: "你好 ni'hao",
            rawPreedit: "",
            pinyinComplete: true
        )
        XCTAssertEqual(full.version, 1)
        XCTAssertEqual(full.scheme, "full")
        XCTAssertEqual(full.raw, "你好 ni'hao")
        XCTAssertEqual(full.partial_prefix, "")
        XCTAssertEqual(full.pinyin, "你好 ni'hao")
        XCTAssertEqual(full.terminal, "complete")
        XCTAssertEqual(full.complete, true)
        XCTAssertEqual(full.pinyin_letters, 5)
        XCTAssertEqual(full.token_count, 2)
        XCTAssertEqual(full.shorthand, false)
        XCTAssertEqual(full.shorthand_tokens, 0)
        XCTAssertEqual(full.likely_english, false)
        XCTAssertEqual(full.has_cjk_candidate, false)
        XCTAssertEqual(full.fuzzy_enabled, [])
        XCTAssertEqual(full.tokens, [])
        XCTAssertEqual(full.hints, [])

        // Older engines have no structured facts: prefer the raw marked preedit and keep the
        // reconstructed full pinyin for the prompt.
        let incomplete = AIPinyinInputDTO.fallback(
            preedit: "shuang'pin",
            rawPreedit: "ul'pb",
            pinyinComplete: false
        )
        XCTAssertEqual(incomplete.raw, "ul'pb")
        XCTAssertEqual(incomplete.pinyin, "shuang'pin")
        XCTAssertEqual(incomplete.terminal, "trailing_incomplete")
        XCTAssertEqual(incomplete.complete, false)
        // pinyin_letters follows the frozen raw-key definition, not reconstructed full pinyin.
        XCTAssertEqual(incomplete.pinyin_letters, 4)
        XCTAssertEqual(incomplete.token_count, 2)

        let empty = AIPinyinInputDTO.fallback(
            preedit: "",
            rawPreedit: "",
            pinyinComplete: true
        )
        XCTAssertEqual(empty.raw, "")
        XCTAssertEqual(empty.pinyin, "")
        XCTAssertEqual(empty.terminal, "complete")
        XCTAssertEqual(empty.pinyin_letters, 0)
        XCTAssertEqual(empty.token_count, 0)
    }

    private func responseJSON(
        preedit: String = "ni'hao",
        pinyinText: String = "",
        pinyinComplete: Bool = true,
        aiInput: String = ""
    ) -> String {
        """
        {"handled":true,"committed_text":"","preedit_text":"\(preedit)","pinyin_text":"\(pinyinText)","pinyin_complete":\(pinyinComplete ? "true" : "false"),\(aiInput)"candidates":[],"highlighted_index":0,"page_index":0,"total_pages":0,"inline_english_mode":false,"chinese_punctuation":true,"grid_expanded":false,"ghost_text":"","candidate_layout":"horizontal","generation_id":1}
        """
    }

    func testChimeResponseDecodesLegacyAndStructuredAIInput() throws {
        let legacy = try JSONDecoder().decode(
            ChimeResponse.self,
            from: Data(responseJSON(preedit: "ul'pb", pinyinText: "shuang'pin").utf8)
        )
        XCTAssertNil(legacy.ai_input)
        XCTAssertEqual(legacy.effectivePinyinText, "shuang'pin")

        let legacyFallback = try JSONDecoder().decode(
            ChimeResponse.self,
            from: Data(responseJSON(preedit: "ul'pb").utf8)
        )
        XCTAssertNil(legacyFallback.ai_input)
        XCTAssertEqual(legacyFallback.effectivePinyinText, "ul'pb")

        let nullAI = try JSONDecoder().decode(
            ChimeResponse.self,
            from: Data(responseJSON(aiInput: "\"ai_input\":null,").utf8)
        )
        XCTAssertNil(nullAI.ai_input)

        let aiJSON = """
            {
              "version": 1,
              "scheme": "xiaohe",
              "raw": "ul'p",
              "partial_prefix": "今天",
              "pinyin": "shuang'p",
              "terminal": "trailing_initial",
              "complete": false,
              "pinyin_letters": 3,
              "token_count": 2,
              "shorthand": true,
              "shorthand_tokens": 1,
              "mixed": false,
              "likely_english": false,
              "has_cjk_candidate": true,
              "fuzzy_enabled": ["z_zh"],
              "tokens": [
                {"raw": "ul", "pinyin": "shuang", "kind": "pinyin", "is_english": false, "initial_only": false},
                {"raw": "p", "pinyin": "p", "kind": "initial", "is_english": false, "initial_only": true}
              ],
              "hints": [
                {"text": "双拼", "kind": "Phrase", "rank": 1, "consumed_full": true, "fuzzy": false}
              ]
            }
            """
        let modern = try JSONDecoder().decode(
            ChimeResponse.self,
            from: Data(
                responseJSON(
                    preedit: "ul'p",
                    pinyinText: "shuang'p",
                    pinyinComplete: false,
                    aiInput: "\"ai_input\":\(aiJSON),"
                ).utf8
            )
        )
        let input = try XCTUnwrap(modern.ai_input)
        XCTAssertEqual(input.scheme, "xiaohe")
        XCTAssertEqual(input.raw, "ul'p")
        XCTAssertEqual(input.partial_prefix, "今天")
        XCTAssertEqual(input.pinyin, "shuang'p")
        XCTAssertEqual(input.terminal, "trailing_initial")
        XCTAssertEqual(input.complete, false)
        XCTAssertEqual(input.pinyin_letters, 3)
        XCTAssertEqual(input.token_count, 2)
        XCTAssertEqual(input.shorthand, true)
        XCTAssertEqual(input.shorthand_tokens, 1)
        XCTAssertEqual(input.has_cjk_candidate, true)
        XCTAssertEqual(input.fuzzy_enabled, ["z_zh"])
        XCTAssertEqual(input.tokens.count, 2)
        XCTAssertEqual(input.tokens.last?.initial_only, true)
        XCTAssertEqual(input.hints.first?.text, "双拼")
        XCTAssertEqual(input.hints.first?.consumed_full, true)
    }

    // MARK: - Candidate JSON parser

    func testCandidateParserParsesJSONObjectAndBareArray() {
        XCTAssertEqual(
            AIWholeSentenceCandidateParser.parse(#"{"candidates":["你好世界","拟好世界"]}"#),
            ["你好世界", "拟好世界"]
        )
        XCTAssertEqual(
            AIWholeSentenceCandidateParser.parse(#"["第一句","第二句"]"#),
            ["第一句", "第二句"]
        )
        XCTAssertEqual(
            AIWholeSentenceCandidateParser.parse("  {\n \"candidates\" : [ \"甲\" ] }\n "),
            ["甲"]
        )
    }

    func testCandidateParserFallsBackToSinglePlainTextAndHandlesEmpty() {
        XCTAssertEqual(
            AIWholeSentenceCandidateParser.parse("  你好世界  "),
            ["你好世界"]
        )
        XCTAssertEqual(AIWholeSentenceCandidateParser.parse(""), [])
        XCTAssertEqual(AIWholeSentenceCandidateParser.parse("  \n\t "), [])
        XCTAssertEqual(
            AIWholeSentenceCandidateParser.parse(#"{"candidates":[]}"#),
            []
        )
        XCTAssertEqual(
            AIWholeSentenceCandidateParser.parse(#"{"candidates":["", "   ", "有效"]}"#),
            ["有效"]
        )
        XCTAssertEqual(
            AIWholeSentenceCandidateParser.parse("\n第一行\n第二行\n"),
            ["第一行\n第二行"]
        )
    }

    func testCandidateParserDedupesPunctuationWhitespaceAndCapsThree() {
        let payload = #"{"candidates":["你好，世界！","你好世界"," 你好 世界 ","拟好世界","拟好世界。","第三句","第四句"]}"#
        XCTAssertEqual(
            AIWholeSentenceCandidateParser.parse(payload),
            ["你好，世界！", "拟好世界", "第三句"]
        )
        XCTAssertEqual(
            AIWholeSentenceCandidateParser.sanitize(["  ", "甲", "甲！", "乙", "乙 ", "丙", "丁"]),
            ["甲", "乙", "丙"]
        )
        XCTAssertEqual(
            AIWholeSentenceCandidateParser.sanitize(["甲", "乙"], max: 0),
            []
        )
        XCTAssertEqual(
            AIWholeSentenceCandidateParser.sanitize(["  ", "甲", "甲", "乙"], max: 1),
            ["甲"]
        )
    }

    // MARK: - Structured policy

    func testStructuredPolicyNormalFullPinyinThresholdsAndGates() {
        let config6 = makeConfig(minChars: 6)
        let long = makeInput(
            raw: "nihaoshijie",
            pinyin: "ni'hao'shi'jie",
            letters: 11,
            tokens: 4
        )
        XCTAssertTrue(structuredEligible(long, config: config6))

        let fiveLetters = makeInput(
            raw: "nihao",
            pinyin: "ni'hao",
            letters: 5,
            tokens: 2
        )
        XCTAssertFalse(structuredEligible(fiveLetters, config: config6))
        XCTAssertTrue(structuredEligible(fiveLetters, config: makeConfig(minChars: 5)))
        XCTAssertTrue(structuredEligible(fiveLetters, config: makeConfig(minChars: 4)))

        let oneToken = makeInput(
            raw: "shuang",
            pinyin: "shuang",
            letters: 6,
            tokens: 1
        )
        XCTAssertFalse(structuredEligible(oneToken, config: config6))

        let incomplete = makeInput(
            raw: "nihaoshijie",
            pinyin: "ni'hao'shi'jie",
            terminal: "complete",
            complete: false,
            letters: 11,
            tokens: 4
        )
        XCTAssertFalse(structuredEligible(incomplete, config: config6))
        let trailingIncomplete = makeInput(
            raw: "nisha",
            pinyin: "ni'sha'",
            terminal: "trailing_incomplete",
            complete: false,
            letters: 5,
            tokens: 2,
            shorthand: true,
            shorthandTokens: 1
        )
        XCTAssertFalse(structuredEligible(trailingIncomplete, config: config6))

        XCTAssertFalse(structuredEligible(long, config: config6, loaded: false))
        XCTAssertFalse(structuredEligible(long, config: config6, inlineEnglish: true))
        XCTAssertFalse(structuredEligible(long, config: config6, secure: true))
        XCTAssertFalse(structuredEligible(long, config: config6, marked: false))

        var disabled = config6
        disabled.enabled = false
        XCTAssertFalse(structuredEligible(long, config: disabled))
        var autoOff = config6
        autoOff.auto_pinyin = false
        XCTAssertFalse(structuredEligible(long, config: autoOff))
        var missingKey = config6
        missingKey.api_key = ""
        XCTAssertFalse(structuredEligible(long, config: missingKey))
        var badDelay = config6
        badDelay.auto_pinyin_delay_ms = 50
        XCTAssertFalse(structuredEligible(long, config: badDelay))
        var badMinChars = config6
        badMinChars.auto_pinyin_min_chars = 1
        XCTAssertFalse(structuredEligible(long, config: badMinChars))
    }

    func testStructuredPolicyShorthandInitialsAndMixed() {
        let config6 = makeConfig(minChars: 6)
        let config20 = makeConfig(minChars: 20)

        let nhsj = makeInput(
            raw: "nhsj",
            pinyin: "n'h's'j",
            letters: 4,
            tokens: 4,
            shorthand: true,
            shorthandTokens: 4,
            hints: [hint("你好世界", kind: "Abbreviation")]
        )
        XCTAssertTrue(structuredEligible(nhsj, config: config6))
        // Shorthand is exempt from the normal min-chars gate.
        XCTAssertTrue(structuredEligible(nhsj, config: config20))

        let zgr = makeInput(
            raw: "zgr",
            pinyin: "z'g'r",
            letters: 3,
            tokens: 3,
            shorthand: true,
            shorthandTokens: 3,
            hints: [hint("中国人", kind: "Abbreviation")]
        )
        XCTAssertTrue(structuredEligible(zgr, config: config20))

        let mixed = makeInput(
            raw: "nihaosj",
            pinyin: "ni'hao's'j",
            letters: 7,
            tokens: 4,
            shorthand: true,
            shorthandTokens: 2
        )
        XCTAssertTrue(structuredEligible(mixed, config: config20))
        XCTAssertTrue(structuredEligible(mixed, config: config6))

        let twoLetters = makeInput(
            raw: "nh",
            pinyin: "n'h",
            letters: 2,
            tokens: 2,
            shorthand: true,
            shorthandTokens: 2
        )
        XCTAssertFalse(structuredEligible(twoLetters, config: config20))

        let shorthandTokensFallback = makeInput(
            raw: "abc",
            pinyin: "abc",
            letters: 3,
            tokens: 1,
            shorthand: true,
            shorthandTokens: 2
        )
        XCTAssertTrue(structuredEligible(shorthandTokensFallback, config: config20))

        let shorthandFlagOff = makeInput(
            raw: "nhsj",
            pinyin: "n'h's'j",
            letters: 4,
            tokens: 4,
            shorthand: false,
            shorthandTokens: 4
        )
        XCTAssertFalse(structuredEligible(shorthandFlagOff, config: config6))

        // Full mixed pinyin + English/code: core may report token_count=0/single token but
        // mixed + CJK evidence + min letter threshold must trigger.
        let mixedCode = makeInput(
            raw: "nihaochrome",
            pinyin: "nihaochrome",
            letters: 11,
            tokens: 0,
            mixed: true,
            hasCJK: true,
            hints: [hint("你好chrome", kind: "CodeSwitch")]
        )
        XCTAssertTrue(structuredEligible(mixedCode, config: config6))
        XCTAssertFalse(structuredEligible(mixedCode, config: config20))

        let mixedShort = makeInput(
            raw: "nihao",
            pinyin: "nihao",
            letters: 5,
            tokens: 0,
            mixed: true,
            hasCJK: true
        )
        XCTAssertFalse(structuredEligible(mixedShort, config: config6))

        let mixedPureCode = makeInput(
            raw: "chrome",
            pinyin: "chrome",
            letters: 6,
            tokens: 0,
            mixed: true,
            likelyEnglish: true,
            hasCJK: false,
            hints: [hint("chrome", kind: "CodeSwitch")]
        )
        XCTAssertFalse(structuredEligible(mixedPureCode, config: config6))

        let mixedLikelyEnglish = makeInput(
            raw: "nihaochrome",
            pinyin: "nihaochrome",
            letters: 11,
            tokens: 0,
            mixed: true,
            likelyEnglish: true,
            hasCJK: true
        )
        XCTAssertFalse(structuredEligible(mixedLikelyEnglish, config: config6))
    }

    func testStructuredPolicyFuzzyHintsAndCJKEvidence() {
        let config6 = makeConfig(minChars: 6)
        let fuzzyTriggered = makeInput(
            raw: "zongguo",
            pinyin: "zong'guo",
            letters: 7,
            tokens: 2,
            hasCJK: false,
            fuzzyEnabled: ["z_zh", "c_ch", "an_ang"],
            hints: [
                hint("中国", kind: "Fuzzy", rank: 1, fuzzy: true)
            ]
        )
        XCTAssertTrue(AIWholeSentencePolicy.hasCJKEvidence(fuzzyTriggered))
        XCTAssertTrue(structuredEligible(fuzzyTriggered, config: config6))

        let flaggedCJK = makeInput(
            raw: "zongguo",
            pinyin: "zong'guo",
            letters: 7,
            tokens: 2,
            hasCJK: true,
            fuzzyEnabled: ["z_zh"]
        )
        XCTAssertTrue(AIWholeSentencePolicy.hasCJKEvidence(flaggedCJK))
        XCTAssertTrue(structuredEligible(flaggedCJK, config: config6))

        let noEvidence = makeInput(
            raw: "hello",
            pinyin: "hello",
            letters: 5,
            tokens: 2,
            hasCJK: false,
            hints: [hint("hello", kind: "CodeSwitch", rank: 1)]
        )
        XCTAssertFalse(AIWholeSentencePolicy.hasCJKEvidence(noEvidence))
        XCTAssertFalse(structuredEligible(noEvidence, config: makeConfig(minChars: 4)))

        let likelyEnglish = makeInput(
            raw: "chrome",
            pinyin: "chrome",
            letters: 6,
            tokens: 2,
            likelyEnglish: true,
            hasCJK: true,
            hints: [hint("chrome", kind: "CodeSwitch", rank: 1)]
        )
        XCTAssertFalse(structuredEligible(likelyEnglish, config: config6))
    }

    func testResponseModeUsesRecallForShortWordsAndSentenceForLongInput() {
        let shortWord = makeInput(
            raw: "fan'chuang",
            pinyin: "fan'chuang",
            letters: 9,
            tokens: 2
        )
        XCTAssertEqual(
            AIWholeSentencePolicy.responseMode(input: shortWord, preedit: "fan'chuang"),
            .recall
        )
        XCTAssertEqual(AIAutoMode.recall.badge, "✨ AI 召回")

        let threeToken = makeInput(raw: "jisuanji", pinyin: "ji'suan'ji", letters: 8, tokens: 3)
        XCTAssertEqual(
            AIWholeSentencePolicy.responseMode(input: threeToken, preedit: "ji'suan'ji"),
            .recall
        )

        let sentence = makeInput(
            raw: "nihaoshijie",
            pinyin: "ni'hao'shi'jie",
            letters: 11,
            tokens: 4
        )
        XCTAssertEqual(
            AIWholeSentencePolicy.responseMode(input: sentence, preedit: "ni'hao'shi'jie"),
            .sentence
        )
        XCTAssertEqual(AIAutoMode.sentence.badge, "✨ AI 整句")
        XCTAssertEqual(
            AIWholeSentencePolicy.responseMode(input: nil, preedit: "fan'chuang"),
            .recall
        )
        XCTAssertEqual(
            AIWholeSentencePolicy.responseMode(input: nil, preedit: "ni'hao'shi'jie"),
            .sentence
        )

        let mixedTokens = [
            AIInputTokenDTO(raw: "ji", pinyin: "ji", kind: "pinyin"),
            AIInputTokenDTO(raw: "suan", pinyin: "suan", kind: "pinyin"),
            AIInputTokenDTO(raw: "ji", pinyin: "ji", kind: "pinyin"),
            AIInputTokenDTO(raw: "chrome", pinyin: "chrome", kind: "code", is_english: true),
        ]
        let mixedApostrophe = makeInput(
            raw: "ji'suan'ji'chrome",
            pinyin: "ji'suan'ji'chrome",
            letters: 15,
            tokens: 0,
            tokensList: mixedTokens
        )
        let mixedCompact = makeInput(
            raw: "jisuanjichrome",
            pinyin: "jisuanjichrome",
            letters: 15,
            tokens: 0,
            tokensList: mixedTokens
        )
        XCTAssertEqual(
            AIWholeSentencePolicy.responseMode(
                input: mixedApostrophe, preedit: "ji'suan'ji'chrome"),
            .sentence
        )
        XCTAssertEqual(
            AIWholeSentencePolicy.responseMode(input: mixedCompact, preedit: "jisuanjichrome"),
            .sentence
        )
    }

    func testStructuredPolicyTypoCorrectedTranspositionTriggersBelowMinChars() {
        let config6 = makeConfig(minChars: 6)
        let typoShort = makeInput(
            raw: "womne",
            pinyin: "wo'men",
            letters: 5,
            tokens: 2,
            hints: [hint("我们", kind: "TypoCorrected", rank: 1)]
        )
        XCTAssertTrue(AIWholeSentencePolicy.hasTypoCorrectedEvidence(typoShort))
        XCTAssertTrue(AIWholeSentencePolicy.hasCJKEvidence(typoShort))
        XCTAssertTrue(structuredEligible(typoShort, config: config6))

        // Corrected Shuangpin payload after core metadata repair (`lu'pb` -> `shuang'pin`),
        // with minChars high enough that only typoOK can trigger. Case-insensitive kind too.
        let shuangpinTypo = makeInput(
            raw: "lu'pb",
            pinyin: "shuang'pin",
            scheme: "xiaohe",
            letters: 4,
            tokens: 2,
            hints: [hint("双拼", kind: "typoCorrected", rank: 1)]
        )
        XCTAssertTrue(structuredEligible(shuangpinTypo, config: makeConfig(minChars: 10)))

        // Exact top hint + secondary TypoCorrected hint must not relax min_chars (`nihao`).
        let exactWithSecondaryTypo = makeInput(
            raw: "nihao",
            pinyin: "ni'hao",
            letters: 5,
            tokens: 2,
            hints: [
                hint("你好", kind: "Exact", rank: 1),
                hint("你还", kind: "TypoCorrected", rank: 2),
            ]
        )
        XCTAssertFalse(AIWholeSentencePolicy.hasTypoCorrectedEvidence(exactWithSecondaryTypo))
        XCTAssertFalse(structuredEligible(exactWithSecondaryTypo, config: config6))

        // Short English look-alike (`wifi`, 4 letters) with a TypoCorrected CJK top hint must
        // stay below typoOK's 5-letter threshold.
        let shortEnglishLookalike = makeInput(
            raw: "wifi",
            pinyin: "wi'fi",
            letters: 4,
            tokens: 2,
            hints: [hint("我地", kind: "TypoCorrected", rank: 1)]
        )
        XCTAssertTrue(AIWholeSentencePolicy.hasTypoCorrectedEvidence(shortEnglishLookalike))
        XCTAssertFalse(structuredEligible(shortEnglishLookalike, config: config6))

        // One-token typo evidence stays below the multi-syllable trigger threshold.
        let singleToken = makeInput(
            raw: "lu",
            pinyin: "lv",
            scheme: "xiaohe",
            letters: 2,
            tokens: 1,
            hints: [hint("双", kind: "TypoCorrected", rank: 1)]
        )
        XCTAssertFalse(structuredEligible(singleToken, config: config6))

        // English spelling transposition has no CJK evidence and stays suppressed.
        let englishTypo = makeInput(
            raw: "teh",
            pinyin: "teh",
            letters: 3,
            tokens: 1,
            hasCJK: false,
            hints: [hint("the", kind: "TypoCorrected", rank: 1)]
        )
        XCTAssertFalse(AIWholeSentencePolicy.hasCJKEvidence(englishTypo))
        XCTAssertFalse(structuredEligible(englishTypo, config: makeConfig(minChars: 3)))
    }

    func testStructuredPolicyShuangpinCompleteTrailingInitialAndIncomplete() {
        let config6 = makeConfig(minChars: 6)
        let config20 = makeConfig(minChars: 20)

        // Complete pairs use restored full pinyin letters/syllables (`shuang'pin` = 9 / 2),
        // even though raw Xiaohe keys only contain 4 letters.
        let completePair = makeInput(
            raw: "ul'pb",
            pinyin: "shuang'pin",
            scheme: "xiaohe",
            letters: 4,
            tokens: 2,
            hasCJK: true
        )
        XCTAssertTrue(structuredEligible(completePair, config: config6))
        XCTAssertFalse(structuredEligible(completePair, config: makeConfig(minChars: 12)))

        let trailingInitial = makeInput(
            raw: "ul'p",
            pinyin: "shuang'p",
            scheme: "xiaohe",
            terminal: "trailing_initial",
            complete: false,
            letters: 3,
            tokens: 2,
            shorthand: true,
            shorthandTokens: 1,
            hasCJK: true
        )
        XCTAssertTrue(structuredEligible(trailingInitial, config: config6))
        XCTAssertTrue(structuredEligible(trailingInitial, config: config20))
        XCTAssertTrue(
            AIWholeSentencePolicy.coreCompleteness(
                aiInput: trailingInitial,
                pinyinComplete: false
            )
        )

        let trailingInitialLowLetters = makeInput(
            raw: "p",
            pinyin: "p",
            scheme: "xiaohe",
            terminal: "trailing_initial",
            complete: false,
            letters: 1,
            tokens: 1,
            shorthand: true,
            shorthandTokens: 1
        )
        XCTAssertFalse(structuredEligible(trailingInitialLowLetters, config: config6))

        let trailingInitialOneToken = makeInput(
            raw: "ul",
            pinyin: "shuangp",
            scheme: "xiaohe",
            terminal: "trailing_initial",
            complete: false,
            letters: 2,
            tokens: 1,
            shorthand: true,
            shorthandTokens: 1
        )
        XCTAssertFalse(structuredEligible(trailingInitialOneToken, config: config6))

        let trailingIncomplete = makeInput(
            raw: "ul'pb'",
            pinyin: "shuang'pin'",
            scheme: "xiaohe",
            terminal: "trailing_incomplete",
            complete: false,
            letters: 5,
            tokens: 2,
            shorthand: true,
            shorthandTokens: 1
        )
        XCTAssertFalse(structuredEligible(trailingIncomplete, config: config6))
    }

    func testStructuredPolicyCodeEnglishPartialPrefixAndSingleLetter() {
        let config6 = makeConfig(minChars: 6)
        let config5 = makeConfig(minChars: 5)

        let chrome = makeInput(
            raw: "chrome",
            pinyin: "chrome",
            letters: 6,
            tokens: 1,
            likelyEnglish: true,
            hasCJK: false,
            hints: [hint("chrome", kind: "CodeSwitch", rank: 1)]
        )
        XCTAssertFalse(structuredEligible(chrome, config: config6))

        let englishNoCJK = makeInput(
            raw: "hello world",
            pinyin: "hello'world",
            letters: 10,
            tokens: 2,
            likelyEnglish: false,
            hasCJK: false,
            hints: [hint("hello", kind: "CodeSwitch", rank: 1)]
        )
        XCTAssertFalse(structuredEligible(englishNoCJK, config: config6))

        let partial = makeInput(
            raw: "women",
            pinyin: "wo'men",
            partialPrefix: "今天",
            letters: 5,
            tokens: 2,
            hasCJK: true
        )
        XCTAssertTrue(structuredEligible(partial, config: config5))
        XCTAssertFalse(structuredEligible(partial, config: config6))

        let partialSingleLetter = makeInput(
            raw: "a",
            pinyin: "a",
            partialPrefix: "今天",
            letters: 1,
            tokens: 1,
            shorthand: true,
            shorthandTokens: 1,
            hasCJK: true
        )
        XCTAssertFalse(
            structuredEligible(partialSingleLetter, config: makeConfig(minChars: 2))
        )

        let singleLetterWithCJKHint = makeInput(
            raw: "a",
            pinyin: "a",
            letters: 1,
            tokens: 1,
            hasCJK: false,
            hints: [hint("啊", kind: "Abbreviation", rank: 1)]
        )
        XCTAssertFalse(
            structuredEligible(singleLetterWithCJKHint, config: makeConfig(minChars: 2))
        )
    }

    func testStructuredPolicyDebounceAndCoreCompleteness() {
        let config = makeConfig(minChars: 6, delayMs: 300)
        let normal = makeInput(
            raw: "nihaoshijie",
            pinyin: "ni'hao'shi'jie",
            letters: 11,
            tokens: 4
        )
        let shorthand = makeInput(
            raw: "nhsj",
            pinyin: "n'h's'j",
            letters: 4,
            tokens: 4,
            shorthand: true,
            shorthandTokens: 4
        )
        let trailingInitial = makeInput(
            raw: "ul'p",
            pinyin: "shuang'p",
            scheme: "xiaohe",
            terminal: "trailing_initial",
            complete: false,
            letters: 3,
            tokens: 2,
            shorthand: false
        )

        XCTAssertEqual(AIWholeSentencePolicy.trailingInitialExtraDelayMs, 150)
        XCTAssertEqual(
            AIWholeSentencePolicy.debounceDelayMs(input: nil, config: config),
            300
        )
        XCTAssertEqual(
            AIWholeSentencePolicy.debounceDelayMs(input: normal, config: config),
            300
        )
        XCTAssertEqual(
            AIWholeSentencePolicy.debounceDelayMs(input: shorthand, config: config),
            450
        )
        XCTAssertEqual(
            AIWholeSentencePolicy.debounceDelayMs(input: trailingInitial, config: config),
            450
        )

        let fastConfig = makeConfig(minChars: 6, delayMs: 150)
        XCTAssertEqual(
            AIWholeSentencePolicy.debounceDelayMs(input: normal, config: fastConfig),
            150
        )
        XCTAssertEqual(
            AIWholeSentencePolicy.debounceDelayMs(input: shorthand, config: fastConfig),
            300
        )

        let completeInput = makeInput(
            raw: "nihaoshijie",
            pinyin: "ni'hao'shi'jie",
            terminal: "complete",
            complete: true,
            letters: 11,
            tokens: 4
        )
        let incompleteInput = makeInput(
            raw: "ul'pb'",
            pinyin: "shuang'pin'",
            scheme: "xiaohe",
            terminal: "trailing_incomplete",
            complete: false,
            letters: 5,
            tokens: 2
        )
        XCTAssertTrue(
            AIWholeSentencePolicy.coreCompleteness(
                aiInput: nil,
                pinyinComplete: true
            )
        )
        XCTAssertFalse(
            AIWholeSentencePolicy.coreCompleteness(
                aiInput: nil,
                pinyinComplete: false
            )
        )
        XCTAssertTrue(
            AIWholeSentencePolicy.coreCompleteness(
                aiInput: completeInput,
                pinyinComplete: false
            )
        )
        XCTAssertTrue(
            AIWholeSentencePolicy.coreCompleteness(
                aiInput: trailingInitial,
                pinyinComplete: false
            )
        )
        XCTAssertFalse(
            AIWholeSentencePolicy.coreCompleteness(
                aiInput: incompleteInput,
                pinyinComplete: false
            )
        )
    }

    func testStructuredPolicyActionHotkeyCycleConsumption() {
        XCTAssertTrue(
            AIWholeSentencePolicy.shouldConsumeActionHotkeyForCycle(
                configLoaded: true,
                llmEnabled: true,
                secureInput: false,
                isCommandShortcut: false,
                matchesHotkey: true,
                hasMarkedPreedit: true,
                hasSuggestions: true
            )
        )
        // The normal palette interceptor blocks marked preedit; cycle consumption owns it.
        XCTAssertFalse(
            AIActionHotkeyPolicy.shouldIntercept(
                configLoaded: true,
                llmEnabled: true,
                secureInput: false,
                isCommandShortcut: false,
                hasMarkedPreedit: true,
                matchesHotkey: true
            )
        )
        XCTAssertTrue(
            AIActionHotkeyPolicy.shouldIntercept(
                configLoaded: true,
                llmEnabled: true,
                secureInput: false,
                isCommandShortcut: false,
                hasMarkedPreedit: false,
                matchesHotkey: true
            )
        )

        XCTAssertFalse(
            AIWholeSentencePolicy.shouldConsumeActionHotkeyForCycle(
                configLoaded: false,
                llmEnabled: true,
                secureInput: false,
                isCommandShortcut: false,
                matchesHotkey: true,
                hasMarkedPreedit: true,
                hasSuggestions: true
            )
        )
        XCTAssertFalse(
            AIWholeSentencePolicy.shouldConsumeActionHotkeyForCycle(
                configLoaded: true,
                llmEnabled: false,
                secureInput: false,
                isCommandShortcut: false,
                matchesHotkey: true,
                hasMarkedPreedit: true,
                hasSuggestions: true
            )
        )
        XCTAssertFalse(
            AIWholeSentencePolicy.shouldConsumeActionHotkeyForCycle(
                configLoaded: true,
                llmEnabled: true,
                secureInput: true,
                isCommandShortcut: false,
                matchesHotkey: true,
                hasMarkedPreedit: true,
                hasSuggestions: true
            )
        )
        XCTAssertFalse(
            AIWholeSentencePolicy.shouldConsumeActionHotkeyForCycle(
                configLoaded: true,
                llmEnabled: true,
                secureInput: false,
                isCommandShortcut: true,
                matchesHotkey: true,
                hasMarkedPreedit: true,
                hasSuggestions: true
            )
        )
        XCTAssertFalse(
            AIWholeSentencePolicy.shouldConsumeActionHotkeyForCycle(
                configLoaded: true,
                llmEnabled: true,
                secureInput: false,
                isCommandShortcut: false,
                matchesHotkey: false,
                hasMarkedPreedit: true,
                hasSuggestions: true
            )
        )
        XCTAssertFalse(
            AIWholeSentencePolicy.shouldConsumeActionHotkeyForCycle(
                configLoaded: true,
                llmEnabled: true,
                secureInput: false,
                isCommandShortcut: false,
                matchesHotkey: true,
                hasMarkedPreedit: false,
                hasSuggestions: true
            )
        )
        XCTAssertFalse(
            AIWholeSentencePolicy.shouldConsumeActionHotkeyForCycle(
                configLoaded: true,
                llmEnabled: true,
                secureInput: false,
                isCommandShortcut: false,
                matchesHotkey: true,
                hasMarkedPreedit: true,
                hasSuggestions: false
            )
        )
    }

    func testLegacyStringOverloadFallbackBehavior() {
        let config = makeConfig(minChars: 4)
        func eligible(
            _ preedit: String,
            config override: LLMConfigDTO? = nil,
            complete: Bool = true
        ) -> Bool {
            AIWholeSentencePolicy.shouldSchedule(
                preedit: preedit,
                config: override ?? config,
                isLoaded: true,
                isInlineEnglish: false,
                secureInput: false,
                hasMarkedPreedit: true,
                pinyinComplete: complete
            )
        }

        XCTAssertTrue(eligible("ni'ha"))
        XCTAssertTrue(eligible("你好 ni'haoma"))
        XCTAssertFalse(eligible("ni'ha", complete: false))
        XCTAssertFalse(eligible("nihaoma"))
        XCTAssertFalse(eligible("你好"))
        XCTAssertFalse(eligible("   "))
    }

    // MARK: - Tracker multi-candidate state machine

    func testTrackerStoresCandidatesFromJSONAndCapsAfterDedupe() {
        var tracker = AIWholeSentenceTracker()
        let generation = tracker.beginDebounce().generation
        XCTAssertTrue(tracker.beginRequest(generation: generation))
        XCTAssertTrue(tracker.registerRequestID(101, generation: generation))

        XCTAssertEqual(
            tracker.receiveFinal(
                generation: generation,
                requestID: 999,
                status: AIWholeSentenceStreamEvent.statusOK,
                text: #"{"candidates":["错"]}"#
            ),
            .ignored
        )
        XCTAssertEqual(tracker.phase, .requesting)

        let payload = #"{"candidates":["你好世界","你好世界！"," 你好世界 ","拟好世界","再见","多余"]}"#
        XCTAssertEqual(
            tracker.receiveFinal(
                generation: generation,
                requestID: 101,
                status: AIWholeSentenceStreamEvent.statusOK,
                text: payload
            ),
            .suggested("你好世界")
        )
        XCTAssertEqual(tracker.phase, .suggested)
        XCTAssertEqual(tracker.suggestions, ["你好世界", "拟好世界", "再见"])
        XCTAssertEqual(tracker.selectedIndex, 0)
        XCTAssertEqual(tracker.suggestion, "你好世界")
        XCTAssertEqual(tracker.currentSuggestion, "你好世界")
        XCTAssertEqual(tracker.requestID, 0)
    }

    func testTrackerAcceptsBareArrayPlainTextAndFailsOnEmpty() {
        var bare = AIWholeSentenceTracker()
        let g1 = bare.beginDebounce().generation
        XCTAssertTrue(bare.beginRequest(generation: g1))
        XCTAssertTrue(bare.registerRequestID(201, generation: g1))
        XCTAssertEqual(
            bare.receiveFinal(
                generation: g1,
                requestID: 201,
                status: AIWholeSentenceStreamEvent.statusOK,
                text: #"["第一句","第二句"]"#
            ),
            .suggested("第一句")
        )
        XCTAssertEqual(bare.suggestions, ["第一句", "第二句"])

        var plain = AIWholeSentenceTracker()
        let g2 = plain.beginDebounce().generation
        XCTAssertTrue(plain.beginRequest(generation: g2))
        XCTAssertTrue(plain.registerRequestID(202, generation: g2))
        XCTAssertEqual(
            plain.receiveFinal(
                generation: g2,
                requestID: 202,
                status: AIWholeSentenceStreamEvent.statusOK,
                text: "  你好世界 \n"
            ),
            .suggested("你好世界")
        )
        XCTAssertEqual(plain.suggestions, ["你好世界"])
        XCTAssertEqual(plain.selectedIndex, 0)

        var empty = AIWholeSentenceTracker()
        let g3 = empty.beginDebounce().generation
        XCTAssertTrue(empty.beginRequest(generation: g3))
        XCTAssertTrue(empty.registerRequestID(203, generation: g3))
        XCTAssertEqual(
            empty.receiveFinal(
                generation: g3,
                requestID: 203,
                status: AIWholeSentenceStreamEvent.statusOK,
                text: #"{"candidates":[]}"#
            ),
            .failed
        )
        XCTAssertEqual(empty.phase, .failed)
        XCTAssertEqual(empty.suggestions, [])
        XCTAssertEqual(empty.selectedIndex, 0)
        XCTAssertNil(empty.suggestion)

        let g4 = empty.beginDebounce().generation
        XCTAssertTrue(empty.beginRequest(generation: g4))
        XCTAssertTrue(empty.registerRequestID(204, generation: g4))
        XCTAssertEqual(
            empty.receiveFinal(
                generation: g4,
                requestID: 204,
                status: AIWholeSentenceStreamEvent.statusCancelled,
                text: #"{"candidates":["取消"]}"#
            ),
            .failed
        )
        XCTAssertEqual(empty.suggestions, [])
        XCTAssertNil(empty.suggestion)
    }

    func testTrackerCyclesWithWrapAroundAndConsumesCurrentSelection() {
        var tracker = trackerWithCandidates(["一", "二", "三"])

        XCTAssertEqual(tracker.cycleSuggestion(delta: 1), "二")
        XCTAssertEqual(tracker.selectedIndex, 1)
        XCTAssertEqual(tracker.cycleSuggestion(delta: 1), "三")
        XCTAssertEqual(tracker.selectedIndex, 2)
        XCTAssertEqual(tracker.cycleSuggestion(delta: 1), "一")
        XCTAssertEqual(tracker.selectedIndex, 0)
        XCTAssertEqual(tracker.cycleSuggestion(delta: -1), "三")
        XCTAssertEqual(tracker.selectedIndex, 2)
        XCTAssertEqual(tracker.cycleSuggestion(delta: -5), "一")
        XCTAssertEqual(tracker.selectedIndex, 0)
        XCTAssertEqual(tracker.cycleSuggestion(delta: 0), "一")
        XCTAssertEqual(tracker.selectedIndex, 0)

        XCTAssertEqual(tracker.selectSuggestion(index: 2), "三")
        XCTAssertEqual(tracker.selectedIndex, 2)
        XCTAssertEqual(tracker.suggestion, "三")
        XCTAssertEqual(tracker.currentSuggestion, "三")
        XCTAssertNil(tracker.selectSuggestion(index: 3))
        XCTAssertNil(tracker.selectSuggestion(index: -1))
        XCTAssertEqual(tracker.selectedIndex, 2)

        let consumed = tracker.consumeForAccept()
        XCTAssertEqual(consumed?.text, "三")
        XCTAssertNil(consumed?.cancelledRequestID)
        XCTAssertEqual(tracker.phase, .idle)
        XCTAssertEqual(tracker.suggestions, [])
        XCTAssertEqual(tracker.selectedIndex, 0)
        XCTAssertNil(tracker.suggestion)
        XCTAssertNil(tracker.currentSuggestion)
        XCTAssertNil(tracker.cycleSuggestion(delta: 1))
        XCTAssertNil(tracker.selectSuggestion(index: 0))
        XCTAssertNil(tracker.consumeForAccept())
    }

    func testTrackerSingleCandidateCycleIsNoOpAndSelectsOnlyIndexZero() {
        var tracker = trackerWithCandidates(["唯一"])
        XCTAssertEqual(tracker.suggestions, ["唯一"])
        XCTAssertEqual(tracker.selectedIndex, 0)

        XCTAssertEqual(tracker.cycleSuggestion(delta: 1), "唯一")
        XCTAssertEqual(tracker.selectedIndex, 0)
        XCTAssertEqual(tracker.cycleSuggestion(delta: -1), "唯一")
        XCTAssertEqual(tracker.selectedIndex, 0)
        XCTAssertNil(tracker.selectSuggestion(index: 1))
        XCTAssertEqual(tracker.selectSuggestion(index: 0), "唯一")
        XCTAssertEqual(tracker.consumeForAccept()?.text, "唯一")
    }

    func testTrackerClearStaleGenerationAndDuplicateFinalPreserveSelection() {
        var tracker = trackerWithCandidates(["一", "二", "三"], requestID: 77)
        let suggestedGeneration = tracker.generation
        XCTAssertEqual(tracker.cycleSuggestion(delta: 1), "二")
        XCTAssertEqual(tracker.selectedIndex, 1)

        // Duplicate final for the completed request is ignored and must not reset the selection.
        XCTAssertEqual(
            tracker.receiveFinal(
                generation: suggestedGeneration,
                requestID: 77,
                status: AIWholeSentenceStreamEvent.statusOK,
                text: #"{"candidates":["覆盖"]}"#
            ),
            .ignored
        )
        XCTAssertEqual(tracker.suggestions, ["一", "二", "三"])
        XCTAssertEqual(tracker.selectedIndex, 1)

        let next = tracker.beginDebounce()
        XCTAssertNil(next.cancelledRequestID)
        XCTAssertEqual(next.generation, suggestedGeneration &+ 1)
        XCTAssertEqual(tracker.suggestions, [])
        XCTAssertEqual(tracker.selectedIndex, 0)
        XCTAssertNil(tracker.suggestion)

        XCTAssertEqual(
            tracker.receiveFinal(
                generation: suggestedGeneration,
                requestID: 77,
                status: AIWholeSentenceStreamEvent.statusOK,
                text: #"{"candidates":["迟到"]}"#
            ),
            .ignored
        )
        XCTAssertEqual(tracker.phase, .debouncing)

        XCTAssertTrue(tracker.beginRequest(generation: next.generation))
        XCTAssertFalse(tracker.beginRequest(generation: next.generation))
        XCTAssertFalse(tracker.beginRequest(generation: suggestedGeneration))
        XCTAssertTrue(tracker.registerRequestID(88, generation: next.generation))
        XCTAssertTrue(tracker.registerRequestID(88, generation: next.generation))
        XCTAssertFalse(tracker.registerRequestID(89, generation: next.generation))
        XCTAssertFalse(tracker.registerRequestID(90, generation: suggestedGeneration))

        let generationBeforeClear = tracker.generation
        XCTAssertEqual(tracker.clear(), 88)
        XCTAssertEqual(tracker.generation, generationBeforeClear &+ 1)
        XCTAssertEqual(tracker.phase, .idle)
        XCTAssertNil(tracker.clear())
        XCTAssertEqual(
            tracker.receiveFinal(
                generation: next.generation,
                requestID: 88,
                status: AIWholeSentenceStreamEvent.statusOK,
                text: #"{"candidates":["迟到二"]}"#
            ),
            .ignored
        )
    }

    // MARK: - CandidatePanel multi-suggestion state & callbacks

    @MainActor
    private func makePanelResponse(
        preedit: String = "ni'hao",
        candidates: [ChimeCandidate] = [
            ChimeCandidate(text: "你好", score: 1, kind: "Phrase", consumed_bytes: 5),
            ChimeCandidate(text: "拟好", score: 0.5, kind: "Phrase", consumed_bytes: 5),
        ],
        gridExpanded: Bool = false
    ) -> ChimeResponse {
        ChimeResponse(
            handled: true,
            committed_text: "",
            preedit_text: preedit,
            pinyin_text: preedit,
            pinyin_complete: true,
            candidates: candidates,
            highlighted_index: 0,
            page_index: 0,
            total_pages: candidates.isEmpty ? 0 : 1,
            inline_english_mode: false,
            chinese_punctuation: true,
            grid_expanded: gridExpanded,
            ghost_text: "",
            candidate_layout: "horizontal",
            candidate_font_size: 15,
            generation_id: 42
        )
    }

    @MainActor
    private func allSubviews(of view: NSView?) -> [NSView] {
        guard let view else { return [] }
        var result = [view]
        for subview in view.subviews {
            result.append(contentsOf: allSubviews(of: subview))
        }
        return result
    }

    @MainActor
    private func labels(in view: NSView?) -> [String] {
        allSubviews(of: view).compactMap { ($0 as? NSTextField)?.stringValue }
    }

    @MainActor
    private func views(withToolTip toolTip: String, in view: NSView?) -> [NSView] {
        allSubviews(of: view).filter { $0.toolTip == toolTip }
    }

    @MainActor
    private func click(_ view: NSView) {
        let event = NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        )
        XCTAssertNotNil(event)
        if let event {
            view.mouseDown(with: event)
        }
    }

    @MainActor
    private func resetPanel(_ panel: CandidatePanel) {
        panel.onAcceptAISuggestion = nil
        panel.onSelectAISuggestion = nil
        panel.onCycleAISuggestion = nil
        panel.hide()
    }

    @MainActor
    func testCandidatePanelMultiSuggestionStateAndCallbacks() {
        let panel = CandidatePanel.shared
        panel.hide()
        defer { resetPanel(panel) }

        let caret = NSRect(x: 120, y: 240, width: 1, height: 18)
        panel.update(response: makePanelResponse(), caretRect: caret)
        XCTAssertTrue(panel.isVisible)
        let anchor = panel.activeAnchorCaret
        XCTAssertNotNil(anchor)

        var accepted = 0
        var selected: [Int] = []
        var cycles: [Int] = []
        panel.onAcceptAISuggestion = { accepted += 1 }
        panel.onSelectAISuggestion = { selected.append($0) }
        panel.onCycleAISuggestion = { cycles.append($0) }

        let suggestions = ["你好世界", "拟好事件", "你号视界"]
        panel.setAISuggestions(suggestions)
        XCTAssertEqual(panel.currentAISuggestions, suggestions)
        XCTAssertEqual(panel.currentAISuggestionIndex, 0)
        XCTAssertTrue(panel.hasVisibleAISuggestion)
        XCTAssertTrue(labels(in: panel.contentView).contains("1/3"))
        XCTAssertTrue(labels(in: panel.contentView).contains("你好世界"))
        XCTAssertTrue(labels(in: panel.contentView).contains("Tab 采用 · 继续输入忽略"))
        XCTAssertTrue(labels(in: panel.contentView).contains("‹"))
        XCTAssertTrue(labels(in: panel.contentView).contains("›"))
        XCTAssertFalse(views(withToolTip: "你好世界", in: panel.contentView).isEmpty)

        let widthAtStart = panel.frame.width
        panel.selectAISuggestion(index: 2)
        XCTAssertEqual(panel.currentAISuggestionIndex, 2)
        XCTAssertEqual(panel.activeAnchorCaret, anchor)
        XCTAssertEqual(panel.frame.width, widthAtStart, accuracy: 0.5)
        XCTAssertTrue(labels(in: panel.contentView).contains("3/3"))
        XCTAssertTrue(labels(in: panel.contentView).contains("你号视界"))
        XCTAssertTrue(
            views(withToolTip: "你号视界", in: panel.contentView)
                .contains(where: { !($0 is NSTextField) })
        )

        if let container = views(withToolTip: "你号视界", in: panel.contentView)
            .first(where: { !($0 is NSTextField) })
        {
            click(container)
        } else {
            XCTFail("missing clickable AI candidate container")
        }
        XCTAssertEqual(selected, [2])

        if let nextButton = views(withToolTip: "下一个候选", in: panel.contentView).first {
            click(nextButton)
        } else {
            XCTFail("missing next arrow")
        }
        XCTAssertEqual(cycles.last, 1)

        if let prevButton = views(withToolTip: "上一个候选", in: panel.contentView).first {
            click(prevButton)
        } else {
            XCTFail("missing previous arrow")
        }
        XCTAssertEqual(cycles.last, -1)

        if let countButton = views(withToolTip: "切换候选", in: panel.contentView).first {
            click(countButton)
        } else {
            XCTFail("missing count button")
        }
        XCTAssertEqual(cycles.last, 1)
        XCTAssertEqual(accepted, 0)
    }

    @MainActor
    func testCandidatePanelSingleSuggestionHidesArrowsAndCount() {
        let panel = CandidatePanel.shared
        panel.hide()
        defer { resetPanel(panel) }

        let caret = NSRect(x: 120, y: 240, width: 1, height: 18)
        panel.update(response: makePanelResponse(), caretRect: caret)
        panel.setAISuggestions(["唯一候选"])
        XCTAssertTrue(panel.hasVisibleAISuggestion)
        let panelLabels = labels(in: panel.contentView)
        XCTAssertTrue(panelLabels.contains("唯一候选"))
        XCTAssertTrue(panelLabels.contains("Tab 采用 · 继续输入忽略"))
        XCTAssertFalse(panelLabels.contains("1/1"))
        XCTAssertFalse(panelLabels.contains("‹"))
        XCTAssertFalse(panelLabels.contains("›"))
        XCTAssertTrue(views(withToolTip: "上一个候选", in: panel.contentView).isEmpty)
        XCTAssertTrue(views(withToolTip: "下一个候选", in: panel.contentView).isEmpty)
        XCTAssertTrue(views(withToolTip: "切换候选", in: panel.contentView).isEmpty)

        // Clicking the single suggestion still accepts/selects via the candidate container.
        var selected: [Int] = []
        var accepted = 0
        panel.onSelectAISuggestion = { selected.append($0) }
        panel.onAcceptAISuggestion = { accepted += 1 }
        if let container = views(withToolTip: "唯一候选", in: panel.contentView)
            .first(where: { !($0 is NSTextField) })
        {
            click(container)
        } else {
            XCTFail("missing clickable single AI candidate container")
        }
        XCTAssertEqual(selected, [0])
        XCTAssertEqual(accepted, 0)

        // Without the select callback the same click falls back to the legacy accept callback.
        panel.onSelectAISuggestion = nil
        if let container = views(withToolTip: "唯一候选", in: panel.contentView)
            .first(where: { !($0 is NSTextField) })
        {
            click(container)
        } else {
            XCTFail("missing clickable single AI candidate container for accept fallback")
        }
        XCTAssertEqual(accepted, 1)

        // Legacy single-suggestion API still works and stays single.
        panel.setAISuggestion("旧版候选")
        XCTAssertEqual(panel.currentAISuggestions, ["旧版候选"])
        XCTAssertEqual(panel.currentAISuggestionIndex, 0)
    }

    @MainActor
    func testCandidatePanelGridExpandedHidesAIButKeepsState() {
        let panel = CandidatePanel.shared
        panel.hide()
        defer { resetPanel(panel) }

        let caret = NSRect(x: 120, y: 240, width: 1, height: 18)
        panel.update(
            response: makePanelResponse(gridExpanded: true),
            caretRect: caret
        )
        XCTAssertTrue(panel.isVisible)
        panel.setAISuggestions(["甲方案", "乙方案"])
        XCTAssertEqual(panel.currentAISuggestions, ["甲方案", "乙方案"])
        XCTAssertEqual(panel.currentAISuggestionIndex, 0)
        XCTAssertFalse(panel.hasVisibleAISuggestion)
        XCTAssertFalse(labels(in: panel.contentView).contains("甲方案"))
        XCTAssertFalse(labels(in: panel.contentView).contains("1/2"))

        panel.selectAISuggestion(index: 1)
        XCTAssertEqual(panel.currentAISuggestionIndex, 1)
        XCTAssertFalse(panel.hasVisibleAISuggestion)
        XCTAssertFalse(labels(in: panel.contentView).contains("乙方案"))

        // Collapsing the grid restores the retained suggestion and selected index.
        panel.update(
            response: makePanelResponse(gridExpanded: false),
            caretRect: caret
        )
        XCTAssertTrue(panel.hasVisibleAISuggestion)
        XCTAssertEqual(panel.currentAISuggestions, ["甲方案", "乙方案"])
        XCTAssertEqual(panel.currentAISuggestionIndex, 1)
        XCTAssertTrue(labels(in: panel.contentView).contains("乙方案"))
        XCTAssertTrue(labels(in: panel.contentView).contains("2/2"))
    }

    @MainActor
    func testCandidatePanelLegacySetAISuggestionCompatAndNormalization() {
        let panel = CandidatePanel.shared
        panel.hide()
        defer { resetPanel(panel) }

        let caret = NSRect(x: 120, y: 240, width: 1, height: 18)
        panel.update(response: makePanelResponse(), caretRect: caret)
        panel.setAISuggestion("  旧版候选  ")
        XCTAssertEqual(panel.currentAISuggestions, ["旧版候选"])
        XCTAssertEqual(panel.currentAISuggestionIndex, 0)
        XCTAssertTrue(panel.hasVisibleAISuggestion)
        XCTAssertTrue(labels(in: panel.contentView).contains("旧版候选"))

        panel.setAISuggestion(nil)
        XCTAssertEqual(panel.currentAISuggestions, [])
        XCTAssertEqual(panel.currentAISuggestionIndex, 0)
        XCTAssertFalse(panel.hasVisibleAISuggestion)
        // Core candidate bar remains visible even after the AI row clears.
        XCTAssertTrue(panel.isVisible)

        panel.setAISuggestions(["  ", " 甲 ", "乙", "  "])
        XCTAssertEqual(panel.currentAISuggestions, ["甲", "乙"])
        XCTAssertEqual(panel.currentAISuggestionIndex, 0)
        XCTAssertTrue(panel.hasVisibleAISuggestion)

        panel.selectAISuggestion(index: 1)
        XCTAssertEqual(panel.currentAISuggestionIndex, 1)
        panel.setAISuggestions(["甲", "乙"])
        XCTAssertEqual(panel.currentAISuggestionIndex, 0)
    }

    @MainActor
    func testCandidatePanelShowsRecallBadgeForShortWordSuggestions() {
        let panel = CandidatePanel.shared
        panel.hide()
        defer { resetPanel(panel) }
        let caret = NSRect(x: 120, y: 240, width: 1, height: 18)
        panel.update(response: makePanelResponse(), caretRect: caret)
        panel.setAISuggestions(["帆船", "翻窗"], label: "✨ AI 召回")
        panel.contentView?.layoutSubtreeIfNeeded()
        let labels = allSubviews(of: panel.contentView)
            .compactMap { ($0 as? NSTextField)?.stringValue }
        XCTAssertTrue(labels.contains("✨ AI 召回"))
        XCTAssertFalse(labels.contains("✨ AI 整句"))
        XCTAssertEqual(panel.currentAISuggestions, ["帆船", "翻窗"])

        panel.setAISuggestions(["帆船"], label: "✨ AI 整句")
        panel.contentView?.layoutSubtreeIfNeeded()
        let updated = allSubviews(of: panel.contentView)
            .compactMap { ($0 as? NSTextField)?.stringValue }
        XCTAssertTrue(updated.contains("✨ AI 整句"))
        XCTAssertFalse(updated.contains("✨ AI 召回"))
    }

    @MainActor
    func testCandidatePanelOnlyCandidateTextAcceptsAndBadgeHintAreNoOps() {
        let panel = CandidatePanel.shared
        panel.hide()
        defer { resetPanel(panel) }

        let caret = NSRect(x: 120, y: 240, width: 1, height: 18)
        panel.update(response: makePanelResponse(), caretRect: caret)
        panel.setAISuggestions(["你好世界", "拟好事件"])
        panel.contentView?.layoutSubtreeIfNeeded()

        var accepted = 0
        var selected: [Int] = []
        var cycles: [Int] = []
        panel.onAcceptAISuggestion = { accepted += 1 }
        panel.onSelectAISuggestion = { selected.append($0) }
        panel.onCycleAISuggestion = { cycles.append($0) }

        guard
            let textButton = views(withToolTip: "你好世界", in: panel.contentView)
                .first(where: { !($0 is NSTextField) })
        else {
            return XCTFail("missing clickable candidate text button")
        }
        let row = textButton.superview
        let outer = row?.superview
        let badgeLabel = allSubviews(of: panel.contentView)
            .compactMap { $0 as? NSTextField }
            .first(where: { $0.stringValue == "✨ AI 整句" })
        let hintLabel = allSubviews(of: panel.contentView)
            .compactMap { $0 as? NSTextField }
            .first(where: { $0.stringValue == "Tab 采用 · 继续输入忽略" })

        if let outer { click(outer) }
        if let row { click(row) }
        if let badgeLabel {
            click(badgeLabel)
            if let badgeSuperview = badgeLabel.superview { click(badgeSuperview) }
        }
        if let hintLabel { click(hintLabel) }
        XCTAssertEqual(selected, [])
        XCTAssertEqual(accepted, 0)
        XCTAssertEqual(cycles, [])

        click(textButton)
        XCTAssertEqual(selected, [0])
        XCTAssertEqual(accepted, 0)

        // Arrows/count remain independent and only cycle.
        if let nextButton = views(withToolTip: "下一个候选", in: panel.contentView).first {
            click(nextButton)
        } else {
            XCTFail("missing next arrow")
        }
        XCTAssertEqual(cycles.last, 1)
        XCTAssertEqual(selected, [0])
        XCTAssertEqual(accepted, 0)
    }

    @MainActor
    func testCandidatePanelAccessibilityLabelsRolesAndHitAreas() {
        let panel = CandidatePanel.shared
        panel.hide()
        defer { resetPanel(panel) }

        let caret = NSRect(x: 120, y: 240, width: 1, height: 18)
        panel.update(response: makePanelResponse(), caretRect: caret)
        panel.setAISuggestions(["你好世界", "拟好事件", "你号视界"])
        panel.contentView?.layoutSubtreeIfNeeded()

        var accepted = 0
        var selected: [Int] = []
        var cycles: [Int] = []
        panel.onAcceptAISuggestion = { accepted += 1 }
        panel.onSelectAISuggestion = { selected.append($0) }
        panel.onCycleAISuggestion = { cycles.append($0) }

        let views = allSubviews(of: panel.contentView)
        func button(label: String) -> NSView? {
            views.first {
                $0.accessibilityLabel() == label && $0.accessibilityRole() == .button
            }
        }

        guard
            let candidateButton = button(label: "采用当前 AI 候选"),
            let prevButton = button(label: "上一个候选"),
            let nextButton = button(label: "下一个候选"),
            let countButton = button(label: "候选 1/3")
        else {
            return XCTFail("missing accessible AI row controls")
        }

        XCTAssertTrue(candidateButton.accessibilityPerformPress())
        XCTAssertEqual(selected, [0])
        XCTAssertTrue(nextButton.accessibilityPerformPress())
        XCTAssertEqual(cycles.last, 1)
        XCTAssertTrue(prevButton.accessibilityPerformPress())
        XCTAssertEqual(cycles.last, -1)
        XCTAssertTrue(countButton.accessibilityPerformPress())
        XCTAssertEqual(cycles.last, 1)
        XCTAssertEqual(accepted, 0)

        for control in [prevButton, nextButton, countButton] {
            XCTAssertGreaterThanOrEqual(control.frame.width, 28)
            XCTAssertGreaterThanOrEqual(control.frame.height, 28)
        }
        XCTAssertGreaterThanOrEqual(candidateButton.frame.height, 28)
    }

    @MainActor
    func testCandidatePanelLongSuggestionWidthCappedAndTooltipKept() {
        let panel = CandidatePanel.shared
        panel.hide()
        defer { resetPanel(panel) }

        let caret = NSRect(x: 120, y: 240, width: 1, height: 18)
        panel.update(response: makePanelResponse(), caretRect: caret)
        let long = String(repeating: "很长候选", count: 80)
        panel.setAISuggestions([long, "短候选"])
        panel.contentView?.layoutSubtreeIfNeeded()

        let candidateButton = views(withToolTip: long, in: panel.contentView)
            .first(where: { !($0 is NSTextField) })
        XCTAssertNotNil(candidateButton)
        XCTAssertEqual(candidateButton?.toolTip, long)
        let screenWidth = NSScreen.main?.visibleFrame.width ?? 1440
        XCTAssertLessThanOrEqual(
            candidateButton?.frame.width ?? .infinity, min(420, screenWidth) + 4)
    }

    // MARK: - Profile menu labels (pure values used by the input menu)

    func testProfileMenuLabelsAndHotkeyMenuTitle() {
        let unnamed = LLMProviderProfile(
            id: "p1",
            name: "   ",
            base_url: "https://api.example.com/v1",
            model: "model-x",
            temperature: 0.3,
            max_tokens: 512,
            timeout_ms: 15_000,
            streaming: true
        )
        XCTAssertEqual(unnamed.displayName, "默认配置")
        let named = LLMProviderProfile(
            id: "p2",
            name: "  工作  ",
            base_url: "https://api.example.com/v1",
            model: " ",
            temperature: 0.3,
            max_tokens: 512,
            timeout_ms: 15_000,
            streaming: true
        )
        XCTAssertEqual(named.displayName, "工作")
        XCTAssertEqual(named.pickerLabel, "工作 · api.example.com")
        XCTAssertEqual(LLMActionHotkey.optionReturn.paletteMenuTitle, "AI 动作胶囊（⌥↩）…")
        XCTAssertEqual(LLMActionHotkey.none.paletteMenuTitle, "AI 动作胶囊…")
    }
}
