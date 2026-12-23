import Foundation

/// Non-sensitive LLM generation settings that can change the output for the same input.
/// Deliberately excludes `api_key` so secrets never enter cache keys or logs.
public struct LLMGenerationSettings: Hashable, Sendable {
    public let baseURL: String
    public let model: String
    public let temperature: Double
    public let maxTokens: UInt32

    public init(baseURL: String, model: String, temperature: Double, maxTokens: UInt32) {
        self.baseURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        self.model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        self.temperature = temperature
        self.maxTokens = maxTokens
    }

    public init(config: LLMConfigDTO) {
        self.init(
            baseURL: config.base_url,
            model: config.model,
            temperature: config.temperature,
            maxTokens: config.max_tokens
        )
    }
}

/// Cache key for same-task/original/instruction/config alternatives. Instruction is normalized
/// so nil and whitespace-only instructions share one bucket; text is kept verbatim (callers pass
/// the trimmed selection) so differing originals never share alternatives. The optional generation
/// settings signature keeps model/temperature/endpoint changes from serving stale alternatives.
public struct LLMAlternativeKey: Hashable, Sendable {
    public let task: LLMTask
    public let text: String
    public let instruction: String?
    public let generationSettings: LLMGenerationSettings?

    public init(
        task: LLMTask,
        text: String,
        instruction: String?,
        generationSettings: LLMGenerationSettings? = nil
    ) {
        self.task = task
        self.text = text
        let normalized = instruction?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.instruction = (normalized?.isEmpty ?? true) ? nil : normalized
        self.generationSettings = generationSettings
    }

    public init(task: LLMTask, text: String, instruction: String?, config: LLMConfigDTO) {
        self.init(
            task: task,
            text: text,
            instruction: instruction,
            generationSettings: LLMGenerationSettings(config: config)
        )
    }
}

/// Process-local, memory-only LRU cache of successful AI alternatives.
///
/// - Per key: newest-first, deduplicated, capped at `maxPerKey` (default 4).
/// - Across keys: least-recently-used key is evicted beyond `maxKeys` (default 24).
/// - Never persists to disk and never touches API keys.
///
/// Owned and mutated on the main actor by `LLMRewriteController`; kept as a plain class so the
/// pure cache behavior is directly unit-testable.
public final class LLMAlternativeStore {
    public static let defaultMaxPerKey = 4
    public static let defaultMaxKeys = 24

    public let maxPerKey: Int
    public let maxKeys: Int

    /// Most-recently-used key first. Each entry's values are newest-first.
    private var entries: [(key: LLMAlternativeKey, values: [String])] = []

    public init(
        maxPerKey: Int = LLMAlternativeStore.defaultMaxPerKey,
        maxKeys: Int = LLMAlternativeStore.defaultMaxKeys
    ) {
        self.maxPerKey = max(1, maxPerKey)
        self.maxKeys = max(1, maxKeys)
    }

    public var keyCount: Int { entries.count }

    public var totalAlternativeCount: Int {
        entries.reduce(0) { $0 + $1.values.count }
    }

    /// Returns the newest-first alternatives for `key` and marks the key most-recently-used.
    public func alternatives(for key: LLMAlternativeKey) -> [String] {
        guard let index = entries.firstIndex(where: { $0.key == key }) else { return [] }
        let entry = entries.remove(at: index)
        entries.insert(entry, at: 0)
        return entry.values
    }

    /// Records a successful result at the front of `key`'s list, deduplicating and enforcing caps.
    /// Returns the updated newest-first list.
    @discardableResult
    public func record(_ text: String, for key: LLMAlternativeKey) -> [String] {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else {
            if let entry = entries.first(where: { $0.key == key }) {
                return entry.values
            }
            return []
        }

        var values: [String]
        if let index = entries.firstIndex(where: { $0.key == key }) {
            values = entries.remove(at: index).values
        } else {
            values = []
        }
        values.removeAll { $0 == cleaned }
        values.insert(cleaned, at: 0)
        if values.count > maxPerKey {
            values = Array(values.prefix(maxPerKey))
        }
        entries.insert((key: key, values: values), at: 0)
        if entries.count > maxKeys {
            entries.removeLast(entries.count - maxKeys)
        }
        return values
    }

    public func removeAll() {
        entries.removeAll()
    }

    /// Builds the exclusion-only instruction for requesting a new alternative: deduplicated,
    /// truncated existing versions plus an explicit "avoid duplicates" ask. Does not include the
    /// user's base instruction (the backend keeps its own default task instructions intact).
    /// Returns an empty string when there are no usable existing versions.
    public static func exclusionInstruction(
        existing: [String],
        maxExisting: Int = LLMAlternativeStore.defaultMaxPerKey,
        maxCharacters: Int = 240
    ) -> String {
        let limit = max(0, maxExisting)
        var seen = Set<String>()
        var versions: [String] = []
        for raw in existing where versions.count < limit {
            let collapsed = raw
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .split(whereSeparator: { $0.isWhitespace })
                .joined(separator: " ")
            guard !collapsed.isEmpty, seen.insert(collapsed).inserted else { continue }
            versions.append(excerpt(collapsed, maxCharacters: maxCharacters))
        }
        guard !versions.isEmpty else { return "" }

        var lines = ["请给出与以下已有版本明显不同的措辞和句式，不要重复已有版本："]
        for (index, version) in versions.enumerated() {
            lines.append("\(index + 1). \(version)")
        }
        return lines.joined(separator: "\n")
    }

    /// Builds the full instruction for requesting a new alternative, combining the user's
    /// original instruction with `exclusionInstruction(existing:)`. Kept for compatibility and
    /// pure unit tests; the controller passes base instruction and exclusion separately to FFI.
    public static func alternativeInstruction(
        original: String?,
        existing: [String],
        maxExisting: Int = LLMAlternativeStore.defaultMaxPerKey,
        maxCharsPerAlternative: Int = 240
    ) -> String {
        let base = original?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let exclusion = exclusionInstruction(
            existing: existing,
            maxExisting: maxExisting,
            maxCharacters: maxCharsPerAlternative
        )
        guard !exclusion.isEmpty else { return base }
        if base.isEmpty { return exclusion }
        return base + "\n\n" + exclusion
    }

    private static func excerpt(_ collapsed: String, maxCharacters: Int) -> String {
        guard !collapsed.isEmpty else { return "" }
        let limit = max(0, maxCharacters)
        if collapsed.count <= limit {
            return collapsed
        }
        return String(collapsed.prefix(limit)) + "…"
    }
}
