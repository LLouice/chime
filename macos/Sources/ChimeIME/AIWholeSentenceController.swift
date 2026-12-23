import AppKit
import CChimeFFI
import Foundation
import InputMethodKit

/// Pure heuristics and context cleanup for the active-pinyin automatic AI whole-sentence
/// suggestion. Kept free of AppKit/IMK state so every threshold and stripping rule is unit-testable.
enum AIWholeSentencePolicy {
    static let maxContextCharacters = 240
    static let tabKeyCode: UInt16 = 48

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
        activeSessionComplete: Bool = true
    ) -> AIWholeSentenceCoreResponseAction {
        let trimmed = preedit.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, gatesPass, pinyinComplete, activeSessionComplete else {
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

    /// Starts a fresh debounce generation and returns any in-flight request id that must be
    /// cancelled before the new timer begins.
    @discardableResult
    mutating func beginDebounce() -> (generation: UInt64, cancelledRequestID: UInt64?) {
        let oldRequestID = requestID
        generation &+= 1
        phase = .debouncing
        requestID = 0
        suggestion = nil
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
        text: String
    ) -> FinalOutcome {
        guard self.generation == generation, phase == .requesting else { return .ignored }
        if requestID != 0, eventRequestID != 0, requestID != eventRequestID {
            return .ignored
        }
        requestID = 0
        guard status == AIWholeSentenceStreamEvent.statusOK else {
            suggestion = nil
            phase = .failed
            return .failed
        }
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else {
            suggestion = nil
            phase = .failed
            return .failed
        }
        suggestion = cleaned
        phase = .suggested
        return .suggested(cleaned)
    }

    /// Atomically consumes a suggestion for Tab/click acceptance, returning any still-active
    /// request id to cancel and advancing the generation to invalidate late events.
    mutating func consumeForAccept() -> (text: String, cancelledRequestID: UInt64?)? {
        guard phase == .suggested, let text = suggestion else { return nil }
        let oldRequestID = requestID
        generation &+= 1
        phase = .idle
        requestID = 0
        suggestion = nil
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
        let controllerKey: ObjectIdentifier
        let client: IMKTextInput
    }

    private var tracker = AIWholeSentenceTracker()
    private var activeSession: ActiveSession?
    private var debounceTask: Task<Void, Never>?
    /// Mirrored only so `deinit` can cancel a still-running FFI request without touching
    /// main-actor-only state.
    private nonisolated(unsafe) var requestIDForDeinit: UInt64 = 0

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
        controllerKey: ObjectIdentifier,
        client: IMKTextInput,
        pinyinComplete: Bool = true
    ) {
        guard
            isEligible(
                preedit: preedit,
                controllerKey: controllerKey,
                pinyinComplete: pinyinComplete
            )
        else {
            clear()
            return
        }
        let delayMs = LLMSettingsStore.shared.config.auto_pinyin_delay_ms
        let effectiveRaw = rawPreedit.isEmpty ? preedit : rawPreedit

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
            controllerKey: controllerKey,
            client: client
        )
        CandidatePanel.shared.setAISuggestion(nil)
        CandidatePanel.shared.onAcceptAISuggestion = nil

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
        controllerKey: ObjectIdentifier,
        client: IMKTextInput,
        pinyinComplete: Bool = true
    ) {
        let gatesPass = isEligible(
            preedit: preedit,
            controllerKey: controllerKey,
            pinyinComplete: pinyinComplete
        )
        let action = AIWholeSentencePolicy.coreResponseAction(
            preedit: preedit,
            activeSessionPreedit: activeSession?.preedit,
            rawPreedit: rawPreedit,
            activeSessionRawPreedit: activeSession?.rawPreedit,
            controllerMatches: activeSession?.controllerKey == controllerKey,
            phase: tracker.phase,
            gatesPass: gatesPass,
            pinyinComplete: pinyinComplete,
            activeSessionComplete: activeSession?.pinyinComplete ?? true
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
                rawPreedit: rawPreedit,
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

    /// Cancels debounce/in-flight work, drops any suggestion, and removes the AI pill.
    public func clear() {
        debounceTask?.cancel()
        debounceTask = nil
        let cancelledRequestID = tracker.clear()
        requestIDForDeinit = 0
        if let cancelledRequestID, cancelledRequestID != 0 {
            chime_llm_cancel(cancelledRequestID)
        }
        activeSession = nil
        CandidatePanel.shared.setAISuggestion(nil)
        CandidatePanel.shared.onAcceptAISuggestion = nil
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
        guard ChimeEngineBridge.shared.hadMarkedPreedit(for: controllerKey),
            CandidatePanel.shared.isVisible,
            isEligible(
                preedit: session.preedit,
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
        CandidatePanel.shared.setAISuggestion(nil)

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
        CandidatePanel.shared.setAISuggestion(nil)
        CandidatePanel.shared.hide()
        StatusToastPanel.shared.show(badge: "✨ AI 整句已上屏", caretRect: anchor)
        return true
    }

    // MARK: - Debounce / streaming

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
        let raw = Unmanaged.passRetained(callbackContext).toOpaque()
        let requestID: UInt64 = preedit.withCString { pinyinC in
            context.withCString { contextC in
                chime_llm_convert_pinyin_stream(
                    pinyinC,
                    contextC,
                    nil,
                    aiWholeSentenceStreamCallback,
                    raw
                )
            }
        }
        if requestID == 0 {
            let finished = callbackContext.hasFinished
            if !finished, callbackContext.claimRelease() {
                Unmanaged<AIWholeSentenceCallbackContext>.fromOpaque(raw).release()
            }
            clear()
            return
        }
        if tracker.registerRequestID(requestID, generation: generation) {
            requestIDForDeinit = requestID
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
        let outcome = tracker.receiveFinal(
            generation: generation,
            requestID: event.requestID,
            status: event.status,
            text: event.text
        )
        switch outcome {
        case .ignored:
            return
        case .failed:
            requestIDForDeinit = 0
            clear()
        case .suggested(let text):
            requestIDForDeinit = 0
            guard CandidatePanel.shared.isVisible,
                isEligible(
                    preedit: session.preedit,
                    controllerKey: session.controllerKey,
                    pinyinComplete: session.pinyinComplete
                )
            else {
                clear()
                return
            }
            CandidatePanel.shared.onAcceptAISuggestion = { [weak self] in
                self?.acceptFromPanel()
            }
            CandidatePanel.shared.setAISuggestion(text)
        }
    }

    private func isEligible(
        preedit: String,
        controllerKey: ObjectIdentifier,
        pinyinComplete: Bool = true
    ) -> Bool {
        let config = LLMSettingsStore.shared.config
        return AIWholeSentencePolicy.shouldSchedule(
            preedit: preedit,
            config: config,
            isLoaded: LLMSettingsStore.shared.isLoaded,
            isInlineEnglish: ChimeEngineBridge.shared.isInlineEnglish(
                controllerKey: controllerKey),
            secureInput: IsSecureEventInputEnabled(),
            hasMarkedPreedit: ChimeEngineBridge.shared.hadMarkedPreedit(
                for: controllerKey),
            pinyinComplete: pinyinComplete
        )
    }

    private func acceptFromPanel() {
        guard let session = activeSession else { return }
        _ = acceptIfAvailable(controllerKey: session.controllerKey, client: session.client)
    }
}
