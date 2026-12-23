import AppKit
import InputMethodKit

/// Key-event matching and menu labels for the `action_hotkey` values stored in `llm.toml`.
public extension LLMActionHotkey {
    /// Tolerates unknown/blank config values by falling back to the default `Option+Return`.
    init(configValue: String) {
        let normalized = configValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self = LLMActionHotkey(rawValue: normalized) ?? .optionReturn
    }

    /// Matches a key-down event against the configured modifier + key. Caps Lock / Fn flags are
    /// ignored, while an extra Shift/Command/Control/Option disqualifies the match so host
    /// shortcuts are never swallowed.
    func matches(keyCode: UInt16, flags: NSEvent.ModifierFlags) -> Bool {
        let relevant = flags.intersection([.command, .control, .option, .shift])
        switch self {
        case .optionReturn:
            return relevant == [.option] && (keyCode == 36 || keyCode == 76)
        case .controlReturn:
            return relevant == [.control] && (keyCode == 36 || keyCode == 76)
        case .optionSpace:
            return relevant == [.option] && keyCode == 49
        case .none:
            return false
        }
    }

    /// Compact glyph shown in the input menu title (e.g. `⌥↩`).
    var menuShortcutLabel: String {
        switch self {
        case .optionReturn: return "⌥↩"
        case .controlReturn: return "⌃↩"
        case .optionSpace: return "⌥Space"
        case .none: return ""
        }
    }

    /// Visible menu entry title so the capsule stays discoverable without memorizing the hotkey.
    var paletteMenuTitle: String {
        let shortcut = menuShortcutLabel
        return shortcut.isEmpty ? "AI 动作胶囊…" : "AI 动作胶囊（\(shortcut)）…"
    }
}

/// Pure gating/priority decisions around the action hotkey. Kept free of AppKit windows so the
/// voice-arming vs. hotkey ordering and config-enabled checks are unit-testable.
public enum AIActionHotkeyPolicy {
    /// Only intercept when the config has loaded and LLM is actually enabled. Disabled/not yet
    /// loaded configs must let `Option+Return` pass through to the host untouched.
    public static func shouldIntercept(
        configLoaded: Bool,
        llmEnabled: Bool,
        secureInput: Bool,
        isCommandShortcut: Bool,
        hasMarkedPreedit: Bool,
        matchesHotkey: Bool
    ) -> Bool {
        configLoaded
            && llmEnabled
            && !secureInput
            && !isCommandShortcut
            && !hasMarkedPreedit
            && matchesHotkey
    }

    public enum VoiceKeyResolution: Equatable, Sendable {
        /// Active recording/finishing consumed the key; keep native dictation semantics.
        case passToVoice
        /// Voice arming was canceled (or voice was idle) and the hotkey should open the palette.
        case openPalette
        /// Voice handled the key (not consumed) with no palette action; continue normal typing.
        case passthrough
    }

    /// Key-down priority between voice dictation and the AI action hotkey.
    ///
    /// - Voice `.arming` cancels itself on the first keyDown and returns `false`; a matching
    ///   action hotkey then wins and opens the palette instead of being swallowed.
    /// - Voice `.recording`/`.finishing` consume the key (`voiceConsumed == true`) so hold-to-talk
    ///   keeps owning the keyboard; the hotkey is explicitly treated as pass-through/skip there.
    /// - `flagsChanged` never reaches this helper (voice always handles modifier transitions).
    public static func resolveVoiceKeyDown(
        hotkeyEligible: Bool,
        voiceWasActive: Bool,
        voiceConsumed: Bool
    ) -> VoiceKeyResolution {
        if voiceWasActive {
            if voiceConsumed { return .passToVoice }
            return hotkeyEligible ? .openPalette : .passthrough
        }
        return hotkeyEligible ? .openPalette : .passthrough
    }
}

/// One action rendered in the palette: `1/C 转换`, `2/P 润色`, etc.
public struct AIActionPaletteAction: Equatable, Sendable {
    public let numberKey: String
    public let letterKey: String
    public let task: LLMTask
    public let title: String

    public init(numberKey: String, letterKey: String, task: LLMTask, title: String) {
        self.numberKey = numberKey
        self.letterKey = letterKey
        self.task = task
        self.title = title
    }

    /// Compact keycap text, e.g. `1/C`.
    public var keyHint: String { "\(numberKey)/\(letterKey)" }

    /// Button label, e.g. `1/C 转换`.
    public var buttonTitle: String { "\(keyHint) \(title)" }
}

/// Pure key mapping for the action palette (no AppKit window required).
public enum AIActionPaletteMapping {
    public static let actions: [AIActionPaletteAction] = [
        AIActionPaletteAction(numberKey: "1", letterKey: "C", task: .convertPinyin, title: "转换"),
        AIActionPaletteAction(numberKey: "2", letterKey: "P", task: .polish, title: "润色"),
        AIActionPaletteAction(numberKey: "3", letterKey: "T", task: .translate, title: "翻译"),
        AIActionPaletteAction(numberKey: "4", letterKey: "S", task: .summarize, title: "摘要"),
        AIActionPaletteAction(numberKey: "5", letterKey: "R", task: .rewrite, title: "改写"),
    ]

    private static let keyCodeTasks: [UInt16: LLMTask] = [
        18: .convertPinyin, // 1
        19: .polish, // 2
        20: .translate, // 3
        21: .summarize, // 4
        23: .rewrite, // 5
        8: .convertPinyin, // C
        35: .polish, // P
        17: .translate, // T
        1: .summarize, // S
        15: .rewrite, // R
    ]

    public static func task(
        forKeyCode keyCode: UInt16,
        chars: String?,
        flags: NSEvent.ModifierFlags = []
    ) -> LLMTask? {
        // Command shortcuts (⌘C, ⌘1, …) belong to the host app and pass through untouched.
        // Option/Control may still be held from the hotkey that opened the palette.
        guard !flags.contains(.command) else { return nil }
        if let chars, !chars.isEmpty {
            let lower = chars.lowercased()
            if let action = actions.first(where: {
                $0.numberKey == lower || $0.letterKey.lowercased() == lower
            }) {
                return action.task
            }
            return nil
        }
        return keyCodeTasks[keyCode]
    }

    /// Whether an action makes sense for the captured target. Convert (`1/C`) only accepts
    /// ASCII pinyin-like text; the palette dims/annotates it for Chinese sentences.
    public static func isApplicable(_ action: AIActionPaletteAction, for text: String) -> Bool {
        action.task.validationError(for: text) == nil
    }
}

/// Clickable keycap pill in the action palette. Clicking never activates the host app because
/// the panel is non-activating and accepts first mouse.
@MainActor
private final class AIAPalettePill: NSView {
    private let keyLabel = NSTextField(labelWithString: "")
    private let titleLabel = NSTextField(labelWithString: "")
    private let onClick: () -> Void
    private var isAvailable = true

    init(keyText: String, titleText: String, onClick: @escaping () -> Void) {
        self.onClick = onClick
        super.init(frame: .zero)

        wantsLayer = true
        layer?.cornerRadius = 6.0
        layer?.borderWidth = 0.5
        applyAppearance()

        keyLabel.stringValue = keyText
        keyLabel.font = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .semibold)
        keyLabel.textColor = .controlAccentColor

        titleLabel.stringValue = titleText
        titleLabel.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        titleLabel.textColor = .labelColor

        let stack = NSStackView(views: [keyLabel, titleLabel])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 7),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -7),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setAvailable(_ available: Bool, hint: String?) {
        isAvailable = available
        alphaValue = available ? 1.0 : 0.5
        titleLabel.textColor = available ? .labelColor : .tertiaryLabelColor
        toolTip = available ? nil : hint
        applyAppearance()
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        onClick()
    }

    private func applyAppearance() {
        layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(isAvailable ? 0.065 : 0.035).cgColor
        layer?.borderColor = NSColor.labelColor.withAlphaComponent(isAvailable ? 0.10 : 0.06).cgColor
    }
}

/// Floating non-activating action palette opened by the AI action hotkey or the input menu.
/// Shows the captured target summary (`选中文本` / `当前句` + excerpt) and five one-key actions.
/// Never steals focus (`canBecomeKey == false`, `.nonactivatingPanel`, `.floating`), auto-dismisses
/// on outside clicks/blur after a lazy timeout, and forwards keyboard actions from
/// `ChimeInputController`.
@MainActor
public final class AIActionPalettePanel: NSPanel {
    public static let shared = AIActionPalettePanel()

    public nonisolated static let autoDismissInterval: TimeInterval = 10

    /// Snapshot kept while the panel is visible so an action always targets the text captured
    /// when the hotkey/menu fired, even if focus/selection changes before a choice is made.
    public struct Session {
        public let controllerKey: ObjectIdentifier
        public let client: IMKTextInput
        public let target: AITextContext

        public init(controllerKey: ObjectIdentifier, client: IMKTextInput, target: AITextContext) {
            self.controllerKey = controllerKey
            self.client = client
            self.target = target
        }
    }

    private static let panelWidth: CGFloat = 460
    private static let horizontalInset: CGFloat = 12
    private static let verticalInset: CGFloat = 11
    private static let panelHeight: CGFloat = 104

    // MARK: - Callbacks

    public var onSelect: ((LLMTask) -> Void)?
    public var onCancel: (() -> Void)?

    // MARK: - State

    public private(set) var session: Session?

    // MARK: - Views

    private let vibrancy = NSVisualEffectView()
    private let sourcePillHost = NSView()
    private let sourceLabel = NSTextField(labelWithString: "")
    private let excerptLabel = NSTextField(labelWithString: "")
    private let actionBar = NSStackView()
    private let hintLabel = NSTextField(labelWithString: "")
    private var actionPills: [LLMTask: AIAPalettePill] = [:]

    private var anchorCaretRect: NSRect?
    private var preferBelowCaret = true

    // MARK: - Auto-dismiss resources

    private var timeoutTimer: Timer?
    private var globalMouseMonitor: Any?
    private var localMouseMonitor: Any?
    private var resignObserver: NSObjectProtocol?
    private var workspaceObserver: NSObjectProtocol?

    private init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: Self.panelWidth, height: Self.panelHeight),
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
        isMovableByWindowBackground = false
        becomesKeyOnlyIfNeeded = true

        setupContentView()
    }

    override public var canBecomeKey: Bool { false }
    override public var canBecomeMain: Bool { false }

    // MARK: - Presentation

    public func present(
        target: AITextContext,
        controllerKey: ObjectIdentifier,
        client: IMKTextInput,
        anchorCaret: NSRect? = nil
    ) {
        teardownAutoDismiss()
        let caret = anchorCaret ?? target.anchorCaret
        session = Session(controllerKey: controllerKey, client: client, target: target)
        anchorCaretRect = caret

        sourceLabel.stringValue =
            target.truncated ? "\(target.sourceLabel) · 截断" : target.sourceLabel
        excerptLabel.stringValue = target.summaryExcerpt(maxCharacters: 40)
        excerptLabel.toolTip = target.text

        var convertApplicable = true
        for action in AIActionPaletteMapping.actions {
            let applicable = AIActionPaletteMapping.isApplicable(action, for: target.text)
            if action.task == .convertPinyin { convertApplicable = applicable }
            actionPills[action.task]?.setAvailable(
                applicable,
                hint: "仅适用于 ASCII 拼音文本（例如 ni hao）"
            )
        }

        if target.truncated {
            hintLabel.stringValue = "当前句已截断 · 仅处理可见片段 · Esc 关闭"
        } else if !convertApplicable {
            hintLabel.stringValue = "1/C 转换仅适用于 ASCII 拼音 · Esc 关闭"
        } else {
            hintLabel.stringValue = "数字或字母键选择 · Esc 关闭"
        }

        let screen = NSScreen.screens.first(where: { $0.frame.contains(caret.origin) }) ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        preferBelowCaret = (caret.minY - Self.panelHeight - 10) >= visible.minY + 10

        relayoutAndOrderFront()
        installAutoDismiss()
    }

    public func dismiss() {
        teardownAutoDismiss()
        session = nil
        anchorCaretRect = nil
        orderOut(nil)
    }

    // MARK: - Keyboard / Action Routing

    /// Handles keys forwarded from `ChimeInputController` while the palette is visible.
    /// Returns `true` when consumed (Esc / 1-5 / C P T S R); otherwise `false` so the caller
    /// can dismiss and pass the key through untouched.
    public func handleKeyDown(
        keyCode: UInt16,
        chars: String?,
        flags: NSEvent.ModifierFlags = []
    ) -> Bool {
        guard isVisible else { return false }

        if keyCode == 53 || chars == "\u{1B}" {
            guard !flags.contains(.command) else { return false }
            let cancel = onCancel
            dismiss()
            cancel?()
            return true
        }

        guard
            let task = AIActionPaletteMapping.task(
                forKeyCode: keyCode,
                chars: chars,
                flags: flags
            )
        else {
            return false
        }
        let select = onSelect
        select?(task)
        dismiss()
        return true
    }

    private func selectByClick(_ task: LLMTask) {
        guard isVisible else { return }
        let select = onSelect
        select?(task)
        dismiss()
    }

    // MARK: - Auto-dismiss lifecycle

    private func installAutoDismiss() {
        teardownAutoDismiss()

        let mouseMask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: mouseMask) { [weak self] _ in
            Task { @MainActor in self?.dismiss() }
        }
        localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: mouseMask) { [weak self] event in
            let isInside: Bool = MainActor.assumeIsolated {
                guard let self else { return false }
                return event.window === self
            }
            if isInside { return event }
            Task { @MainActor in self?.dismiss() }
            return event
        }
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.dismiss() }
        }
        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.dismiss() }
        }

        let timer = Timer(timeInterval: Self.autoDismissInterval, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.dismiss() }
        }
        RunLoop.main.add(timer, forMode: .common)
        timeoutTimer = timer
    }

    private func teardownAutoDismiss() {
        if let globalMouseMonitor {
            NSEvent.removeMonitor(globalMouseMonitor)
        }
        globalMouseMonitor = nil
        if let localMouseMonitor {
            NSEvent.removeMonitor(localMouseMonitor)
        }
        localMouseMonitor = nil
        if let resignObserver {
            NotificationCenter.default.removeObserver(resignObserver)
        }
        resignObserver = nil
        if let workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceObserver)
        }
        workspaceObserver = nil
        timeoutTimer?.invalidate()
        timeoutTimer = nil
    }

    // MARK: - View Construction

    private func setupContentView() {
        vibrancy.material = .popover
        vibrancy.blendingMode = .behindWindow
        vibrancy.state = .active
        vibrancy.wantsLayer = true
        vibrancy.layer?.cornerRadius = 12.0
        vibrancy.layer?.masksToBounds = true
        vibrancy.layer?.borderWidth = 0.5
        vibrancy.layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.14).cgColor

        sourcePillHost.wantsLayer = true
        sourcePillHost.layer?.cornerRadius = 6
        sourcePillHost.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.14).cgColor
        sourcePillHost.translatesAutoresizingMaskIntoConstraints = false

        sourceLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        sourceLabel.textColor = .controlAccentColor
        sourceLabel.lineBreakMode = .byTruncatingTail
        sourceLabel.maximumNumberOfLines = 1
        sourceLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        sourceLabel.translatesAutoresizingMaskIntoConstraints = false
        sourcePillHost.addSubview(sourceLabel)
        NSLayoutConstraint.activate([
            sourceLabel.leadingAnchor.constraint(equalTo: sourcePillHost.leadingAnchor, constant: 8),
            sourceLabel.trailingAnchor.constraint(equalTo: sourcePillHost.trailingAnchor, constant: -8),
            sourceLabel.topAnchor.constraint(equalTo: sourcePillHost.topAnchor, constant: 3),
            sourceLabel.bottomAnchor.constraint(equalTo: sourcePillHost.bottomAnchor, constant: -3),
        ])

        excerptLabel.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        excerptLabel.textColor = .labelColor
        excerptLabel.lineBreakMode = .byTruncatingTail
        excerptLabel.maximumNumberOfLines = 1
        excerptLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        excerptLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let summaryRow = NSStackView(views: [sourcePillHost, excerptLabel])
        summaryRow.orientation = .horizontal
        summaryRow.alignment = .centerY
        summaryRow.spacing = 8
        summaryRow.translatesAutoresizingMaskIntoConstraints = false

        actionBar.orientation = .horizontal
        actionBar.alignment = .centerY
        actionBar.spacing = 5
        actionBar.translatesAutoresizingMaskIntoConstraints = false
        for action in AIActionPaletteMapping.actions {
            let pill = AIAPalettePill(
                keyText: action.keyHint,
                titleText: action.title
            ) { [weak self] in
                self?.selectByClick(action.task)
            }
            actionPills[action.task] = pill
            actionBar.addArrangedSubview(pill)
        }

        hintLabel.stringValue = "数字或字母键选择 · Esc 关闭"
        hintLabel.font = NSFont.systemFont(ofSize: 10.5, weight: .regular)
        hintLabel.textColor = .tertiaryLabelColor
        hintLabel.lineBreakMode = .byTruncatingTail
        hintLabel.maximumNumberOfLines = 1

        let rootStack = NSStackView(views: [summaryRow, actionBar, hintLabel])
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
            summaryRow.widthAnchor.constraint(equalTo: rootStack.widthAnchor, constant: innerWidthOffset),
            actionBar.widthAnchor.constraint(lessThanOrEqualTo: rootStack.widthAnchor, constant: innerWidthOffset),
            hintLabel.widthAnchor.constraint(lessThanOrEqualTo: rootStack.widthAnchor, constant: innerWidthOffset),
        ])

        contentView = vibrancy
    }

    private func relayoutAndOrderFront() {
        let size = NSSize(width: Self.panelWidth, height: Self.panelHeight)
        let caret = anchorCaretRect ?? NSRect(x: 480, y: 420, width: 1, height: 18)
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
            originY = max(
                visible.minY + margin,
                min(visible.maxY - size.height - margin, caret.minY - size.height - margin)
            )
        }

        setFrame(NSRect(origin: NSPoint(x: originX, y: originY), size: size), display: true)
        orderFrontRegardless()
    }
}
