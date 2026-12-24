import AppKit
import XCTest

@testable import ChimeIME

final class AIWholeSentenceTests: XCTestCase {
    // MARK: - Preedit thresholds (pure)

    func testNormalizedLetterCountIgnoresSeparatorsAndChinesePrefix() {
        XCTAssertEqual(AIWholeSentencePolicy.normalizedLetterCount("ni'hao"), 5)
        XCTAssertEqual(AIWholeSentencePolicy.normalizedLetterCount("ni hao"), 5)
        XCTAssertEqual(AIWholeSentencePolicy.normalizedLetterCount("你好 ni'hao"), 5)
        XCTAssertEqual(AIWholeSentencePolicy.normalizedLetterCount("123 'aBc"), 3)
        XCTAssertEqual(AIWholeSentencePolicy.normalizedLetterCount("你好"), 0)
        XCTAssertEqual(AIWholeSentencePolicy.normalizedLetterCount(""), 0)
    }

    func testSyllableCountSplitsOnApostropheAndWhitespace() {
        XCTAssertEqual(AIWholeSentencePolicy.syllableCount("ni'hao"), 2)
        XCTAssertEqual(AIWholeSentencePolicy.syllableCount("ni hao"), 2)
        XCTAssertEqual(AIWholeSentencePolicy.syllableCount("nihao"), 1)
        XCTAssertEqual(AIWholeSentencePolicy.syllableCount("你好 ni'hao"), 2)
        XCTAssertEqual(AIWholeSentencePolicy.syllableCount("ni'"), 1)
        XCTAssertEqual(AIWholeSentencePolicy.syllableCount("' ' '"), 0)
        XCTAssertEqual(AIWholeSentencePolicy.syllableCount(""), 0)
    }

    func testShouldScheduleRequiresThresholdsAndAllGates() {
        var config = LLMConfigDTO.default
        config.enabled = true
        config.auto_pinyin = true
        config.auto_pinyin_min_chars = 4
        config.api_key = "test-key"

        func eligible(
            preedit: String,
            configOverride: LLMConfigDTO? = nil,
            loaded: Bool = true,
            inlineEnglish: Bool = false,
            secure: Bool = false,
            marked: Bool = true,
            complete: Bool = true
        ) -> Bool {
            AIWholeSentencePolicy.shouldSchedule(
                preedit: preedit,
                config: configOverride ?? config,
                isLoaded: loaded,
                isInlineEnglish: inlineEnglish,
                secureInput: secure,
                hasMarkedPreedit: marked,
                pinyinComplete: complete
            )
        }

        XCTAssertTrue(eligible(preedit: "ni'ha"))  // 4 letters, 2 syllables
        XCTAssertTrue(eligible(preedit: "你好 ni'haoma"))
        XCTAssertFalse(eligible(preedit: "ni'h"))  // 3 letters < 4
        XCTAssertFalse(eligible(preedit: "nihaoma"))  // single syllable
        XCTAssertFalse(eligible(preedit: ""))
        XCTAssertFalse(eligible(preedit: "   "))
        XCTAssertFalse(eligible(preedit: "你好"))
        XCTAssertFalse(eligible(preedit: "ni'ha", loaded: false))
        XCTAssertFalse(eligible(preedit: "ni'ha", inlineEnglish: true))
        XCTAssertFalse(eligible(preedit: "ni'ha", secure: true))
        XCTAssertFalse(eligible(preedit: "ni'ha", marked: false))
        XCTAssertFalse(eligible(preedit: "ni'ha", complete: false))

        var disabled = config
        disabled.enabled = false
        XCTAssertFalse(eligible(preedit: "ni'ha", configOverride: disabled))

        var autoOff = config
        autoOff.auto_pinyin = false
        XCTAssertFalse(eligible(preedit: "ni'ha", configOverride: autoOff))

        // Unsaved/invalid settings drafts must not drive auto conversion.
        var missingKey = config
        missingKey.api_key = ""
        XCTAssertFalse(eligible(preedit: "ni'ha", configOverride: missingKey))

        var badDelay = config
        badDelay.auto_pinyin_delay_ms = 50
        XCTAssertFalse(eligible(preedit: "ni'ha", configOverride: badDelay))
    }

    func testShuangpinFullPinyinDrivesThresholds() {
        var config = LLMConfigDTO.default
        config.enabled = true
        config.auto_pinyin = true
        config.auto_pinyin_min_chars = 6
        config.api_key = "test-key"

        // Shuangpin raw keys (`ul'pb`, 4 letters) are shorter than the threshold, but the
        // restored full pinyin (`shuang'pin`, 9 letters / 2 syllables) must trigger.
        XCTAssertEqual(AIWholeSentencePolicy.normalizedLetterCount("shuang'pin"), 9)
        XCTAssertEqual(AIWholeSentencePolicy.syllableCount("shuang'pin"), 2)
        XCTAssertTrue(
            AIWholeSentencePolicy.shouldSchedule(
                preedit: "shuang'pin",
                config: config,
                isLoaded: true,
                isInlineEnglish: false,
                secureInput: false,
                hasMarkedPreedit: true
            )
        )
        // A single restored syllable still fails the >=2 syllable gate.
        XCTAssertFalse(
            AIWholeSentencePolicy.shouldSchedule(
                preedit: "shuang",
                config: config,
                isLoaded: true,
                isInlineEnglish: false,
                secureInput: false,
                hasMarkedPreedit: true
            )
        )

        // Code-switch text (`chrome`) is complete but a single syllable, so it must not trigger.
        XCTAssertEqual(AIWholeSentencePolicy.normalizedLetterCount("chrome"), 6)
        XCTAssertEqual(AIWholeSentencePolicy.syllableCount("chrome"), 1)
        XCTAssertFalse(
            AIWholeSentencePolicy.shouldSchedule(
                preedit: "chrome",
                config: config,
                isLoaded: true,
                isInlineEnglish: false,
                secureInput: false,
                hasMarkedPreedit: true,
                pinyinComplete: true
            )
        )

        // Odd trailing Shuangpin keys (`ul'p` / `ulb`) are incomplete and must not trigger.
        for (raw, full) in [("ul'p", "shuang'p"), ("ulb", "shuang'b")] {
            let response = ChimeResponse(
                handled: true,
                committed_text: "",
                preedit_text: raw,
                pinyin_text: full,
                pinyin_complete: false,
                candidates: [],
                highlighted_index: 0,
                page_index: 0,
                total_pages: 0,
                inline_english_mode: false,
                chinese_punctuation: true,
                grid_expanded: false,
                ghost_text: "",
                candidate_layout: "horizontal",
                generation_id: 9
            )
            XCTAssertEqual(response.effectivePinyinText, full)
            XCTAssertFalse(response.pinyin_complete)
            XCTAssertFalse(
                AIWholeSentencePolicy.shouldSchedule(
                    preedit: response.effectivePinyinText,
                    config: config,
                    isLoaded: true,
                    isInlineEnglish: false,
                    secureInput: false,
                    hasMarkedPreedit: true,
                    pinyinComplete: response.pinyin_complete
                )
            )
        }
        XCTAssertFalse(
            AIWholeSentencePolicy.shouldSchedule(
                preedit: "shuang'pin",
                config: config,
                isLoaded: true,
                isInlineEnglish: false,
                secureInput: false,
                hasMarkedPreedit: true,
                pinyinComplete: false
            )
        )
        // Complete `ul'pb` reconstructs to `shuang'pin` and triggers.
        XCTAssertTrue(
            AIWholeSentencePolicy.shouldSchedule(
                preedit: "shuang'pin",
                config: config,
                isLoaded: true,
                isInlineEnglish: false,
                secureInput: false,
                hasMarkedPreedit: true,
                pinyinComplete: true
            )
        )
    }

    // MARK: - Context stripping / sanitization (pure)

    func testPinyinPortionExtractsTrailingASCIIPinyin() {
        XCTAssertEqual(AIWholeSentencePolicy.pinyinPortion(of: "ni'hao"), "ni'hao")
        XCTAssertEqual(AIWholeSentencePolicy.pinyinPortion(of: "你好 ni'hao"), "ni'hao")
        XCTAssertEqual(AIWholeSentencePolicy.pinyinPortion(of: "  你好  "), "")
    }

    func testStripTrailingPreeditRemovesCurrentCompositionOnly() {
        XCTAssertEqual(
            AIWholeSentencePolicy.stripTrailingPreedit(from: "ni'hao", preedit: "ni'hao"),
            ""
        )
        XCTAssertEqual(
            AIWholeSentencePolicy.stripTrailingPreedit(
                from: "今天天气 ni'hao", preedit: "ni'hao"),
            "今天天气 "
        )
        XCTAssertEqual(
            AIWholeSentencePolicy.stripTrailingPreedit(
                from: "今天天气nihao", preedit: "ni'hao"),
            "今天天气"
        )
        XCTAssertEqual(
            AIWholeSentencePolicy.stripTrailingPreedit(
                from: "hello ni hao", preedit: "ni'hao"),
            "hello "
        )
        XCTAssertEqual(
            AIWholeSentencePolicy.stripTrailingPreedit(
                from: "前文你好 ni'hao", preedit: "你好 ni'hao"),
            "前文"
        )
        XCTAssertEqual(
            AIWholeSentencePolicy.stripTrailingPreedit(
                from: "前面 hello", preedit: "ni'hao"),
            "前面 hello"
        )
        XCTAssertEqual(
            AIWholeSentencePolicy.stripTrailingPreedit(from: "你好", preedit: "ni'hao"),
            "你好"
        )
    }

    func testSanitizeContextTrimsStripsAndCapsCharacters() {
        XCTAssertEqual(
            AIWholeSentencePolicy.sanitizeContext("  前文 ni'hao  ", preedit: "ni'hao"),
            "前文"
        )
        let long = String(repeating: "甲", count: 300) + " ni'hao"
        let sanitized = AIWholeSentencePolicy.sanitizeContext(long, preedit: "ni'hao")
        XCTAssertEqual(sanitized, String(repeating: "甲", count: 240))
        XCTAssertEqual(sanitized.count, 240)
        XCTAssertEqual(
            AIWholeSentencePolicy.sanitizeContext(" 前文 ", preedit: "", maxCharacters: 0),
            "前文"
        )
    }

    func testSanitizeContextStripsRawFirstThenFullShuangpinPreedits() {
        // Marked text displays raw Xiaohe keys: strip raw first.
        XCTAssertEqual(
            AIWholeSentencePolicy.sanitizeContext(
                "前文 ul'pb",
                preedit: "shuang'pin",
                rawPreedit: "ul'pb"
            ),
            "前文"
        )
        // Marked text displays the restored full pinyin: strip full first.
        XCTAssertEqual(
            AIWholeSentencePolicy.sanitizeContext(
                "前文 shuang'pin",
                preedit: "shuang'pin",
                rawPreedit: "ul'pb"
            ),
            "前文"
        )
        // Partial Chinese prefix is included in both full and raw preedit text.
        XCTAssertEqual(
            AIWholeSentencePolicy.sanitizeContext(
                "前文你好 ul'pb",
                preedit: "你好 shuang'pin",
                rawPreedit: "你好 ul'pb"
            ),
            "前文"
        )
        XCTAssertEqual(
            AIWholeSentencePolicy.sanitizeContext(
                "前文你好 shuang'pin",
                preedit: "你好 shuang'pin",
                rawPreedit: "你好 ul'pb"
            ),
            "前文"
        )
        // Unrelated context remains intact.
        XCTAssertEqual(
            AIWholeSentencePolicy.sanitizeContext(
                "前面 hello",
                preedit: "shuang'pin",
                rawPreedit: "ul'pb"
            ),
            "前面 hello"
        )
        // Zero-initial single-letter syllables: raw `aa` expands to full `a`, so raw must be
        // stripped before full to avoid leaving a stray raw head (`前文a`).
        XCTAssertEqual(
            AIWholeSentencePolicy.sanitizeContext(
                "前文aaniwota",
                preedit: "a'ni'wo'ta",
                rawPreedit: "aa'ni'wo'ta"
            ),
            "前文"
        )
        XCTAssertEqual(
            AIWholeSentencePolicy.sanitizeContext(
                "前文aa'ni'wo'ta",
                preedit: "a'ni'wo'ta",
                rawPreedit: "aa'ni'wo'ta"
            ),
            "前文"
        )
        // If the client displays the restored full pinyin, raw misses and full strips it.
        XCTAssertEqual(
            AIWholeSentencePolicy.sanitizeContext(
                "前文a'ni'wo'ta",
                preedit: "a'ni'wo'ta",
                rawPreedit: "aa'ni'wo'ta"
            ),
            "前文"
        )
        // Partial-prefix composition with zero-initial raw keys.
        XCTAssertEqual(
            AIWholeSentencePolicy.sanitizeContext(
                "前文你好 aa'ni'wo'ta",
                preedit: "你好 a'ni'wo'ta",
                rawPreedit: "你好 aa'ni'wo'ta"
            ),
            "前文"
        )
    }

    // MARK: - Tab decision (pure)

    func testPlainTabAndAcceptancePolicy() {
        XCTAssertTrue(AIWholeSentencePolicy.isPlainTab(keyCode: 48, flags: .init()))
        XCTAssertTrue(AIWholeSentencePolicy.isPlainTab(keyCode: 48, flags: [.capsLock]))
        XCTAssertFalse(AIWholeSentencePolicy.isPlainTab(keyCode: 48, flags: [.shift]))
        XCTAssertFalse(AIWholeSentencePolicy.isPlainTab(keyCode: 48, flags: [.command]))
        XCTAssertFalse(AIWholeSentencePolicy.isPlainTab(keyCode: 48, flags: [.control]))
        XCTAssertFalse(AIWholeSentencePolicy.isPlainTab(keyCode: 48, flags: [.option]))
        XCTAssertFalse(AIWholeSentencePolicy.isPlainTab(keyCode: 49, flags: .init()))

        XCTAssertTrue(
            AIWholeSentencePolicy.shouldAcceptAISuggestion(
                isPlainTab: true,
                hasSuggestion: true,
                controllerMatches: true,
                isComposing: true,
                panelVisible: true,
                gatesPass: true
            )
        )
        // No suggestion: Tab must pass through to the normal candidate/ghost logic.
        XCTAssertFalse(
            AIWholeSentencePolicy.shouldAcceptAISuggestion(
                isPlainTab: true,
                hasSuggestion: false,
                controllerMatches: true,
                isComposing: true,
                panelVisible: true,
                gatesPass: true
            )
        )
        XCTAssertFalse(
            AIWholeSentencePolicy.shouldAcceptAISuggestion(
                isPlainTab: false,
                hasSuggestion: true,
                controllerMatches: true,
                isComposing: true,
                panelVisible: true,
                gatesPass: true
            )
        )
        XCTAssertFalse(
            AIWholeSentencePolicy.shouldAcceptAISuggestion(
                isPlainTab: true,
                hasSuggestion: true,
                controllerMatches: false,
                isComposing: true,
                panelVisible: true,
                gatesPass: true
            )
        )
        XCTAssertFalse(
            AIWholeSentencePolicy.shouldAcceptAISuggestion(
                isPlainTab: true,
                hasSuggestion: true,
                controllerMatches: true,
                isComposing: false,
                panelVisible: true,
                gatesPass: true
            )
        )
        XCTAssertFalse(
            AIWholeSentencePolicy.shouldAcceptAISuggestion(
                isPlainTab: true,
                hasSuggestion: true,
                controllerMatches: true,
                isComposing: true,
                panelVisible: false,
                gatesPass: true
            )
        )
        XCTAssertFalse(
            AIWholeSentencePolicy.shouldAcceptAISuggestion(
                isPlainTab: true,
                hasSuggestion: true,
                controllerMatches: true,
                isComposing: true,
                panelVisible: true,
                gatesPass: false
            )
        )
    }

    func testCoreResponseActionReschedulesNonEmptyPreeditWhileConfigLoads() {
        XCTAssertEqual(
            AIWholeSentencePolicy.coreResponseAction(
                preedit: "womne",
                activeSessionPreedit: nil,
                controllerMatches: true,
                phase: .idle,
                gatesPass: false,
                configLoaded: false
            ),
            .reschedule
        )
        XCTAssertEqual(
            AIWholeSentencePolicy.coreResponseAction(
                preedit: "   ",
                activeSessionPreedit: nil,
                controllerMatches: true,
                phase: .idle,
                gatesPass: false,
                configLoaded: false
            ),
            .clear
        )
        XCTAssertEqual(
            AIWholeSentencePolicy.coreResponseAction(
                preedit: "nihaoshijie",
                activeSessionPreedit: nil,
                controllerMatches: true,
                phase: .idle,
                gatesPass: false,
                configLoaded: true
            ),
            .clear
        )
    }

    func testCoreResponseActionKeepsSamePreeditAndReschedulesChanges() {
        for phase in [
            AIWholeSentenceTracker.Phase.debouncing,
            .requesting,
            .suggested,
        ] {
            XCTAssertEqual(
                AIWholeSentencePolicy.coreResponseAction(
                    preedit: "ni'hao",
                    activeSessionPreedit: "ni'hao",
                    controllerMatches: true,
                    phase: phase,
                    gatesPass: true
                ),
                .keep
            )
        }
        XCTAssertEqual(
            AIWholeSentencePolicy.coreResponseAction(
                preedit: "ni'hao",
                activeSessionPreedit: "ni'hao",
                controllerMatches: true,
                phase: .requesting,
                gatesPass: false
            ),
            .clear
        )
        XCTAssertEqual(
            AIWholeSentencePolicy.coreResponseAction(
                preedit: "",
                activeSessionPreedit: "ni'hao",
                controllerMatches: true,
                phase: .suggested,
                gatesPass: true
            ),
            .clear
        )
        XCTAssertEqual(
            AIWholeSentencePolicy.coreResponseAction(
                preedit: "ni'hao'ma",
                activeSessionPreedit: "ni'hao",
                controllerMatches: true,
                phase: .suggested,
                gatesPass: true
            ),
            .reschedule
        )
        XCTAssertEqual(
            AIWholeSentencePolicy.coreResponseAction(
                preedit: "ni'hao",
                activeSessionPreedit: "ni'hao",
                controllerMatches: false,
                phase: .suggested,
                gatesPass: true
            ),
            .reschedule
        )
        XCTAssertEqual(
            AIWholeSentencePolicy.coreResponseAction(
                preedit: "ni'hao",
                activeSessionPreedit: "ni'hao",
                controllerMatches: true,
                phase: .failed,
                gatesPass: true
            ),
            .reschedule
        )
        // Shuangpin full+raw both matching keeps the active request/suggestion.
        XCTAssertEqual(
            AIWholeSentencePolicy.coreResponseAction(
                preedit: "shuang'pin",
                activeSessionPreedit: "shuang'pin",
                rawPreedit: "ul'pb",
                activeSessionRawPreedit: "ul'pb",
                controllerMatches: true,
                phase: .requesting,
                gatesPass: true
            ),
            .keep
        )
        // Xiaohe `jv` vs `ju` both reconstruct to full `ju`; raw marked-text change reschedules.
        XCTAssertEqual(
            AIWholeSentencePolicy.coreResponseAction(
                preedit: "ju",
                activeSessionPreedit: "ju",
                rawPreedit: "ju",
                activeSessionRawPreedit: "jv",
                controllerMatches: true,
                phase: .suggested,
                gatesPass: true
            ),
            .reschedule
        )
        // Full pinyin changing reschedules even with unchanged raw keys.
        XCTAssertEqual(
            AIWholeSentencePolicy.coreResponseAction(
                preedit: "shuang'pin",
                activeSessionPreedit: "shuang",
                rawPreedit: "ul'pb",
                activeSessionRawPreedit: "ul'pb",
                controllerMatches: true,
                phase: .suggested,
                gatesPass: true
            ),
            .reschedule
        )
        // Incomplete Shuangpin (odd trailing key) clears instead of keeping/rescheduling.
        XCTAssertEqual(
            AIWholeSentencePolicy.coreResponseAction(
                preedit: "shuang'p",
                activeSessionPreedit: "shuang'pin",
                rawPreedit: "ul'p",
                activeSessionRawPreedit: "ul'pb",
                controllerMatches: true,
                phase: .suggested,
                gatesPass: true,
                pinyinComplete: false,
                activeSessionComplete: true
            ),
            .clear
        )
        XCTAssertEqual(
            AIWholeSentencePolicy.coreResponseAction(
                preedit: "ju",
                activeSessionPreedit: "ju",
                rawPreedit: "jv",
                activeSessionRawPreedit: "jv",
                controllerMatches: true,
                phase: .requesting,
                gatesPass: true,
                pinyinComplete: true,
                activeSessionComplete: false
            ),
            .clear
        )
    }

    func testChimeResponsePinyinTextFallbackAndPreference() throws {
        func decode(_ extra: String) throws -> ChimeResponse {
            let json = """
                {"handled":true,"committed_text":"","preedit_text":"ul'pb",\(extra)"candidates":[],"highlighted_index":0,"page_index":0,"total_pages":0,"inline_english_mode":false,"chinese_punctuation":true,"grid_expanded":false,"ghost_text":"","candidate_layout":"horizontal","generation_id":1}
                """
            return try JSONDecoder().decode(ChimeResponse.self, from: Data(json.utf8))
        }

        // Older engine payloads omit `pinyin_text`/`pinyin_complete`: fall back to raw preedit
        // and treat the composition as complete.
        let legacy = try decode("")
        XCTAssertEqual(legacy.pinyin_text, "")
        XCTAssertEqual(legacy.pinyin_complete, true)
        XCTAssertEqual(legacy.preedit_text, "ul'pb")
        XCTAssertEqual(legacy.effectivePinyinText, "ul'pb")

        // New payloads prefer restored full pinyin and decode pinyin_complete explicitly.
        let modern = try decode("\"pinyin_text\":\"shuang'pin\",")
        XCTAssertEqual(modern.pinyin_text, "shuang'pin")
        XCTAssertEqual(modern.pinyin_complete, true)
        XCTAssertEqual(modern.preedit_text, "ul'pb")
        XCTAssertEqual(modern.effectivePinyinText, "shuang'pin")

        let incomplete = try decode(
            "\"pinyin_text\":\"shuang'p\",\"pinyin_complete\":false,"
        )
        XCTAssertEqual(incomplete.pinyin_text, "shuang'p")
        XCTAssertEqual(incomplete.pinyin_complete, false)
        XCTAssertEqual(incomplete.effectivePinyinText, "shuang'p")

        let explicit = ChimeResponse(
            handled: true,
            committed_text: "",
            preedit_text: "ul'pb",
            pinyin_text: "shuang'pin",
            candidates: [],
            highlighted_index: 0,
            page_index: 0,
            total_pages: 0,
            inline_english_mode: false,
            chinese_punctuation: true,
            grid_expanded: false,
            ghost_text: "",
            candidate_layout: "horizontal",
            generation_id: 2
        )
        XCTAssertEqual(explicit.effectivePinyinText, "shuang'pin")
        XCTAssertEqual(explicit.pinyin_complete, true)

        let explicitIncomplete = ChimeResponse(
            handled: true,
            committed_text: "",
            preedit_text: "ul'p",
            pinyin_text: "shuang'p",
            pinyin_complete: false,
            candidates: [],
            highlighted_index: 0,
            page_index: 0,
            total_pages: 0,
            inline_english_mode: false,
            chinese_punctuation: true,
            grid_expanded: false,
            ghost_text: "",
            candidate_layout: "horizontal",
            generation_id: 3
        )
        XCTAssertEqual(explicitIncomplete.pinyin_complete, false)
    }

    // MARK: - Generation / cancellation state machine (pure)

    func testTrackerIgnoresLateAndDuplicateEventsAndAcceptsOnce() {
        var tracker = AIWholeSentenceTracker()
        let first = tracker.beginDebounce()
        XCTAssertNil(first.cancelledRequestID)
        XCTAssertEqual(tracker.phase, .debouncing)
        XCTAssertTrue(tracker.beginRequest(generation: first.generation))
        XCTAssertTrue(tracker.registerRequestID(11, generation: first.generation))
        XCTAssertEqual(tracker.requestID, 11)

        // Mismatched request id ignored while still requesting.
        XCTAssertEqual(
            tracker.receiveFinal(
                generation: first.generation,
                requestID: 99,
                status: AIWholeSentenceStreamEvent.statusOK,
                text: "错"
            ),
            .ignored
        )
        XCTAssertEqual(tracker.phase, .requesting)

        // A new debounce cancels the old request; late old-generation finals are ignored.
        let second = tracker.beginDebounce()
        XCTAssertEqual(second.cancelledRequestID, 11)
        XCTAssertNotEqual(second.generation, first.generation)
        XCTAssertEqual(
            tracker.receiveFinal(
                generation: first.generation,
                requestID: 11,
                status: AIWholeSentenceStreamEvent.statusOK,
                text: "迟到"
            ),
            .ignored
        )

        XCTAssertTrue(tracker.beginRequest(generation: second.generation))
        XCTAssertTrue(tracker.registerRequestID(22, generation: second.generation))
        XCTAssertEqual(
            tracker.receiveFinal(
                generation: second.generation,
                requestID: 22,
                status: AIWholeSentenceStreamEvent.statusOK,
                text: "  你好世界 \n"
            ),
            .suggested("你好世界")
        )
        XCTAssertEqual(tracker.suggestion, "你好世界")
        XCTAssertEqual(tracker.phase, .suggested)
        // Duplicate final for the same completed request is ignored.
        XCTAssertEqual(
            tracker.receiveFinal(
                generation: second.generation,
                requestID: 22,
                status: AIWholeSentenceStreamEvent.statusOK,
                text: "覆盖"
            ),
            .ignored
        )
        XCTAssertEqual(tracker.suggestion, "你好世界")

        let consumed = tracker.consumeForAccept()
        XCTAssertEqual(consumed?.text, "你好世界")
        XCTAssertNil(consumed?.cancelledRequestID)
        XCTAssertNil(tracker.suggestion)
        XCTAssertEqual(tracker.phase, .idle)
        XCTAssertNil(tracker.consumeForAccept())
    }

    func testTrackerHandlesFailureCancelEmptyAndClear() {
        var tracker = AIWholeSentenceTracker()
        let g1 = tracker.beginDebounce().generation
        XCTAssertTrue(tracker.beginRequest(generation: g1))
        XCTAssertTrue(tracker.registerRequestID(31, generation: g1))
        XCTAssertEqual(
            tracker.receiveFinal(
                generation: g1,
                requestID: 31,
                status: AIWholeSentenceStreamEvent.statusCancelled,
                text: ""
            ),
            .failed
        )
        XCTAssertNil(tracker.suggestion)
        XCTAssertEqual(tracker.phase, .failed)

        let g2 = tracker.beginDebounce().generation
        XCTAssertTrue(tracker.beginRequest(generation: g2))
        XCTAssertTrue(tracker.registerRequestID(32, generation: g2))
        XCTAssertEqual(
            tracker.receiveFinal(
                generation: g2,
                requestID: 32,
                status: AIWholeSentenceStreamEvent.statusOK,
                text: "   "
            ),
            .failed
        )
        XCTAssertNil(tracker.suggestion)

        let g3 = tracker.beginDebounce().generation
        XCTAssertTrue(tracker.beginRequest(generation: g3))
        XCTAssertTrue(tracker.registerRequestID(33, generation: g3))
        XCTAssertEqual(tracker.clear(), 33)
        XCTAssertEqual(tracker.phase, .idle)
        XCTAssertNil(tracker.clear())
        XCTAssertEqual(
            tracker.receiveFinal(
                generation: g3,
                requestID: 33,
                status: AIWholeSentenceStreamEvent.statusOK,
                text: "迟到"
            ),
            .ignored
        )
    }

    // MARK: - Candidate panel integration (AppKit, headless-safe)

    @MainActor
    func testCandidatePanelKeepsCandidatesAndAnchorWhenAISuggestionChanges() {
        let panel = CandidatePanel.shared
        panel.hide()
        defer { panel.hide() }

        let response = makeResponse(
            preedit: "ni'hao",
            candidates: [
                ChimeCandidate(text: "你好", score: 1, kind: "Phrase", consumed_bytes: 5),
                ChimeCandidate(text: "拟好", score: 0.5, kind: "Phrase", consumed_bytes: 5),
            ]
        )
        let caret = NSRect(x: 120, y: 240, width: 1, height: 18)
        panel.update(response: response, caretRect: caret)
        let anchor = panel.activeAnchorCaret
        XCTAssertTrue(panel.isVisible)
        XCTAssertNotNil(anchor)

        panel.setAISuggestion("你好世界")
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(panel.activeAnchorCaret, anchor)

        // Clearing the AI pill keeps the original candidate panel and its locked anchor alive.
        panel.setAISuggestion(nil)
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(panel.activeAnchorCaret, anchor)
    }

    @MainActor
    func testCandidatePanelRequiresVisibilityForAISuggestion() {
        let panel = CandidatePanel.shared
        panel.hide()
        defer { panel.hide() }

        let caret = NSRect(x: 120, y: 240, width: 1, height: 18)
        let candidates = [
            ChimeCandidate(text: "你好", score: 1, kind: "Phrase", consumed_bytes: 5)
        ]
        let empty = makeResponse(preedit: "", candidates: [], ghost: "")

        // A hidden panel never stores an invisible suggestion.
        panel.setAISuggestion("  你好世界  ")
        panel.update(response: empty, caretRect: caret)
        XCTAssertFalse(panel.isVisible)

        // Visible panel with candidates accepts the AI row; an AI-only core response keeps
        // the panel visible until hide() clears the suggestion.
        panel.update(
            response: makeResponse(preedit: "ni'hao", candidates: candidates),
            caretRect: caret
        )
        XCTAssertTrue(panel.isVisible)
        panel.setAISuggestion("  你好世界  ")
        XCTAssertTrue(panel.isVisible)
        panel.update(response: empty, caretRect: caret)
        XCTAssertTrue(panel.isVisible)

        panel.hide()
        XCTAssertNil(panel.activeAnchorCaret)
        panel.update(response: empty, caretRect: caret)
        XCTAssertFalse(panel.isVisible)
    }

    func testPreservedVerticalPlacementFlipsWhenExpandedPillNoLongerFits() {
        let visible = NSRect(x: 0, y: 0, width: 1_000, height: 900)
        let bottomAnchor = NSRect(x: 100, y: 100, width: 1, height: 18)

        let below = CandidatePanel.preservedVerticalPlacement(
            fittingHeight: 60,
            lockedAnchor: bottomAnchor,
            visible: visible,
            previouslyPlacedAbove: false
        )
        XCTAssertFalse(below.placedAbove)
        XCTAssertEqual(below.y, 34)

        let flipped = CandidatePanel.preservedVerticalPlacement(
            fittingHeight: 110,
            lockedAnchor: bottomAnchor,
            visible: visible,
            previouslyPlacedAbove: false
        )
        XCTAssertTrue(flipped.placedAbove)
        XCTAssertEqual(flipped.y, 124)

        let topAnchor = NSRect(x: 100, y: 800, width: 1, height: 18)
        let flippedDown = CandidatePanel.preservedVerticalPlacement(
            fittingHeight: 100,
            lockedAnchor: topAnchor,
            visible: visible,
            previouslyPlacedAbove: true
        )
        XCTAssertFalse(flippedDown.placedAbove)
        XCTAssertEqual(flippedDown.y, 694)

        let midAnchor = NSRect(x: 100, y: 400, width: 1, height: 18)
        let keptAbove = CandidatePanel.preservedVerticalPlacement(
            fittingHeight: 60,
            lockedAnchor: midAnchor,
            visible: visible,
            previouslyPlacedAbove: true
        )
        XCTAssertTrue(keptAbove.placedAbove)
        XCTAssertEqual(keptAbove.y, 424)
    }

    func testTrackerRecallFilteringNormalizesCasePunctuationAndCapsAfterFilter() {
        var tracker = AIWholeSentenceTracker()
        let generation = tracker.beginDebounce().generation
        XCTAssertTrue(tracker.beginRequest(generation: generation))
        XCTAssertTrue(tracker.registerRequestID(89, generation: generation))
        let outcome = tracker.receiveFinal(
            generation: generation,
            requestID: 89,
            status: AIWholeSentenceStreamEvent.statusOK,
            text: #"{"candidates":["chrome","帆船。","翻窗","翻窗。","翻船","额外"]}"#,
            excluding: ["chrome", "帆船"]
        )
        XCTAssertEqual(outcome, .suggested("翻窗"))
        XCTAssertEqual(tracker.suggestions, ["翻窗", "翻船", "额外"])
    }

    func testTrackerRecallFinalFiltersLocalDuplicateCandidates() {
        var tracker = AIWholeSentenceTracker()
        let generation = tracker.beginDebounce().generation
        XCTAssertTrue(tracker.beginRequest(generation: generation))
        XCTAssertTrue(tracker.registerRequestID(88, generation: generation))
        let outcome = tracker.receiveFinal(
            generation: generation,
            requestID: 88,
            status: AIWholeSentenceStreamEvent.statusOK,
            text: #"{"candidates":["翻窗","帆船","帆船","方窗"]}"#,
            excluding: ["翻窗", "方窗"]
        )
        XCTAssertEqual(outcome, .suggested("帆船"))
        XCTAssertEqual(tracker.suggestions, ["帆船"])
        XCTAssertEqual(tracker.currentSuggestion, "帆船")
    }

    @MainActor
    private func makeResponse(
        preedit: String,
        pinyinText: String = "",
        pinyinComplete: Bool = true,
        candidates: [ChimeCandidate],
        ghost: String = ""
    ) -> ChimeResponse {
        ChimeResponse(
            handled: true,
            committed_text: "",
            preedit_text: preedit,
            pinyin_text: pinyinText,
            pinyin_complete: pinyinComplete,
            candidates: candidates,
            highlighted_index: 0,
            page_index: 0,
            total_pages: candidates.isEmpty ? 0 : 1,
            inline_english_mode: false,
            chinese_punctuation: true,
            grid_expanded: false,
            ghost_text: ghost,
            candidate_layout: "horizontal",
            candidate_font_size: 15,
            generation_id: 42
        )
    }
}
