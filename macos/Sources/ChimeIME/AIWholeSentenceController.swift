import AppKit
import CChimeFFI
import Foundation
import InputMethodKit
import os

private let aiWholeLog = Logger(
    subsystem: "app.tyrchen.inputmethod.Chime",
    category: "ai-auto"
)

/// Whether the automatic AI request should supplement short-word candidates or generate a
/// whole sentence. Short compositions (<=3 syllables) use word/phrase recall; longer ones keep
/// whole-sentence prediction.
enum AIAutoMode: String, Equatable, Sendable {
    case recall
    case sentence

    var badge: String {
        switch self {
        case .recall: "✨ AI 召回"
        case .sentence: "✨ AI 整句"
        }
    }
}

/// Pure heuristics and context cleanup for the active-pinyin automatic AI suggestion.
/// Kept free of AppKit/IMK state so every threshold and stripping rule is unit-testable.
enum AIWholeSentencePolicy {
    static let maxContextCharacters = 240
    static let tabKeyCode: UInt16 = 48
    static let trailingInitialExtraDelayMs: UInt32 = 150
    static let shortRecallMaxTokens = 3

    /// Chooses recall for short words/phrases and sentence generation only for longer inputs.
    static func responseMode(input: AIPinyinInputDTO?, preedit: String) -> AIAutoMode {
        let tokens: Int
        if let input, !input.tokens.isEmpty {
            // Count every token (including English/code) so mixed input does not flip mode based
            // on whether the user typed apostrophe separators.
            tokens = input.tokens.count
        } else {
            tokens = max(Int(input?.token_count ?? 0), syllableCount(preedit))
        }
        return tokens <= shortRecallMaxTokens ? .recall : .sentence
    }

    /// Counts ASCII letters in the active preedit, ignoring `'`, spaces, and any already-selected
    /// Chinese partial prefix.
    static func normalizedLetterCount(_ preedit: String) -> Int {
        preedit.unicodeScalars.reduce(0) { count, scalar in
            count + (isASCIILetter(scalar) ? 1 : 0)
        }
    }

    /// Number of pinyin syllables expressed by the preedit's `'`/whitespace separators. Segments
    /// without ASCII letters (e.g. an already-committed Chinese partial prefix) are ignored.
    static func syllableCount(_ preedit: String) -> Int {
        preedit.split(whereSeparator: { $0 == "'" || $0.isWhitespace }).reduce(0) { count, part in
            let hasLetter = part.unicodeScalars.contains(where: isASCIILetter)
            return count + (hasLetter ? 1 : 0)
        }
    }

    /// Central gating rule: only request an automatic conversion when the feature is loaded and
    /// enabled, the active preedit has enough letters and at least two syllables, and composition
    /// is still live outside inline-English / secure-input contexts.
    static func shouldSchedule(
        preedit: String,
        config: LLMConfigDTO,
        isLoaded: Bool,
        isInlineEnglish: Bool,
        secureInput: Bool,
        hasMarkedPreedit: Bool,
        pinyinComplete: Bool = true
    ) -> Bool {
        guard isLoaded, config.enabled, config.auto_pinyin, pinyinComplete else { return false }
        guard LLMConfigValidator.validationError(for: config) == nil else { return false }
        guard !secureInput, !isInlineEnglish, hasMarkedPreedit else { return false }
        let trimmed = preedit.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        guard normalizedLetterCount(preedit) >= Int(config.auto_pinyin_min_chars) else {
            return false
        }
        guard syllableCount(preedit) >= 2 else { return false }
        return true
    }

    /// Structured-evidence trigger using `AiPinyinInput` facts:
    /// - normal: letters >= min_chars and tokens >= 2
    /// - shorthand/initial/mixed: letters >= 3 and (tokens >= 2 or shorthand_tokens >= 2)
    /// - Shuangpin trailing initial: shorthand threshold + 150ms debounce
    /// - trailing_incomplete / likely_english / no CJK evidence / single-letter suppressed
    static func shouldSchedule(
        input: AIPinyinInputDTO,
        config: LLMConfigDTO,
        isLoaded: Bool,
        isInlineEnglish: Bool,
        secureInput: Bool,
        hasMarkedPreedit: Bool
    ) -> Bool {
        guard isLoaded, config.enabled, config.auto_pinyin else { return false }
        guard LLMConfigValidator.validationError(for: config) == nil else { return false }
        guard !secureInput, !isInlineEnglish, hasMarkedPreedit else { return false }
        guard !input.likely_english else { return false }
        guard hasCJKEvidence(input) else { return false }

        let terminal = input.terminal.lowercased()
        guard terminal != "trailing_incomplete" else { return false }
        if terminal != "trailing_initial", !input.complete { return false }

        let canonicalLetters = normalizedLetterCount(input.pinyin)
        let canonicalTokens = syllableCount(input.pinyin)
        let letters = max(Int(input.pinyin_letters), canonicalLetters)
        let tokens = max(Int(input.token_count), canonicalTokens)
        guard letters >= 2 else { return false }
        let shorthandThresholdOK =
            letters >= 3 && (tokens >= 2 || input.shorthand_tokens >= 2)

        if terminal == "trailing_initial" {
            return shorthandThresholdOK
        }
        guard input.complete else { return false }
        let minChars = Int(config.auto_pinyin_min_chars)
        let normalOK = letters >= minChars && tokens >= 2
        if normalOK { return true }
        // Adjacent transposed letters (`womne` -> `women`, `nhiao` -> `nihao`) appear as the
        // top TypoCorrected hint only when the normal decoder actually corrected the reading.
        // Require >=5 letters + 2 tokens so short exact/English look-alikes (`wifi`, `name`) do
        // not bypass min_chars; Rime's own bar still handles short typos.
        let typoOK = hasTypoCorrectedEvidence(input) && letters >= 5 && tokens >= 2
        if typoOK { return true }
        // Full mixed pinyin + English/code (e.g. `nihaochrome`): core tokenization may yield
        // token_count=0/single token, but the CJK evidence + mixed flag is enough once the
        // minimum letter threshold is met. Pure code/English stays suppressed by the earlier
        // likely_english / hasCJKEvidence gates.
        if input.mixed, hasCJKEvidence(input), !input.likely_english, letters >= minChars {
            return true
        }
        return input.shorthand && shorthandThresholdOK
    }

    static func hasCJKEvidence(_ input: AIPinyinInputDTO) -> Bool {
        if input.has_cjk_candidate { return true }
        return input.hints.contains { hint in
            hint.text.unicodeScalars.contains { scalar in
                switch scalar.value {
                case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF:
                    return true
                default:
                    return false
                }
            }
        }
    }

    /// True when the top (rank-1) normal-decoder reading is a typo-corrected recovery.
    /// Secondary TypoCorrected hints (e.g., `nihao` exact top + `你还` typo rank2) must not relax
    /// the normal min-chars gate.
    static func hasTypoCorrectedEvidence(_ input: AIPinyinInputDTO) -> Bool {
        guard let top = input.hints.first else { return false }
        return top.kind.caseInsensitiveCompare("TypoCorrected") == .orderedSame
    }

    static func debounceDelayMs(input: AIPinyinInputDTO?, config: LLMConfigDTO) -> UInt32 {
        let base = config.auto_pinyin_delay_ms
        guard let input else { return base }
        if input.shorthand || input.terminal.lowercased() == "trailing_initial" {
            return base + trailingInitialExtraDelayMs
        }
        return base
    }

    /// Compatibility completeness for core-response reconciliation: Shuangpin trailing initial
    /// is allowed to trigger even though the old `pinyin_complete` flag is false.
    static func coreCompleteness(aiInput: AIPinyinInputDTO?, pinyinComplete: Bool) -> Bool {
        guard let aiInput else { return pinyinComplete }
        return aiInput.complete || aiInput.terminal.lowercased() == "trailing_initial"
    }

    /// Action hotkey owns the key while an AI suggestion exists during composition, even though
    /// `AIActionHotkeyPolicy` normally blocks the palette while marked preedit exists.
    static func shouldConsumeActionHotkeyForCycle(
        configLoaded: Bool,
        llmEnabled: Bool,
        secureInput: Bool,
        isCommandShortcut: Bool,
        matchesHotkey: Bool,
        hasMarkedPreedit: Bool,
        hasSuggestions: Bool
    ) -> Bool {
        configLoaded && llmEnabled && !secureInput && !isCommandShortcut && matchesHotkey
            && hasMarkedPreedit && hasSuggestions
    }

    /// Decides whether a core response with `preedit` should preserve an existing AI session
    /// (arrow/page/grid/punctuation changes keep the same preedit), cancel it, or reschedule.
    static func coreResponseAction(
        preedit: String,
        activeSessionPreedit: String?,
        rawPreedit: String = "",
        activeSessionRawPreedit: String? = nil,
        controllerMatches: Bool,
        phase: AIWholeSentenceTracker.Phase,
        gatesPass: Bool,
        pinyinComplete: Bool = true,
        activeSessionComplete: Bool = true,
        configLoaded: Bool = true
    ) -> AIWholeSentenceCoreResponseAction {
        let trimmed = preedit.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .clear }
        // Before LLMSettingsStore finishes loading, `isEligible` necessarily returns false.
        // Reschedule instead of clearing so `schedule` can still arm its config retry window
        // (otherwise the first composition after launch/Keychain migration loses AI forever).
        if !configLoaded { return .reschedule }
        guard gatesPass, pinyinComplete, activeSessionComplete else {
            return .clear
        }
        let effectiveRaw = rawPreedit.isEmpty ? preedit : rawPreedit
        let activeRaw = activeSessionRawPreedit ?? activeSessionPreedit ?? ""
        if controllerMatches, activeSessionPreedit == preedit, activeRaw == effectiveRaw,
            phase == .debouncing || phase == .requesting || phase == .suggested
        {
            return .keep
        }
        return .reschedule
    }

    /// Extracts the trailing ASCII pinyin portion of a preedit that may include an already-selected
    /// Chinese partial prefix (`你好 ni'hao` -> `ni'hao`).
    static func pinyinPortion(of preedit: String) -> String {
        let trimmed = preedit.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        var start = trimmed.endIndex
        var index = trimmed.endIndex
        while index > trimmed.startIndex {
            let previous = trimmed.index(before: index)
            let character = trimmed[previous]
            guard isPinyinRunCharacter(character) else { break }
            start = previous
            index = previous
        }
        return String(trimmed[start...]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Strips a trailing copy of the current preedit (or its raw pinyin text) from surrounding
    /// document context so the model never mistakes the marked composition for prior prose.
    /// Matching tolerates the client displaying `ni'hao` as `ni hao` or `nihao`.
    static func stripTrailingPreedit(from context: String, preedit: String) -> String {
        guard !context.isEmpty else { return context }
        let trimmedPreedit = preedit.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPreedit.isEmpty else { return context }

        if context.hasSuffix(trimmedPreedit) {
            return String(context.dropLast(trimmedPreedit.count))
        }

        let pinyin = pinyinPortion(of: trimmedPreedit)
        if !pinyin.isEmpty, context.hasSuffix(pinyin) {
            return String(context.dropLast(pinyin.count))
        }

        let target = Array(normalizedLetters(pinyin))
        guard !target.isEmpty else { return context }

        let characters = Array(context)
        var scan = characters.count
        while scan > 0, characters[scan - 1] == "'" || characters[scan - 1].isWhitespace {
            scan -= 1
        }
        var position = scan - 1
        var matched = 0
        var cut = scan
        while position >= 0, matched < target.count {
            let character = characters[position]
            if let letter = asciiLowercaseLetter(character) {
                guard letter == target[target.count - 1 - matched] else { break }
                matched += 1
                cut = position
                position -= 1
            } else if character == "'" || character.isWhitespace {
                guard matched > 0 else { break }
                position -= 1
            } else {
                break
            }
        }
        if matched == target.count {
            return String(characters[..<cut])
        }
        return context
    }

    /// Trims context, removes the trailing active preedit, and caps it to the small disambiguation
    /// budget sent alongside the pinyin request.
    static func sanitizeContext(
        _ raw: String,
        preedit: String,
        rawPreedit: String = "",
        maxCharacters: Int = maxContextCharacters
    ) -> String {
        // Strip the client's actual marked text (raw Shuangpin keys) first: full pinyin can be
        // shorter for zero-initial single-letter syllables (raw `aa` -> full `a`), so stripping
        // full first could leave a stray raw tail that the full needle can never match again.
        let rawNeedle = rawPreedit.isEmpty ? preedit : rawPreedit
        var stripped = stripTrailingPreedit(from: raw, preedit: rawNeedle)
        if stripped == raw, rawNeedle != preedit, !preedit.isEmpty {
            stripped = stripTrailingPreedit(from: raw, preedit: preedit)
        }
        let trimmed = stripped.trimmingCharacters(in: .whitespacesAndNewlines)
        guard maxCharacters > 0, trimmed.count > maxCharacters else { return trimmed }
        return String(trimmed.suffix(maxCharacters))
    }

    /// Plain `Tab` with no Command/Control/Option/Shift modifier.
    static func isPlainTab(keyCode: UInt16, flags: NSEvent.ModifierFlags) -> Bool {
        keyCode == tabKeyCode
            && flags.isDisjoint(with: [.command, .control, .option, .shift])
    }

    /// Pure Tab decision: accept AI only for plain Tab with a matching suggestion while still
    /// composing and visibly presented; otherwise Tab passes through untouched.
    static func shouldAcceptAISuggestion(
        isPlainTab: Bool,
        hasSuggestion: Bool,
        controllerMatches: Bool,
        isComposing: Bool,
        panelVisible: Bool,
        gatesPass: Bool
    ) -> Bool {
        isPlainTab && hasSuggestion && controllerMatches && isComposing && panelVisible && gatesPass
    }

    private static func normalizedLetters(_ text: String) -> String {
        var result = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            guard isASCIILetter(scalar) else { continue }
            let lowered =
                scalar.value >= 65 && scalar.value <= 90 ? scalar.value + 32 : scalar.value
            if let loweredScalar = Unicode.Scalar(lowered) {
                result.append(loweredScalar)
            }
        }
        return String(result)
    }

    private static func asciiLowercaseLetter(_ character: Character) -> Character? {
        let scalars = character.unicodeScalars
        guard scalars.count == 1, let scalar = scalars.first, isASCIILetter(scalar) else {
            return nil
        }
        let lowered = scalar.value >= 65 && scalar.value <= 90 ? scalar.value + 32 : scalar.value
        guard let loweredScalar = Unicode.Scalar(lowered) else { return nil }
        return Character(loweredScalar)
    }

    private static func isPinyinRunCharacter(_ character: Character) -> Bool {
        character == "'" || character.isWhitespace || asciiLowercaseLetter(character) != nil
    }

    private static func isASCIILetter(_ scalar: Unicode.Scalar) -> Bool {
        (scalar.value >= 65 && scalar.value <= 90) || (scalar.value >= 97 && scalar.value <= 122)
    }
}

/// Result of reconciling a core response with the current AI suggestion session.
enum AIWholeSentenceCoreResponseAction: Equatable, Sendable {
    case keep
    case clear
    case reschedule
}

/// Pure generation/request state machine for automatic whole-sentence conversion.
///
/// Every new schedule, clear, or accept advances `generation`, so late deltas/finals from a
/// cancelled or superseded request are ignored deterministically.
struct AIWholeSentenceTracker: Equatable, Sendable {
    enum Phase: Equatable, Sendable {
        case idle
        case debouncing
        case requesting
        case suggested
        case failed
    }

    enum FinalOutcome: Equatable, Sendable {
        case ignored
        case failed
        case suggested(String)
    }

    private(set) var generation: UInt64 = 0
    private(set) var phase: Phase = .idle
    private(set) var requestID: UInt64 = 0
    private(set) var suggestion: String?
    private(set) var suggestions: [String] = []
    private(set) var selectedIndex: Int = 0

    var currentSuggestion: String? {
        guard phase == .suggested, suggestions.indices.contains(selectedIndex) else {
            return suggestion
        }
        return suggestions[selectedIndex]
    }

    /// Starts a fresh debounce generation and returns any in-flight request id that must be
    /// cancelled before the new timer begins.
    @discardableResult
    mutating func beginDebounce() -> (generation: UInt64, cancelledRequestID: UInt64?) {
        let oldRequestID = requestID
        generation &+= 1
        phase = .debouncing
        requestID = 0
        suggestion = nil
        suggestions = []
        selectedIndex = 0
        return (generation, oldRequestID == 0 ? nil : oldRequestID)
    }

    /// Moves the current debounce generation into the network-request phase before invoking FFI.
    mutating func beginRequest(generation: UInt64) -> Bool {
        guard phase == .debouncing, self.generation == generation else { return false }
        phase = .requesting
        requestID = 0
        return true
    }

    /// Records the FFI request id; rejects ids from stale generations.
    mutating func registerRequestID(_ id: UInt64, generation: UInt64) -> Bool {
        guard phase == .requesting, self.generation == generation, id != 0 else { return false }
        if requestID == 0 {
            requestID = id
            return true
        }
        return requestID == id
    }

    /// Applies the single terminal callback event. Deltas are handled by the caller; only a
    /// matching requesting generation can produce `.suggested` or `.failed`.
    mutating func receiveFinal(
        generation: UInt64,
        requestID eventRequestID: UInt64,
        status: Int32,
        text: String,
        excluding: Set<String> = []
    ) -> FinalOutcome {
        guard self.generation == generation, phase == .requesting else { return .ignored }
        if requestID != 0, eventRequestID != 0, requestID != eventRequestID {
            return .ignored
        }
        requestID = 0
        guard status == AIWholeSentenceStreamEvent.statusOK else {
            suggestion = nil
            suggestions = []
            selectedIndex = 0
            phase = .failed
            return .failed
        }
        let parseLimit =
            excluding.isEmpty
            ? AIWholeSentenceCandidateParser.maxCandidates
            : AIWholeSentenceCandidateParser.maxRecallCandidates
        let parsedAll = AIWholeSentenceCandidateParser.parse(text, max: parseLimit).filter {
            !excluding.contains(AIWholeSentenceCandidateParser.dedupeKey($0))
        }
        let parsed = Array(parsedAll.prefix(AIWholeSentenceCandidateParser.maxCandidates))
        guard let first = parsed.first else {
            suggestion = nil
            suggestions = []
            selectedIndex = 0
            phase = .failed
            return .failed
        }
        suggestions = parsed
        selectedIndex = 0
        suggestion = first
        phase = .suggested
        return .suggested(first)
    }

    /// Cycles the selected candidate with wrap-around. Returns the new current suggestion.
    @discardableResult
    mutating func cycleSuggestion(delta: Int) -> String? {
        guard phase == .suggested, !suggestions.isEmpty else { return nil }
        guard suggestions.count > 1, delta != 0 else {
            suggestion =
                suggestions.indices.contains(selectedIndex)
                ? suggestions[selectedIndex] : suggestions[0]
            return suggestion
        }
        let count = suggestions.count
        let next = ((selectedIndex + delta) % count + count) % count
        selectedIndex = next
        suggestion = suggestions[next]
        return suggestion
    }

    /// Selects a specific candidate index (e.g. a panel click). Returns the selected text.
    @discardableResult
    mutating func selectSuggestion(index: Int) -> String? {
        guard phase == .suggested, suggestions.indices.contains(index) else { return nil }
        selectedIndex = index
        suggestion = suggestions[index]
        return suggestion
    }

    /// Atomically consumes a suggestion for Tab/click acceptance, returning any still-active
    /// request id to cancel and advancing the generation to invalidate late events.
    mutating func consumeForAccept() -> (text: String, cancelledRequestID: UInt64?)? {
        guard phase == .suggested, let text = currentSuggestion else { return nil }
        let oldRequestID = requestID
        generation &+= 1
        phase = .idle
        requestID = 0
        suggestion = nil
        suggestions = []
        selectedIndex = 0
        return (text, oldRequestID == 0 ? nil : oldRequestID)
    }

    /// Cancels/reset the tracker, returning an in-flight request id to pass to `chime_llm_cancel`.
    @discardableResult
    mutating func clear() -> UInt64? {
        let oldRequestID = requestID
        generation &+= 1
        phase = .idle
        requestID = 0
        suggestion = nil
        suggestions = []
        selectedIndex = 0
        return oldRequestID == 0 ? nil : oldRequestID
    }
}

/// Sendable stream event copied off the C callback thread before hopping to `@MainActor`.
struct AIWholeSentenceStreamEvent: Equatable, Sendable {
    static let kindDelta: Int32 = 0
    static let kindFinal: Int32 = 1
    static let statusOK: Int32 = 0
    static let statusCancelled: Int32 = 2

    let requestID: UInt64
    let kind: Int32
    let status: Int32
    let text: String

    var isDelta: Bool { kind == Self.kindDelta }
    var isFinal: Bool { kind == Self.kindFinal }
}

/// Thread-safe callback context retained via `Unmanaged.passRetained` as C `userData`.
private final class AIWholeSentenceCallbackContext: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false
    private var released = false
    let handler: @Sendable (AIWholeSentenceStreamEvent) -> Void

    init(handler: @escaping @Sendable (AIWholeSentenceStreamEvent) -> Void) {
        self.handler = handler
    }

    var hasFinished: Bool {
        lock.lock()
        defer { lock.unlock() }
        return finished
    }

    /// Delivers the first terminal event and ignores late/duplicate callbacks afterwards.
    func deliver(_ event: AIWholeSentenceStreamEvent) -> Bool {
        lock.lock()
        if finished {
            lock.unlock()
            return false
        }
        if event.isFinal {
            finished = true
        }
        lock.unlock()
        handler(event)
        return true
    }

    func claimRelease() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if released { return false }
        released = true
        return true
    }
}

/// C trampoline: copies the C string immediately, hops to the main thread, and releases the
/// retained `user_data` exactly once after the final callback.
private func aiWholeSentenceStreamCallback(
    userData: UnsafeMutableRawPointer?,
    requestID: UInt64,
    kind: Int32,
    status: Int32,
    text: UnsafePointer<CChar>?
) {
    guard let userData else { return }
    let unmanaged = Unmanaged<AIWholeSentenceCallbackContext>.fromOpaque(userData)
    let context = unmanaged.takeUnretainedValue()
    let copied = text.map { String(cString: $0) } ?? ""
    let event = AIWholeSentenceStreamEvent(
        requestID: requestID,
        kind: kind,
        status: status,
        text: copied
    )
    if context.deliver(event), event.isFinal, context.claimRelease() {
        unmanaged.release()
    }
}

/// Automatically turns a paused active pinyin composition into a non-intrusive AI whole-sentence
/// candidate in `CandidatePanel`. Typing resets the debounce and cancels stale requests; only plain
/// `Tab` (or clicking the AI pill) accepts, committing the result in one `insertText` call.
@MainActor
public final class AIWholeSentenceController {
    public static let shared = AIWholeSentenceController()

    private struct ActiveSession {
        let generation: UInt64
        /// Full pinyin sent to the LLM and used for eligibility/word-count gates.
        let preedit: String
        /// Raw/client preedit displayed as marked text (Shuangpin keys for non-Full schemes).
        let rawPreedit: String
        /// False while Shuangpin has an odd trailing incomplete key (no request).
        let pinyinComplete: Bool
        /// Structured core evidence for the new candidates prompt/FFI; nil for older engines.
        let aiInput: AIPinyinInputDTO?
        /// Short words use supplemental recall; longer input keeps whole-sentence prediction.
        let mode: AIAutoMode
        let controllerKey: ObjectIdentifier
        let client: IMKTextInput
    }

    private var tracker = AIWholeSentenceTracker()
    private var activeSession: ActiveSession?
    private var debounceTask: Task<Void, Never>?
    private var configRetryTask: Task<Void, Never>?
    /// Mirrored only so `deinit` can cancel a still-running FFI request without touching
    /// main-actor-only state.
    private nonisolated(unsafe) var requestIDForDeinit: UInt64 = 0
    private var requestStartedAt: CFAbsoluteTime?

    private init() {}

    deinit {
        if requestIDForDeinit != 0 {
            chime_llm_cancel(requestIDForDeinit)
        }
    }

    /// Called after each keystroke with the core's current preedit. Resets the debounce, cancels
    /// any in-flight request, clears the old suggestion, and schedules a request only when all
    /// feature/threshold/composition gates pass.
    public func schedule(
        preedit: String,
        rawPreedit: String = "",
        aiInput: AIPinyinInputDTO? = nil,
        controllerKey: ObjectIdentifier,
        client: IMKTextInput,
        pinyinComplete: Bool = true
    ) {
        // Settings load asynchronously on activation; if the first keystroke arrives before it
        // finishes, retry briefly instead of dropping this composition's AI suggestion forever.
        if !LLMSettingsStore.shared.isLoaded {
            LLMSettingsStore.shared.ensureLoaded()
            let stillLoaded = LLMSettingsStore.shared.isLoaded
            if !stillLoaded {
                scheduleConfigRetry(
                    preedit: preedit,
                    rawPreedit: rawPreedit,
                    aiInput: aiInput,
                    controllerKey: controllerKey,
                    client: client,
                    pinyinComplete: pinyinComplete
                )
                return
            }
        }
        configRetryTask?.cancel()
        configRetryTask = nil
        guard
            isEligible(
                preedit: preedit,
                aiInput: aiInput,
                controllerKey: controllerKey,
                pinyinComplete: pinyinComplete
            )
        else {
            clear()
            return
        }
        let delayMs = AIWholeSentencePolicy.debounceDelayMs(
            input: aiInput,
            config: LLMSettingsStore.shared.config
        )
        let effectiveRaw = effectiveRawPreedit(
            rawPreedit,
            aiInput: aiInput,
            preedit: preedit
        )

        recordInFlightAutoCancellationIfNeeded()
        debounceTask?.cancel()
        debounceTask = nil
        let (generation, cancelledRequestID) = tracker.beginDebounce()
        requestIDForDeinit = 0
        if let cancelledRequestID, cancelledRequestID != 0 {
            chime_llm_cancel(cancelledRequestID)
        }
        activeSession = ActiveSession(
            generation: generation,
            preedit: preedit,
            rawPreedit: effectiveRaw,
            pinyinComplete: pinyinComplete,
            aiInput: aiInput,
            mode: AIWholeSentencePolicy.responseMode(input: aiInput, preedit: preedit),
            controllerKey: controllerKey,
            client: client
        )
        CandidatePanel.shared.setAISuggestions([])
        CandidatePanel.shared.onAcceptAISuggestion = nil
        CandidatePanel.shared.onSelectAISuggestion = nil
        CandidatePanel.shared.onCycleAISuggestion = nil

        debounceTask = Task { [weak self] in
            if delayMs > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delayMs) * 1_000_000)
            }
            guard !Task.isCancelled else { return }
            self?.debounceFired(generation: generation)
        }
    }

    /// Reconciles an already-applied core response (keyboard or mouse/panel action) without
    /// restarting the debounce/LLM request when the composition preedit is unchanged.
    public func handleCoreResponse(
        preedit: String,
        rawPreedit: String = "",
        aiInput: AIPinyinInputDTO? = nil,
        controllerKey: ObjectIdentifier,
        client: IMKTextInput,
        pinyinComplete: Bool = true
    ) {
        let gatesPass = isEligible(
            preedit: preedit,
            aiInput: aiInput,
            controllerKey: controllerKey,
            pinyinComplete: pinyinComplete
        )
        let effectiveRaw = effectiveRawPreedit(
            rawPreedit,
            aiInput: aiInput,
            preedit: preedit
        )
        let action = AIWholeSentencePolicy.coreResponseAction(
            preedit: preedit,
            activeSessionPreedit: activeSession?.preedit,
            rawPreedit: effectiveRaw,
            activeSessionRawPreedit: activeSession?.rawPreedit,
            controllerMatches: activeSession?.controllerKey == controllerKey,
            phase: tracker.phase,
            gatesPass: gatesPass,
            pinyinComplete: AIWholeSentencePolicy.coreCompleteness(
                aiInput: aiInput,
                pinyinComplete: pinyinComplete
            ),
            activeSessionComplete: AIWholeSentencePolicy.coreCompleteness(
                aiInput: activeSession?.aiInput,
                pinyinComplete: activeSession?.pinyinComplete ?? true
            ),
            configLoaded: LLMSettingsStore.shared.isLoaded
        )
        switch action {
        case .keep:
            return
        case .clear:
            clear()
        case .reschedule:
            clear()
            schedule(
                preedit: preedit,
                rawPreedit: effectiveRaw,
                aiInput: aiInput,
                controllerKey: controllerKey,
                client: client,
                pinyinComplete: pinyinComplete
            )
        }
    }

    /// Cancels the old request/pill for key paths that bypass core-response reconciliation
    /// (Command shortcuts and similar early returns).
    public func clearForKeystroke(controllerKey: ObjectIdentifier) {
        if let session = activeSession, session.controllerKey != controllerKey {
            return
        }
        clear()
    }

    /// Records an in-flight request cancellation before `tracker.clear()`/generation bump, since
    /// the asynchronous FFI final callback will be ignored once the generation/session changes.
    private func recordInFlightAutoCancellationIfNeeded() {
        guard tracker.phase == .requesting, let session = activeSession else { return }
        let elapsedMs =
            requestStartedAt.map { Int(((CFAbsoluteTimeGetCurrent() - $0) * 1000).rounded()) } ?? 0
        let candidateCount = tracker.suggestions.count
        ChimeDiagnostics.shared.recordAIEvent(
            kind: "auto",
            fields: [
                "status": "cancelled",
                "outcome": "cancelled",
                "reason": "cancelled",
                "candidates": "\(candidateCount)",
                "elapsed_ms": "\(elapsedMs)",
                "letters": "\(session.aiInput?.pinyin_letters ?? 0)",
                "tokens": "\(session.aiInput?.token_count ?? 0)",
                "hint": session.aiInput?.hints.first?.kind ?? "none",
                "mode": session.mode.rawValue,
            ]
        )
        aiWholeLog.info(
            "AI auto status=cancelled outcome=cancelled mode=\(session.mode.rawValue, privacy: .public) elapsed_ms=\(elapsedMs, privacy: .public)"
        )
    }

    /// Cancels debounce/in-flight work, drops any suggestion, and removes the AI pill.
    public func clear() {
        recordInFlightAutoCancellationIfNeeded()
        debounceTask?.cancel()
        debounceTask = nil
        configRetryTask?.cancel()
        configRetryTask = nil
        let cancelledRequestID = tracker.clear()
        requestIDForDeinit = 0
        if let cancelledRequestID, cancelledRequestID != 0 {
            chime_llm_cancel(cancelledRequestID)
        }
        activeSession = nil
        requestStartedAt = nil
        CandidatePanel.shared.setAISuggestions([])
        CandidatePanel.shared.onAcceptAISuggestion = nil
        CandidatePanel.shared.onSelectAISuggestion = nil
        CandidatePanel.shared.onCycleAISuggestion = nil
    }

    /// Accepts the current AI suggestion for plain Tab or a click on the AI pill. Returns false
    /// without touching anything when no valid suggestion exists or composition has ended.
    @discardableResult
    public func acceptIfAvailable(controllerKey: ObjectIdentifier, client: IMKTextInput) -> Bool {
        guard let session = activeSession, session.controllerKey == controllerKey else {
            return false
        }
        guard tracker.phase == .suggested, tracker.suggestion != nil else {
            return false
        }
        guard ChimeEngineBridge.shared.hadMarkedPreedit(for: controllerKey) else {
            clear()
            return false
        }
        guard CandidatePanel.shared.isVisible else {
            clear()
            return false
        }
        // Grid-expanded panels hide the AI row while retaining state: let Tab go to Rime and
        // keep the suggestions intact so collapsing the grid restores them.
        guard CandidatePanel.shared.hasVisibleAISuggestion else {
            return false
        }
        guard
            isEligible(
                preedit: session.preedit,
                aiInput: session.aiInput,
                controllerKey: controllerKey,
                pinyinComplete: session.pinyinComplete
            ),
            let consumed = tracker.consumeForAccept()
        else {
            clear()
            return false
        }

        debounceTask?.cancel()
        debounceTask = nil
        requestIDForDeinit = 0
        if let cancelledRequestID = consumed.cancelledRequestID, cancelledRequestID != 0 {
            chime_llm_cancel(cancelledRequestID)
        }
        let anchor =
            CandidatePanel.shared.activeAnchorCaret
            ?? ChimeEngineBridge.shared.caretRect(for: controllerKey)
        activeSession = nil
        CandidatePanel.shared.onAcceptAISuggestion = nil
        CandidatePanel.shared.onSelectAISuggestion = nil
        CandidatePanel.shared.onCycleAISuggestion = nil
        CandidatePanel.shared.setAISuggestions([])
        ChimeEngineBridge.shared.recordAIPinyinCommit(
            controllerKey: controllerKey,
            rawKeys: session.aiInput?.raw ?? session.rawPreedit,
            committedSurface: consumed.text
        )

        _ = ChimeEngineBridge.shared.commitComposition(controllerKey: controllerKey)
        // `insertText` with NSNotFound replacement finishes the marked composition natively;
        // sending an extra empty setMarkedText first is a cancel in Chromium (see ClientMarkUpdate)
        // and can add an extra host edit/undo step. Mirror the standard commit path: insert first,
        // then just clear the bridge's local marked-text flag.
        ChimeSafeIMK.safeInsertText(
            consumed.text,
            replacementRange: NSRange(location: NSNotFound, length: 0),
            into: client
        )
        ChimeEngineBridge.shared.setHadMarkedPreedit(for: controllerKey, value: false)
        CandidatePanel.shared.setAISuggestions([])
        CandidatePanel.shared.hide()
        StatusToastPanel.shared.show(
            badge: "\(session.mode.badge)已上屏",
            caretRect: anchor
        )
        return true
    }

    /// True while the active composition currently owns at least one *visible* AI candidate.
    /// Grid-expanded/hidden panels hide the AI row while retaining state, so the action hotkey
    /// must fall back to its normal passthrough/palette semantics there.
    public func hasSuggestions(for controllerKey: ObjectIdentifier) -> Bool {
        guard let session = activeSession, session.controllerKey == controllerKey,
            tracker.phase == .suggested, !tracker.suggestions.isEmpty,
            ChimeEngineBridge.shared.hadMarkedPreedit(for: controllerKey),
            CandidatePanel.shared.hasVisibleAISuggestion
        else {
            return false
        }
        return true
    }

    /// Cycles the active candidate list with wrap-around. A single candidate consumes the hotkey
    /// with a no-op so it never falls through to the action palette/core.
    @discardableResult
    public func cycleSuggestion(delta: Int, controllerKey: ObjectIdentifier) -> Bool {
        guard let session = activeSession, session.controllerKey == controllerKey,
            tracker.phase == .suggested, !tracker.suggestions.isEmpty,
            CandidatePanel.shared.hasVisibleAISuggestion
        else {
            return false
        }
        if tracker.suggestions.count > 1 {
            tracker.cycleSuggestion(delta: delta)
            CandidatePanel.shared.selectAISuggestion(index: tracker.selectedIndex)
        }
        return true
    }

    // MARK: - Debounce / streaming

    private func scheduleConfigRetry(
        preedit: String,
        rawPreedit: String,
        aiInput: AIPinyinInputDTO?,
        controllerKey: ObjectIdentifier,
        client: IMKTextInput,
        pinyinComplete: Bool
    ) {
        configRetryTask?.cancel()
        configRetryTask = Task { [weak self] in
            // App activation may load the engine/config asynchronously; stay alive long enough
            // for the first composition after switching back to Chime to still get AI candidates.
            for _ in 0..<30 {
                try? await Task.sleep(nanoseconds: 200_000_000)
                if Task.isCancelled { return }
                guard let self else { return }
                if LLMSettingsStore.shared.isLoaded {
                    self.configRetryTask = nil
                    self.schedule(
                        preedit: preedit,
                        rawPreedit: rawPreedit,
                        aiInput: aiInput,
                        controllerKey: controllerKey,
                        client: client,
                        pinyinComplete: pinyinComplete
                    )
                    return
                }
                LLMSettingsStore.shared.ensureLoaded()
            }
            self?.configRetryTask = nil
        }
    }

    private func debounceFired(generation: UInt64) {
        debounceTask = nil
        guard tracker.generation == generation, tracker.phase == .debouncing,
            let session = activeSession, session.generation == generation
        else {
            return
        }
        guard
            isEligible(
                preedit: session.preedit,
                aiInput: session.aiInput,
                controllerKey: session.controllerKey,
                pinyinComplete: session.pinyinComplete
            ),
            tracker.beginRequest(generation: generation)
        else {
            clear()
            return
        }
        let rawLeft = ChimeSafeIMK.safeReadSurroundingContext(of: session.client)?.left ?? ""
        let context = AIWholeSentencePolicy.sanitizeContext(
            rawLeft,
            preedit: session.preedit,
            rawPreedit: session.rawPreedit
        )
        startStream(session: session, generation: generation, context: context)
    }

    private func startStream(session: ActiveSession, generation: UInt64, context: String) {
        let preedit = session.preedit
        let rawPreedit = session.rawPreedit
        let callbackContext = AIWholeSentenceCallbackContext { event in
            guard event.isFinal else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    AIWholeSentenceController.shared.handleStreamEvent(
                        event,
                        generation: generation,
                        preedit: preedit,
                        rawPreedit: rawPreedit
                    )
                }
            }
        }
        let metaJSON: String =
            if let input = session.aiInput, let encoded = input.encodedJSONString() {
                encoded
            } else {
                AIPinyinInputDTO.fallback(
                    preedit: session.preedit,
                    rawPreedit: session.rawPreedit,
                    pinyinComplete: session.pinyinComplete
                ).encodedJSONString() ?? "{}"
            }
        let raw = Unmanaged.passRetained(callbackContext).toOpaque()
        let requestID: UInt64 = preedit.withCString { pinyinC in
            context.withCString { contextC in
                metaJSON.withCString { metaC in
                    switch session.mode {
                    case .recall:
                        chime_llm_convert_pinyin_recall_stream(
                            pinyinC,
                            contextC,
                            metaC,
                            5,
                            nil,
                            nil,
                            aiWholeSentenceStreamCallback,
                            raw
                        )
                    case .sentence:
                        chime_llm_convert_pinyin_candidates_stream(
                            pinyinC,
                            contextC,
                            metaC,
                            3,
                            nil,
                            nil,
                            aiWholeSentenceStreamCallback,
                            raw
                        )
                    }
                }
            }
        }
        if requestID == 0 {
            ChimeDiagnostics.shared.recordAIEvent(
                kind: "auto",
                fields: [
                    "status": "start_failed",
                    "outcome": "failed",
                    "reason": "start_failed",
                    "candidates": "0",
                    "elapsed_ms": "0",
                    "letters": "\(session.aiInput?.pinyin_letters ?? 0)",
                    "tokens": "\(session.aiInput?.token_count ?? 0)",
                    "hint": session.aiInput?.hints.first?.kind ?? "none",
                    "mode": session.mode.rawValue,
                ]
            )
            aiWholeLog.info("AI auto status=start_failed")
            let finished = callbackContext.hasFinished
            if !finished, callbackContext.claimRelease() {
                Unmanaged<AIWholeSentenceCallbackContext>.fromOpaque(raw).release()
            }
            clear()
            return
        }
        if tracker.registerRequestID(requestID, generation: generation) {
            requestIDForDeinit = requestID
            requestStartedAt = CFAbsoluteTimeGetCurrent()
        } else {
            chime_llm_cancel(requestID)
        }
    }

    private func handleStreamEvent(
        _ event: AIWholeSentenceStreamEvent,
        generation: UInt64,
        preedit: String,
        rawPreedit: String
    ) {
        guard let session = activeSession,
            session.generation == generation,
            session.preedit == preedit,
            session.rawPreedit == rawPreedit,
            tracker.generation == generation,
            event.isFinal
        else {
            return
        }
        let localHints: Set<String> =
            session.mode == .recall
            ? Set(
                (session.aiInput?.hints ?? []).map {
                    AIWholeSentenceCandidateParser.dedupeKey($0.text)
                }
            )
            : []
        let outcome = tracker.receiveFinal(
            generation: generation,
            requestID: event.requestID,
            status: event.status,
            text: event.text,
            excluding: localHints
        )
        let elapsedMs =
            requestStartedAt.map { Int(((CFAbsoluteTimeGetCurrent() - $0) * 1000).rounded()) } ?? 0
        let statusTag: String =
            switch event.status {
            case AIWholeSentenceStreamEvent.statusOK: "ok"
            case AIWholeSentenceStreamEvent.statusCancelled: "cancelled"
            default: "error"
            }
        let outcomeTag: String =
            switch outcome {
            case .ignored: "ignored"
            case .failed: "failed"
            case .suggested: "suggested"
            }
        let candidateCount = tracker.suggestions.count
        var fields: [String: String] = [
            "status": statusTag,
            "outcome": outcomeTag,
            "candidates": "\(candidateCount)",
            "elapsed_ms": "\(elapsedMs)",
            "letters": "\(session.aiInput?.pinyin_letters ?? 0)",
            "tokens": "\(session.aiInput?.token_count ?? 0)",
            "hint": session.aiInput?.hints.first?.kind ?? "none",
            "mode": session.mode.rawValue,
        ]
        if statusTag == "error" {
            fields["reason"] = ChimeDiagnostics.classifyFailureReason(event.text)
        }
        ChimeDiagnostics.shared.recordAIEvent(kind: "auto", fields: fields)
        let reasonTag = fields["reason"] ?? "-"
        aiWholeLog.info(
            "AI auto status=\(statusTag, privacy: .public) outcome=\(outcomeTag, privacy: .public) reason=\(reasonTag, privacy: .public) candidates=\(candidateCount, privacy: .public) elapsed_ms=\(elapsedMs, privacy: .public)"
        )
        switch outcome {
        case .ignored:
            return
        case .failed:
            requestIDForDeinit = 0
            clear()
        case .suggested:
            requestIDForDeinit = 0
            guard CandidatePanel.shared.isVisible,
                isEligible(
                    preedit: session.preedit,
                    aiInput: session.aiInput,
                    controllerKey: session.controllerKey,
                    pinyinComplete: session.pinyinComplete
                ),
                !tracker.suggestions.isEmpty
            else {
                clear()
                return
            }
            CandidatePanel.shared.onAcceptAISuggestion = { [weak self] in
                self?.acceptFromPanel()
            }
            CandidatePanel.shared.onSelectAISuggestion = { [weak self] index in
                self?.acceptFromPanel(index: index)
            }
            CandidatePanel.shared.onCycleAISuggestion = { [weak self] delta in
                self?.cycleFromPanel(delta: delta)
            }
            CandidatePanel.shared.setAISuggestions(
                tracker.suggestions,
                label: session.mode.badge
            )
        }
    }

    private func isEligible(
        preedit: String,
        aiInput: AIPinyinInputDTO? = nil,
        controllerKey: ObjectIdentifier,
        pinyinComplete: Bool = true
    ) -> Bool {
        let config = LLMSettingsStore.shared.config
        let isLoaded = LLMSettingsStore.shared.isLoaded
        let isInlineEnglish = ChimeEngineBridge.shared.isInlineEnglish(controllerKey: controllerKey)
        let secure = IsSecureEventInputEnabled()
        let hasMarkedPreedit = ChimeEngineBridge.shared.hadMarkedPreedit(for: controllerKey)
        if let aiInput {
            return AIWholeSentencePolicy.shouldSchedule(
                input: aiInput,
                config: config,
                isLoaded: isLoaded,
                isInlineEnglish: isInlineEnglish,
                secureInput: secure,
                hasMarkedPreedit: hasMarkedPreedit
            )
        }
        return AIWholeSentencePolicy.shouldSchedule(
            preedit: preedit,
            config: config,
            isLoaded: isLoaded,
            isInlineEnglish: isInlineEnglish,
            secureInput: secure,
            hasMarkedPreedit: hasMarkedPreedit,
            pinyinComplete: pinyinComplete
        )
    }

    private func effectiveRawPreedit(
        _ rawPreedit: String,
        aiInput: AIPinyinInputDTO?,
        preedit: String
    ) -> String {
        if !rawPreedit.isEmpty { return rawPreedit }
        if let aiInput, !aiInput.raw.isEmpty { return aiInput.raw }
        return preedit
    }

    private func acceptFromPanel(index: Int? = nil) {
        guard let session = activeSession else { return }
        if let index { tracker.selectSuggestion(index: index) }
        _ = acceptIfAvailable(controllerKey: session.controllerKey, client: session.client)
    }

    private func cycleFromPanel(delta: Int) {
        guard let session = activeSession else { return }
        _ = cycleSuggestion(delta: delta, controllerKey: session.controllerKey)
    }
}
