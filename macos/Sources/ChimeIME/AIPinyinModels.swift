import Foundation

/// One tokenized segment of the active composition supplied by the Rust core as trusted hints
/// for AI candidate generation.
public struct AIInputTokenDTO: Codable, Sendable, Equatable {
    public var raw: String
    public var pinyin: String
    public var kind: String
    public var is_english: Bool
    public var initial_only: Bool

    public init(
        raw: String = "",
        pinyin: String = "",
        kind: String = "",
        is_english: Bool = false,
        initial_only: Bool = false
    ) {
        self.raw = raw
        self.pinyin = pinyin
        self.kind = kind
        self.is_english = is_english
        self.initial_only = initial_only
    }

    private enum CodingKeys: String, CodingKey {
        case raw
        case pinyin
        case kind
        case is_english
        case initial_only
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.raw = try c.decodeIfPresent(String.self, forKey: .raw) ?? ""
        self.pinyin = try c.decodeIfPresent(String.self, forKey: .pinyin) ?? ""
        self.kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? ""
        self.is_english = try c.decodeIfPresent(Bool.self, forKey: .is_english) ?? false
        self.initial_only = try c.decodeIfPresent(Bool.self, forKey: .initial_only) ?? false
    }
}

/// One Rime candidate hint for the current composition (ranked top candidates only).
public struct AICandidateHintDTO: Codable, Sendable, Equatable {
    public var text: String
    public var kind: String
    public var rank: UInt8
    public var consumed_full: Bool
    public var fuzzy: Bool

    public init(
        text: String = "",
        kind: String = "",
        rank: UInt8 = 0,
        consumed_full: Bool = false,
        fuzzy: Bool = false
    ) {
        self.text = text
        self.kind = kind
        self.rank = rank
        self.consumed_full = consumed_full
        self.fuzzy = fuzzy
    }

    private enum CodingKeys: String, CodingKey {
        case text
        case kind
        case rank
        case consumed_full
        case fuzzy
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        self.kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? ""
        self.rank = try c.decodeIfPresent(UInt8.self, forKey: .rank) ?? 0
        self.consumed_full = try c.decodeIfPresent(Bool.self, forKey: .consumed_full) ?? false
        self.fuzzy = try c.decodeIfPresent(Bool.self, forKey: .fuzzy) ?? false
    }
}

/// Structured composition evidence mirrored from `EngineResponse.ai_input` (`AiPinyinInput`).
/// Every field decodes leniently so older or partial payloads remain compatible.
public struct AIPinyinInputDTO: Codable, Sendable, Equatable {
    public var version: UInt8
    public var scheme: String
    public var raw: String
    public var partial_prefix: String
    public var pinyin: String
    public var terminal: String
    public var complete: Bool
    public var pinyin_letters: UInt32
    public var token_count: UInt32
    public var shorthand: Bool
    public var shorthand_tokens: UInt32
    public var mixed: Bool
    public var likely_english: Bool
    public var has_cjk_candidate: Bool
    public var fuzzy_enabled: [String]
    public var tokens: [AIInputTokenDTO]
    public var hints: [AICandidateHintDTO]

    public init(
        version: UInt8 = 1,
        scheme: String = "full",
        raw: String = "",
        partial_prefix: String = "",
        pinyin: String = "",
        terminal: String = "complete",
        complete: Bool = true,
        pinyin_letters: UInt32 = 0,
        token_count: UInt32 = 0,
        shorthand: Bool = false,
        shorthand_tokens: UInt32 = 0,
        mixed: Bool = false,
        likely_english: Bool = false,
        has_cjk_candidate: Bool = false,
        fuzzy_enabled: [String] = [],
        tokens: [AIInputTokenDTO] = [],
        hints: [AICandidateHintDTO] = []
    ) {
        self.version = version
        self.scheme = scheme
        self.raw = raw
        self.partial_prefix = partial_prefix
        self.pinyin = pinyin
        self.terminal = terminal
        self.complete = complete
        self.pinyin_letters = pinyin_letters
        self.token_count = token_count
        self.shorthand = shorthand
        self.shorthand_tokens = shorthand_tokens
        self.mixed = mixed
        self.likely_english = likely_english
        self.has_cjk_candidate = has_cjk_candidate
        self.fuzzy_enabled = fuzzy_enabled
        self.tokens = tokens
        self.hints = hints
    }

    private enum CodingKeys: String, CodingKey {
        case version
        case scheme
        case raw
        case partial_prefix
        case pinyin
        case terminal
        case complete
        case pinyin_letters
        case token_count
        case shorthand
        case shorthand_tokens
        case mixed
        case likely_english
        case has_cjk_candidate
        case fuzzy_enabled
        case tokens
        case hints
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.version = try c.decodeIfPresent(UInt8.self, forKey: .version) ?? 1
        self.scheme = try c.decodeIfPresent(String.self, forKey: .scheme) ?? "full"
        self.raw = try c.decodeIfPresent(String.self, forKey: .raw) ?? ""
        self.partial_prefix = try c.decodeIfPresent(String.self, forKey: .partial_prefix) ?? ""
        self.pinyin = try c.decodeIfPresent(String.self, forKey: .pinyin) ?? ""
        self.terminal = try c.decodeIfPresent(String.self, forKey: .terminal) ?? "complete"
        self.complete = try c.decodeIfPresent(Bool.self, forKey: .complete) ?? true
        self.pinyin_letters = try c.decodeIfPresent(UInt32.self, forKey: .pinyin_letters) ?? 0
        self.token_count = try c.decodeIfPresent(UInt32.self, forKey: .token_count) ?? 0
        self.shorthand = try c.decodeIfPresent(Bool.self, forKey: .shorthand) ?? false
        self.shorthand_tokens = try c.decodeIfPresent(UInt32.self, forKey: .shorthand_tokens) ?? 0
        self.mixed = try c.decodeIfPresent(Bool.self, forKey: .mixed) ?? false
        self.likely_english = try c.decodeIfPresent(Bool.self, forKey: .likely_english) ?? false
        self.has_cjk_candidate =
            try c.decodeIfPresent(Bool.self, forKey: .has_cjk_candidate) ?? false
        self.fuzzy_enabled = try c.decodeIfPresent([String].self, forKey: .fuzzy_enabled) ?? []
        self.tokens = try c.decodeIfPresent([AIInputTokenDTO].self, forKey: .tokens) ?? []
        self.hints = try c.decodeIfPresent([AICandidateHintDTO].self, forKey: .hints) ?? []
    }

    /// Deterministic JSON for the new streaming candidates FFI `meta_json` argument. The API key
    /// is never part of this DTO.
    public func encodedJSONString() -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(self) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Minimal metadata used when an older engine payload has no `ai_input`.
    public static func fallback(
        preedit: String,
        rawPreedit: String,
        pinyinComplete: Bool
    ) -> AIPinyinInputDTO {
        let raw = rawPreedit.isEmpty ? preedit : rawPreedit
        // `pinyin_letters` is frozen as the ASCII letter count of the raw key buffer, not the
        // reconstructed full pinyin (Shuangpin `ul'pb` = 4, not `shuang'pin` = 9).
        let letters = raw.unicodeScalars.reduce(0) { count, scalar in
            let isASCIILetter =
                (scalar.value >= 65 && scalar.value <= 90)
                || (scalar.value >= 97 && scalar.value <= 122)
            return count + (isASCIILetter ? 1 : 0)
        }
        let tokens = preedit.split(whereSeparator: { $0 == "'" || $0.isWhitespace }).reduce(
            0
        ) { count, part in
            let hasLetter = part.unicodeScalars.contains {
                (($0.value >= 65 && $0.value <= 90) || ($0.value >= 97 && $0.value <= 122))
            }
            return count + (hasLetter ? 1 : 0)
        }
        return AIPinyinInputDTO(
            version: 1,
            scheme: "full",
            raw: raw,
            pinyin: preedit,
            terminal: pinyinComplete ? "complete" : "trailing_incomplete",
            complete: pinyinComplete,
            pinyin_letters: UInt32(letters),
            token_count: UInt32(tokens)
        )
    }
}

/// Parses the candidates streaming FFI final payload (`{"candidates":[...]}`) with a lenient
/// plain-text fallback, then trims, removes punctuation/whitespace-equivalent duplicates, and
/// caps the result to the frozen maximum of 3 candidates.
enum AIWholeSentenceCandidateParser {
    static let maxCandidates = 3
    static let maxRecallCandidates = 5

    private struct Payload: Decodable {
        let candidates: [String]
    }

    static func parse(_ raw: String, max: Int = maxCandidates) -> [String] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let decoded: [String]
        if let data = trimmed.data(using: .utf8),
            let payload = try? JSONDecoder().decode(Payload.self, from: data)
        {
            decoded = payload.candidates
        } else if let data = trimmed.data(using: .utf8),
            let array = try? JSONDecoder().decode([String].self, from: data)
        {
            decoded = array
        } else {
            decoded = [trimmed]
        }
        return sanitize(decoded, max: max)
    }

    static func sanitize(_ rawCandidates: [String], max: Int = maxCandidates) -> [String] {
        guard max > 0 else { return [] }
        var seen = Set<String>()
        var result: [String] = []
        for raw in rawCandidates {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = dedupeKey(trimmed)
            guard seen.insert(key).inserted else { continue }
            result.append(trimmed)
            if result.count >= max { break }
        }
        return result
    }

    static func dedupeKey(_ text: String) -> String {
        var view = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if CharacterSet.whitespacesAndNewlines.contains(scalar) { continue }
            if CharacterSet.punctuationCharacters.contains(scalar) { continue }
            view.append(scalar)
        }
        let normalized = String(view).lowercased()
        if !normalized.isEmpty { return normalized }
        return text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}
