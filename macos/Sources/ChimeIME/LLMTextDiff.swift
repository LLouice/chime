import AppKit
import Foundation

/// Kind of one inline diff segment relative to the original text.
public enum LLMDiffKind: Equatable, Sendable {
    case equal
    case insert
    case delete
}

/// One contiguous inline diff run. Concatenating `.equal` + `.insert` segments reconstructs the
/// revised text; concatenating `.equal` + `.delete` segments reconstructs the original text.
public struct LLMDiffSegment: Equatable, Sendable {
    public let kind: LLMDiffKind
    public let text: String

    public init(kind: LLMDiffKind, text: String) {
        self.kind = kind
        self.text = text
    }
}

/// Bounded token-level LCS diff used by the rewrite preview panel.
///
/// Tokenization keeps ASCII words intact, coalesces whitespace, and splits CJK text per
/// character so Chinese edits are highlighted at character granularity while English edits stay
/// word-level. Bounded DP (default 1200 tokens per side after trimming common affixes) keeps the
/// main-thread cost and memory predictable; oversized changes return `nil` so callers can fall
/// back to plain text.
public enum LLMTextDiff {
    public static let defaultMaxTokens = 1_200

    /// Inline diff is only meaningful for polish/rewrite; translate/summarize/convert change the
    /// whole text and would turn into noisy full-document highlights.
    public static func supportsInlineDiff(task: LLMTask) -> Bool {
        task == .polish || task == .rewrite
    }

    /// Splits `text` into diff tokens whose concatenation is exactly `text`.
    public static func tokenize(_ text: String) -> [String] {
        var tokens: [String] = []
        var buffer = ""
        var bufferMode = BufferMode.none

        func flush() {
            if !buffer.isEmpty {
                tokens.append(buffer)
                buffer = ""
            }
            bufferMode = .none
        }

        for character in text {
            if isCJK(character) {
                flush()
                tokens.append(String(character))
            } else if isASCIIWordCharacter(character) {
                if bufferMode == .word {
                    buffer.append(character)
                } else {
                    flush()
                    bufferMode = .word
                    buffer.append(character)
                }
            } else if character.isWhitespace {
                if bufferMode == .whitespace {
                    buffer.append(character)
                } else {
                    flush()
                    bufferMode = .whitespace
                    buffer.append(character)
                }
            } else {
                flush()
                tokens.append(String(character))
            }
        }
        flush()
        return tokens
    }

    /// Computes merged inline diff segments from `original` to `revised`.
    ///
    /// Returns `nil` when the changed middle exceeds `maxTokens` tokens on either side (too
    /// expensive to LCS), signaling the caller to render plain text instead.
    public static func segments(
        original: String,
        revised: String,
        maxTokens: Int = defaultMaxTokens
    ) -> [LLMDiffSegment]? {
        if original == revised {
            return original.isEmpty ? [] : [LLMDiffSegment(kind: .equal, text: original)]
        }

        let originalTokens = tokenize(original)
        let revisedTokens = tokenize(revised)

        // Trim identical token prefix/suffix so a tiny edit in a long sentence stays cheap.
        let minCount = min(originalTokens.count, revisedTokens.count)
        var prefix = 0
        while prefix < minCount && originalTokens[prefix] == revisedTokens[prefix] {
            prefix += 1
        }
        var suffix = 0
        while suffix < minCount - prefix
            && originalTokens[originalTokens.count - 1 - suffix]
                == revisedTokens[revisedTokens.count - 1 - suffix]
        {
            suffix += 1
        }

        let originalMid = Array(originalTokens[prefix..<(originalTokens.count - suffix)])
        let revisedMid = Array(revisedTokens[prefix..<(revisedTokens.count - suffix)])

        if originalMid.count > maxTokens || revisedMid.count > maxTokens {
            return nil
        }

        var segments: [LLMDiffSegment] = []
        func append(_ kind: LLMDiffKind, _ text: String) {
            guard !text.isEmpty else { return }
            if let last = segments.last, last.kind == kind {
                segments[segments.count - 1] = LLMDiffSegment(kind: kind, text: last.text + text)
            } else {
                segments.append(LLMDiffSegment(kind: kind, text: text))
            }
        }

        if prefix > 0 {
            append(.equal, originalTokens[0..<prefix].joined())
        }
        appendLCS(originalMid, revisedMid, append: append)
        if suffix > 0 {
            append(.equal, originalTokens[(originalTokens.count - suffix)...].joined())
        }
        return segments
    }

    /// Builds an attributed string for inline display: equal text uses normal color, insertions
    /// are green with a light green background, deletions are red with a strikethrough.
    public static func attributedString(
        segments: [LLMDiffSegment],
        font: NSFont,
        paragraphStyle: NSParagraphStyle? = nil,
        baseColor: NSColor = .labelColor
    ) -> NSAttributedString {
        let result = NSMutableAttributedString()
        for segment in segments {
            var attributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: baseColor,
            ]
            if let paragraphStyle {
                attributes[.paragraphStyle] = paragraphStyle
            }
            switch segment.kind {
            case .equal:
                break
            case .insert:
                attributes[.foregroundColor] = NSColor.systemGreen
                attributes[.backgroundColor] = NSColor.systemGreen.withAlphaComponent(0.16)
            case .delete:
                attributes[.foregroundColor] = NSColor.systemRed
                attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
                attributes[.strikethroughColor] = NSColor.systemRed
                attributes[.backgroundColor] = NSColor.systemRed.withAlphaComponent(0.08)
            }
            result.append(NSAttributedString(string: segment.text, attributes: attributes))
        }
        return result
    }

    // MARK: - Internals

    private enum BufferMode {
        case none
        case word
        case whitespace
    }

    private static func appendLCS(
        _ original: [String],
        _ revised: [String],
        append: (LLMDiffKind, String) -> Void
    ) {
        let n = original.count
        let m = revised.count
        if n == 0 {
            append(.insert, revised.joined())
            return
        }
        if m == 0 {
            append(.delete, original.joined())
            return
        }

        let rowStride = m + 1
        var dp = [UInt16](repeating: 0, count: (n + 1) * rowStride)
        for i in Swift.stride(from: n - 1, through: 0, by: -1) {
            let row = i * rowStride
            let nextRow = (i + 1) * rowStride
            for j in Swift.stride(from: m - 1, through: 0, by: -1) {
                if original[i] == revised[j] {
                    dp[row + j] = dp[nextRow + j + 1] + 1
                } else {
                    dp[row + j] = max(dp[nextRow + j], dp[row + j + 1])
                }
            }
        }

        var i = 0
        var j = 0
        while i < n && j < m {
            if original[i] == revised[j] {
                append(.equal, original[i])
                i += 1
                j += 1
            } else if dp[(i + 1) * rowStride + j] >= dp[i * rowStride + j + 1] {
                append(.delete, original[i])
                i += 1
            } else {
                append(.insert, revised[j])
                j += 1
            }
        }
        while i < n {
            append(.delete, original[i])
            i += 1
        }
        while j < m {
            append(.insert, revised[j])
            j += 1
        }
    }

    private static func isCJK(_ character: Character) -> Bool {
        guard character.unicodeScalars.count == 1,
              let scalar = character.unicodeScalars.first
        else { return false }
        let value = scalar.value
        return (0x3400...0x4DBF).contains(value)
            || (0x4E00...0x9FFF).contains(value)
            || (0xF900...0xFAFF).contains(value)
            || (0x20000...0x2A6DF).contains(value)
            || (0x3040...0x30FF).contains(value) // Hiragana/Katakana: per character
            || (0xAC00...0xD7AF).contains(value) // Hangul syllables: per character
    }

    private static func isASCIIWordCharacter(_ character: Character) -> Bool {
        guard character.isASCII else { return false }
        return character.isLetter || character.isNumber
    }
}
