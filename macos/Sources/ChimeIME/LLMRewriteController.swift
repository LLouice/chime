import AppKit
import CChimeFFI
import Foundation
import InputMethodKit
import os

private let llmRewriteLog = Logger(
    subsystem: "app.tyrchen.inputmethod.Chime",
    category: "llm-rewrite"
)

/// Sendable result handed from the background FFI queue back to `@MainActor`.
private enum LLMBridgeOutcome: Sendable {
    case success(String, elapsedMs: UInt64)
    case failure(String, elapsedMs: UInt64)
}

/// Stream event copied off the C callback thread before hopping to the main actor.
struct LLMStreamEvent: Equatable, Sendable {
    static let kindDelta: Int32 = 0
    static let kindFinal: Int32 = 1
    static let statusOK: Int32 = 0
    static let statusError: Int32 = 1
    static let statusCancelled: Int32 = 2

    let requestID: UInt64
    let kind: Int32
    let status: Int32
    let text: String

    var isDelta: Bool { kind == Self.kindDelta }
    var isFinal: Bool { kind == Self.kindFinal }
}

/// Pure UI transition produced by `LLMRewriteAttemptState`.
enum LLMRewriteTransition: Equatable {
    case delta(String)
    case completed(text: String)
    case failed(message: String)
    case cancelled
}

/// Pure decision for the "换一个" action (button or action hotkey) within an active session.
enum LLMAlternativeCycleDecision: Equatable {
    /// Show the next already-cached alternative without issuing a request.
    case selectCached(index: Int)
    /// Cancel the in-flight request (if any) and request a fresh alternative.
    case requestNewAlternative
    /// Consume the key/click without cancelling or re-requesting (non-streaming request in flight).
    case ignore
}

/// Pure navigation policy for alternatives.
///
/// Streaming running requests are superseded by a fresh alternative request; a non-streaming
/// request cannot be cancelled cleanly, so cycling while it runs is a consumed no-op. Completed
/// results advance through cached alternatives first and only hit the model once the cache is
/// exhausted; failed/cancelled attempts start a new request (retaining cached alternatives).
enum LLMAlternativeCyclePolicy {
    static func decision(
        phase: LLMRewriteAttemptState.Phase,
        alternativeCount: Int,
        currentIndex: Int,
        streamingEnabled: Bool = true
    ) -> LLMAlternativeCycleDecision {
        switch phase {
        case .running:
            return streamingEnabled ? .requestNewAlternative : .ignore
        case .completed:
            guard alternativeCount > 0, currentIndex >= 0 else { return .requestNewAlternative }
            let next = currentIndex + 1
            if next < alternativeCount {
                return .selectCached(index: next)
            }
            return .requestNewAlternative
        case .idle, .failed, .cancelled:
            return .requestNewAlternative
        }
    }
}

/// Coalesces high-frequency streaming deltas into at most one preview refresh per interval.
struct LLMStreamThrottle: Equatable {
    static let defaultMinInterval: TimeInterval = 0.05

    let minInterval: TimeInterval
    private(set) var lastFlushAt: CFAbsoluteTime?
    private(set) var pendingText: String?

    init(minInterval: TimeInterval = defaultMinInterval) {
        self.minInterval = minInterval
    }

    /// Records the latest accumulated text. Returns the text to render immediately, or nil when
    /// the interval has not elapsed yet (the latest snapshot stays pending for a trailing flush).
    mutating func recordDelta(accumulated: String, at now: CFAbsoluteTime) -> String? {
        pendingText = accumulated
        if let lastFlushAt, now - lastFlushAt < minInterval {
            return nil
        }
        return takePending(at: now)
    }

    /// Returns the latest pending text once the throttle interval has elapsed.
    mutating func flushPending(at now: CFAbsoluteTime) -> String? {
        guard pendingText != nil else { return nil }
        if let lastFlushAt, now - lastFlushAt < minInterval {
            return nil
        }
        return takePending(at: now)
    }

    func remainingDelay(at now: CFAbsoluteTime) -> TimeInterval {
        guard let lastFlushAt else { return 0 }
        return max(0, minInterval - (now - lastFlushAt))
    }

    mutating func reset() {
        lastFlushAt = nil
        pendingText = nil
    }

    private mutating func takePending(at now: CFAbsoluteTime) -> String? {
        guard let text = pendingText else { return nil }
        pendingText = nil
        lastFlushAt = now
        return text
    }
}

/// Pure attempt/stream state machine for one AI rewrite session.
///
/// Tracks the current retry attempt and request id so late events from a cancelled or superseded
/// request are ignored. Terminal events (completed / failed / cancelled) are applied only once.
struct LLMRewriteAttemptState: Equatable {
    enum Phase: Equatable {
        case idle
        case running
        case completed(text: String)
        case failed(message: String)
        case cancelled
    }

    private(set) var phase: Phase = .idle
    private(set) var currentAttempt: Int = 0
    private(set) var requestID: UInt64 = 0
    private(set) var accumulatedText: String = ""
    private(set) var deltaCount: Int = 0

    var isTerminal: Bool {
        switch phase {
        case .completed, .failed, .cancelled: return true
        case .idle, .running: return false
        }
    }

    /// Starts a new attempt (initial request or retry), clearing previous text/request state.
    @discardableResult
    mutating func beginAttempt() -> Int {
        currentAttempt += 1
        requestID = 0
        accumulatedText = ""
        deltaCount = 0
        phase = .running
        return currentAttempt
    }

    /// Records the FFI request id for an attempt; stale attempts are ignored.
    @discardableResult
    mutating func register(requestID: UInt64, attempt: Int) -> Bool {
        guard attempt == currentAttempt else { return false }
        guard requestID != 0 else { return true }
        if self.requestID == 0 {
            self.requestID = requestID
            return true
        }
        return self.requestID == requestID
    }

    /// Applies a stream event; returns nil when the event is stale, mismatched, or duplicate.
    mutating func receive(_ event: LLMStreamEvent, attempt: Int) -> LLMRewriteTransition? {
        guard attempt == currentAttempt else { return nil }
        guard !isTerminal else { return nil }
        if requestID != 0, event.requestID != 0, requestID != event.requestID {
            return nil
        }
        if requestID == 0, event.requestID != 0 {
            requestID = event.requestID
        }
        if event.isDelta {
            deltaCount += 1
            accumulatedText += event.text
            return .delta(accumulatedText)
        }
        guard event.isFinal else { return nil }
        switch event.status {
        case LLMStreamEvent.statusOK:
            let cleaned = event.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else {
                phase = .failed(message: "AI 没有返回可用文本")
                return .failed(message: "AI 没有返回可用文本")
            }
            accumulatedText = cleaned
            phase = .completed(text: cleaned)
            return .completed(text: cleaned)
        case LLMStreamEvent.statusCancelled:
            phase = .cancelled
            return .cancelled
        default:
            let message = event.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let finalMessage = message.isEmpty ? "AI 没有返回可用文本" : message
            phase = .failed(message: finalMessage)
            return .failed(message: finalMessage)
        }
    }

    /// Applies a non-streaming success result; stale attempts and duplicate terminals are ignored.
    mutating func finish(text: String, attempt: Int) -> LLMRewriteTransition? {
        guard attempt == currentAttempt, !isTerminal else { return nil }
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else {
            phase = .failed(message: "AI 没有返回可用文本")
            return .failed(message: "AI 没有返回可用文本")
        }
        accumulatedText = cleaned
        phase = .completed(text: cleaned)
        return .completed(text: cleaned)
    }

    /// Applies a non-streaming failure result; stale attempts and duplicate terminals are ignored.
    mutating func fail(message: String, attempt: Int) -> LLMRewriteTransition? {
        guard attempt == currentAttempt, !isTerminal else { return nil }
        let finalMessage = message.isEmpty ? "AI 没有返回可用文本" : message
        phase = .failed(message: finalMessage)
        return .failed(message: finalMessage)
    }
}

/// Thread-safe bridge context retained via `Unmanaged.passRetained` as C `user_data`.
final class LLMStreamCallbackContext: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false
    private var released = false
    let handler: @Sendable (LLMStreamEvent) -> Void

    init(handler: @escaping @Sendable (LLMStreamEvent) -> Void) {
        self.handler = handler
    }

    var hasFinished: Bool {
        lock.lock()
        defer { lock.unlock() }
        return finished
    }

    /// Delivers the first terminal event and ignores any late/duplicate events afterwards.
    func deliver(_ event: LLMStreamEvent) -> Bool {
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
private func llmStreamCallback(
    userData: UnsafeMutableRawPointer?,
    requestID: UInt64,
    kind: Int32,
    status: Int32,
    text: UnsafePointer<CChar>?
) {
    guard let userData else { return }
    let unmanaged = Unmanaged<LLMStreamCallbackContext>.fromOpaque(userData)
    let context = unmanaged.takeUnretainedValue()
    let copied = text.map { String(cString: $0) } ?? ""
    let event = LLMStreamEvent(requestID: requestID, kind: kind, status: status, text: copied)
    if context.deliver(event), event.isFinal, context.claimRelease() {
        unmanaged.release()
    }
}

/// Result of starting a background streaming FFI request.
private struct LLMStreamStartResult: Sendable {
    let requestID: UInt64
    let finishedSynchronously: Bool
}

/// Coordinates the active-client AI writing flows (polish / rewrite / translate / summarize /
/// whole-sentence pinyin): reads the IMK selection/range/caret on the main actor, calls the
/// streaming or blocking Rust FFI on a background thread, reuses `RewritePreviewPanel` for
/// preview/Enter/Esc/Retry, and atomically replaces the target range only when the selection and
/// original text are still unchanged (preventing stale overwrites if the user edited meanwhile).
@MainActor
public final class LLMRewriteController {
    public static let shared = LLMRewriteController()

    private static let maxSelectionUTF16 = 4_000

    private struct ActiveSession {
        let id: UUID
        let task: LLMTask
        let instruction: String?
        let cacheKey: LLMAlternativeKey
        let controllerKey: ObjectIdentifier
        let client: IMKTextInput
        let originalRange: NSRange
        let initialSelectionRange: NSRange
        let originalText: String
        let anchorCaret: NSRect
        var state = LLMRewriteAttemptState()
        var alternatives: [String] = []
        var currentAlternativeIndex: Int = 0
        var startedAt: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    }

    private var activeSession: ActiveSession?
    private var activeTask: Task<Void, Never>?
    private var streamThrottle = LLMStreamThrottle()
    private var streamFlushTask: Task<Void, Never>?
    private let alternativeStore = LLMAlternativeStore()

    /// Whether an LLM preview session is currently active (used to gate preview hotkey cycling).
    var hasActiveSession: Bool { activeSession != nil }

    /// Test hook for seeding/inspecting the in-memory alternative cache.
    var alternativeStoreForTesting: LLMAlternativeStore { alternativeStore }

    /// Pure gate for cycling via the action hotkey while the preview panel is visible.
    nonisolated static func shouldHandleCycleHotkey(
        previewVisible: Bool,
        showsVoiceActions: Bool,
        hotkeyEligible: Bool,
        hasActiveSession: Bool
    ) -> Bool {
        previewVisible && !showsVoiceActions && hotkeyEligible && hasActiveSession
    }

    private init() {}

    /// Entry point invoked by `ChimeInputController.menu()`.
    ///
    /// `fallbackClient` is the controller's own IMK client; when nil we use the last active client
    /// recorded by the engine bridge. No FFI or network work runs on the main thread.
    public func present(
        task: LLMTask = .polish,
        instruction: String? = nil,
        controllerKey: ObjectIdentifier,
        fallbackClient: IMKTextInput?
    ) {
        let client = fallbackClient ?? ChimeEngineBridge.shared.activeTextClient()?.client
        guard let client else {
            StatusToastPanel.shared.show(
                badge: task.emptySelectionBadge,
                caretRect: ChimeEngineBridge.shared.caretRect(for: controllerKey)
            )
            return
        }

        let caret = validatedCaret(for: controllerKey, client: client)
        let range = ChimeSafeIMK.safeSelectedRange(of: client)
        guard range.location != NSNotFound, range.length > 0 else {
            StatusToastPanel.shared.show(badge: task.emptySelectionBadge, caretRect: caret)
            return
        }
        guard let raw = ChimeSafeIMK.safeAttributedSubstring(of: client, range: range) else {
            StatusToastPanel.shared.show(badge: "无法读取选中的文本", caretRect: caret)
            return
        }
        let selected = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !selected.isEmpty else {
            StatusToastPanel.shared.show(badge: task.emptySelectionBadge, caretRect: caret)
            return
        }
        guard selected.utf16.count <= Self.maxSelectionUTF16 else {
            StatusToastPanel.shared.show(
                badge: "选中文本过长（最多 \(Self.maxSelectionUTF16) 字）",
                caretRect: caret
            )
            return
        }
        if let validationError = task.validationError(for: selected) {
            StatusToastPanel.shared.show(badge: validationError, caretRect: caret)
            return
        }

        present(
            task: task,
            instruction: instruction,
            controllerKey: controllerKey,
            client: client,
            range: range,
            originalText: selected,
            anchorCaret: caret
        )
    }

    /// Explicit-target overload used by the AI action capsule (selection or current sentence).
    ///
    /// `range` is the exact UTF-16 target range to replace on Enter; `anchorCaret` positions the
    /// non-activating preview panel. Streaming is selected from the cached `streaming` setting.
    public func present(
        task: LLMTask,
        instruction: String?,
        controllerKey: ObjectIdentifier,
        client: IMKTextInput,
        range: NSRange,
        originalText: String,
        anchorCaret: NSRect
    ) {
        let selected = originalText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard range.location != NSNotFound, range.length > 0, !selected.isEmpty else {
            StatusToastPanel.shared.show(badge: task.emptySelectionBadge, caretRect: anchorCaret)
            return
        }
        guard selected.utf16.count <= Self.maxSelectionUTF16 else {
            StatusToastPanel.shared.show(
                badge: "选中文本过长（最多 \(Self.maxSelectionUTF16) 字）",
                caretRect: anchorCaret
            )
            return
        }
        if let validationError = task.validationError(for: selected) {
            StatusToastPanel.shared.show(badge: validationError, caretRect: anchorCaret)
            return
        }

        stopActiveRequest()
        activeSession = nil

        let id = UUID()
        let baseInstruction = Self.requestInstruction(instruction)
        let cacheKey = LLMAlternativeKey(
            task: task,
            text: selected,
            instruction: baseInstruction,
            config: LLMSettingsStore.shared.config
        )
        let cachedAlternatives = alternativeStore.alternatives(for: cacheKey)
        var state = LLMRewriteAttemptState()
        let attempt = state.beginAttempt()
        var alternatives: [String] = []
        if let firstCached = cachedAlternatives.first,
            let transition = state.finish(text: firstCached, attempt: attempt),
            case .completed = transition
        {
            alternatives = cachedAlternatives
        }
        let initialSelection = ChimeSafeIMK.safeSelectedRange(of: client)
        activeSession = ActiveSession(
            id: id,
            task: task,
            instruction: baseInstruction,
            cacheKey: cacheKey,
            controllerKey: controllerKey,
            client: client,
            originalRange: range,
            initialSelectionRange: initialSelection,
            originalText: selected,
            anchorCaret: anchorCaret,
            state: state,
            alternatives: alternatives,
            currentAlternativeIndex: 0,
            startedAt: CFAbsoluteTimeGetCurrent()
        )

        let panel = RewritePreviewPanel.shared
        panel.onAcceptReplace = { [weak self] finalText in
            self?.accept(finalText: finalText, id: id)
        }
        panel.onCopy = { [weak self] text in
            self?.copy(text: text, id: id)
        }
        panel.onCancel = { [weak self] in
            self?.cancel(id: id)
        }
        panel.onRetry = { [weak self] in
            self?.cycleAlternative(id: id)
        }
        panel.onFollowUpVoice = nil
        panel.onInsertRawSpeech = nil
        let diffOriginal: String? = LLMTextDiff.supportsInlineDiff(task: task) ? selected : nil
        panel.present(
            anchor: anchorCaret,
            instruction: task.panelTitle,
            statusText: task.statusText,
            showsVoiceActions: false,
            diffOriginal: diffOriginal
        )

        if let firstCached = alternatives.first {
            panel.showAlternative(text: firstCached, elapsedMs: 0)
            panel.setAlternativePosition(current: 1, total: alternatives.count)
            recordActionDiagnostics(
                task: task,
                status: "cached",
                elapsedMs: 0,
                alternatives: alternatives.count
            )
            llmRewriteLog.info(
                "AI \(task.rawValue, privacy: .public) reused cached alternative 1/\(alternatives.count, privacy: .public)"
            )
            return
        }

        startAttempt(sessionID: id, attempt: attempt)
    }

    private func validatedCaret(for controllerKey: ObjectIdentifier, client: IMKTextInput) -> NSRect
    {
        let observed = ChimeEngineBridge.shared.caretRect(for: controllerKey)
        if observed.width > 0 || observed.height > 0 {
            return observed
        }
        return ChimeEngineBridge.queryValidatedCaretRect(from: client) ?? observed
    }

    // MARK: - Attempt lifecycle

    /// Normalizes the user's base instruction (nil/whitespace-only becomes nil).
    nonisolated static func requestInstruction(_ instruction: String?) -> String? {
        let trimmed = instruction?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Builds the exclusion-only extra instruction from existing alternatives (nil when empty).
    nonisolated static func requestExtra(existing: [String]) -> String? {
        let exclusion = LLMAlternativeStore.exclusionInstruction(existing: existing)
        let trimmed = exclusion.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func startAttempt(sessionID: UUID, attempt: Int) {
        guard let session = activeSession, session.id == sessionID else { return }
        resetStreamThrottle()
        let task = session.task
        let text = session.originalText
        let instruction = session.instruction
        let extraInstruction = Self.requestExtra(existing: session.alternatives)
        let startedAt = session.startedAt
        let streaming = LLMSettingsStore.shared.config.streaming
        let sessionID = sessionID

        if streaming {
            activeTask = Task { [weak self] in
                let result = await Task.detached(priority: .userInitiated) {
                    Self.startStream(
                        task: task,
                        text: text,
                        instruction: instruction,
                        extraInstruction: extraInstruction,
                        sessionID: sessionID,
                        attempt: attempt
                    )
                }.value
                guard let self else { return }
                self.handleStreamStarted(result, sessionID: sessionID, attempt: attempt)
            }
        } else {
            activeTask = Task { [weak self] in
                let outcome = await Task.detached(priority: .userInitiated) {
                    Self.perform(
                        task: task,
                        text: text,
                        instruction: instruction,
                        extraInstruction: extraInstruction,
                        startedAt: startedAt
                    )
                }.value
                guard !Task.isCancelled else { return }
                guard let self else { return }
                self.handle(outcome, sessionID: sessionID, attempt: attempt)
            }
        }
    }

    private func stopActiveRequest() {
        guard let session = activeSession else { return }
        recordInFlightCancellationIfNeeded(session)
        if !session.state.isTerminal, session.state.requestID != 0 {
            chime_llm_cancel(session.state.requestID)
        }
        activeTask?.cancel()
        activeTask = nil
        resetStreamThrottle()
    }

    /// Dismisses the AI preview when a key passes through to the host app, cancelling any active
    /// request and ignoring late results. No-op when no LLM session is active (preserves voice
    /// rewrite preview panels).
    public func dismissForPassthrough() {
        guard let session = activeSession else { return }
        // A voice rewrite session may have reused the shared panel; leave it untouched.
        guard !RewritePreviewPanel.shared.showsVoiceActions else { return }
        recordInFlightCancellationIfNeeded(session)
        if !session.state.isTerminal, session.state.requestID != 0 {
            chime_llm_cancel(session.state.requestID)
        }
        activeTask?.cancel()
        activeTask = nil
        resetStreamThrottle()
        activeSession = nil
        RewritePreviewPanel.shared.dismiss()
        llmRewriteLog.info("AI \(session.task.rawValue, privacy: .public) dismissed on passthrough")
    }

    private func resetStreamThrottle() {
        streamFlushTask?.cancel()
        streamFlushTask = nil
        streamThrottle.reset()
    }

    private func scheduleStreamFlush(after delay: TimeInterval, sessionID: UUID, attempt: Int) {
        guard streamFlushTask == nil else { return }
        let nanos = UInt64(max(0.001, delay) * 1_000_000_000)
        streamFlushTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: nanos)
            guard !Task.isCancelled else { return }
            self?.flushPendingStream(sessionID: sessionID, attempt: attempt)
        }
    }

    private func flushPendingStream(sessionID: UUID, attempt: Int) {
        streamFlushTask = nil
        guard let session = activeSession,
            session.id == sessionID,
            session.state.currentAttempt == attempt,
            !session.state.isTerminal
        else { return }
        let now = CFAbsoluteTimeGetCurrent()
        if let text = streamThrottle.flushPending(at: now) {
            RewritePreviewPanel.shared.updateStreamingProgress(
                text: text,
                deltaCount: session.state.deltaCount,
                elapsedMs: Self.elapsedMs(since: session.startedAt)
            )
        } else if streamThrottle.pendingText != nil {
            let delay = max(0.005, streamThrottle.remainingDelay(at: now))
            scheduleStreamFlush(after: delay, sessionID: sessionID, attempt: attempt)
        }
    }

    /// Action-hotkey / panel-button entry: select the next cached alternative or request a fresh
    /// one. Returns false when no AI preview session is active (e.g. voice preview panels).
    public func handleCycleHotkey() -> Bool {
        guard
            Self.shouldHandleCycleHotkey(
                previewVisible: RewritePreviewPanel.shared.isVisible,
                showsVoiceActions: RewritePreviewPanel.shared.showsVoiceActions,
                hotkeyEligible: true,
                hasActiveSession: activeSession != nil
            ), let session = activeSession
        else {
            return false
        }
        cycleAlternative(id: session.id)
        return true
    }

    /// Routes the "换一个/重试" action according to the current attempt phase.
    private func cycleAlternative(id: UUID) {
        guard var session = activeSession, session.id == id else { return }
        switch LLMAlternativeCyclePolicy.decision(
            phase: session.state.phase,
            alternativeCount: session.alternatives.count,
            currentIndex: session.currentAlternativeIndex,
            streamingEnabled: LLMSettingsStore.shared.config.streaming
        ) {
        case .ignore:
            return
        case .selectCached(let index):
            guard session.alternatives.indices.contains(index) else { return }
            session.currentAlternativeIndex = index
            activeSession = session
            let panel = RewritePreviewPanel.shared
            panel.showAlternative(text: session.alternatives[index], elapsedMs: 0)
            panel.setAlternativePosition(current: index + 1, total: session.alternatives.count)
            llmRewriteLog.info(
                "AI \(session.task.rawValue, privacy: .public) showing alternative \(index + 1, privacy: .public)/\(session.alternatives.count, privacy: .public)"
            )
        case .requestNewAlternative:
            requestNewAlternativeAttempt(id: id)
        }
    }

    /// Cancels any in-flight request and starts a fresh attempt, preserving cached alternatives.
    private func requestNewAlternativeAttempt(id: UUID) {
        guard var session = activeSession, session.id == id else { return }
        recordInFlightCancellationIfNeeded(session)
        if !session.state.isTerminal, session.state.requestID != 0 {
            chime_llm_cancel(session.state.requestID)
        }
        activeTask?.cancel()
        activeTask = nil
        resetStreamThrottle()

        let attempt = session.state.beginAttempt()
        session.startedAt = CFAbsoluteTimeGetCurrent()
        activeSession = session

        let statusText =
            session.alternatives.isEmpty
            ? session.task.statusText
            : "正在生成新备选…"
        RewritePreviewPanel.shared.beginRetry(statusText: statusText)
        startAttempt(sessionID: id, attempt: attempt)
    }

    private func handleStreamStarted(_ result: LLMStreamStartResult, sessionID: UUID, attempt: Int)
    {
        guard var session = activeSession, session.id == sessionID else {
            if result.requestID != 0 {
                chime_llm_cancel(result.requestID)
            }
            return
        }
        guard session.state.currentAttempt == attempt else {
            if result.requestID != 0 {
                chime_llm_cancel(result.requestID)
            }
            return
        }
        if result.requestID != 0 {
            _ = session.state.register(requestID: result.requestID, attempt: attempt)
            activeSession = session
            return
        }
        guard !result.finishedSynchronously else { return }
        guard let transition = session.state.fail(message: "无法启动 AI 请求", attempt: attempt)
        else { return }
        activeSession = session
        apply(transition, session: session)
    }

    private func handleStreamEvent(_ event: LLMStreamEvent, sessionID: UUID, attempt: Int) {
        guard var session = activeSession, session.id == sessionID else { return }
        guard let transition = session.state.receive(event, attempt: attempt) else { return }
        activeSession = session
        switch transition {
        case .delta(let text):
            handleStreamDelta(text, session: session, sessionID: sessionID, attempt: attempt)
        case .completed, .failed, .cancelled:
            apply(transition, session: session)
        }
    }

    private func handleStreamDelta(
        _ accumulated: String,
        session: ActiveSession,
        sessionID: UUID,
        attempt: Int
    ) {
        let now = CFAbsoluteTimeGetCurrent()
        if let flushText = streamThrottle.recordDelta(accumulated: accumulated, at: now) {
            streamFlushTask?.cancel()
            streamFlushTask = nil
            RewritePreviewPanel.shared.updateStreamingProgress(
                text: flushText,
                deltaCount: session.state.deltaCount,
                elapsedMs: Self.elapsedMs(since: session.startedAt)
            )
        } else if streamFlushTask == nil {
            let delay = max(0.001, streamThrottle.remainingDelay(at: now))
            scheduleStreamFlush(after: delay, sessionID: sessionID, attempt: attempt)
        }
    }

    private func recordActionDiagnostics(
        task: LLMTask,
        status: String,
        elapsedMs: UInt64,
        alternatives: Int,
        reason: String? = nil
    ) {
        var fields: [String: String] = [
            "task": task.rawValue,
            "status": status,
            "elapsed_ms": "\(elapsedMs)",
            "alternatives": "\(alternatives)",
        ]
        if let reason {
            fields["reason"] = reason
        }
        ChimeDiagnostics.shared.recordAIEvent(kind: "action", fields: fields)
    }

    /// Records a cancellation only while the action request is still in flight.
    private func recordInFlightCancellationIfNeeded(_ session: ActiveSession) {
        guard !session.state.isTerminal else { return }
        recordActionDiagnostics(
            task: session.task,
            status: "cancelled",
            elapsedMs: Self.elapsedMs(since: session.startedAt),
            alternatives: session.alternatives.count,
            reason: "cancelled"
        )
    }

    private func apply(_ transition: LLMRewriteTransition, session: ActiveSession) {
        let elapsedMs = Self.elapsedMs(since: session.startedAt)
        switch transition {
        case .delta(let text):
            RewritePreviewPanel.shared.updateStreamingProgress(
                text: text,
                deltaCount: session.state.deltaCount,
                elapsedMs: elapsedMs
            )
        case .completed(let text):
            didComplete(text: text, elapsedMs: elapsedMs, sessionID: session.id)
        case .failed(let message):
            resetStreamThrottle()
            activeTask = nil
            recordActionDiagnostics(
                task: session.task,
                status: "error",
                elapsedMs: elapsedMs,
                alternatives: session.alternatives.count,
                reason: ChimeDiagnostics.classifyFailureReason(message)
            )
            llmRewriteLog.info(
                "AI \(session.task.rawValue, privacy: .public) failed: \(message, privacy: .public)"
            )
            RewritePreviewPanel.shared.showError(
                message,
                title: session.task.failureTitle,
                elapsedMs: elapsedMs
            )
        case .cancelled:
            resetStreamThrottle()
            activeTask = nil
            recordActionDiagnostics(
                task: session.task,
                status: "cancelled",
                elapsedMs: elapsedMs,
                alternatives: session.alternatives.count,
                reason: "cancelled"
            )
            llmRewriteLog.info("AI \(session.task.rawValue, privacy: .public) cancelled")
            RewritePreviewPanel.shared.showError(
                "AI 请求已取消",
                title: session.task.failureTitle,
                elapsedMs: elapsedMs
            )
        }
    }

    // MARK: - Preview actions

    /// Enter: replace the original target range in one `insertText` call (single Undo step) only
    /// if the selection and target text still match what was sent to the model; otherwise copy.
    private func accept(finalText: String, id: UUID) {
        guard let session = activeSession, session.id == id else { return }
        if !session.state.isTerminal, session.state.requestID != 0 {
            chime_llm_cancel(session.state.requestID)
        }
        activeTask?.cancel()
        activeTask = nil
        resetStreamThrottle()
        activeSession = nil
        RewritePreviewPanel.shared.dismiss()

        let currentSelection = ChimeSafeIMK.safeSelectedRange(of: session.client)
        let currentText = ChimeSafeIMK.safeAttributedSubstring(
            of: session.client,
            range: session.originalRange
        )?
        .trimmingCharacters(in: .whitespacesAndNewlines)
        if currentSelection == session.initialSelectionRange && currentText == session.originalText
        {
            ChimeEngineBridge.shared.recordAIAction(
                appBundleId: ChimeSafeIMK.safeBundleIdentifier(of: session.client),
                modality: session.task.rawValue,
                originalText: session.originalText,
                finalText: finalText
            )
            ChimeSafeIMK.safeInsertText(
                finalText,
                replacementRange: session.originalRange,
                into: session.client
            )
            StatusToastPanel.shared.show(
                badge: session.task.appliedBadge, caretRect: session.anchorCaret)
            llmRewriteLog.info(
                "AI \(session.task.rawValue, privacy: .public) applied (\(finalText.utf16.count, privacy: .public) utf16)"
            )
        } else {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(finalText, forType: .string)
            StatusToastPanel.shared.show(
                badge: session.task.selectionChangedBadge,
                caretRect: session.anchorCaret
            )
        }
    }

    /// Esc: cancel the pending request and dismiss without touching the host document.
    private func cancel(id: UUID) {
        guard let session = activeSession, session.id == id else { return }
        recordInFlightCancellationIfNeeded(session)
        if !session.state.isTerminal, session.state.requestID != 0 {
            chime_llm_cancel(session.state.requestID)
        }
        activeTask?.cancel()
        activeTask = nil
        resetStreamThrottle()
        activeSession = nil
        RewritePreviewPanel.shared.dismiss()
        llmRewriteLog.info("AI \(session.task.rawValue, privacy: .public) cancelled")
    }

    private func copy(text: String, id: UUID) {
        guard let session = activeSession, session.id == id else { return }
        if !session.state.isTerminal, session.state.requestID != 0 {
            chime_llm_cancel(session.state.requestID)
        }
        activeTask?.cancel()
        activeTask = nil
        resetStreamThrottle()
        activeSession = nil
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        RewritePreviewPanel.shared.dismiss()
        StatusToastPanel.shared.show(
            badge: session.task.copiedBadge, caretRect: session.anchorCaret)
    }

    // MARK: - Non-streaming completion

    /// Records a completed result into the per-key alternative cache (newest-first) and shows it
    /// as position 1/N; late completion for a superseded session is ignored.
    private func didComplete(text: String, elapsedMs: UInt64, sessionID: UUID) {
        guard var session = activeSession, session.id == sessionID else { return }
        resetStreamThrottle()
        activeTask = nil
        let stored = alternativeStore.record(text, for: session.cacheKey)
        session.alternatives = stored.isEmpty ? [text] : stored
        session.currentAlternativeIndex = 0
        activeSession = session
        let panel = RewritePreviewPanel.shared
        panel.markCompletedRemote(finalText: text, elapsedMs: elapsedMs)
        panel.setAlternativePosition(current: 1, total: session.alternatives.count)
        recordActionDiagnostics(
            task: session.task,
            status: "ok",
            elapsedMs: elapsedMs,
            alternatives: session.alternatives.count
        )
        llmRewriteLog.info(
            "AI \(session.task.rawValue, privacy: .public) completed (\(text.utf16.count, privacy: .public) utf16, \(elapsedMs, privacy: .public) ms, alternatives \(session.alternatives.count, privacy: .public))"
        )
    }

    private func handle(_ outcome: LLMBridgeOutcome, sessionID: UUID, attempt: Int) {
        guard var session = activeSession, session.id == sessionID else { return }
        switch outcome {
        case .success(let text, let elapsedMs):
            guard let transition = session.state.finish(text: text, attempt: attempt),
                case .completed(let finalText) = transition
            else { return }
            activeSession = session
            didComplete(text: finalText, elapsedMs: elapsedMs, sessionID: sessionID)
        case .failure(let message, let elapsedMs):
            guard let transition = session.state.fail(message: message, attempt: attempt),
                case .failed(let finalMessage) = transition
            else { return }
            activeSession = session
            activeTask = nil
            resetStreamThrottle()
            recordActionDiagnostics(
                task: session.task,
                status: "error",
                elapsedMs: elapsedMs,
                alternatives: session.alternatives.count,
                reason: ChimeDiagnostics.classifyFailureReason(finalMessage)
            )
            llmRewriteLog.info(
                "AI \(session.task.rawValue, privacy: .public) failed: \(finalMessage, privacy: .public)"
            )
            RewritePreviewPanel.shared.showError(
                finalMessage,
                title: session.task.failureTitle,
                elapsedMs: elapsedMs
            )
        }
    }

    // MARK: - Background FFI

    /// Starts a streaming FFI request off the main thread. `context` is retained via
    /// `Unmanaged.passRetained` and released exactly once by the final callback.
    private nonisolated static func startStream(
        task: LLMTask,
        text: String,
        instruction: String?,
        extraInstruction: String?,
        sessionID: UUID,
        attempt: Int
    ) -> LLMStreamStartResult {
        let context = LLMStreamCallbackContext { event in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    LLMRewriteController.shared.handleStreamEvent(
                        event,
                        sessionID: sessionID,
                        attempt: attempt
                    )
                }
            }
        }
        let raw = Unmanaged.passRetained(context).toOpaque()
        let extra = (extraInstruction?.isEmpty ?? true) ? nil : extraInstruction
        let baseInstruction = (instruction?.isEmpty ?? true) ? nil : instruction
        let requestID: UInt64 = text.withCString { textC in
            if task.usesConvertPinyinFFI {
                if let extra {
                    return extra.withCString { extraC in
                        chime_llm_convert_pinyin_stream_with_extra(
                            textC,
                            nil,
                            extraC,
                            nil,
                            llmStreamCallback,
                            raw
                        )
                    }
                }
                return chime_llm_convert_pinyin_stream(
                    textC,
                    nil,
                    nil,
                    llmStreamCallback,
                    raw
                )
            }
            let ffiTask = task.ffiTask ?? "rewrite"
            return ffiTask.withCString { taskC in
                if let extra {
                    return extra.withCString { extraC in
                        if let baseInstruction {
                            return baseInstruction.withCString { instructionC in
                                chime_llm_apply_stream_with_extra(
                                    taskC,
                                    textC,
                                    instructionC,
                                    extraC,
                                    nil,
                                    llmStreamCallback,
                                    raw
                                )
                            }
                        }
                        return chime_llm_apply_stream_with_extra(
                            taskC,
                            textC,
                            nil,
                            extraC,
                            nil,
                            llmStreamCallback,
                            raw
                        )
                    }
                }
                if let baseInstruction {
                    return baseInstruction.withCString { instructionC in
                        chime_llm_apply_stream(
                            taskC, textC, instructionC, nil, llmStreamCallback, raw)
                    }
                }
                return chime_llm_apply_stream(taskC, textC, nil, nil, llmStreamCallback, raw)
            }
        }
        if requestID == 0 {
            let finished = context.hasFinished
            if !finished, context.claimRelease() {
                Unmanaged<LLMStreamCallbackContext>.fromOpaque(raw).release()
            }
            return LLMStreamStartResult(requestID: 0, finishedSynchronously: finished)
        }
        return LLMStreamStartResult(
            requestID: requestID, finishedSynchronously: context.hasFinished)
    }

    /// Runs status + task FFI off the main thread (non-streaming fallback). The API key stays
    /// inside Rust/config and is never logged or returned in the JSON payload.
    private nonisolated static func perform(
        task: LLMTask,
        text: String,
        instruction: String?,
        extraInstruction: String?,
        startedAt: CFAbsoluteTime
    ) -> LLMBridgeOutcome {
        let status = decode(chime_llm_status_json(nil))
        guard status.ok else {
            let message = status.errorMessage ?? "AI 尚未配置"
            return .failure(message, elapsedMs: elapsedMs(since: startedAt))
        }

        let pointer: UnsafeMutablePointer<CChar>?
        let extra = (extraInstruction?.isEmpty ?? true) ? nil : extraInstruction
        let baseInstruction = (instruction?.isEmpty ?? true) ? nil : instruction
        if task.usesConvertPinyinFFI {
            if let extra {
                pointer = text.withCString { textC in
                    extra.withCString { extraC in
                        chime_llm_convert_pinyin_with_extra(textC, nil, extraC, nil)
                    }
                }
            } else {
                pointer = text.withCString { textC in
                    chime_llm_convert_pinyin(textC, nil)
                }
            }
        } else {
            let ffiTask = task.ffiTask ?? "rewrite"
            pointer = text.withCString { textC in
                ffiTask.withCString { taskC in
                    if let extra {
                        return extra.withCString { extraC in
                            if let baseInstruction {
                                return baseInstruction.withCString { instructionC in
                                    chime_llm_apply_with_extra(
                                        taskC,
                                        textC,
                                        instructionC,
                                        extraC,
                                        nil
                                    )
                                }
                            }
                            return chime_llm_apply_with_extra(taskC, textC, nil, extraC, nil)
                        }
                    }
                    if let baseInstruction {
                        return baseInstruction.withCString { instructionC in
                            chime_llm_apply(taskC, textC, instructionC, nil)
                        }
                    }
                    return chime_llm_apply(taskC, textC, nil, nil)
                }
            }
        }

        let response = decode(pointer)
        let elapsed = elapsedMs(since: startedAt)
        if response.ok {
            let cleaned = response.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty {
                return .success(cleaned, elapsedMs: elapsed)
            }
        }
        let message = response.errorMessage ?? "AI 没有返回可用文本"
        return .failure(message, elapsedMs: elapsed)
    }

    private nonisolated static func elapsedMs(since startedAt: CFAbsoluteTime) -> UInt64 {
        UInt64(max(0, ((CFAbsoluteTimeGetCurrent() - startedAt) * 1000.0).rounded()))
    }

    private nonisolated static func decode(_ pointer: UnsafeMutablePointer<CChar>?)
        -> LLMFfiResponse
    {
        LLMConfigCodec.decode(pointer)
    }
}
