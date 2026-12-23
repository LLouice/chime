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
    case failure(String)
}

/// Coordinates the active-client AI writing flows (polish / rewrite / translate / summarize /
/// whole-sentence pinyin): reads the IMK selection/range/caret on the main actor, calls the
/// blocking Rust FFI on a background thread, reuses `RewritePreviewPanel` for preview/Enter/Esc,
/// and atomically replaces the selection only when its range and text are still unchanged
/// (preventing stale overwrites if the user edited text while waiting).
@MainActor
public final class LLMRewriteController {
    public static let shared = LLMRewriteController()

    private static let maxSelectionUTF16 = 4_000

    private struct ActiveSession {
        let id: UUID
        let task: LLMTask
        let controllerKey: ObjectIdentifier
        let client: IMKTextInput
        let originalRange: NSRange
        let originalText: String
        let anchorCaret: NSRect
    }

    private var activeSession: ActiveSession?
    private var activeTask: Task<Void, Never>?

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

        activeTask?.cancel()
        let id = UUID()
        activeSession = ActiveSession(
            id: id,
            task: task,
            controllerKey: controllerKey,
            client: client,
            originalRange: range,
            originalText: selected,
            anchorCaret: caret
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
        panel.onFollowUpVoice = nil
        panel.onInsertRawSpeech = nil
        panel.present(
            anchor: caret,
            instruction: task.panelTitle,
            statusText: task.statusText,
            showsVoiceActions: false
        )

        let startedAt = CFAbsoluteTimeGetCurrent()
        activeTask = Task { [weak self] in
            let outcome = await Task.detached(priority: .userInitiated) {
                Self.perform(task: task, text: selected, instruction: instruction, startedAt: startedAt)
            }.value
            guard !Task.isCancelled else { return }
            self?.handle(outcome, for: id)
        }
    }

    private func validatedCaret(for controllerKey: ObjectIdentifier, client: IMKTextInput) -> NSRect
    {
        let observed = ChimeEngineBridge.shared.caretRect(for: controllerKey)
        if observed.width > 0 || observed.height > 0 {
            return observed
        }
        return ChimeEngineBridge.queryValidatedCaretRect(from: client) ?? observed
    }

    /// Enter: replace the original range in one `insertText` call (single Undo step) only if the
    /// selection range and text still match what was sent to the model; otherwise copy instead.
    private func accept(finalText: String, id: UUID) {
        guard let session = activeSession, session.id == id else { return }
        activeTask?.cancel()
        activeTask = nil
        activeSession = nil
        RewritePreviewPanel.shared.dismiss()

        let currentRange = ChimeSafeIMK.safeSelectedRange(of: session.client)
        let currentText = ChimeSafeIMK.safeAttributedSubstring(
            of: session.client, range: currentRange)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if currentRange == session.originalRange && currentText == session.originalText {
            ChimeSafeIMK.safeInsertText(
                finalText,
                replacementRange: session.originalRange,
                into: session.client
            )
            StatusToastPanel.shared.show(badge: session.task.appliedBadge, caretRect: session.anchorCaret)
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
        activeTask?.cancel()
        activeTask = nil
        activeSession = nil
        RewritePreviewPanel.shared.dismiss()
        llmRewriteLog.info("AI \(session.task.rawValue, privacy: .public) cancelled")
    }

    private func copy(text: String, id: UUID) {
        guard let session = activeSession, session.id == id else { return }
        activeTask?.cancel()
        activeTask = nil
        activeSession = nil
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        RewritePreviewPanel.shared.dismiss()
        StatusToastPanel.shared.show(badge: session.task.copiedBadge, caretRect: session.anchorCaret)
    }

    private func handle(_ outcome: LLMBridgeOutcome, for id: UUID) {
        guard let session = activeSession, session.id == id else { return }
        activeTask = nil
        switch outcome {
        case .success(let text, let elapsedMs):
            RewritePreviewPanel.shared.markCompletedRemote(finalText: text, elapsedMs: elapsedMs)
        case .failure(let message):
            llmRewriteLog.info(
                "AI \(session.task.rawValue, privacy: .public) failed: \(message, privacy: .public)"
            )
            RewritePreviewPanel.shared.showError(message, title: session.task.failureTitle)
        }
    }

    /// Runs status + task FFI off the main thread. The API key stays inside Rust/config and is
    /// never logged or returned in the JSON payload.
    private nonisolated static func perform(
        task: LLMTask,
        text: String,
        instruction: String?,
        startedAt: CFAbsoluteTime
    ) -> LLMBridgeOutcome {
        let status = decode(chime_llm_status_json(nil))
        guard status.ok else {
            let message = status.errorMessage ?? "AI 尚未配置"
            return .failure(message)
        }

        let pointer: UnsafeMutablePointer<CChar>?
        if task.usesConvertPinyinFFI {
            pointer = text.withCString { textC in
                chime_llm_convert_pinyin(textC, nil)
            }
        } else {
            let ffiTask = task.ffiTask ?? "rewrite"
            pointer = text.withCString { textC in
                ffiTask.withCString { taskC in
                    if let instruction, !instruction.isEmpty {
                        return instruction.withCString { instructionC in
                            chime_llm_apply(taskC, textC, instructionC, nil)
                        }
                    }
                    return chime_llm_apply(taskC, textC, nil, nil)
                }
            }
        }

        let response = decode(pointer)
        let elapsedMs = UInt64(
            max(0, ((CFAbsoluteTimeGetCurrent() - startedAt) * 1000.0).rounded())
        )
        if response.ok {
            let cleaned = response.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty {
                return .success(cleaned, elapsedMs: elapsedMs)
            }
        }
        let message = response.errorMessage ?? "AI 没有返回可用文本"
        return .failure(message)
    }

    private nonisolated static func decode(_ pointer: UnsafeMutablePointer<CChar>?)
        -> LLMFfiResponse
    {
        LLMConfigCodec.decode(pointer)
    }
}
