import AppKit
import InputMethodKit
import XCTest
@testable import ChimeIME

final class LLMAlternativesDiffTests: XCTestCase {
    // MARK: - Diff helpers

    private func assertDiffInvariants(
        original: String,
        revised: String,
        maxTokens: Int = LLMTextDiff.defaultMaxTokens,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> [LLMDiffSegment] {
        guard let segments = LLMTextDiff.segments(
            original: original,
            revised: revised,
            maxTokens: maxTokens
        ) else {
            XCTFail("expected diff segments", file: file, line: line)
            return []
        }
        for segment in segments {
            XCTAssertFalse(segment.text.isEmpty, "empty segment", file: file, line: line)
        }
        for index in 1..<max(1, segments.count) {
            XCTAssertNotEqual(
                segments[index - 1].kind,
                segments[index].kind,
                "adjacent operations must be merged",
                file: file,
                line: line
            )
        }
        var originalRebuilt = ""
        var revisedRebuilt = ""
        for segment in segments {
            switch segment.kind {
            case .equal:
                originalRebuilt += segment.text
                revisedRebuilt += segment.text
            case .delete:
                originalRebuilt += segment.text
            case .insert:
                revisedRebuilt += segment.text
            }
        }
        XCTAssertEqual(originalRebuilt, original, file: file, line: line)
        XCTAssertEqual(revisedRebuilt, revised, file: file, line: line)
        return segments
    }

    // MARK: - Diff

    func testDiffIdenticalAndEmpty() {
        XCTAssertEqual(
            LLMTextDiff.segments(original: "今天天气很好", revised: "今天天气很好"),
            [LLMDiffSegment(kind: .equal, text: "今天天气很好")]
        )
        XCTAssertEqual(LLMTextDiff.segments(original: "", revised: ""), [])
        XCTAssertEqual(
            LLMTextDiff.segments(original: "", revised: "新增"),
            [LLMDiffSegment(kind: .insert, text: "新增")]
        )
        XCTAssertEqual(
            LLMTextDiff.segments(original: "删除", revised: ""),
            [LLMDiffSegment(kind: .delete, text: "删除")]
        )
    }

    func testDiffChineseReplaceInsertDelete() {
        XCTAssertEqual(
            LLMTextDiff.segments(original: "今天天气很好", revised: "今天天气不错"),
            [
                LLMDiffSegment(kind: .equal, text: "今天天气"),
                LLMDiffSegment(kind: .delete, text: "很好"),
                LLMDiffSegment(kind: .insert, text: "不错"),
            ]
        )
        XCTAssertEqual(
            LLMTextDiff.segments(original: "你好", revised: "你好世界"),
            [
                LLMDiffSegment(kind: .equal, text: "你好"),
                LLMDiffSegment(kind: .insert, text: "世界"),
            ]
        )
        XCTAssertEqual(
            LLMTextDiff.segments(original: "你好世界", revised: "你好"),
            [
                LLMDiffSegment(kind: .equal, text: "你好"),
                LLMDiffSegment(kind: .delete, text: "世界"),
            ]
        )
        _ = assertDiffInvariants(original: "第一段，第二段。", revised: "第一段，改写的第二段！")
    }

    func testDiffEnglishUsesWordTokens() {
        let segments = assertDiffInvariants(
            original: "The quick brown fox",
            revised: "The fast brown fox"
        )
        XCTAssertEqual(
            segments,
            [
                LLMDiffSegment(kind: .equal, text: "The "),
                LLMDiffSegment(kind: .delete, text: "quick"),
                LLMDiffSegment(kind: .insert, text: "fast"),
                LLMDiffSegment(kind: .equal, text: " brown fox"),
            ]
        )
        // Single-character tweaks inside a word stay word-level (not per-character noise).
        let typo = assertDiffInvariants(original: "recieve", revised: "receive")
        XCTAssertEqual(
            typo,
            [
                LLMDiffSegment(kind: .delete, text: "recieve"),
                LLMDiffSegment(kind: .insert, text: "receive"),
            ]
        )
    }

    func testDiffWhitespaceAndPunctuation() {
        let segments = assertDiffInvariants(
            original: "Hello, world!",
            revised: "Hello world。"
        )
        XCTAssertTrue(segments.contains(where: { $0.kind == .equal && $0.text.contains("Hello") }))
        XCTAssertTrue(segments.contains(where: { $0.kind == .delete && $0.text == "," }))
        XCTAssertTrue(segments.contains(where: { $0.kind == .insert && $0.text == "。" }))

        let spacing = assertDiffInvariants(original: "a b", revised: "a  b")
        XCTAssertEqual(
            spacing,
            [
                LLMDiffSegment(kind: .equal, text: "a"),
                LLMDiffSegment(kind: .delete, text: " "),
                LLMDiffSegment(kind: .insert, text: "  "),
                LLMDiffSegment(kind: .equal, text: "b"),
            ]
        )
    }

    func testDiffMergesAdjacentOperations() {
        XCTAssertEqual(
            LLMTextDiff.segments(original: "甲乙丙", revised: "丁戊己"),
            [
                LLMDiffSegment(kind: .delete, text: "甲乙丙"),
                LLMDiffSegment(kind: .insert, text: "丁戊己"),
            ]
        )
        XCTAssertEqual(
            LLMTextDiff.segments(original: "Hello", revised: "Hi"),
            [
                LLMDiffSegment(kind: .delete, text: "Hello"),
                LLMDiffSegment(kind: .insert, text: "Hi"),
            ]
        )
        _ = assertDiffInvariants(
            original: "alpha beta gamma delta",
            revised: "omega gamma delta epsilon"
        )
    }

    func testDiffFallsBackWhenOverTokenLimit() {
        XCTAssertNil(
            LLMTextDiff.segments(original: "甲乙丙丁戊", revised: "子丑寅卯辰", maxTokens: 3)
        )
        // Common prefix/suffix trimming keeps a tiny edit in a long string within budget.
        let trimmed = assertDiffInvariants(
            original: "共同前缀很长很长很多很多字",
            revised: "共同前缀很长很长很多很多词",
            maxTokens: 4
        )
        XCTAssertTrue(trimmed.contains(where: { $0.kind == .delete && $0.text == "字" }))
        XCTAssertTrue(trimmed.contains(where: { $0.kind == .insert && $0.text == "词" }))

        let longOriginal = String(repeating: "甲", count: 1300) + "原"
        let longRevised = String(repeating: "乙", count: 1300) + "改"
        XCTAssertNil(LLMTextDiff.segments(original: longOriginal, revised: longRevised))
    }

    func testTokenizePreservesTextAndGranularity() {
        let chinese = "今天天气很好"
        XCTAssertEqual(LLMTextDiff.tokenize(chinese), ["今", "天", "天", "气", "很", "好"])

        let english = "The quick, brown fox!"
        XCTAssertEqual(
            LLMTextDiff.tokenize(english),
            ["The", " ", "quick", ",", " ", "brown", " ", "fox", "!"]
        )

        let mixed = "你好 hello 世界"
        let tokens = LLMTextDiff.tokenize(mixed)
        XCTAssertEqual(tokens, ["你", "好", " ", "hello", " ", "世", "界"])
        XCTAssertEqual(tokens.joined(), mixed)
    }

    func testDiffTaskEligibility() {
        XCTAssertTrue(LLMTextDiff.supportsInlineDiff(task: .polish))
        XCTAssertTrue(LLMTextDiff.supportsInlineDiff(task: .rewrite))
        XCTAssertFalse(LLMTextDiff.supportsInlineDiff(task: .translate))
        XCTAssertFalse(LLMTextDiff.supportsInlineDiff(task: .summarize))
        XCTAssertFalse(LLMTextDiff.supportsInlineDiff(task: .convertPinyin))
    }

    func testAttributedDiffStyling() {
        let segments = [
            LLMDiffSegment(kind: .equal, text: "aa"),
            LLMDiffSegment(kind: .insert, text: "bb"),
            LLMDiffSegment(kind: .delete, text: "cc"),
        ]
        let attributed = LLMTextDiff.attributedString(
            segments: segments,
            font: .systemFont(ofSize: 14)
        )
        XCTAssertEqual(attributed.string, "aabbcc")

        let equalAttrs = attributed.attributes(at: 0, effectiveRange: nil)
        XCTAssertNil(equalAttrs[.strikethroughStyle])
        XCTAssertNil(equalAttrs[.backgroundColor])

        let insertAttrs = attributed.attributes(at: 2, effectiveRange: nil)
        XCTAssertNotNil(insertAttrs[.backgroundColor])
        XCTAssertNil(insertAttrs[.strikethroughStyle])
        if let color = (insertAttrs[.foregroundColor] as? NSColor)?.usingColorSpace(.sRGB) {
            XCTAssertGreaterThan(color.greenComponent, color.redComponent)
            XCTAssertGreaterThan(color.greenComponent, color.blueComponent)
        }

        let deleteAttrs = attributed.attributes(at: 4, effectiveRange: nil)
        let strikethrough = deleteAttrs[.strikethroughStyle] as? Int ?? 0
        XCTAssertNotEqual(strikethrough, 0)
        if let color = (deleteAttrs[.foregroundColor] as? NSColor)?.usingColorSpace(.sRGB) {
            XCTAssertGreaterThan(color.redComponent, color.greenComponent)
            XCTAssertGreaterThan(color.redComponent, color.blueComponent)
        }
    }

    // MARK: - Alternative store

    func testAlternativeStoreNewestFirstDedupeAndPerKeyCap() {
        let store = LLMAlternativeStore(maxPerKey: 3, maxKeys: 10)
        let key = LLMAlternativeKey(task: .polish, text: "今天天气很好", instruction: nil)

        XCTAssertEqual(store.alternatives(for: key), [])
        XCTAssertEqual(store.record("版本一", for: key), ["版本一"])
        XCTAssertEqual(store.record("版本二", for: key), ["版本二", "版本一"])
        // Duplicate moves to front without growing the list.
        XCTAssertEqual(store.record("版本一", for: key), ["版本一", "版本二"])
        XCTAssertEqual(store.record("版本三", for: key), ["版本三", "版本一", "版本二"])
        // Per-key cap drops the oldest version.
        XCTAssertEqual(store.record("版本四", for: key), ["版本四", "版本三", "版本一"])
        XCTAssertEqual(store.alternatives(for: key), ["版本四", "版本三", "版本一"])

        // Whitespace/empty records are ignored.
        XCTAssertEqual(store.record("  \n", for: key), ["版本四", "版本三", "版本一"])
        XCTAssertEqual(store.totalAlternativeCount, 3)
    }

    func testAlternativeStoreKeyLRUAndLimits() {
        let store = LLMAlternativeStore(maxPerKey: 2, maxKeys: 2)
        let key1 = LLMAlternativeKey(task: .polish, text: "文本一", instruction: nil)
        let key2 = LLMAlternativeKey(task: .polish, text: "文本二", instruction: nil)
        let key3 = LLMAlternativeKey(task: .rewrite, text: "文本一", instruction: nil)

        store.record("一", for: key1)
        store.record("二", for: key2)
        XCTAssertEqual(store.keyCount, 2)
        // Touching key1 keeps it fresh, so key2 is evicted when key3 arrives.
        XCTAssertEqual(store.alternatives(for: key1), ["一"])
        store.record("三", for: key3)
        XCTAssertEqual(store.keyCount, 2)
        XCTAssertEqual(store.alternatives(for: key2), [])
        XCTAssertEqual(store.alternatives(for: key1), ["一"])
        XCTAssertEqual(store.alternatives(for: key3), ["三"])

        let defaults = LLMAlternativeStore()
        for index in 0..<25 {
            let key = LLMAlternativeKey(task: .polish, text: "text-\(index)", instruction: nil)
            defaults.record("v\(index)", for: key)
        }
        XCTAssertEqual(defaults.keyCount, LLMAlternativeStore.defaultMaxKeys)
        XCTAssertEqual(defaults.maxPerKey, 4)
        let evicted = LLMAlternativeKey(task: .polish, text: "text-0", instruction: nil)
        XCTAssertEqual(defaults.alternatives(for: evicted), [])
        let kept = LLMAlternativeKey(task: .polish, text: "text-24", instruction: nil)
        XCTAssertEqual(defaults.alternatives(for: kept), ["v24"])

        defaults.removeAll()
        XCTAssertEqual(defaults.keyCount, 0)
        XCTAssertEqual(defaults.totalAlternativeCount, 0)
    }

    func testAlternativeKeyDistinguishesTaskTextAndInstruction() {
        let base = LLMAlternativeKey(task: .polish, text: "原文", instruction: "更正式")
        XCTAssertNotEqual(base, LLMAlternativeKey(task: .rewrite, text: "原文", instruction: "更正式"))
        XCTAssertNotEqual(base, LLMAlternativeKey(task: .polish, text: "原文2", instruction: "更正式"))
        XCTAssertNotEqual(base, LLMAlternativeKey(task: .polish, text: "原文", instruction: "更口语"))
        XCTAssertNotEqual(base, LLMAlternativeKey(task: .polish, text: "原文", instruction: nil))
        XCTAssertEqual(
            LLMAlternativeKey(task: .polish, text: "原文", instruction: "  "),
            LLMAlternativeKey(task: .polish, text: "原文", instruction: nil)
        )
        XCTAssertEqual(
            LLMAlternativeKey(task: .polish, text: "原文", instruction: " 更正式 "),
            base
        )

        let store = LLMAlternativeStore(maxPerKey: 4, maxKeys: 8)
        store.record("润色版", for: base)
        XCTAssertEqual(store.alternatives(for: base), ["润色版"])
        let otherTask = LLMAlternativeKey(task: .rewrite, text: "原文", instruction: "更正式")
        XCTAssertEqual(store.alternatives(for: otherTask), [])
        let otherInstruction = LLMAlternativeKey(task: .polish, text: "原文", instruction: nil)
        XCTAssertEqual(store.alternatives(for: otherInstruction), [])
    }

    func testAlternativeKeyIncludesNonSensitiveConfigSignature() {
        let baseConfig = LLMConfigDTO.default
        let key = LLMAlternativeKey(
            task: .polish,
            text: "原文",
            instruction: nil,
            config: baseConfig
        )

        var otherModel = baseConfig
        otherModel.model = "group/other-model"
        var otherBaseURL = baseConfig
        otherBaseURL.base_url = "http://127.0.0.1:9999/v1"
        var otherTemperature = baseConfig
        otherTemperature.temperature = 0.9
        var otherMaxTokens = baseConfig
        otherMaxTokens.max_tokens = 1024

        XCTAssertNotEqual(key, LLMAlternativeKey(task: .polish, text: "原文", instruction: nil, config: otherModel))
        XCTAssertNotEqual(key, LLMAlternativeKey(task: .polish, text: "原文", instruction: nil, config: otherBaseURL))
        XCTAssertNotEqual(key, LLMAlternativeKey(task: .polish, text: "原文", instruction: nil, config: otherTemperature))
        XCTAssertNotEqual(key, LLMAlternativeKey(task: .polish, text: "原文", instruction: nil, config: otherMaxTokens))

        // api_key is deliberately excluded: rotating the secret must keep cached alternatives.
        var otherKey = baseConfig
        otherKey.api_key = "test-secret-not-logged"
        XCTAssertEqual(
            key,
            LLMAlternativeKey(task: .polish, text: "原文", instruction: nil, config: otherKey)
        )

        // Model/temperature changes isolate cache buckets.
        let store = LLMAlternativeStore(maxPerKey: 4, maxKeys: 8)
        store.record("旧模型结果", for: key)
        let newModelKey = LLMAlternativeKey(task: .polish, text: "原文", instruction: nil, config: otherModel)
        XCTAssertEqual(store.alternatives(for: newModelKey), [])
        XCTAssertEqual(store.alternatives(for: key), ["旧模型结果"])
    }

    func testAlternativeInstructionCombinesAndTruncatesExisting() {
        XCTAssertEqual(
            LLMAlternativeStore.alternativeInstruction(original: "请润色", existing: []),
            "请润色"
        )
        XCTAssertEqual(
            LLMAlternativeStore.alternativeInstruction(original: "  ", existing: []),
            ""
        )
        XCTAssertEqual(
            LLMAlternativeStore.alternativeInstruction(original: nil, existing: []),
            ""
        )

        let longVersion = String(repeating: "甲", count: 50)
        let instruction = LLMAlternativeStore.alternativeInstruction(
            original: "请润色得更正式",
            existing: [longVersion, "第二版", "第三版"],
            maxExisting: 2,
            maxCharsPerAlternative: 10
        )
        XCTAssertTrue(instruction.hasPrefix("请润色得更正式\n\n"))
        XCTAssertTrue(instruction.contains("明显不同"))
        XCTAssertTrue(instruction.contains("不要重复已有版本"))
        XCTAssertTrue(instruction.contains("1. \(String(repeating: "甲", count: 10))…"))
        XCTAssertTrue(instruction.contains("2. 第二版"))
        XCTAssertFalse(instruction.contains("第三版"))
        // Base instruction alone (no existing) is never wrapped with the exclusion ask.
        let onlyBase = LLMAlternativeStore.alternativeInstruction(
            original: "请润色",
            existing: ["   "]
        )
        XCTAssertEqual(onlyBase, "请润色")

        // Whitespace is collapsed before excerpting.
        let collapsed = LLMAlternativeStore.alternativeInstruction(
            original: nil,
            existing: ["第一行\n  第二行"]
        )
        XCTAssertTrue(collapsed.contains("1. 第一行 第二行"))
    }

    func testExclusionInstructionContentDedupeAndTruncation() {
        XCTAssertEqual(LLMAlternativeStore.exclusionInstruction(existing: []), "")
        XCTAssertEqual(LLMAlternativeStore.exclusionInstruction(existing: ["  ", "\n"]), "")

        let exclusion = LLMAlternativeStore.exclusionInstruction(
            existing: ["版本一", " 版本一 ", "版本二", "版本三"],
            maxExisting: 3,
            maxCharacters: 20
        )
        XCTAssertTrue(exclusion.hasPrefix("请给出与以下已有版本明显不同的措辞和句式，不要重复已有版本："))
        XCTAssertTrue(exclusion.contains("1. 版本一"))
        XCTAssertTrue(exclusion.contains("2. 版本二"))
        XCTAssertTrue(exclusion.contains("3. 版本三"))
        XCTAssertFalse(exclusion.contains("4. "))
        XCTAssertFalse(exclusion.contains("版本一\n1. 版本一"))

        let longVersion = String(repeating: "甲", count: 30)
        let truncated = LLMAlternativeStore.exclusionInstruction(
            existing: [longVersion, "第二版"],
            maxExisting: 1,
            maxCharacters: 8
        )
        XCTAssertTrue(truncated.contains("1. \(String(repeating: "甲", count: 8))…"))
        XCTAssertFalse(truncated.contains("第二版"))

        // Collapsed whitespace and dedupe after normalization.
        let collapsed = LLMAlternativeStore.exclusionInstruction(
            existing: ["第一行\n  第二行", "第一行 第二行"]
        )
        XCTAssertTrue(collapsed.contains("1. 第一行 第二行"))
        XCTAssertFalse(collapsed.contains("2. "))
    }

    // MARK: - Cycle policy

    func testAlternativeCyclePolicyDecisions() {
        // Streaming running: cancel and request a new alternative, preserving cached ones.
        XCTAssertEqual(
            LLMAlternativeCyclePolicy.decision(
                phase: .running,
                alternativeCount: 2,
                currentIndex: 0
            ),
            .requestNewAlternative
        )
        XCTAssertEqual(
            LLMAlternativeCyclePolicy.decision(
                phase: .running,
                alternativeCount: 0,
                currentIndex: 0,
                streamingEnabled: true
            ),
            .requestNewAlternative
        )
        // Non-streaming running: cannot cancel cleanly, so cycling is a consumed no-op.
        XCTAssertEqual(
            LLMAlternativeCyclePolicy.decision(
                phase: .running,
                alternativeCount: 2,
                currentIndex: 0,
                streamingEnabled: false
            ),
            .ignore
        )
        XCTAssertEqual(
            LLMAlternativeCyclePolicy.decision(
                phase: .running,
                alternativeCount: 0,
                currentIndex: 0,
                streamingEnabled: false
            ),
            .ignore
        )
        // Completed: advance through cached alternatives newest-first.
        XCTAssertEqual(
            LLMAlternativeCyclePolicy.decision(
                phase: .completed(text: "一"),
                alternativeCount: 3,
                currentIndex: 0
            ),
            .selectCached(index: 1)
        )
        XCTAssertEqual(
            LLMAlternativeCyclePolicy.decision(
                phase: .completed(text: "二"),
                alternativeCount: 3,
                currentIndex: 1
            ),
            .selectCached(index: 2)
        )
        // Completed at the last cached alternative: request a new one.
        XCTAssertEqual(
            LLMAlternativeCyclePolicy.decision(
                phase: .completed(text: "三"),
                alternativeCount: 3,
                currentIndex: 2
            ),
            .requestNewAlternative
        )
        XCTAssertEqual(
            LLMAlternativeCyclePolicy.decision(
                phase: .completed(text: "一"),
                alternativeCount: 1,
                currentIndex: 0
            ),
            .requestNewAlternative
        )
        // Failed/cancelled/idle always start a new attempt.
        XCTAssertEqual(
            LLMAlternativeCyclePolicy.decision(
                phase: .failed(message: "err"),
                alternativeCount: 3,
                currentIndex: 1
            ),
            .requestNewAlternative
        )
        XCTAssertEqual(
            LLMAlternativeCyclePolicy.decision(
                phase: .cancelled,
                alternativeCount: 3,
                currentIndex: 0
            ),
            .requestNewAlternative
        )
        XCTAssertEqual(
            LLMAlternativeCyclePolicy.decision(
                phase: .idle,
                alternativeCount: 0,
                currentIndex: 0
            ),
            .requestNewAlternative
        )
    }

    func testCycleHotkeyGate() {
        XCTAssertTrue(
            LLMRewriteController.shouldHandleCycleHotkey(
                previewVisible: true,
                showsVoiceActions: false,
                hotkeyEligible: true,
                hasActiveSession: true
            )
        )
        XCTAssertFalse(
            LLMRewriteController.shouldHandleCycleHotkey(
                previewVisible: false,
                showsVoiceActions: false,
                hotkeyEligible: true,
                hasActiveSession: true
            )
        )
        XCTAssertFalse(
            LLMRewriteController.shouldHandleCycleHotkey(
                previewVisible: true,
                showsVoiceActions: true,
                hotkeyEligible: true,
                hasActiveSession: true
            )
        )
        XCTAssertFalse(
            LLMRewriteController.shouldHandleCycleHotkey(
                previewVisible: true,
                showsVoiceActions: false,
                hotkeyEligible: false,
                hasActiveSession: true
            )
        )
        XCTAssertFalse(
            LLMRewriteController.shouldHandleCycleHotkey(
                previewVisible: true,
                showsVoiceActions: false,
                hotkeyEligible: true,
                hasActiveSession: false
            )
        )
    }

    func testRequestInstructionAndExtraAreSeparatePureHelpers() {
        XCTAssertNil(LLMRewriteController.requestInstruction(nil))
        XCTAssertNil(LLMRewriteController.requestInstruction("  \n"))
        XCTAssertEqual(LLMRewriteController.requestInstruction(" 请更正式 "), "请更正式")

        XCTAssertNil(LLMRewriteController.requestExtra(existing: []))
        XCTAssertNil(LLMRewriteController.requestExtra(existing: ["  "]))
        let extra = LLMRewriteController.requestExtra(existing: ["版本一", "版本二"])
        XCTAssertNotNil(extra)
        XCTAssertTrue(extra?.hasPrefix("请给出与以下已有版本明显不同的措辞和句式") ?? false)
        XCTAssertTrue(extra?.contains("1. 版本一") ?? false)
        XCTAssertTrue(extra?.contains("2. 版本二") ?? false)
        XCTAssertFalse(extra?.contains("请更正式") ?? true)
    }

    @MainActor
    func testHandleCycleHotkeyReturnsFalseWithoutActiveSession() {
        let panel = RewritePreviewPanel.shared
        let controller = LLMRewriteController.shared
        defer {
            controller.dismissForPassthrough()
            panel.dismiss()
        }
        controller.dismissForPassthrough()
        XCTAssertFalse(controller.handleCycleHotkey())

        // Voice previews also have no LLM session; cycling must pass through to the old path.
        panel.present(
            anchor: NSRect(x: 100, y: 100, width: 1, height: 18),
            instruction: "本地改写",
            statusText: "正在本地流式改写…",
            showsVoiceActions: true
        )
        XCTAssertFalse(controller.handleCycleHotkey())
    }

    // MARK: - Preview panel behavior

    @MainActor
    func testPreviewPanelAlternativePositionAndPillState() {
        let panel = RewritePreviewPanel.shared
        defer { panel.dismiss() }
        panel.present(
            anchor: NSRect(x: 100, y: 100, width: 1, height: 18),
            instruction: "AI 润色",
            statusText: "正在调用 AI 润色…",
            showsVoiceActions: false
        )
        XCTAssertEqual(panel.alternativeCurrent, 1)
        XCTAssertEqual(panel.alternativeTotal, 1)
        XCTAssertEqual(panel.currentInstruction, "AI 润色")
        XCTAssertEqual(panel.retryActionTitle, "重试")
        XCTAssertEqual(panel.retryActionKey, "点击")
        XCTAssertEqual(panel.bodyPresentation, .placeholder)

        panel.setAlternativePosition(current: 2, total: 3)
        XCTAssertEqual(panel.alternativeCurrent, 2)
        XCTAssertEqual(panel.alternativeTotal, 3)
        XCTAssertEqual(panel.currentInstruction, "AI 润色 · 备选 2/3")

        panel.setAlternativePosition(current: 9, total: 3)
        XCTAssertEqual(panel.alternativeCurrent, 3)
        panel.setAlternativePosition(current: 0, total: 0)
        XCTAssertEqual(panel.alternativeCurrent, 1)
        XCTAssertEqual(panel.alternativeTotal, 1)
        XCTAssertEqual(panel.currentInstruction, "AI 润色")

        panel.markCompletedRemote(finalText: "改好了", elapsedMs: 12)
        XCTAssertEqual(panel.retryActionTitle, "换一个")
        XCTAssertEqual(panel.retryActionKey, "⇄")

        // Retry/new-alternative generation resets stale `备选 2/2` to the base instruction.
        panel.setAlternativePosition(current: 2, total: 2)
        XCTAssertEqual(panel.currentInstruction, "AI 润色 · 备选 2/2")
        panel.beginRetry(statusText: "正在生成新备选…")
        XCTAssertEqual(panel.alternativeCurrent, 1)
        XCTAssertEqual(panel.alternativeTotal, 1)
        XCTAssertEqual(panel.currentInstruction, "AI 润色")
        XCTAssertEqual(panel.retryActionTitle, "重试")
        XCTAssertEqual(panel.retryActionKey, "点击")
        XCTAssertEqual(panel.bodyPresentation, .placeholder)

        // Failure also resets the counter/instruction to the base.
        panel.setAlternativePosition(current: 2, total: 2)
        panel.showError("超时", title: "AI 润色失败", elapsedMs: 20)
        XCTAssertEqual(panel.alternativeCurrent, 1)
        XCTAssertEqual(panel.alternativeTotal, 1)
        XCTAssertEqual(panel.currentInstruction, "AI 润色")
        XCTAssertEqual(panel.retryActionTitle, "重试")
        XCTAssertEqual(panel.retryActionKey, "点击")
        XCTAssertEqual(panel.bodyPresentation, .error)
    }

    @MainActor
    func testPreviewPanelDiffOnlyForCompletedAndFallsBackToPlain() {
        let panel = RewritePreviewPanel.shared
        defer { panel.dismiss() }

        panel.present(
            anchor: NSRect(x: 100, y: 100, width: 1, height: 18),
            instruction: "AI 润色",
            statusText: "正在调用 AI 润色…",
            showsVoiceActions: false,
            diffOriginal: "今天天气很好"
        )
        XCTAssertEqual(panel.bodyPresentation, .placeholder)
        panel.updateStreamingProgress(text: "今天天气", deltaCount: 1, elapsedMs: 10)
        XCTAssertEqual(panel.bodyPresentation, .plain)
        XCTAssertEqual(panel.bodyScrollAnchor, .bottom)

        panel.markCompletedRemote(finalText: "今天天气不错", elapsedMs: 20)
        XCTAssertEqual(panel.currentRewrittenText, "今天天气不错")
        XCTAssertEqual(panel.bodyPresentation, .diff)

        panel.showAlternative(text: "今日天气不错")
        XCTAssertEqual(panel.currentRewrittenText, "今日天气不错")
        XCTAssertEqual(panel.bodyPresentation, .diff)
        XCTAssertEqual(panel.bodyScrollAnchor, .top)

        panel.beginRetry(statusText: "正在生成新备选…")
        XCTAssertEqual(panel.bodyPresentation, .placeholder)
        XCTAssertTrue(panel.currentRewrittenText.isEmpty)

        panel.showError("网络错误", title: "AI 润色失败")
        XCTAssertEqual(panel.bodyPresentation, .error)

        // No original (translate/summarize/convert or default callers): plain text.
        panel.present(
            anchor: NSRect(x: 100, y: 100, width: 1, height: 18),
            instruction: "AI 翻译",
            statusText: "正在调用 AI 翻译…",
            showsVoiceActions: false
        )
        panel.markCompletedRemote(finalText: "Hello world", elapsedMs: 5)
        XCTAssertEqual(panel.bodyPresentation, .plain)

        // Oversized diff falls back to plain text.
        let longOriginal = String(repeating: "甲", count: 1300) + "原"
        let longRevised = String(repeating: "乙", count: 1300) + "改"
        panel.present(
            anchor: NSRect(x: 100, y: 100, width: 1, height: 18),
            instruction: "AI 润色",
            statusText: "正在调用 AI 润色…",
            showsVoiceActions: false,
            diffOriginal: longOriginal
        )
        panel.markCompletedRemote(finalText: longRevised, elapsedMs: 5)
        XCTAssertEqual(panel.bodyPresentation, .plain)
        XCTAssertEqual(panel.currentRewrittenText, longRevised)
    }

    @MainActor
    func testPreviewPanelAcceptsCurrentAlternative() {
        let panel = RewritePreviewPanel.shared
        var accepted: [String] = []
        panel.onAcceptReplace = { accepted.append($0) }
        defer {
            panel.onAcceptReplace = nil
            panel.onCancel = nil
            panel.dismiss()
        }
        panel.present(
            anchor: NSRect(x: 100, y: 100, width: 1, height: 18),
            instruction: "AI 润色",
            statusText: "正在调用 AI 润色…",
            showsVoiceActions: false,
            diffOriginal: "今天天气很好"
        )
        panel.showAlternative(text: "版本一")
        panel.setAlternativePosition(current: 2, total: 3)
        XCTAssertTrue(panel.handleKeyDown(keyCode: 36, chars: "\r"))
        XCTAssertEqual(accepted, ["版本一"])
    }

    // MARK: - Controller cache reuse integration (no FFI/network)

    @MainActor
    func testControllerReusesCachedAlternativesAndCyclesViaHotkey() {
        let panel = RewritePreviewPanel.shared
        let controller = LLMRewriteController.shared
        let store = controller.alternativeStoreForTesting
        store.removeAll()
        defer {
            controller.dismissForPassthrough()
            store.removeAll()
            panel.onAcceptReplace = nil
            panel.onCopy = nil
            panel.onCancel = nil
            panel.onRetry = nil
            panel.dismiss()
        }

        let original = "今天天气很好"
        let key = LLMAlternativeKey(
            task: .polish,
            text: original,
            instruction: nil,
            config: LLMSettingsStore.shared.config
        )
        store.record("今天天气不错", for: key)
        store.record("今日天气甚佳", for: key) // newest-first: ["今日天气甚佳", "今天天气不错"]

        let range = NSRange(location: 0, length: (original as NSString).length)
        let client = DiffStubTextInput(text: original, selection: range)
        controller.present(
            task: .polish,
            instruction: nil,
            controllerKey: ObjectIdentifier(client),
            client: client,
            range: range,
            originalText: original,
            anchorCaret: NSRect(x: 100, y: 100, width: 1, height: 18)
        )

        // Cache hit: newest cached alternative is shown immediately without a request.
        XCTAssertEqual(panel.currentRewrittenText, "今日天气甚佳")
        XCTAssertEqual(panel.alternativeCurrent, 1)
        XCTAssertEqual(panel.alternativeTotal, 2)
        XCTAssertEqual(panel.bodyPresentation, .diff)
        XCTAssertEqual(panel.retryActionTitle, "换一个")

        // Action hotkey cycles to the next cached alternative (no request).
        XCTAssertTrue(controller.handleCycleHotkey())
        XCTAssertEqual(panel.currentRewrittenText, "今天天气不错")
        XCTAssertEqual(panel.alternativeCurrent, 2)
        XCTAssertEqual(panel.alternativeTotal, 2)

        // Enter accepts the currently displayed alternative.
        XCTAssertTrue(panel.handleKeyDown(keyCode: 36, chars: "\r"))
        XCTAssertEqual(client.insertedText, "今天天气不错")
        XCTAssertEqual(client.insertedRange, range)
    }
}

/// Minimal `IMKTextInput` stub that records inserted text for controller integration tests.
private final class DiffStubTextInput: NSObject, IMKTextInput {
    let text: String
    let selection: NSRange
    var insertedText: String?
    var insertedRange: NSRange?

    init(text: String, selection: NSRange) {
        self.text = text
        self.selection = selection
    }

    func insertText(_ string: Any?, replacementRange: NSRange) {
        insertedText = string as? String
        insertedRange = replacementRange
    }
    func setMarkedText(_ string: Any?, selectionRange: NSRange, replacementRange: NSRange) {}
    func selectedRange() -> NSRange { selection }
    func markedRange() -> NSRange { NSRange(location: NSNotFound, length: 0) }

    func attributedSubstring(from range: NSRange) -> NSAttributedString? {
        let ns = text as NSString
        guard range.location != NSNotFound, range.location >= 0, range.length > 0 else {
            return nil
        }
        guard range.location <= ns.length, range.length <= ns.length - range.location else {
            return nil
        }
        return NSAttributedString(string: ns.substring(with: range))
    }

    func length() -> Int { (text as NSString).length }
    func characterIndex(
        for point: NSPoint,
        tracking mappingMode: IMKLocationToOffsetMappingMode,
        inMarkedRange: UnsafeMutablePointer<ObjCBool>?
    ) -> Int { 0 }
    func attributes(
        forCharacterIndex index: Int,
        lineHeightRectangle lineRect: UnsafeMutablePointer<NSRect>?
    ) -> [AnyHashable: Any]? { nil }
    func validAttributesForMarkedText() -> [Any]? { [] }
    func overrideKeyboard(withKeyboardNamed keyboardUniqueName: String?) {}
    func selectMode(_ modeIdentifier: String?) {}
    func supportsUnicode() -> Bool { true }
    func bundleIdentifier() -> String? { "app.tyrchen.chime.tests" }
    func windowLevel() -> CGWindowLevel { 0 }
    func supportsProperty(_ property: TSMDocumentPropertyTag) -> Bool { false }
    func uniqueClientIdentifierString() -> String? { "ChimeTests" }
    func string(from range: NSRange, actualRange: NSRangePointer?) -> String? { nil }
    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect { .zero }
}
