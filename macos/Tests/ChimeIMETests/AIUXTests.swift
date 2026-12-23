import AppKit
import InputMethodKit
import XCTest
@testable import ChimeIME

final class AIUXTests: XCTestCase {
    // MARK: - Current-sentence splitting (pure)

    func testSplitChineseSentencesAndIncludedPunctuation() {
        let doc = "第一句。第二句！第三句？"
        let ns = doc as NSString

        let midThird = ns.range(of: "第三句").location + 1
        let third = AITextContextExtractor.splitCurrentSentence(in: doc, caretOffset: midThird)
        XCTAssertEqual(third?.text, "第三句？")
        XCTAssertEqual(third?.range, ns.range(of: "第三句？"))

        let atEnd = AITextContextExtractor.splitCurrentSentence(in: doc, caretOffset: ns.length)
        XCTAssertEqual(atEnd?.text, "第三句？")
        XCTAssertEqual(atEnd?.range, ns.range(of: "第三句？"))

        let startSecond = AITextContextExtractor.splitCurrentSentence(in: doc, caretOffset: 4)
        XCTAssertEqual(startSecond?.text, "第二句！")

        let trailing = AITextContextExtractor.splitCurrentSentence(in: "第一句。 ", caretOffset: 5)
        XCTAssertEqual(trailing?.text, "第一句。")

        let spacedDoc = "第一句。 第二句"
        let spaced = AITextContextExtractor.splitCurrentSentence(in: spacedDoc, caretOffset: 7)
        XCTAssertEqual(spaced?.text, "第二句")
        XCTAssertEqual(spaced?.range, (spacedDoc as NSString).range(of: "第二句"))
    }

    func testSplitChineseClosingQuotesAndConsecutiveTerminators() {
        let quoted = "他说：“你好。”下一句。"
        let ns = quoted as NSString
        let next = AITextContextExtractor.splitCurrentSentence(
            in: quoted,
            caretOffset: ns.range(of: "下一句").location + 1
        )
        XCTAssertEqual(next?.text, "下一句。")
        XCTAssertEqual(next?.range, ns.range(of: "下一句。"))

        let quotedEnd = AITextContextExtractor.splitCurrentSentence(in: quoted, caretOffset: ns.length)
        XCTAssertEqual(quotedEnd?.text, "下一句。")

        let combined = "What?! Next"
        let cns = combined as NSString
        XCTAssertEqual(
            AITextContextExtractor.splitCurrentSentence(in: combined, caretOffset: cns.length)?.text,
            "Next"
        )
        XCTAssertEqual(
            AITextContextExtractor.splitCurrentSentence(
                in: combined,
                caretOffset: cns.range(of: "What?!").location + 2
            )?.text,
            "What?!"
        )
        XCTAssertEqual(
            AITextContextExtractor.splitCurrentSentence(
                in: combined,
                caretOffset: cns.range(of: "Next").location
            )?.text,
            "Next"
        )
    }

    /// Regression: caret sitting between a sentence terminator and its closing quote/bracket
    /// must stay with the sentence that just ended rather than merging the next sentence.
    func testSplitCaretBetweenTerminatorAndClosingQuoteOrBracket() {
        let quoted = "第一句。“你好。”第二句。"
        let qns = quoted as NSString
        let marker = qns.range(of: "。”")
        XCTAssertNotEqual(marker.location, NSNotFound)
        let caretInsideQuote = marker.location + 1 // between 。 and ”
        let slice = AITextContextExtractor.splitCurrentSentence(
            in: quoted,
            caretOffset: caretInsideQuote
        )
        XCTAssertEqual(slice?.text, "“你好。”")
        XCTAssertEqual(slice?.range, NSRange(location: 4, length: 5))

        let done = "Done.) Next"
        let dns = done as NSString
        let paren = dns.range(of: ".)")
        let betweenDotParen = AITextContextExtractor.splitCurrentSentence(
            in: done,
            caretOffset: paren.location + 1
        )
        XCTAssertEqual(betweenDotParen?.text, "Done.)")
        XCTAssertEqual(betweenDotParen?.range, NSRange(location: 0, length: 6))

        let multi = "Hi. Done.) Next"
        let mns = multi as NSString
        let mParen = mns.range(of: ".)")
        XCTAssertEqual(
            AITextContextExtractor.splitCurrentSentence(
                in: multi,
                caretOffset: mParen.location + 1
            )?.text,
            "Done.)"
        )

        let bang = "What?! Next"
        let bns = bang as NSString
        let qbang = bns.range(of: "?!")
        let betweenQuestionBang = AITextContextExtractor.splitCurrentSentence(
            in: bang,
            caretOffset: qbang.location + 1
        )
        XCTAssertEqual(betweenQuestionBang?.text, "What?!")
        XCTAssertEqual(betweenQuestionBang?.range, NSRange(location: 0, length: 6))
    }

    func testSplitEnglishSentencesAndDecimalPeriod() {
        let doc = "Hello world. Next sentence!"
        let ns = doc as NSString
        let slice = AITextContextExtractor.splitCurrentSentence(
            in: doc,
            caretOffset: ns.range(of: "sentence").location
        )
        XCTAssertEqual(slice?.text, "Next sentence!")
        XCTAssertEqual(slice?.range, ns.range(of: "Next sentence!"))

        let decimal = "Pi is 3.14 today."
        let dns = decimal as NSString
        let decimalSlice = AITextContextExtractor.splitCurrentSentence(
            in: decimal,
            caretOffset: dns.range(of: "today").location + 2
        )
        XCTAssertEqual(decimalSlice?.text, decimal)

        let semicolon = "Alpha; Beta"
        let sns = semicolon as NSString
        let semiSlice = AITextContextExtractor.splitCurrentSentence(in: semicolon, caretOffset: sns.length)
        XCTAssertEqual(semiSlice?.text, "Beta")
        XCTAssertEqual(semiSlice?.range, sns.range(of: "Beta"))

        let chineseSemicolon = "甲；乙"
        XCTAssertEqual(
            AITextContextExtractor.splitCurrentSentence(
                in: chineseSemicolon,
                caretOffset: (chineseSemicolon as NSString).length
            )?.text,
            "乙"
        )
    }

    func testSplitLineBreaksCRLFAndCaretClamping() {
        XCTAssertEqual(
            AITextContextExtractor.splitCurrentSentence(in: "line1\nline2", caretOffset: 9)?.text,
            "line2"
        )
        let crlf = "line1\r\nline2"
        let cns = crlf as NSString
        let afterBreak = AITextContextExtractor.splitCurrentSentence(
            in: crlf,
            caretOffset: cns.range(of: "line2").location
        )
        XCTAssertEqual(afterBreak?.text, "line2")
        XCTAssertEqual(afterBreak?.range, cns.range(of: "line2"))

        let crlfEnd = AITextContextExtractor.splitCurrentSentence(in: crlf, caretOffset: cns.length)
        XCTAssertEqual(crlfEnd?.text, "line2")

        let blankLine = "first\n\nthird"
        XCTAssertEqual(
            AITextContextExtractor.splitCurrentSentence(
                in: blankLine,
                caretOffset: (blankLine as NSString).range(of: "third").location
            )?.text,
            "third"
        )

        XCTAssertEqual(
            AITextContextExtractor.splitCurrentSentence(in: "Hello.", caretOffset: 999)?.text,
            "Hello."
        )
        XCTAssertEqual(
            AITextContextExtractor.splitCurrentSentence(in: "Hello.", caretOffset: -5)?.text,
            "Hello."
        )
    }

    func testSplitEmptyWhitespaceAndEmojiUTF16Ranges() {
        XCTAssertNil(AITextContextExtractor.splitCurrentSentence(in: "", caretOffset: 0))
        XCTAssertNil(AITextContextExtractor.splitCurrentSentence(in: "   \n\t", caretOffset: 3))

        let emojiDoc = "😀第一句。😀第二句。"
        let ns = emojiDoc as NSString
        let expected = ns.range(of: "😀第二句。")
        XCTAssertEqual(expected.location, 6)
        XCTAssertEqual(expected.length, 6)
        let slice = AITextContextExtractor.splitCurrentSentence(in: emojiDoc, caretOffset: ns.length)
        XCTAssertEqual(slice?.text, "😀第二句。")
        XCTAssertEqual(slice?.range, expected)

        let oddDoc = "a" + String(repeating: "😀", count: 6) + "尾"
        let ons = oddDoc as NSString
        let oddSlice = AITextContextExtractor.splitCurrentSentence(in: oddDoc, caretOffset: ons.length)
        XCTAssertEqual(oddSlice?.text, oddDoc)
    }

    // MARK: - Bounded caret window (pure)

    func testCaretWindowBounds() {
        XCTAssertEqual(
            AITextContextExtractor.caretWindow(caret: 500, documentLength: 1000),
            NSRange(location: 260, length: 560)
        )
        XCTAssertEqual(
            AITextContextExtractor.caretWindow(caret: 100, documentLength: 1000),
            NSRange(location: 0, length: 420)
        )
        XCTAssertEqual(
            AITextContextExtractor.caretWindow(caret: 950, documentLength: 1000),
            NSRange(location: 710, length: 290)
        )
        XCTAssertEqual(
            AITextContextExtractor.caretWindow(caret: 0, documentLength: 5),
            NSRange(location: 0, length: 5)
        )
        XCTAssertEqual(
            AITextContextExtractor.caretWindow(caret: 1200, documentLength: 1000),
            NSRange(location: 760, length: 240)
        )
        XCTAssertEqual(
            AITextContextExtractor.caretWindow(caret: 10, documentLength: nil),
            NSRange(location: 0, length: 10)
        )
        XCTAssertNil(AITextContextExtractor.caretWindow(caret: 0, documentLength: nil))
        XCTAssertNil(AITextContextExtractor.caretWindow(caret: 0, documentLength: 0))
        XCTAssertNil(AITextContextExtractor.caretWindow(caret: -1, documentLength: 10))
        XCTAssertNil(AITextContextExtractor.caretWindow(caret: 10, documentLength: -1))
        XCTAssertNil(
            AITextContextExtractor.caretWindow(
                caret: 5,
                documentLength: 10,
                leftLimit: 0,
                rightLimit: 0
            )
        )
        XCTAssertEqual(AITextContextExtractor.initialLeftUTF16, 240)
        XCTAssertEqual(AITextContextExtractor.initialRightUTF16, 320)
        XCTAssertEqual(AITextContextExtractor.maxSentenceUTF16, 4_000)
    }

    func testClampSentenceRangeKeepsSurrogatePairsAndMaxLength() throws {
        let emojis = String(repeating: "😀", count: 10)
        let ns = emojis as NSString
        let clamped = AITextContextExtractor.clampSentenceRange(
            in: emojis,
            range: NSRange(location: 0, length: ns.length),
            caretOffset: 10,
            maxUTF16: 5
        )
        let range = try XCTUnwrap(clamped)
        XCTAssertLessThanOrEqual(range.length, 5)
        XCTAssertEqual(ns.substring(with: range), "😀😀")
        XCTAssertNil(
            AITextContextExtractor.clampSentenceRange(
                in: emojis,
                range: NSRange(location: 0, length: 4),
                caretOffset: 2,
                maxUTF16: 0
            )
        )
        XCTAssertNil(
            AITextContextExtractor.clampSentenceRange(
                in: "",
                range: NSRange(location: 0, length: 0),
                caretOffset: 0,
                maxUTF16: 5
            )
        )
    }

    // MARK: - Client extraction (selection priority, bounds, emoji, CRLF)

    @MainActor
    func testExtractPrefersNonEmptySelectionAndTrimsPreview() throws {
        let client = AIStubTextInput(
            text: "  hello  world",
            selection: NSRange(location: 0, length: 7)
        )
        let target = try XCTUnwrap(
            AITextContextExtractor.extract(from: client, controllerKey: ObjectIdentifier(self))
        )
        XCTAssertEqual(target.source, .selection)
        XCTAssertEqual(target.range, NSRange(location: 0, length: 7))
        XCTAssertEqual(target.text, "hello")
        XCTAssertEqual(target.sourceLabel, "选中文本")
        XCTAssertFalse(target.truncated)
    }

    @MainActor
    func testExtractSelectionWithEmojiKeepsUTF16Range() throws {
        let text = "  😀好  "
        let ns = text as NSString
        let client = AIStubTextInput(
            text: text,
            selection: NSRange(location: 0, length: ns.length)
        )
        let target = try XCTUnwrap(
            AITextContextExtractor.extract(from: client, controllerKey: ObjectIdentifier(self))
        )
        XCTAssertEqual(target.source, .selection)
        XCTAssertEqual(target.range, NSRange(location: 0, length: ns.length))
        XCTAssertEqual(target.text, "😀好")
        XCTAssertFalse(target.truncated)
    }

    @MainActor
    func testExtractWhitespaceSelectionAndEmptyDocumentReturnNil() {
        let whitespaceSelection = AIStubTextInput(
            text: "   ",
            selection: NSRange(location: 0, length: 3)
        )
        XCTAssertNil(
            AITextContextExtractor.extract(from: whitespaceSelection, controllerKey: ObjectIdentifier(self))
        )
        let empty = AIStubTextInput(text: "", selection: NSRange(location: 0, length: 0))
        XCTAssertNil(
            AITextContextExtractor.extract(from: empty, controllerKey: ObjectIdentifier(self))
        )
        let invalidSelection = AIStubTextInput(
            text: "abc",
            selection: NSRange(location: NSNotFound, length: 0)
        )
        XCTAssertNil(
            AITextContextExtractor.extract(from: invalidSelection, controllerKey: ObjectIdentifier(self))
        )
        let whitespaceDoc = AIStubTextInput(text: "   \n", selection: NSRange(location: 4, length: 0))
        XCTAssertNil(
            AITextContextExtractor.extract(from: whitespaceDoc, controllerKey: ObjectIdentifier(self))
        )
    }

    @MainActor
    func testExtractCurrentSentenceWithSelectionAndAtDocumentEdges() throws {
        let doc = "第一句。第二句！第三句？"
        let ns = doc as NSString
        let caret = ns.range(of: "第三句").location + 1
        let client = AIStubTextInput(text: doc, selection: NSRange(location: caret, length: 0))
        let target = try XCTUnwrap(
            AITextContextExtractor.extract(from: client, controllerKey: ObjectIdentifier(self))
        )
        XCTAssertEqual(target.source, .sentence)
        XCTAssertEqual(target.text, "第三句？")
        XCTAssertEqual(target.range, ns.range(of: "第三句？"))
        XCTAssertEqual(target.sourceLabel, "当前句")
        XCTAssertFalse(target.truncated)

        let endClient = AIStubTextInput(text: doc, selection: NSRange(location: ns.length, length: 0))
        let endTarget = try XCTUnwrap(
            AITextContextExtractor.extract(from: endClient, controllerKey: ObjectIdentifier(self))
        )
        XCTAssertEqual(endTarget.text, "第三句？")
        XCTAssertEqual(endTarget.range, ns.range(of: "第三句？"))
    }

    @MainActor
    func testExtractCRLFAndEmojiCurrentSentence() throws {
        let crlf = "line1\r\nline2"
        let cns = crlf as NSString
        let expected = cns.range(of: "line2")
        let crlfClient = AIStubTextInput(
            text: crlf,
            selection: NSRange(location: expected.location, length: 0)
        )
        let crlfTarget = try XCTUnwrap(
            AITextContextExtractor.extract(from: crlfClient, controllerKey: ObjectIdentifier(self))
        )
        XCTAssertEqual(crlfTarget.source, .sentence)
        XCTAssertEqual(crlfTarget.text, "line2")
        XCTAssertEqual(crlfTarget.range, expected)
        XCTAssertFalse(crlfTarget.truncated)

        let emoji = "😀第一句。😀第二句。"
        let ens = emoji as NSString
        let emojiRange = ens.range(of: "😀第二句。")
        let emojiClient = AIStubTextInput(
            text: emoji,
            selection: NSRange(location: ens.length, length: 0)
        )
        let emojiTarget = try XCTUnwrap(
            AITextContextExtractor.extract(from: emojiClient, controllerKey: ObjectIdentifier(self))
        )
        XCTAssertEqual(emojiTarget.text, "😀第二句。")
        XCTAssertEqual(emojiTarget.range, emojiRange)
        XCTAssertFalse(emojiTarget.truncated)
    }

    @MainActor
    func testExtractUnknownDocumentLengthReadsBoundedLeftOnlyAndMarksTruncated() throws {
        let client = AIStubTextInput(
            text: "abc def",
            selection: NSRange(location: 3, length: 0)
        )
        client.reportsUnknownLength = true
        let target = try XCTUnwrap(
            AITextContextExtractor.extract(from: client, controllerKey: ObjectIdentifier(self))
        )
        XCTAssertEqual(target.source, .sentence)
        XCTAssertEqual(target.range, NSRange(location: 0, length: 3))
        XCTAssertEqual(target.text, "abc")
        XCTAssertTrue(target.truncated)

        // Unknown document length + >4000 left text expands only to the 4000 UTF-16 cap.
        let longDoc = String(repeating: "a", count: 5_000)
        let longClient = AIStubTextInput(
            text: longDoc,
            selection: NSRange(location: 4_500, length: 0)
        )
        longClient.reportsUnknownLength = true
        let longTarget = try XCTUnwrap(
            AITextContextExtractor.extract(from: longClient, controllerKey: ObjectIdentifier(self))
        )
        XCTAssertEqual(longTarget.range, NSRange(location: 500, length: 4_000))
        XCTAssertEqual(longTarget.text, String(repeating: "a", count: 4_000))
        XCTAssertTrue(longTarget.truncated)
    }

    @MainActor
    func testExtractAdaptsToLongSentencesWithinBudget() throws {
        // 3000-char Chinese sentence ending at the caret is read completely.
        let chineseDoc = String(repeating: "甲", count: 3_000) + "。"
        let cns = chineseDoc as NSString
        let chineseClient = AIStubTextInput(
            text: chineseDoc,
            selection: NSRange(location: cns.length, length: 0)
        )
        let chineseTarget = try XCTUnwrap(
            AITextContextExtractor.extract(from: chineseClient, controllerKey: ObjectIdentifier(self))
        )
        XCTAssertEqual(chineseTarget.text, chineseDoc)
        XCTAssertEqual(chineseTarget.range, NSRange(location: 0, length: cns.length))
        XCTAssertFalse(chineseTarget.truncated)

        // Long English sentence with caret in the middle still returns the whole sentence.
        let prefix = String(repeating: "a", count: 1_800) + ". "
        let tail = String(repeating: "b", count: 1_800) + "!"
        let doc = prefix + tail
        let ns = doc as NSString
        let caret = (prefix as NSString).length + 900
        let client = AIStubTextInput(text: doc, selection: NSRange(location: caret, length: 0))
        let target = try XCTUnwrap(
            AITextContextExtractor.extract(from: client, controllerKey: ObjectIdentifier(self))
        )
        XCTAssertEqual(target.text, tail)
        XCTAssertEqual(target.range, NSRange(location: (prefix as NSString).length, length: (tail as NSString).length))
        XCTAssertFalse(target.truncated)
        XCTAssertEqual(ns.substring(with: target.range), tail)
    }

    @MainActor
    func testExtractLongNoPunctuationClampsTo4000AndMarksTruncated() throws {
        let chineseDoc = String(repeating: "甲", count: 5_000) + "。"
        let cns = chineseDoc as NSString
        let chineseClient = AIStubTextInput(
            text: chineseDoc,
            selection: NSRange(location: cns.length, length: 0)
        )
        let chineseTarget = try XCTUnwrap(
            AITextContextExtractor.extract(from: chineseClient, controllerKey: ObjectIdentifier(self))
        )
        XCTAssertEqual(chineseTarget.range, NSRange(location: 1_001, length: 4_000))
        XCTAssertEqual(chineseTarget.text.count, 4_000)
        XCTAssertTrue(chineseTarget.text.hasSuffix("。"))
        XCTAssertTrue(chineseTarget.truncated)
        XCTAssertEqual(cns.substring(with: chineseTarget.range), chineseTarget.text)

        // Caret in the middle of a 5000-char unpunctuated run: clamped around the caret.
        let middleDoc = String(repeating: "a", count: 5_000)
        let middleClient = AIStubTextInput(
            text: middleDoc,
            selection: NSRange(location: 2_500, length: 0)
        )
        let middleTarget = try XCTUnwrap(
            AITextContextExtractor.extract(from: middleClient, controllerKey: ObjectIdentifier(self))
        )
        XCTAssertEqual(middleTarget.range, NSRange(location: 500, length: 4_000))
        XCTAssertEqual(middleTarget.text, String(repeating: "a", count: 4_000))
        XCTAssertTrue(middleTarget.truncated)
        XCTAssertTrue(middleTarget.range.location <= 2_500)
        XCTAssertTrue(2_500 < middleTarget.range.location + middleTarget.range.length)
    }

    @MainActor
    func testExtractRightSideWindowStopsAtSentenceBoundary() throws {
        let doc = "第一句。" + String(repeating: "丙", count: 400) + "。"
        let ns = doc as NSString
        let client = AIStubTextInput(text: doc, selection: NSRange(location: 1, length: 0))
        let target = try XCTUnwrap(
            AITextContextExtractor.extract(from: client, controllerKey: ObjectIdentifier(self))
        )
        XCTAssertEqual(target.text, "第一句。")
        XCTAssertEqual(target.range, NSRange(location: 0, length: 4))
        XCTAssertFalse(target.truncated)
        XCTAssertEqual(ns.substring(with: target.range), target.text)
    }

    @MainActor
    func testExtractDropsLoneSurrogatesAtWindowEdgesWithCap() throws {
        // Caret at end of a >4000 emoji sentence: the 4000-unit left window lands mid-surrogate.
        let emojiDoc = String(repeating: "😀", count: 2_100) + "。"
        let ens = emojiDoc as NSString
        let emojiClient = AIStubTextInput(
            text: emojiDoc,
            selection: NSRange(location: ens.length, length: 0)
        )
        let emojiTarget = try XCTUnwrap(
            AITextContextExtractor.extract(from: emojiClient, controllerKey: ObjectIdentifier(self))
        )
        XCTAssertEqual(emojiTarget.range, NSRange(location: 202, length: 3_999))
        XCTAssertEqual(emojiTarget.text, String(repeating: "😀", count: 1_999) + "。")
        XCTAssertEqual(ens.substring(with: emojiTarget.range), emojiTarget.text)
        XCTAssertTrue(emojiTarget.truncated)

        // Caret at 0 of "a" + emojis: the 4000-unit right window ends on a high surrogate.
        let rightDoc = "a" + String(repeating: "😀", count: 2_100) + "尾"
        let rns = rightDoc as NSString
        let rightClient = AIStubTextInput(
            text: rightDoc,
            selection: NSRange(location: 0, length: 0)
        )
        let rightTarget = try XCTUnwrap(
            AITextContextExtractor.extract(from: rightClient, controllerKey: ObjectIdentifier(self))
        )
        XCTAssertEqual(rightTarget.range, NSRange(location: 0, length: 3_999))
        XCTAssertEqual(rightTarget.text, "a" + String(repeating: "😀", count: 1_999))
        XCTAssertEqual(rns.substring(with: rightTarget.range), rightTarget.text)
        XCTAssertTrue(rightTarget.truncated)
    }

    // MARK: - Summary excerpt

    func testSummaryExcerptCollapsesWhitespaceAndTruncatesSafely() {
        let context = AITextContext(
            source: .sentence,
            range: NSRange(location: 0, length: 10),
            text: "  多行\n文本\t 内容  ",
            anchorCaret: .zero
        )
        XCTAssertEqual(context.summaryExcerpt(maxCharacters: 20), "多行 文本 内容")
        XCTAssertEqual(context.summaryExcerpt(maxCharacters: 0), "")

        let long = String(repeating: "长", count: 50)
        let truncated = AITextContext(
            source: .selection,
            range: NSRange(location: 0, length: 50),
            text: long,
            anchorCaret: .zero
        ).summaryExcerpt(maxCharacters: 10)
        XCTAssertEqual(truncated, String(repeating: "长", count: 10) + "…")

        let emoji = AITextContext(
            source: .selection,
            range: NSRange(location: 0, length: 20),
            text: String(repeating: "😀", count: 10),
            anchorCaret: .zero
        ).summaryExcerpt(maxCharacters: 3)
        XCTAssertEqual(emoji, "😀😀😀…")
    }

    // MARK: - Hotkey parsing/matching & policy

    func testActionHotkeyConfigValuesAndDefault() {
        XCTAssertEqual(LLMActionHotkey.optionReturn.rawValue, "option_return")
        XCTAssertEqual(LLMActionHotkey(configValue: "option_return"), .optionReturn)
        XCTAssertEqual(LLMActionHotkey(configValue: " OPTION_RETURN "), .optionReturn)
        XCTAssertEqual(LLMActionHotkey(configValue: "control_return"), .controlReturn)
        XCTAssertEqual(LLMActionHotkey(configValue: "option_space"), .optionSpace)
        XCTAssertEqual(LLMActionHotkey(configValue: "none"), .none)
        XCTAssertEqual(LLMActionHotkey(configValue: ""), .optionReturn)
        XCTAssertEqual(LLMActionHotkey(configValue: "unknown"), .optionReturn)

        for hotkey in LLMActionHotkey.allCases {
            XCTAssertEqual(LLMActionHotkey(rawValue: hotkey.rawValue), Optional(hotkey))
            XCTAssertFalse(hotkey.displayName.isEmpty)
        }

        XCTAssertEqual(LLMActionHotkey.optionReturn.menuShortcutLabel, "⌥↩")
        XCTAssertEqual(LLMActionHotkey.controlReturn.menuShortcutLabel, "⌃↩")
        XCTAssertEqual(LLMActionHotkey.optionSpace.menuShortcutLabel, "⌥Space")
        XCTAssertEqual(LLMActionHotkey.none.menuShortcutLabel, "")
        XCTAssertEqual(LLMActionHotkey.optionReturn.paletteMenuTitle, "AI 动作胶囊（⌥↩）…")
        XCTAssertEqual(LLMActionHotkey.controlReturn.paletteMenuTitle, "AI 动作胶囊（⌃↩）…")
        XCTAssertEqual(LLMActionHotkey.optionSpace.paletteMenuTitle, "AI 动作胶囊（⌥Space）…")
        XCTAssertEqual(LLMActionHotkey.none.paletteMenuTitle, "AI 动作胶囊…")
    }

    func testActionHotkeyMatching() {
        let optionReturn = LLMActionHotkey.optionReturn
        XCTAssertTrue(optionReturn.matches(keyCode: 36, flags: [.option]))
        XCTAssertTrue(optionReturn.matches(keyCode: 76, flags: [.option]))
        XCTAssertTrue(optionReturn.matches(keyCode: 36, flags: [.option, .capsLock]))
        XCTAssertFalse(optionReturn.matches(keyCode: 36, flags: []))
        XCTAssertFalse(optionReturn.matches(keyCode: 36, flags: [.option, .shift]))
        XCTAssertFalse(optionReturn.matches(keyCode: 36, flags: [.option, .command]))
        XCTAssertFalse(optionReturn.matches(keyCode: 36, flags: [.option, .control]))
        XCTAssertFalse(optionReturn.matches(keyCode: 49, flags: [.option]))

        let controlReturn = LLMActionHotkey.controlReturn
        XCTAssertTrue(controlReturn.matches(keyCode: 36, flags: [.control]))
        XCTAssertTrue(controlReturn.matches(keyCode: 76, flags: [.control]))
        XCTAssertFalse(controlReturn.matches(keyCode: 36, flags: [.option]))
        XCTAssertFalse(controlReturn.matches(keyCode: 49, flags: [.control]))

        let optionSpace = LLMActionHotkey.optionSpace
        XCTAssertTrue(optionSpace.matches(keyCode: 49, flags: [.option]))
        XCTAssertFalse(optionSpace.matches(keyCode: 36, flags: [.option]))
        XCTAssertFalse(optionSpace.matches(keyCode: 49, flags: []))

        XCTAssertFalse(LLMActionHotkey.none.matches(keyCode: 36, flags: [.option]))
        XCTAssertFalse(LLMActionHotkey.none.matches(keyCode: 49, flags: [.option]))
    }

    func testActionHotkeyPolicyRequiresLoadedEnabledAndSafeContext() {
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
        // Default async startup / disabled LLM must pass Option+Return through to the host.
        XCTAssertFalse(
            AIActionHotkeyPolicy.shouldIntercept(
                configLoaded: false,
                llmEnabled: true,
                secureInput: false,
                isCommandShortcut: false,
                hasMarkedPreedit: false,
                matchesHotkey: true
            )
        )
        XCTAssertFalse(
            AIActionHotkeyPolicy.shouldIntercept(
                configLoaded: true,
                llmEnabled: false,
                secureInput: false,
                isCommandShortcut: false,
                hasMarkedPreedit: false,
                matchesHotkey: true
            )
        )
        XCTAssertFalse(
            AIActionHotkeyPolicy.shouldIntercept(
                configLoaded: true,
                llmEnabled: true,
                secureInput: true,
                isCommandShortcut: false,
                hasMarkedPreedit: false,
                matchesHotkey: true
            )
        )
        XCTAssertFalse(
            AIActionHotkeyPolicy.shouldIntercept(
                configLoaded: true,
                llmEnabled: true,
                secureInput: false,
                isCommandShortcut: true,
                hasMarkedPreedit: false,
                matchesHotkey: true
            )
        )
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
        XCTAssertFalse(
            AIActionHotkeyPolicy.shouldIntercept(
                configLoaded: true,
                llmEnabled: true,
                secureInput: false,
                isCommandShortcut: false,
                hasMarkedPreedit: false,
                matchesHotkey: false
            )
        )
    }

    func testVoiceKeyDownPriorityAllowsHotkeyAfterArmingCancel() {
        // Core regression: voice arming cancels on keyDown (consumed == false) and the hotkey opens.
        XCTAssertEqual(
            AIActionHotkeyPolicy.resolveVoiceKeyDown(
                hotkeyEligible: true,
                voiceWasActive: true,
                voiceConsumed: false
            ),
            .openPalette
        )
        // Recording/finishing consumed the key: keep native dictation semantics (explicit pass-through).
        XCTAssertEqual(
            AIActionHotkeyPolicy.resolveVoiceKeyDown(
                hotkeyEligible: true,
                voiceWasActive: true,
                voiceConsumed: true
            ),
            .passToVoice
        )
        XCTAssertEqual(
            AIActionHotkeyPolicy.resolveVoiceKeyDown(
                hotkeyEligible: false,
                voiceWasActive: true,
                voiceConsumed: false
            ),
            .passthrough
        )
        XCTAssertEqual(
            AIActionHotkeyPolicy.resolveVoiceKeyDown(
                hotkeyEligible: true,
                voiceWasActive: false,
                voiceConsumed: false
            ),
            .openPalette
        )
        XCTAssertEqual(
            AIActionHotkeyPolicy.resolveVoiceKeyDown(
                hotkeyEligible: false,
                voiceWasActive: false,
                voiceConsumed: false
            ),
            .passthrough
        )
    }

    func testActionPaletteMappingOfKeys() {
        let actions = AIActionPaletteMapping.actions
        XCTAssertEqual(actions.map(\.numberKey), ["1", "2", "3", "4", "5"])
        XCTAssertEqual(actions.map(\.letterKey), ["C", "P", "T", "S", "R"])
        XCTAssertEqual(actions.map(\.title), ["转换", "润色", "翻译", "摘要", "改写"])
        XCTAssertEqual(
            actions.map(\.task),
            [.convertPinyin, .polish, .translate, .summarize, .rewrite]
        )
        XCTAssertEqual(actions.first?.keyHint, "1/C")
        XCTAssertEqual(actions.first?.buttonTitle, "1/C 转换")

        XCTAssertEqual(AIActionPaletteMapping.task(forKeyCode: 0, chars: "1"), .convertPinyin)
        XCTAssertEqual(AIActionPaletteMapping.task(forKeyCode: 0, chars: "2"), .polish)
        XCTAssertEqual(AIActionPaletteMapping.task(forKeyCode: 0, chars: "3"), .translate)
        XCTAssertEqual(AIActionPaletteMapping.task(forKeyCode: 0, chars: "4"), .summarize)
        XCTAssertEqual(AIActionPaletteMapping.task(forKeyCode: 0, chars: "5"), .rewrite)
        XCTAssertEqual(AIActionPaletteMapping.task(forKeyCode: 0, chars: "C"), .convertPinyin)
        XCTAssertEqual(AIActionPaletteMapping.task(forKeyCode: 0, chars: "p"), .polish)
        XCTAssertEqual(AIActionPaletteMapping.task(forKeyCode: 0, chars: "T"), .translate)
        XCTAssertEqual(AIActionPaletteMapping.task(forKeyCode: 0, chars: "s"), .summarize)
        XCTAssertEqual(AIActionPaletteMapping.task(forKeyCode: 0, chars: "R"), .rewrite)

        XCTAssertEqual(AIActionPaletteMapping.task(forKeyCode: 18, chars: nil), .convertPinyin)
        XCTAssertEqual(AIActionPaletteMapping.task(forKeyCode: 19, chars: ""), .polish)
        XCTAssertEqual(AIActionPaletteMapping.task(forKeyCode: 20, chars: nil), .translate)
        XCTAssertEqual(AIActionPaletteMapping.task(forKeyCode: 21, chars: nil), .summarize)
        XCTAssertEqual(AIActionPaletteMapping.task(forKeyCode: 23, chars: nil), .rewrite)
        XCTAssertEqual(AIActionPaletteMapping.task(forKeyCode: 8, chars: nil), .convertPinyin)
        XCTAssertEqual(AIActionPaletteMapping.task(forKeyCode: 35, chars: nil), .polish)
        XCTAssertEqual(AIActionPaletteMapping.task(forKeyCode: 17, chars: nil), .translate)
        XCTAssertEqual(AIActionPaletteMapping.task(forKeyCode: 1, chars: nil), .summarize)
        XCTAssertEqual(AIActionPaletteMapping.task(forKeyCode: 15, chars: nil), .rewrite)

        XCTAssertNil(AIActionPaletteMapping.task(forKeyCode: 0, chars: "x"))
        XCTAssertNil(AIActionPaletteMapping.task(forKeyCode: 18, chars: "9"))
        XCTAssertNil(AIActionPaletteMapping.task(forKeyCode: 36, chars: "\r"))
        XCTAssertNil(AIActionPaletteMapping.task(forKeyCode: 18, chars: "1", flags: [.command]))
        XCTAssertNil(AIActionPaletteMapping.task(forKeyCode: 8, chars: "c", flags: [.command]))
        XCTAssertEqual(
            AIActionPaletteMapping.task(forKeyCode: 18, chars: "1", flags: [.option]),
            .convertPinyin
        )
        XCTAssertEqual(
            AIActionPaletteMapping.task(forKeyCode: 8, chars: "c", flags: [.control]),
            .convertPinyin
        )
        XCTAssertEqual(
            AIActionPaletteMapping.task(forKeyCode: 0, chars: "c", flags: [.shift]),
            .convertPinyin
        )
        XCTAssertEqual(
            AIActionPaletteMapping.task(forKeyCode: 0, chars: "1", flags: [.capsLock]),
            .convertPinyin
        )
    }

    func testConvertApplicabilityAndPaletteTimeout() {
        let convert = AIActionPaletteMapping.actions[0]
        let polish = AIActionPaletteMapping.actions[1]
        XCTAssertTrue(AIActionPaletteMapping.isApplicable(convert, for: "ni hao"))
        XCTAssertFalse(AIActionPaletteMapping.isApplicable(convert, for: "你好"))
        XCTAssertFalse(AIActionPaletteMapping.isApplicable(convert, for: "hello!"))
        XCTAssertTrue(AIActionPaletteMapping.isApplicable(polish, for: "你好"))

        XCTAssertGreaterThanOrEqual(AIActionPalettePanel.autoDismissInterval, 8)
        XCTAssertLessThanOrEqual(AIActionPalettePanel.autoDismissInterval, 12)
    }

    @MainActor
    func testInputMenuExposesAIActionPaletteEntry() throws {
        let controller = try XCTUnwrap(ChimeInputController(server: nil, delegate: nil, client: nil))
        let menu = try XCTUnwrap(controller.menu())
        let item = menu.items.first {
            $0.action == #selector(ChimeInputController.openAIActionPalette(_:))
        }
        let paletteItem = try XCTUnwrap(item)
        XCTAssertTrue(paletteItem.title.hasPrefix("AI 动作胶囊"))
        XCTAssertNotNil(paletteItem.target)
    }
}

/// Minimal `IMKTextInput` stub backed by an in-memory UTF-16 string for extraction tests.
private final class AIStubTextInput: NSObject, IMKTextInput {
    let text: String
    let selection: NSRange
    var reportsUnknownLength = false

    init(text: String, selection: NSRange) {
        self.text = text
        self.selection = selection
    }

    func insertText(_ string: Any?, replacementRange: NSRange) {}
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

    func length() -> Int {
        reportsUnknownLength ? NSNotFound : (text as NSString).length
    }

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
