import AppKit

/// Interactive keycap pill button for the compact Rewrite Preview Panel action bar.
/// Uses click gestures on a non-activating panel so clicking never steals focus from the host app.
@MainActor
private final class RewriteActionPill: NSView {
    private let keyLabel = NSTextField(labelWithString: "")
    private let titleLabel = NSTextField(labelWithString: "")
    private let onClick: () -> Void
    private let accented: Bool

    init(keyText: String, titleText: String, accented: Bool = false, onClick: @escaping () -> Void) {
        self.accented = accented
        self.onClick = onClick
        super.init(frame: .zero)

        wantsLayer = true
        layer?.cornerRadius = 6.0
        layer?.borderWidth = 0.5
        applyAppearance()

        keyLabel.stringValue = keyText
        keyLabel.font = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .semibold)
        keyLabel.textColor = accented ? .white : .labelColor

        titleLabel.stringValue = titleText
        titleLabel.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        titleLabel.textColor = accented ? .white.withAlphaComponent(0.95) : .secondaryLabelColor

        let stack = NSStackView(views: [keyLabel, titleLabel])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 7),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -7),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func mouseDown(with event: NSEvent) {
        onClick()
    }

    func setKeyText(_ text: String) {
        keyLabel.stringValue = text
    }

    func setTitleText(_ text: String) {
        titleLabel.stringValue = text
    }

    private func applyAppearance() {
        if accented {
            layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.90).cgColor
            layer?.borderColor = NSColor.controlAccentColor.cgColor
        } else {
            layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.065).cgColor
            layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.10).cgColor
        }
    }
}

/// Floating non-activating preview HUD anchored near the text caret during local selected-text
/// voice rewriting. Never steals focus (`canBecomeKey == false`, `.nonactivatingPanel`, `.floating`)
/// and supports full keyboard control forwarded from `ChimeInputController`.
@MainActor
public final class RewritePreviewPanel: NSPanel {
    public static let shared = RewritePreviewPanel()

    private static let panelWidth: CGFloat = 500
    private static let minBodyHeight: CGFloat = 38
    private static let maxBodyHeight: CGFloat = 240
    private static let horizontalInset: CGFloat = 14
    private static let verticalInset: CGFloat = 11

    // MARK: - Coordinator Callbacks

    public var onAcceptReplace: ((String) -> Void)?
    public var onFollowUpVoice: (() -> Void)?
    public var onInsertRawSpeech: (() -> Void)?
    public var onCopy: ((String) -> Void)?
    public var onCancel: (() -> Void)?
    public var onRetry: (() -> Void)?

    // MARK: - Observable State

    public private(set) var currentRewrittenText: String = ""
    public private(set) var currentInstruction: String = ""
    public private(set) var isStreaming: Bool = false
    public private(set) var alternativeCurrent: Int = 1
    public private(set) var alternativeTotal: Int = 1
    /// Test-visible label state for the retry/alternative pill (`重试` vs `换一个`).
    private(set) var retryActionTitle: String = "重试"
    private(set) var retryActionKey: String = "点击"
    /// How the body is currently rendered; streaming/error/placeholder always stay plain.
    private(set) var bodyPresentation: BodyPresentation = .placeholder
    /// Test-visible scroll anchor set by the last body update.
    private(set) var bodyScrollAnchor: BodyScrollAnchor = .bottom

    enum BodyPresentation: Equatable {
        case placeholder
        case plain
        case error
        case diff
    }

    enum BodyScrollAnchor: Equatable {
        case top
        case bottom
    }

    // MARK: - Views

    private let vibrancy = NSVisualEffectView()
    private let statusDot = NSView()
    private let instructionPillHost = NSView()
    private let instructionLabel = NSTextField(labelWithString: "")
    private let telemetryLabel = NSTextField(labelWithString: "")
    private let topDivider = NSView()
    private let scrollView = NSScrollView()
    private let textView = NSTextView()
    private let bottomDivider = NSView()
    private let actionBar = NSStackView()

    private var bodyHeightConstraint: NSLayoutConstraint?
    private var anchorCaret: NSRect?
    private var preferBelowCaret = true
    public private(set) var showsVoiceActions = true
    private var tabPillView: NSView?
    private var rawPillView: NSView?
    private var retryPillView: RewriteActionPill?
    private var copyPillView: RewriteActionPill?
    private var baseInstruction = ""
    private var diffOriginal: String?

    private init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: Self.panelWidth, height: 120),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        hidesOnDeactivate = false

        setupContentView()
    }

    override public var canBecomeKey: Bool { false }
    override public var canBecomeMain: Bool { false }

    // MARK: - Public Presentation API

    public func present(
        anchor: NSRect,
        instruction: String,
        statusText: String = "正在加载本地改写模型…",
        showsVoiceActions: Bool = true,
        diffOriginal: String? = nil
    ) {
        anchorCaret = anchor
        baseInstruction = instruction
        self.diffOriginal = diffOriginal
        alternativeCurrent = 1
        alternativeTotal = 1
        currentInstruction = instruction
        currentRewrittenText = ""
        isStreaming = true
        self.showsVoiceActions = showsVoiceActions
        tabPillView?.isHidden = !showsVoiceActions
        rawPillView?.isHidden = !showsVoiceActions
        retryPillView?.isHidden = showsVoiceActions
        // In AI mode single-letter keys pass through to the host; buttons are click-only.
        copyPillView?.setKeyText(showsVoiceActions ? "C" : "点击")
        updateRetryPill(completed: false)

        let screen = NSScreen.screens.first(where: { $0.frame.contains(anchor.origin) }) ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        preferBelowCaret = (anchor.minY - 260) >= visible.minY

        statusDot.layer?.backgroundColor = NSColor.systemOrange.cgColor
        instructionLabel.stringValue = instruction.isEmpty ? "智能改写" : instruction
        telemetryLabel.stringValue = statusText
        telemetryLabel.textColor = .secondaryLabelColor
        applyBodyText("正在生成改写预览…", isPlaceholder: true)

        relayoutAndOrderFront()
    }

    public func updateStreaming(
        text: String,
        tokensGenerated: Int,
        tokensPerSecond: Double,
        elapsedMs: UInt64? = nil
    ) {
        currentRewrittenText = text
        isStreaming = true

        statusDot.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        let elapsedSuffix = elapsedMs.map { " · \($0) ms" } ?? ""
        if tokensPerSecond > 0.1 {
            telemetryLabel.stringValue = String(format: "生成中 · %d tok · %.1f tok/s", tokensGenerated, tokensPerSecond) + elapsedSuffix
        } else {
            telemetryLabel.stringValue = "生成中 · \(tokensGenerated) tok\(elapsedSuffix)"
        }
        telemetryLabel.textColor = .secondaryLabelColor
        applyBodyText(text, isPlaceholder: false)
        scrollToBottom()
        relayoutAndOrderFront()
    }

    /// Updates a streaming preview with an explicit delta count and elapsed time (LLM path).
    /// Avoids mislabeling UTF-16 length as token count.
    public func updateStreamingProgress(text: String, deltaCount: Int, elapsedMs: UInt64) {
        currentRewrittenText = text
        isStreaming = true
        statusDot.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        if deltaCount > 0 {
            telemetryLabel.stringValue = "生成中 · \(deltaCount) 段 · \(elapsedMs) ms"
        } else {
            telemetryLabel.stringValue = "生成中 · \(elapsedMs) ms"
        }
        telemetryLabel.textColor = .secondaryLabelColor
        applyBodyText(text, isPlaceholder: false)
        scrollToBottom()
        relayoutAndOrderFront()
    }

    /// Clears the preview body and restarts the in-flight status for a retry of the same task.
    public func beginRetry(statusText: String) {
        currentRewrittenText = ""
        isStreaming = true
        updateRetryPill(completed: false)
        resetAlternativePosition()
        statusDot.layer?.backgroundColor = NSColor.systemOrange.cgColor
        telemetryLabel.stringValue = statusText
        telemetryLabel.textColor = .secondaryLabelColor
        applyBodyText("正在重新生成预览…", isPlaceholder: true)
        relayoutAndOrderFront()
    }

    public func markCompleted(finalText: String, tokensGenerated: Int, ttftMs: UInt64, totalMs: UInt64) {
        currentRewrittenText = finalText
        isStreaming = false

        statusDot.layer?.backgroundColor = NSColor.systemGreen.cgColor
        let decodeMs = totalMs > ttftMs ? (totalMs - ttftMs) : max(1, totalMs)
        let tps = tokensGenerated > 0
            ? (Double(tokensGenerated) * 1000.0 / Double(max(1, decodeMs)))
            : 0.0
        telemetryLabel.stringValue = String(format: "完成 · %d tok · %.1f tok/s", tokensGenerated, tps)
        telemetryLabel.textColor = .secondaryLabelColor
        updateRetryPill(completed: true)
        applyCompletedBody(finalText)
        scrollToBottom()
        relayoutAndOrderFront()
    }

    public func showError(_ message: String, title: String = "改写失败", elapsedMs: UInt64? = nil) {
        // Drop any partial streaming text so Enter/C can never silently submit a stale partial.
        currentRewrittenText = ""
        isStreaming = false
        statusDot.layer?.backgroundColor = NSColor.systemRed.cgColor
        if let elapsedMs {
            telemetryLabel.stringValue = "\(title) · \(elapsedMs) ms"
        } else {
            telemetryLabel.stringValue = title
        }
        telemetryLabel.textColor = .systemRed
        updateRetryPill(completed: false)
        resetAlternativePosition()
        applyBodyText(message, isPlaceholder: false, isError: true)
        relayoutAndOrderFront()
    }

    /// Marks a non-streaming remote LLM result complete (AI polish has no token stream/telemetry).
    public func markCompletedRemote(finalText: String, elapsedMs: UInt64) {
        currentRewrittenText = finalText
        isStreaming = false
        statusDot.layer?.backgroundColor = NSColor.systemGreen.cgColor
        telemetryLabel.stringValue = String(format: "完成 · %d ms", elapsedMs)
        telemetryLabel.textColor = .secondaryLabelColor
        updateRetryPill(completed: true)
        applyCompletedBody(finalText)
        scrollToBottom()
        relayoutAndOrderFront()
    }

    /// Displays a cached/cycled alternative in completed state (with inline diff when eligible).
    public func showAlternative(text: String, elapsedMs: UInt64 = 0) {
        currentRewrittenText = text
        isStreaming = false
        statusDot.layer?.backgroundColor = NSColor.systemGreen.cgColor
        if elapsedMs > 0 {
            telemetryLabel.stringValue = String(format: "备选 · %d ms", elapsedMs)
        } else {
            telemetryLabel.stringValue = "备选"
        }
        telemetryLabel.textColor = .secondaryLabelColor
        updateRetryPill(completed: true)
        applyCompletedBody(text)
        scrollToTop()
        relayoutAndOrderFront()
    }

    /// Shows the current/total alternative position in the instruction pill when `total > 1`.
    public func setAlternativePosition(current: Int, total: Int) {
        let clampedTotal = max(1, total)
        alternativeTotal = clampedTotal
        alternativeCurrent = min(max(1, current), clampedTotal)
        let base = baseInstruction.isEmpty ? "智能改写" : baseInstruction
        if alternativeTotal > 1 {
            currentInstruction = "\(base) · 备选 \(alternativeCurrent)/\(alternativeTotal)"
        } else {
            currentInstruction = baseInstruction
        }
        instructionLabel.stringValue = currentInstruction
    }

    /// Restores the base instruction label and hides the alternative counter while generating
    /// or on failure (so stale `备选 2/2` never lingers in error/retry states).
    private func resetAlternativePosition() {
        alternativeCurrent = 1
        alternativeTotal = 1
        currentInstruction = baseInstruction
        instructionLabel.stringValue = baseInstruction.isEmpty ? "智能改写" : baseInstruction
    }

    public func dismiss() {
        isStreaming = false
        showsVoiceActions = true
        anchorCaret = nil
        currentRewrittenText = ""
        currentInstruction = ""
        baseInstruction = ""
        diffOriginal = nil
        alternativeCurrent = 1
        alternativeTotal = 1
        bodyPresentation = .placeholder
        orderOut(nil)
    }

    // MARK: - Keyboard Forwarding (Zero Focus Stealing)

    /// Logical panel action resolved from a forwarded key event.
    public enum KeyAction: Equatable, Sendable {
        case acceptReplace
        case followUpVoice
        case cancel
        case insertRawSpeech
        case copy
    }

    /// Pure key mapping shared by `handleKeyDown` and unit tests.
    ///
    /// AI mode (`showsVoiceActions == false`) only consumes Esc, Enter when a non-empty result
    /// exists, and Tab when a follow-up callback exists; printable letters pass through to the
    /// host (retry/copy are click buttons). Voice mode keeps the original Tab/R/C semantics.
    /// Command/Ctrl/Option chords always pass through.
    public static func keyAction(
        keyCode: UInt16,
        chars: String?,
        flags: NSEvent.ModifierFlags = [],
        showsVoiceActions: Bool,
        hasResult: Bool,
        hasFollowUp: Bool
    ) -> KeyAction? {
        if !flags.isDisjoint(with: [.command, .control, .option]) {
            return nil
        }

        if !showsVoiceActions {
            switch keyCode {
            case 53: // Escape
                return .cancel
            case 36, 76: // Return / Keypad Enter
                return hasResult ? .acceptReplace : nil
            case 48: // Tab
                return hasFollowUp ? .followUpVoice : nil
            default:
                return nil
            }
        }

        switch keyCode {
        case 36, 76: // Return / Keypad Enter
            return .acceptReplace
        case 48: // Tab
            return hasFollowUp ? .followUpVoice : nil
        case 53: // Escape
            return .cancel
        default:
            break
        }

        let lower = chars?.lowercased() ?? ""
        if keyCode == 15 || lower == "r" {
            return .insertRawSpeech
        }
        if keyCode == 8 || lower == "c" {
            return .copy
        }
        return nil
    }

    /// Handles shortcut keys forwarded from `ChimeInputController` while the preview panel is visible.
    /// Returns `false` when the key should pass through to the host app (modifier chords, letters
    /// in AI mode, Enter with no valid result, etc.).
    public func handleKeyDown(
        keyCode: UInt16,
        chars: String?,
        flags: NSEvent.ModifierFlags = []
    ) -> Bool {
        guard isVisible else { return false }
        guard let action = Self.keyAction(
            keyCode: keyCode,
            chars: chars,
            flags: flags,
            showsVoiceActions: showsVoiceActions,
            hasResult: !currentRewrittenText.isEmpty,
            hasFollowUp: onFollowUpVoice != nil
        ) else {
            return false
        }

        switch action {
        case .acceptReplace:
            if !currentRewrittenText.isEmpty {
                let accepted = currentRewrittenText
                onAcceptReplace?(accepted)
            }
        case .followUpVoice:
            onFollowUpVoice?()
        case .cancel:
            onCancel?()
        case .insertRawSpeech:
            onInsertRawSpeech?()
        case .copy:
            if !currentRewrittenText.isEmpty {
                let text = currentRewrittenText
                onCopy?(text)
            }
        }
        return true
    }

    // MARK: - View Construction

    private func setupContentView() {
        vibrancy.material = .popover
        vibrancy.blendingMode = .behindWindow
        vibrancy.state = .active
        vibrancy.wantsLayer = true
        vibrancy.layer?.cornerRadius = 14.0
        vibrancy.layer?.masksToBounds = true
        vibrancy.layer?.borderWidth = 0.5
        vibrancy.layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.14).cgColor

        statusDot.wantsLayer = true
        statusDot.layer?.cornerRadius = 4
        statusDot.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        statusDot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            statusDot.widthAnchor.constraint(equalToConstant: 8),
            statusDot.heightAnchor.constraint(equalToConstant: 8)
        ])

        instructionPillHost.wantsLayer = true
        instructionPillHost.layer?.cornerRadius = 6
        instructionPillHost.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.14).cgColor
        instructionPillHost.translatesAutoresizingMaskIntoConstraints = false

        instructionLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        instructionLabel.textColor = .controlAccentColor
        instructionLabel.lineBreakMode = .byTruncatingTail
        instructionLabel.maximumNumberOfLines = 1
        instructionLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        instructionLabel.translatesAutoresizingMaskIntoConstraints = false
        instructionPillHost.addSubview(instructionLabel)
        NSLayoutConstraint.activate([
            instructionLabel.leadingAnchor.constraint(equalTo: instructionPillHost.leadingAnchor, constant: 8),
            instructionLabel.trailingAnchor.constraint(equalTo: instructionPillHost.trailingAnchor, constant: -8),
            instructionLabel.topAnchor.constraint(equalTo: instructionPillHost.topAnchor, constant: 3),
            instructionLabel.bottomAnchor.constraint(equalTo: instructionPillHost.bottomAnchor, constant: -3)
        ])

        telemetryLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        telemetryLabel.textColor = .secondaryLabelColor
        telemetryLabel.alignment = .right
        telemetryLabel.setContentHuggingPriority(.required, for: .horizontal)
        telemetryLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        spacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let headerRow = NSStackView(views: [statusDot, instructionPillHost, spacer, telemetryLabel])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 7
        headerRow.translatesAutoresizingMaskIntoConstraints = false

        configureDivider(topDivider)
        configureDivider(bottomDivider)

        textView.isEditable = false
        textView.isSelectable = false
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 0, height: 2)
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]

        scrollView.documentView = textView
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        let hConstraint = scrollView.heightAnchor.constraint(equalToConstant: Self.minBodyHeight)
        hConstraint.isActive = true
        bodyHeightConstraint = hConstraint

        let enterPill = RewriteActionPill(keyText: "Enter", titleText: "替换", accented: true) { [weak self] in
            guard let self, !self.currentRewrittenText.isEmpty else { return }
            self.onAcceptReplace?(self.currentRewrittenText)
        }
        let tabPill = RewriteActionPill(keyText: "Tab", titleText: "追问") { [weak self] in
            self?.onFollowUpVoice?()
        }
        let rawPill = RewriteActionPill(keyText: "R", titleText: "原话直出") { [weak self] in
            self?.onInsertRawSpeech?()
        }
        let retryPill = RewriteActionPill(keyText: "点击", titleText: "重试") { [weak self] in
            self?.onRetry?()
        }
        retryPill.isHidden = true
        tabPillView = tabPill
        rawPillView = rawPill
        retryPillView = retryPill
        let copyPill = RewriteActionPill(keyText: "C", titleText: "复制") { [weak self] in
            guard let self, !self.currentRewrittenText.isEmpty else { return }
            self.onCopy?(self.currentRewrittenText)
        }
        copyPillView = copyPill
        let escPill = RewriteActionPill(keyText: "Esc", titleText: "取消") { [weak self] in
            self?.onCancel?()
        }

        actionBar.orientation = .horizontal
        actionBar.alignment = .centerY
        actionBar.spacing = 6
        actionBar.translatesAutoresizingMaskIntoConstraints = false
        for pill in [enterPill, tabPill, rawPill, retryPill, copyPill, escPill] {
            actionBar.addArrangedSubview(pill)
        }

        let rootStack = NSStackView(views: [headerRow, topDivider, scrollView, bottomDivider, actionBar])
        rootStack.orientation = .vertical
        rootStack.alignment = .leading
        rootStack.spacing = 8
        rootStack.edgeInsets = NSEdgeInsets(
            top: Self.verticalInset,
            left: Self.horizontalInset,
            bottom: Self.verticalInset,
            right: Self.horizontalInset
        )
        rootStack.translatesAutoresizingMaskIntoConstraints = false

        vibrancy.addSubview(rootStack)
        let innerWidthOffset = -Self.horizontalInset * 2
        NSLayoutConstraint.activate([
            rootStack.leadingAnchor.constraint(equalTo: vibrancy.leadingAnchor),
            rootStack.trailingAnchor.constraint(equalTo: vibrancy.trailingAnchor),
            rootStack.topAnchor.constraint(equalTo: vibrancy.topAnchor),
            rootStack.bottomAnchor.constraint(equalTo: vibrancy.bottomAnchor),
            headerRow.widthAnchor.constraint(equalTo: rootStack.widthAnchor, constant: innerWidthOffset),
            topDivider.widthAnchor.constraint(equalTo: rootStack.widthAnchor, constant: innerWidthOffset),
            scrollView.widthAnchor.constraint(equalTo: rootStack.widthAnchor, constant: innerWidthOffset),
            bottomDivider.widthAnchor.constraint(equalTo: rootStack.widthAnchor, constant: innerWidthOffset),
            actionBar.widthAnchor.constraint(lessThanOrEqualTo: rootStack.widthAnchor, constant: innerWidthOffset)
        ])

        contentView = vibrancy
    }

    private func configureDivider(_ view: NSView) {
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.separatorColor.withAlphaComponent(0.45).cgColor
        view.translatesAutoresizingMaskIntoConstraints = false
        view.heightAnchor.constraint(equalToConstant: 0.5).isActive = true
    }

    private func makeParagraphStyle() -> NSMutableParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 4.5
        style.lineBreakMode = .byWordWrapping
        return style
    }

    private func updateRetryPill(completed: Bool) {
        retryActionTitle = completed ? "换一个" : "重试"
        retryActionKey = completed ? "⇄" : "点击"
        retryPillView?.setKeyText(retryActionKey)
        retryPillView?.setTitleText(retryActionTitle)
    }

    /// Completed-state body: inline diff against the original when eligible and within bounds,
    /// otherwise plain text. Empty results keep the placeholder styling.
    private func applyCompletedBody(_ text: String) {
        guard !text.isEmpty else {
            applyBodyText("（未生成内容）", isPlaceholder: true)
            return
        }
        if let original = diffOriginal, !original.isEmpty,
           let segments = LLMTextDiff.segments(original: original, revised: text),
           !segments.isEmpty {
            let attributed = LLMTextDiff.attributedString(
                segments: segments,
                font: NSFont.systemFont(ofSize: 14, weight: .regular),
                paragraphStyle: makeParagraphStyle()
            )
            textView.textStorage?.setAttributedString(attributed)
            bodyPresentation = .diff
        } else {
            applyBodyText(text, isPlaceholder: false)
        }
    }

    private func applyBodyText(_ text: String, isPlaceholder: Bool, isError: Bool = false) {
        let style = makeParagraphStyle()
        let color: NSColor = if isError {
            .systemRed
        } else if isPlaceholder {
            .tertiaryLabelColor
        } else {
            .labelColor
        }
        let attributed = NSAttributedString(
            string: text,
            attributes: [
                .font: NSFont.systemFont(ofSize: 14, weight: .regular),
                .foregroundColor: color,
                .paragraphStyle: style
            ]
        )
        textView.textStorage?.setAttributedString(attributed)
        bodyPresentation = isError ? .error : (isPlaceholder ? .placeholder : .plain)
    }

    private func scrollToTop() {
        bodyScrollAnchor = .top
        textView.scrollRangeToVisible(NSRange(location: 0, length: 0))
    }

    private func scrollToBottom() {
        bodyScrollAnchor = .bottom
        let len = textView.string.utf16.count
        if len > 0 {
            textView.scrollRangeToVisible(NSRange(location: len, length: 0))
        }
    }

    private func measureBodyHeight(contentWidth: CGFloat) -> CGFloat {
        guard let storage = textView.textStorage, storage.length > 0 else {
            return Self.minBodyHeight
        }
        textView.setFrameSize(NSSize(width: contentWidth, height: 10_000))
        textView.textContainer?.containerSize = NSSize(width: contentWidth, height: CGFloat.greatestFiniteMagnitude)
        if let lm = textView.layoutManager, let tc = textView.textContainer {
            lm.ensureLayout(for: tc)
            let used = lm.usedRect(for: tc)
            return max(Self.minBodyHeight, min(Self.maxBodyHeight, ceil(used.height) + 8))
        }
        return Self.minBodyHeight
    }

    private func relayoutAndOrderFront() {
        let contentWidth = Self.panelWidth - Self.horizontalInset * 2
        let bodyH = measureBodyHeight(contentWidth: contentWidth)
        bodyHeightConstraint?.constant = bodyH

        // Header (~24) + 2 dividers (~1) + bodyH + action bar (~26) + 4 gaps (32) + insets (22).
        let totalHeight = 24 + 1 + bodyH + 26 + 32 + Self.verticalInset * 2
        let size = NSSize(width: Self.panelWidth, height: totalHeight)

        let caret = anchorCaret ?? NSRect(x: 480, y: 420, width: 1, height: 18)
        let screen = NSScreen.screens.first(where: { $0.frame.contains(caret.origin) }) ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let margin: CGFloat = 10
        var originX = caret.minX
        if originX + size.width > visible.maxX - margin {
            originX = visible.maxX - size.width - margin
        }
        if originX < visible.minX + margin {
            originX = visible.minX + margin
        }

        let originY: CGFloat
        if preferBelowCaret && (caret.minY - size.height - margin) >= visible.minY + margin {
            originY = caret.minY - size.height - margin
        } else if (caret.maxY + margin + size.height) <= visible.maxY - margin {
            originY = caret.maxY + margin
        } else {
            originY = max(visible.minY + margin, min(visible.maxY - size.height - margin, caret.minY - size.height - margin))
        }

        setFrame(NSRect(origin: NSPoint(x: originX, y: originY), size: size), display: true)
        if !isVisible {
            orderFrontRegardless()
        }
    }
}
