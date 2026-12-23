import AppKit
import Foundation
import InputMethodKit

/// Where an AI action target was captured from.
public enum AITextContextSource: Equatable, Sendable {
    case selection
    case sentence
}

/// Frozen target snapshot captured when the AI action palette opens. The exact UTF-16 range is
/// kept so the rewrite controller can validate (or safely copy instead of overwriting) before
/// replacing text in the host document.
public struct AITextContext: Equatable {
    public let source: AITextContextSource
    public let range: NSRange
    public let text: String
    public let anchorCaret: NSRect
    /// True when the sentence exceeded the UTF-16 read/output budget or `documentLength` was
    /// unavailable so the trailing boundary could not be verified.
    public let truncated: Bool

    public init(
        source: AITextContextSource,
        range: NSRange,
        text: String,
        anchorCaret: NSRect,
        truncated: Bool = false
    ) {
        self.source = source
        self.range = range
        self.text = text
        self.anchorCaret = anchorCaret
        self.truncated = truncated
    }

    /// Short Chinese label shown in the action palette header.
    public var sourceLabel: String {
        switch source {
        case .selection: return "选中文本"
        case .sentence: return "当前句"
        }
    }

    /// Collapses whitespace/newlines into single spaces and truncates overlong previews by
    /// grapheme clusters so emoji never split.
    public func summaryExcerpt(maxCharacters: Int = 28) -> String {
        guard maxCharacters > 0 else { return "" }
        let collapsed = text
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        guard collapsed.count > maxCharacters else { return collapsed }
        return String(collapsed.prefix(maxCharacters)) + "…"
    }
}

/// Sentence slice expressed in UTF-16 offsets relative to the input window.
public struct AITextSentenceSlice: Equatable, Sendable {
    public let range: NSRange
    public let text: String
    /// The untrimmed sentence scan reached the start of the window without finding a prior
    /// boundary (there may be more sentence text before the window).
    public let reachedWindowStart: Bool
    /// The untrimmed sentence scan reached the end of the window without finding a terminator
    /// before the window edge (there may be more sentence text or a closing quote after it).
    public let reachedWindowEnd: Bool

    public init(
        range: NSRange,
        text: String,
        reachedWindowStart: Bool = false,
        reachedWindowEnd: Bool = false
    ) {
        self.range = range
        self.text = text
        self.reachedWindowStart = reachedWindowStart
        self.reachedWindowEnd = reachedWindowEnd
    }
}

/// Extracts the active text target for AI actions: a non-empty selection wins; otherwise the
/// current sentence around the caret is read from an adaptive bounded UTF-16 window.
///
/// Every `IMKTextInput` read goes through `ChimeSafeIMK` (Objective-C `@try/@catch`). With a
/// known document length the window starts at 240/320 UTF-16 around the caret and expands
/// geometrically until sentence boundaries are found or each side reaches the 4000 UTF-16 read
/// cap; the returned sentence is always capped at 4000 UTF-16. Without a document length only
/// the left side is read (never probing past the caret/EOF) and the result is marked `truncated`
/// because the right boundary cannot be verified.
public enum AITextContextExtractor {
    public static let initialLeftUTF16 = 240
    public static let initialRightUTF16 = 320
    public static let maxSentenceUTF16 = 4_000

    // MARK: - Pure geometry

    /// Bounded caret window in document UTF-16 coordinates. When `documentLength` is nil,
    /// only the safe left side is read (never probe past EOF).
    public static func caretWindow(
        caret: Int,
        documentLength: Int?,
        leftLimit: Int = initialLeftUTF16,
        rightLimit: Int = initialRightUTF16
    ) -> NSRange? {
        guard caret >= 0 else { return nil }
        let left = max(0, leftLimit)
        let right = max(0, rightLimit)
        let start: Int
        let end: Int
        if let documentLength {
            guard documentLength >= 0 else { return nil }
            let clamped = min(caret, documentLength)
            start = max(0, clamped - left)
            end = min(documentLength, clamped.saturatingAdd(right))
        } else {
            start = max(0, caret - left)
            end = caret
        }
        guard end > start else { return nil }
        return NSRange(location: start, length: end - start)
    }

    /// Pure sentence splitter. Given a window of document text and the caret offset (UTF-16
    /// units, relative to `text`), returns the trimmed current sentence and its exact UTF-16
    /// range. Sentence boundaries include Chinese/English terminal punctuation, semicolons,
    /// line breaks, trailing closing quotes/brackets, and consecutive terminators (`?!`).
    public static func splitCurrentSentence(
        in text: String,
        caretOffset: Int
    ) -> AITextSentenceSlice? {
        let ns = text as NSString
        let length = ns.length
        guard length > 0 else { return nil }
        let caret = min(max(caretOffset, 0), length)

        var rightEnd = sentenceEnd(from: caret, in: ns)
        // Caret sitting inside a closing punctuation/bracket run after a terminator (e.g.,
        // between `。` and `”`, or `.` and `)`) belongs to the sentence that just ended.
        if let closingEnd = closingBoundaryEndContainingCaret(caret: caret, in: ns) {
            rightEnd = closingEnd
        }
        let rightHasContent = hasContent(
            in: ns,
            range: NSRange(location: caret, length: max(0, rightEnd - caret))
        )

        var leftStart = 0
        var scan = caret - 1
        while scan >= 0 {
            if let term = terminatorEnding(at: scan, in: ns), term.start == scan {
                let boundaryEnd = sentenceBoundaryEnd(from: term.end, in: ns)
                if boundaryEnd <= caret {
                    let between = NSRange(
                        location: boundaryEnd,
                        length: max(0, caret - boundaryEnd)
                    )
                    if hasContent(in: ns, range: between) || rightHasContent {
                        leftStart = boundaryEnd
                        break
                    }
                }
                scan = term.start - 1
                continue
            }
            scan -= 1
        }

        let rawSegment = NSRange(
            location: leftStart,
            length: max(0, rightEnd - leftStart)
        )
        guard let trimmed = trimRange(ns, rawSegment) else { return nil }
        return AITextSentenceSlice(
            range: trimmed,
            text: ns.substring(with: trimmed),
            reachedWindowStart: leftStart == 0,
            reachedWindowEnd: rightEnd == length
        )
    }

    /// Clamps a sentence slice to at most `maxUTF16` code units, balanced around the caret and
    /// aligned to UTF-16 surrogate boundaries before trimming whitespace.
    public static func clampSentenceRange(
        in text: String,
        range: NSRange,
        caretOffset: Int,
        maxUTF16: Int = maxSentenceUTF16
    ) -> NSRange? {
        let ns = text as NSString
        guard maxUTF16 > 0, ns.length > 0 else { return nil }
        var start = max(0, min(range.location, ns.length))
        var end = max(start, min(ns.length, range.location.saturatingAdd(range.length)))
        guard end > start else { return nil }

        if end - start > maxUTF16 {
            let half = maxUTF16 / 2
            var newStart = caretOffset - half
            let maxStart = end - maxUTF16
            if newStart < start { newStart = start }
            if newStart > maxStart { newStart = maxStart }
            while newStart > start,
                newStart < end,
                isLowSurrogate(ns.character(at: newStart)),
                isHighSurrogate(ns.character(at: newStart - 1))
            {
                newStart += 1
            }
            var newEnd = min(end, newStart.saturatingAdd(maxUTF16))
            while newEnd > newStart,
                newEnd < end,
                isHighSurrogate(ns.character(at: newEnd - 1)),
                isLowSurrogate(ns.character(at: newEnd))
            {
                newEnd -= 1
            }
            start = newStart
            end = newEnd
        }

        guard start < end else { return nil }
        return trimRange(ns, NSRange(location: start, length: end - start))
    }

    // MARK: - Extraction

    /// Reads selection/current-sentence from `client` on the main actor. Returns `nil` when no
    /// usable text exists (empty document, whitespace-only selection, or unreadable client).
    @MainActor
    public static func extract(
        from client: IMKTextInput,
        controllerKey: ObjectIdentifier
    ) -> AITextContext? {
        let anchorCaret = ChimeEngineBridge.shared.liveCaretOrMouseRect(for: controllerKey)

        let selection = ChimeSafeIMK.safeSelectedRange(of: client)
        if selection.location != NSNotFound, selection.length > 0 {
            guard
                let raw = ChimeSafeIMK.safeAttributedSubstring(of: client, range: selection)
            else {
                return nil
            }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            // Keep the full selection range so acceptance can verify the host selection is
            // unchanged; the trimmed text mirrors the existing menu-driven flow.
            return AITextContext(
                source: .selection,
                range: selection,
                text: trimmed,
                anchorCaret: anchorCaret,
                truncated: false
            )
        }

        guard selection.location != NSNotFound, selection.location >= 0 else { return nil }
        let caretLocation = selection.location
        let documentLength = ChimeSafeIMK.safeDocumentLength(of: client)
        if let documentLength, documentLength >= 0 {
            return extractKnownLength(
                from: client,
                caret: min(caretLocation, documentLength),
                documentLength: documentLength,
                anchorCaret: anchorCaret
            )
        }
        return extractUnknownLength(
            from: client,
            caret: caretLocation,
            anchorCaret: anchorCaret
        )
    }

    // MARK: - Adaptive extraction loops

    private struct PreparedWindow {
        let ns: NSString
        let startTrim: Int
        let usableLength: Int
        let effectiveStart: Int
        let caretOffset: Int

        var usableRange: NSRange { NSRange(location: startTrim, length: usableLength) }
        var usableText: String { ns.substring(with: usableRange) }
        var effectiveEnd: Int { effectiveStart + usableLength }
    }

    private static func prepareWindow(
        _ raw: String,
        range: NSRange,
        caret: Int
    ) -> PreparedWindow? {
        let ns = raw as NSString
        var startTrim = 0
        var endTrim = 0
        if ns.length > 0, isLowSurrogate(ns.character(at: 0)) {
            startTrim = 1
        }
        if ns.length - startTrim > 0, isHighSurrogate(ns.character(at: ns.length - 1)) {
            endTrim = 1
        }
        let usableLength = ns.length - startTrim - endTrim
        guard usableLength > 0 else { return nil }
        let relativeCaret = min(
            max(caret - range.location - startTrim, 0),
            usableLength
        )
        return PreparedWindow(
            ns: ns,
            startTrim: startTrim,
            usableLength: usableLength,
            effectiveStart: range.location + startTrim,
            caretOffset: relativeCaret
        )
    }

    private static func growExtent(_ current: Int, available: Int) -> Int {
        let limit = min(max(0, available), maxSentenceUTF16)
        guard current < limit else { return current }
        if current <= 0 {
            return min(limit, initialLeftUTF16)
        }
        let doubled = current.saturatingMultiply(2)
        return min(limit, max(doubled, current + 1))
    }

    private static func extractKnownLength(
        from client: IMKTextInput,
        caret: Int,
        documentLength: Int,
        anchorCaret: NSRect
    ) -> AITextContext? {
        guard documentLength > 0 else { return nil }
        let clampedCaret = min(max(caret, 0), documentLength)
        let availableLeft = clampedCaret
        let availableRight = documentLength - clampedCaret
        var leftExtent = min(availableLeft, initialLeftUTF16)
        var rightExtent = min(availableRight, initialRightUTF16)
        guard leftExtent + rightExtent > 0 else { return nil }

        var attempts = 0
        while attempts < 16 {
            attempts += 1
            let windowStart = clampedCaret - leftExtent
            let windowEnd = clampedCaret + rightExtent
            let windowRange = NSRange(location: windowStart, length: windowEnd - windowStart)
            guard
                let raw = ChimeSafeIMK.safeAttributedSubstring(of: client, range: windowRange),
                !raw.isEmpty,
                let prepared = prepareWindow(raw, range: windowRange, caret: clampedCaret)
            else {
                return nil
            }

            guard
                let slice = splitCurrentSentence(
                    in: prepared.usableText,
                    caretOffset: prepared.caretOffset
                )
            else {
                // Window was whitespace-only: widen both sides until content or document edges.
                let nextLeft = growExtent(leftExtent, available: availableLeft)
                let nextRight = growExtent(rightExtent, available: availableRight)
                if nextLeft == leftExtent && nextRight == rightExtent { return nil }
                leftExtent = nextLeft
                rightExtent = nextRight
                continue
            }

            let leftComplete = !slice.reachedWindowStart || prepared.effectiveStart == 0
            let rightComplete = !slice.reachedWindowEnd || prepared.effectiveEnd == documentLength
            let leftMaxed = leftExtent >= min(availableLeft, maxSentenceUTF16)
            let rightMaxed = rightExtent >= min(availableRight, maxSentenceUTF16)

            if (leftComplete || leftMaxed) && (rightComplete || rightMaxed) {
                return finalizeSentence(
                    prepared: prepared,
                    slice: slice,
                    anchorCaret: anchorCaret,
                    boundaryTruncated: !leftComplete || !rightComplete
                )
            }

            let nextLeft =
                leftComplete ? leftExtent : growExtent(leftExtent, available: availableLeft)
            let nextRight =
                rightComplete ? rightExtent : growExtent(rightExtent, available: availableRight)
            if nextLeft == leftExtent && nextRight == rightExtent {
                return finalizeSentence(
                    prepared: prepared,
                    slice: slice,
                    anchorCaret: anchorCaret,
                    boundaryTruncated: !leftComplete || !rightComplete
                )
            }
            leftExtent = nextLeft
            rightExtent = nextRight
        }
        return nil
    }

    /// Conservative fallback when the host cannot report `length()`: read only the bounded left
    /// window (never past the caret) and mark the result truncated because text after the caret
    /// and the right sentence boundary cannot be verified.
    private static func extractUnknownLength(
        from client: IMKTextInput,
        caret: Int,
        anchorCaret: NSRect
    ) -> AITextContext? {
        guard caret > 0 else { return nil }
        let availableLeft = caret
        var leftExtent = min(availableLeft, initialLeftUTF16)
        guard leftExtent > 0 else { return nil }

        var attempts = 0
        while attempts < 16 {
            attempts += 1
            let windowStart = caret - leftExtent
            let windowRange = NSRange(location: windowStart, length: leftExtent)
            guard
                let raw = ChimeSafeIMK.safeAttributedSubstring(of: client, range: windowRange),
                !raw.isEmpty,
                let prepared = prepareWindow(raw, range: windowRange, caret: caret)
            else {
                return nil
            }

            let slice = splitCurrentSentence(
                in: prepared.usableText,
                caretOffset: prepared.caretOffset
            )
            if let slice {
                let leftComplete = !slice.reachedWindowStart || prepared.effectiveStart == 0
                let leftMaxed = leftExtent >= min(availableLeft, maxSentenceUTF16)
                if leftComplete || leftMaxed {
                    return finalizeSentence(
                        prepared: prepared,
                        slice: slice,
                        anchorCaret: anchorCaret,
                        boundaryTruncated: true
                    )
                }
            }

            let next = growExtent(leftExtent, available: availableLeft)
            if next == leftExtent {
                if let slice {
                    return finalizeSentence(
                        prepared: prepared,
                        slice: slice,
                        anchorCaret: anchorCaret,
                        boundaryTruncated: true
                    )
                }
                return nil
            }
            leftExtent = next
        }
        return nil
    }

    private static func finalizeSentence(
        prepared: PreparedWindow,
        slice: AITextSentenceSlice,
        anchorCaret: NSRect,
        boundaryTruncated: Bool
    ) -> AITextContext? {
        let usableText = prepared.usableText
        let needsClamp = slice.range.length > maxSentenceUTF16
        let finalRange: NSRange
        if needsClamp {
            guard
                let clamped = clampSentenceRange(
                    in: usableText,
                    range: slice.range,
                    caretOffset: prepared.caretOffset,
                    maxUTF16: maxSentenceUTF16
                )
            else {
                return nil
            }
            finalRange = clamped
        } else {
            finalRange = slice.range
        }
        guard finalRange.length > 0, finalRange.location >= 0 else { return nil }
        let ns = usableText as NSString
        guard finalRange.location + finalRange.length <= ns.length else { return nil }
        let text = ns.substring(with: finalRange)
        guard !text.isEmpty else { return nil }
        let documentRange = NSRange(
            location: prepared.effectiveStart + finalRange.location,
            length: finalRange.length
        )
        let truncated =
            boundaryTruncated
            || needsClamp
            || finalRange.length < slice.range.length
        return AITextContext(
            source: .sentence,
            range: documentRange,
            text: text,
            anchorCaret: anchorCaret,
            truncated: truncated
        )
    }

    // MARK: - UTF-16 scanning helpers

    private static func terminatorEnding(at index: Int, in ns: NSString) -> (start: Int, end: Int)? {
        let length = ns.length
        guard index >= 0, index < length else { return nil }
        let unit = ns.character(at: index)
        switch unit {
        case 0x0D: // CR (CRLF counts as one boundary)
            if index + 1 < length, ns.character(at: index + 1) == 0x0A {
                return (index, index + 2)
            }
            return (index, index + 1)
        case 0x0A: // LF
            return (index, index + 1)
        case 0x3002, // 。
            0xFF01, // ！
            0xFF1F, // ？
            0x21, // !
            0x3F, // ?
            0xFF1B, // ；
            0x3B, // ;
            0x2026: // …
            return (index, index + 1)
        case 0x2E: // '.' only when it plausibly ends a sentence (not 3.14 / foo.bar / ...)
            if index + 1 >= length { return (index, index + 1) }
            let next = ns.character(at: index + 1)
            if next == 0x2E { return nil }
            if isWhitespaceUnit(next) || isClosingQuoteOrBracket(next) {
                return (index, index + 1)
            }
            return nil
        default:
            return nil
        }
    }

    private static func sentenceBoundaryEnd(from terminatorEnd: Int, in ns: NSString) -> Int {
        let length = ns.length
        var end = terminatorEnd
        while end < length {
            let unit = ns.character(at: end)
            if isClosingQuoteOrBracket(unit) {
                end += 1
                continue
            }
            if let term = terminatorEnding(at: end, in: ns), term.start == end {
                end = term.end
                continue
            }
            break
        }
        return end
    }

    private static func sentenceEnd(from caret: Int, in ns: NSString) -> Int {
        let length = ns.length
        var index = caret
        while index < length {
            if let term = terminatorEnding(at: index, in: ns), term.start == index {
                return sentenceBoundaryEnd(from: term.end, in: ns)
            }
            index += 1
        }
        return length
    }

    /// When the caret sits inside trailing closing quotes/brackets/terminators of a sentence
    /// ending immediately before it, returns the end of that closing boundary run.
    private static func closingBoundaryEndContainingCaret(caret: Int, in ns: NSString) -> Int? {
        let length = ns.length
        guard caret > 0, caret < length else { return nil }
        var probe = caret - 1
        while probe >= 0 {
            let unit = ns.character(at: probe)
            if isClosingQuoteOrBracket(unit) {
                probe -= 1
                continue
            }
            if let term = terminatorEnding(at: probe, in: ns), term.start == probe {
                let boundaryEnd = sentenceBoundaryEnd(from: term.end, in: ns)
                return boundaryEnd > caret ? boundaryEnd : nil
            }
            return nil
        }
        return nil
    }

    private static func hasContent(in ns: NSString, range: NSRange) -> Bool {
        guard range.location >= 0, range.length > 0 else { return false }
        let start = min(range.location, ns.length)
        let end = min(ns.length, range.location.saturatingAdd(range.length))
        var index = start
        while index < end {
            let unit = ns.character(at: index)
            if isWhitespaceUnit(unit) || isClosingQuoteOrBracket(unit) {
                index += 1
                continue
            }
            if let term = terminatorEnding(at: index, in: ns), term.start == index {
                index = min(end, max(index + 1, term.end))
                continue
            }
            return true
        }
        return false
    }

    private static func trimRange(_ ns: NSString, _ range: NSRange) -> NSRange? {
        var start = max(0, min(range.location, ns.length))
        var end = max(start, min(ns.length, range.location.saturatingAdd(range.length)))
        while start < end, isWhitespaceUnit(ns.character(at: start)) {
            start += 1
        }
        while end > start, isWhitespaceUnit(ns.character(at: end - 1)) {
            end -= 1
        }
        guard end > start else { return nil }
        return NSRange(location: start, length: end - start)
    }

    private static func isWhitespaceUnit(_ unit: unichar) -> Bool {
        guard let scalar = Unicode.Scalar(unit) else { return false }
        return CharacterSet.whitespacesAndNewlines.contains(scalar)
    }

    /// Closing quotes/brackets that stay attached to the sentence they close.
    private static func isClosingQuoteOrBracket(_ unit: unichar) -> Bool {
        switch unit {
        case 0x22, // "
            0x27, // '
            0x29, // )
            0x5D, // ]
            0x7D, // }
            0x2019, // ’
            0x201D, // ”
            0x3009, // 〉
            0x300B, // 》
            0x300D, // 」
            0x300F, // 』
            0x3011, // 】
            0x3015, // 〕
            0x3017, // 〗
            0xFF09, // ）
            0xFF3D, // ］
            0xFF5D: // ｝
            return true
        default:
            return false
        }
    }

    private static func isHighSurrogate(_ unit: unichar) -> Bool {
        unit >= 0xD800 && unit <= 0xDBFF
    }

    private static func isLowSurrogate(_ unit: unichar) -> Bool {
        unit >= 0xDC00 && unit <= 0xDFFF
    }
}

private extension Int {
    func saturatingAdd(_ other: Int) -> Int {
        let (result, overflow) = addingReportingOverflow(other)
        return overflow ? Int.max : result
    }

    func saturatingMultiply(_ other: Int) -> Int {
        let (result, overflow) = multipliedReportingOverflow(by: other)
        return overflow ? Int.max : result
    }
}
