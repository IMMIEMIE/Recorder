import AppKit
import Combine
import CoreText

// MARK: - Native NSPanel

private final class NativeSubtitlePanel: NSPanel {
    var onArrow: ((CGFloat, CGFloat) -> Void)?
    var onEscape: (() -> Void)?

    override var canBecomeKey: Bool { !ignoresMouseEvents }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        if !ignoresMouseEvents, event.type == .keyDown {
            if event.keyCode == 53 { // Escape
                onEscape?()
                return
            }
            if let offset = Self.offset(for: event) {
                onArrow?(offset.dx, offset.dy)
                return
            }
        }
        super.sendEvent(event)
    }

    private static func offset(for event: NSEvent) -> CGVector? {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.command) || flags.contains(.control) { return nil }
        let step: CGFloat = flags.contains(.shift) ? 40 : flags.contains(.option) ? 1 : 10
        switch event.keyCode {
        case 123: return CGVector(dx: -step, dy: 0)
        case 124: return CGVector(dx: step, dy: 0)
        case 125: return CGVector(dx: 0, dy: -step)
        case 126: return CGVector(dx: 0, dy: step)
        default: return nil
        }
    }
}

// MARK: - Window Controller

/// Pure AppKit floating subtitle overlay panel.
/// Supports borderless dragging, 8-way edge/corner resizing, continuous background opacity,
/// frosted vibrancy / dark tint / text-only styles, hover quick toolbar, and screen-share hiding.
final class SubtitleWindowController: NSWindowController, NSWindowDelegate, NSPopoverDelegate {
    private let onClose: () -> Void
    private weak var model: AppModel?
    private let defaults: UserDefaults
    private var prefs: SubtitlePreferences
    private var clickThroughLocked = false

    private let canvasView: SubtitleCanvasView
    private var popover: NSPopover?
    private var styleController: SubtitleStylePopoverController?
    private var cancellables = Set<AnyCancellable>()
    private var screenObserver: NSObjectProtocol?
    private var appSwitchObserver: NSObjectProtocol?
    private var hintTimer: Timer?
    private var saveDebounceTimer: Timer?
    private var hasPendingSave = false
    private var refreshScheduled = false
    private var placing = false

    init(model: AppModel, defaults: UserDefaults = .standard, onClose: @escaping () -> Void) {
        self.onClose = onClose
        self.model = model
        self.defaults = defaults
        self.prefs = SubtitlePreferences.load(from: defaults)
        self.prefs.autoShowOnSystemAudio = model.subtitleAutoShowOnSystemAudio

        let initialFrame = Self.resolvedInitialFrame(saved: prefs.frame)
        let panel = NativeSubtitlePanel(
            contentRect: initialFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.title = InterfaceLanguageSettings.shared.string("声笺字幕")
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = prefs.hasVisibleCardBackdrop
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = false
        panel.isReleasedWhenClosed = false
        panel.sharingType = prefs.hideInScreenShare ? .none : .readOnly
        panel.appearance = NSAppearance(named: .darkAqua)

        let canvas = SubtitleCanvasView(frame: NSRect(origin: .zero, size: initialFrame.size))
        self.canvasView = canvas
        panel.contentView = canvas

        super.init(window: panel)
        panel.delegate = self

        wireCanvasCallbacks()
        wirePanelCallbacks(panel)
        bindModel(model)
        applyPreferences(save: .none)
        refreshContent()

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.clampWindowToAvailableScreens(persist: true)
        }

        appSwitchObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self, let popover = self.popover, popover.isShown else { return }
            let activated = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            if activated?.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                popover.performClose(nil)
            }
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        cleanupResources()
    }

    func show() {
        clampWindowToAvailableScreens(persist: false)
        refreshContent()
        // Order front without activating the app so full-screen videos or meetings stay focused.
        window?.orderFrontRegardless()
        window?.invalidateShadow()
    }

    func setClickThroughLocked(_ locked: Bool) {
        guard clickThroughLocked != locked else { return }
        clickThroughLocked = locked
        if locked {
            popover?.performClose(nil)
            if window?.isKeyWindow == true {
                window?.resignKey()
            }
            window?.ignoresMouseEvents = true
            canvasView.setLocked(true)
            showTransientHint(InterfaceLanguageSettings.shared.string("锁定后可从顶部菜单栏一键解锁"), duration: 3.0)
        } else {
            window?.ignoresMouseEvents = false
            canvasView.setLocked(false)
            canvasView.syncHoverAndCursor()
        }
        styleController?.sync(prefs: prefs, clickThroughLocked: clickThroughLocked)
    }

    func syncAutoShowPreference(_ enabled: Bool) {
        guard prefs.autoShowOnSystemAudio != enabled else { return }
        prefs.autoShowOnSystemAudio = enabled
        styleController?.sync(prefs: prefs, clickThroughLocked: clickThroughLocked)
    }

    // MARK: - NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        flushPendingSave()
        cleanupResources()
        popover?.performClose(nil)
        popover = nil
        styleController = nil
        onClose()
    }

    func windowDidMove(_ notification: Notification) {
        // Ignore programmatic moves and 8-way edge resizes (committed on mouseUp).
        guard !placing, !canvasView.isResizing, let frame = window?.frame else { return }
        prefs.frame = frame
        scheduleSavePreferences()
    }

    func windowDidResize(_ notification: Notification) {
        guard !placing, let frame = window?.frame else { return }
        prefs.frame = frame
        canvasView.refreshLayout()
        window?.invalidateShadow()
    }

    // MARK: - NSPopoverDelegate

    func popoverDidClose(_ notification: Notification) {
        flushPendingSave()
        popover = nil
        styleController = nil
        canvasView.setPopoverOpen(false)
    }

    // MARK: - Wiring & Persistence

    private enum SaveMode {
        case none
        case debounced
        case immediate
    }

    private func cleanupResources() {
        cancellables.removeAll()
        hintTimer?.invalidate()
        hintTimer = nil
        saveDebounceTimer?.invalidate()
        saveDebounceTimer = nil
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
            self.screenObserver = nil
        }
        if let appSwitchObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(appSwitchObserver)
            self.appSwitchObserver = nil
        }
    }

    private func scheduleSavePreferences() {
        hasPendingSave = true
        saveDebounceTimer?.invalidate()
        saveDebounceTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: false) { [weak self] _ in
            self?.flushPendingSave()
        }
    }

    private func flushPendingSave() {
        saveDebounceTimer?.invalidate()
        saveDebounceTimer = nil
        guard hasPendingSave else { return }
        hasPendingSave = false
        prefs.save(to: defaults)
    }

    private func wirePanelCallbacks(_ panel: NativeSubtitlePanel) {
        panel.onArrow = { [weak self] dx, dy in
            self?.nudge(dx: dx, dy: dy)
        }
        panel.onEscape = { [weak self] in
            self?.popover?.performClose(nil)
        }
    }

    private func wireCanvasCallbacks() {
        canvasView.onCycleDisplayMode = { [weak self] in
            guard let self else { return }
            self.prefs.displayMode = self.prefs.displayMode.next()
            self.applyPreferences(save: .immediate)
            self.refreshContent()
        }
        canvasView.onToggleStylePopover = { [weak self] anchorButton in
            self?.toggleStylePopover(relativeTo: anchorButton)
        }
        canvasView.onToggleLock = { [weak self] in
            guard let self else { return }
            self.model?.setSubtitleClickThroughLocked(!self.clickThroughLocked)
        }
        canvasView.onStopRecording = { [weak self] in
            self?.model?.stop()
        }
        canvasView.onOpenMainWindow = { [weak self] in
            self?.model?.openMainWindow()
        }
        canvasView.onCloseRequested = { [weak self] in
            self?.model?.setSubtitleMode(false)
        }
        canvasView.onFrameCommitted = { [weak self] frame in
            guard let self else { return }
            self.prefs.frame = frame
            self.hasPendingSave = true
            self.flushPendingSave()
            self.window?.invalidateShadow()
        }
        canvasView.menuProvider = { [weak self] in
            self?.makeContextMenu() ?? NSMenu()
        }
    }

    private func bindModel(_ model: AppModel) {
        // Subscribe only to transcript & session state — never to high-frequency `model.level`.
        // Coalesce synchronous multi-property updates (e.g. `finalText` + `translationTick`) onto one refresh.
        let trigger: () -> Void = { [weak self] in
            self?.scheduleContentRefresh()
        }

        model.$finalText
            .sink { _ in trigger() }
            .store(in: &cancellables)

        model.$partial
            .sink { _ in trigger() }
            .store(in: &cancellables)

        model.$translationTick
            .sink { _ in trigger() }
            .store(in: &cancellables)

        model.$state
            .sink { _ in trigger() }
            .store(in: &cancellables)

        model.$audioSource
            .sink { _ in trigger() }
            .store(in: &cancellables)

        model.$subtitleAutoShowOnSystemAudio
            .receive(on: DispatchQueue.main)
            .sink { [weak self] enabled in self?.syncAutoShowPreference(enabled) }
            .store(in: &cancellables)

        InterfaceLanguageSettings.shared.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshLocalization() }
            .store(in: &cancellables)
    }

    private func scheduleContentRefresh() {
        let scheduleOnMain = { [weak self] in
            guard let self, !self.refreshScheduled else { return }
            self.refreshScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.refreshScheduled = false
                self.refreshContent()
            }
        }
        if Thread.isMainThread {
            scheduleOnMain()
        } else {
            DispatchQueue.main.async(execute: scheduleOnMain)
        }
    }

    private func refreshLocalization() {
        let lang = InterfaceLanguageSettings.shared
        window?.title = lang.string("声笺字幕")
        canvasView.refreshLocalization()
        styleController?.refreshLocalization()
        refreshContent()
    }

    private func applyPreferences(save: SaveMode) {
        switch save {
        case .none: break
        case .debounced: scheduleSavePreferences()
        case .immediate:
            hasPendingSave = true
            flushPendingSave()
        }
        window?.hasShadow = prefs.hasVisibleCardBackdrop
        window?.sharingType = prefs.hideInScreenShare ? .none : .readOnly
        canvasView.applyPreferences(prefs)
        window?.invalidateShadow()
        styleController?.sync(prefs: prefs, clickThroughLocked: clickThroughLocked)
    }

    private func refreshContent() {
        guard let model else { return }
        let lang = InterfaceLanguageSettings.shared

        // O(1) lazy reverse scan: computes `.translation` only for the last ~2 meaningful rows.
        let snapshot = SubtitleContentBuilder.build(
            count: model.finalText.count,
            rowAt: { index in
                let row = model.finalText[index]
                return SubtitleRowInput(text: row.text, translation: row.translation, isBreak: row.isBreak)
            },
            partial: model.partial,
            displayMode: prefs.displayMode
        )

        let placeholderKey: String
        if model.recording {
            placeholderKey = prefs.displayMode == .translationOnly ? "正在等待译文…" : "正在聆听…"
        } else {
            placeholderKey = "开始转写后，字幕将显示在这里"
        }

        let statusColor = Self.statusColor(for: model.state, recording: model.recording)
        let statusLabel: String
        if model.recording {
            let sourceName = lang.string(model.audioSourceTitle)
            statusLabel = "\(lang.string(model.statusTitle)) · \(sourceName)"
        } else {
            statusLabel = lang.string(model.statusTitle)
        }

        canvasView.updateContent(
            snapshot: snapshot,
            placeholder: lang.string(placeholderKey),
            statusText: statusLabel,
            statusColor: statusColor,
            canStop: model.canStop
        )
    }

    // MARK: - Positioning & Geometry

    private static func resolvedInitialFrame(saved: CGRect?) -> NSRect {
        let screens = NSScreen.screens.map(\.visibleFrame)
        let fallback = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        if let saved {
            return SubtitleFrameGeometry.clamp(saved, to: screens, fallback: fallback)
        }
        return SubtitleFrameGeometry.defaultFrame(in: fallback)
    }

    private func clampWindowToAvailableScreens(persist: Bool) {
        guard let window else { return }
        let screens = NSScreen.screens.map(\.visibleFrame)
        let fallback = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let clamped = SubtitleFrameGeometry.clamp(window.frame, to: screens, fallback: fallback)
        guard clamped != window.frame else { return }
        placing = true
        window.setFrame(clamped, display: true)
        placing = false
        window.invalidateShadow()
        if persist {
            prefs.frame = clamped
            hasPendingSave = true
            flushPendingSave()
        }
    }

    private func nudge(dx: CGFloat, dy: CGFloat) {
        guard !clickThroughLocked, let window else { return }
        let screens = NSScreen.screens.map(\.visibleFrame)
        let fallback = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let moved = window.frame.offsetBy(dx: dx, dy: dy)
        let clamped = SubtitleFrameGeometry.clamp(moved, to: screens, fallback: fallback)
        placing = true
        window.setFrame(clamped, display: true)
        placing = false
        prefs.frame = clamped
        scheduleSavePreferences()
        showTransientHint(InterfaceLanguageSettings.shared.string("方向键移动 · ⇧ 加速 · ⌥ 微调 · 拖拽边缘缩放"))
    }

    private func resetFrameToDefault() {
        guard let window else { return }
        let targetScreen = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let frame = SubtitleFrameGeometry.defaultFrame(in: targetScreen)
        placing = true
        window.setFrame(frame, display: true, animate: true)
        placing = false
        prefs.frame = frame
        hasPendingSave = true
        flushPendingSave()
        window.invalidateShadow()
    }

    private func showTransientHint(_ text: String, duration: TimeInterval = 2.4) {
        canvasView.showHint(text)
        hintTimer?.invalidate()
        hintTimer = Timer.scheduledTimer(withTimeInterval: duration, repeats: false) { [weak self] _ in
            self?.canvasView.hideHint()
        }
    }

    // MARK: - Style Popover

    private func toggleStylePopover(relativeTo anchor: NSView) {
        if let popover, popover.isShown {
            popover.performClose(nil)
            return
        }
        let controller = SubtitleStylePopoverController(prefs: prefs, clickThroughLocked: clickThroughLocked)
        controller.onChangeDisplayMode = { [weak self] mode in
            guard let self else { return }
            self.prefs.displayMode = mode
            self.applyPreferences(save: .immediate)
            self.refreshContent()
        }
        controller.onChangeBackdropStyle = { [weak self] style in
            guard let self else { return }
            self.prefs.backdropStyle = style
            if style != .textOnly && self.prefs.backgroundOpacity <= 0.05 {
                self.prefs.backgroundOpacity = SubtitleStyle.defaultOpacity
            }
            self.applyPreferences(save: .immediate)
        }
        controller.onChangeOpacity = { [weak self] opacity in
            guard let self else { return }
            self.prefs.backgroundOpacity = SubtitlePreferences.clampOpacity(opacity)
            if self.prefs.backdropStyle == .textOnly && self.prefs.backgroundOpacity > 0.02 {
                self.prefs.backdropStyle = .frosted
            }
            self.applyPreferences(save: .debounced)
        }
        controller.onChangeFontSize = { [weak self] size in
            guard let self else { return }
            self.prefs.fontSize = SubtitlePreferences.clampFontSize(size)
            self.applyPreferences(save: .debounced)
        }
        controller.onToggleAutoShowSystem = { [weak self] enabled in
            guard let self else { return }
            self.prefs.autoShowOnSystemAudio = enabled
            self.model?.setSubtitleAutoShowOnSystemAudio(enabled)
            self.applyPreferences(save: .immediate)
        }
        controller.onToggleHideInScreenShare = { [weak self] hidden in
            guard let self else { return }
            self.prefs.hideInScreenShare = hidden
            self.applyPreferences(save: .immediate)
        }
        controller.onToggleClickThrough = { [weak self] locked in
            self?.model?.setSubtitleClickThroughLocked(locked)
        }
        controller.onResetFrame = { [weak self] in
            self?.resetFrameToDefault()
        }

        let pop = NSPopover()
        pop.contentViewController = controller
        pop.behavior = .transient
        pop.animates = true
        pop.appearance = NSAppearance(named: .darkAqua)
        pop.delegate = self

        self.styleController = controller
        self.popover = pop
        canvasView.setPopoverOpen(true)
        pop.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxY)
    }

    // MARK: - Context Menu

    private func makeContextMenu() -> NSMenu {
        let lang = InterfaceLanguageSettings.shared
        let menu = NSMenu()
        menu.autoenablesItems = false

        menu.addItem(Self.submenu(lang.string("显示内容"), SubtitleDisplayMode.allCases.map { mode in
            SubtitleMenuItem(lang.string(mode.titleKey), checked: prefs.displayMode == mode) { [weak self] in
                guard let self else { return }
                self.prefs.displayMode = mode
                self.applyPreferences(save: .immediate)
                self.refreshContent()
            }
        }))

        menu.addItem(Self.submenu(lang.string("背景风格"), SubtitleBackdropStyle.allCases.map { style in
            SubtitleMenuItem(lang.string(style.titleKey), checked: prefs.backdropStyle == style) { [weak self] in
                guard let self else { return }
                self.prefs.backdropStyle = style
                if style != .textOnly && self.prefs.backgroundOpacity <= 0.05 {
                    self.prefs.backgroundOpacity = SubtitleStyle.defaultOpacity
                }
                self.applyPreferences(save: .immediate)
            }
        }))

        menu.addItem(Self.submenu(lang.string("背景不透明度"), [0.0, 0.25, 0.5, 0.75, 0.9, 1.0].map { value in
            SubtitleMenuItem("\(Int((value * 100).rounded()))%", checked: abs(prefs.backgroundOpacity - value) < 0.06) { [weak self] in
                guard let self else { return }
                self.prefs.backgroundOpacity = value
                if self.prefs.backdropStyle == .textOnly && value > 0.02 {
                    self.prefs.backdropStyle = .frosted
                }
                self.applyPreferences(save: .immediate)
            }
        }))

        menu.addItem(Self.submenu(lang.string("字号"), [16, 18, 20, 22, 24, 28, 32, 36, 42].map { size in
            SubtitleMenuItem("\(size) pt", checked: Int(prefs.fontSize.rounded()) == size) { [weak self] in
                guard let self else { return }
                self.prefs.fontSize = Double(size)
                self.applyPreferences(save: .immediate)
            }
        }))

        menu.addItem(.separator())

        menu.addItem(SubtitleMenuItem(
            lang.string("系统声音录制时自动打开"),
            checked: prefs.autoShowOnSystemAudio
        ) { [weak self] in
            guard let self else { return }
            let next = !self.prefs.autoShowOnSystemAudio
            self.prefs.autoShowOnSystemAudio = next
            self.model?.setSubtitleAutoShowOnSystemAudio(next)
            self.applyPreferences(save: .immediate)
        })

        menu.addItem(SubtitleMenuItem(
            lang.string("屏幕共享时隐藏字幕"),
            checked: prefs.hideInScreenShare
        ) { [weak self] in
            guard let self else { return }
            self.prefs.hideInScreenShare.toggle()
            self.applyPreferences(save: .immediate)
        })

        menu.addItem(SubtitleMenuItem(
            lang.string("锁定位置（鼠标穿透）"),
            checked: clickThroughLocked
        ) { [weak self] in
            guard let self else { return }
            self.model?.setSubtitleClickThroughLocked(!self.clickThroughLocked)
        })

        menu.addItem(.separator())
        menu.addItem(SubtitleMenuItem(lang.string("回到默认位置与大小")) { [weak self] in
            self?.resetFrameToDefault()
        })
        menu.addItem(SubtitleMenuItem(lang.string("关闭字幕")) { [weak self] in
            self?.model?.setSubtitleMode(false)
        })
        return menu
    }

    private static func submenu(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        for child in items { submenu.addItem(child) }
        item.submenu = submenu
        return item
    }

    private static func statusColor(for state: String, recording: Bool) -> NSColor {
        switch state {
        case "error": return NSColor(srgbRed: 1.0, green: 0.70, blue: 0.71, alpha: 1)
        case "connecting", "reconnecting", "loading", "warming", "finalizing":
            return NSColor(srgbRed: 0.65, green: 0.82, blue: 0.97, alpha: 1)
        default:
            return recording
                ? NSColor(srgbRed: 1.0, green: 0.66, blue: 0.71, alpha: 1)
                : NSColor(srgbRed: 0.57, green: 0.84, blue: 0.76, alpha: 1)
        }
    }
}

private final class SubtitleMenuItem: NSMenuItem {
    private var handler: (() -> Void)?

    convenience init(_ title: String, checked: Bool = false, handler: @escaping () -> Void) {
        self.init(title: title, action: #selector(run), keyEquivalent: "")
        self.handler = handler
        target = self
        state = checked ? .on : .off
    }

    @objc private func run() { handler?() }
}

// MARK: - Hit-Test-Safe Hover Header Bar

private final class SubtitleHeaderBarView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue >= 0.05 else { return nil }
        return super.hitTest(point)
    }
}

// MARK: - Root Native Canvas View

private final class SubtitleCanvasView: NSView {
    var onCycleDisplayMode: (() -> Void)?
    var onToggleStylePopover: ((NSView) -> Void)?
    var onToggleLock: (() -> Void)?
    var onStopRecording: (() -> Void)?
    var onOpenMainWindow: (() -> Void)?
    var onCloseRequested: (() -> Void)?
    var onFrameCommitted: ((NSRect) -> Void)?
    var menuProvider: (() -> NSMenu)?

    var isResizing: Bool { !activeResizeEdge.isEmpty }

    private var prefs = SubtitlePreferences()
    private var isHovered = false
    private var isPopoverOpen = false
    private var isLocked = false
    private var activeResizeEdge: SubtitleResizeEdge = []
    private var dragStartScreenPoint = NSPoint.zero
    private var dragStartFrame = NSRect.zero
    private var dragStartVisibleFrame: NSRect?
    private var trackingArea: NSTrackingArea?
    private var chromeAnimationGeneration = 0
    private var visualAnimationGeneration = 0
    private var hintAnimationGeneration = 0

    private let cornerRadius: CGFloat = 14
    private let visualEffectView = NSVisualEffectView()
    private let tintView = NSView()
    private let borderView = NSView()
    private let textCanvas = SubtitleTextCanvas()
    private let headerBar = SubtitleHeaderBarView()
    private let statusDot = NSView()
    private let statusLabel = NSTextField(labelWithString: "")
    private let modeButton = NSButton()
    private let styleButton = NSButton()
    private let lockButton = NSButton()
    private let stopButton = NSButton()
    private let mainWindowButton = NSButton()
    private let closeButton = NSButton()
    private let hintPill = NSTextField(labelWithString: "")
    private let resizeGrip = SubtitleResizeGripView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        setupSubviews()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func menu(for event: NSEvent) -> NSMenu? {
        menuProvider?()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func layout() {
        super.layout()
        let full = bounds
        visualEffectView.frame = full
        tintView.frame = full
        borderView.frame = full

        // Keep header controls clear of the 14 pt corner resize zones and 8 pt top edge.
        let headerHeight: CGFloat = 28
        let horizontalInset: CGFloat = 15
        let topInset: CGFloat = 10
        headerBar.frame = NSRect(
            x: horizontalInset,
            y: full.height - headerHeight - topInset,
            width: max(0, full.width - horizontalInset * 2),
            height: headerHeight
        )
        layoutHeaderBar()

        let bottomPadding: CGFloat = 12
        let topTextPadding = SubtitleFrameGeometry.topTextPadding(forPanelHeight: full.height)
        textCanvas.frame = NSRect(
            x: 16,
            y: bottomPadding,
            width: max(40, full.width - 32),
            height: max(24, full.height - topTextPadding - bottomPadding)
        )
        textCanvas.needsDisplay = true

        resizeGrip.frame = NSRect(x: full.width - 18, y: 4, width: 14, height: 14)

        if !hintPill.isHidden {
            hintPill.sizeToFit()
            let pillWidth = min(full.width - 28, hintPill.frame.width + 18)
            let pillHeight: CGFloat = 22
            hintPill.frame = NSRect(
                x: ((full.width - pillWidth) / 2).rounded(),
                y: 8,
                width: pillWidth,
                height: pillHeight
            )
        }
    }

    func refreshLayout() {
        needsLayout = true
        textCanvas.needsDisplay = true
    }

    func applyPreferences(_ prefs: SubtitlePreferences) {
        self.prefs = prefs
        let lang = InterfaceLanguageSettings.shared
        modeButton.title = lang.string(prefs.displayMode.titleKey)
        textCanvas.applyStyle(fontSize: prefs.fontSize, useTextShadow: !prefs.hasVisibleCardBackdrop || prefs.backgroundOpacity < 0.45)
        updateVisualAppearance(animated: false)
        needsLayout = true
    }

    func refreshLocalization() {
        let lang = InterfaceLanguageSettings.shared
        modeButton.title = lang.string(prefs.displayMode.titleKey)
        modeButton.toolTip = lang.string("切换显示内容（双语 / 仅译文 / 仅原文）")
        styleButton.toolTip = lang.string("字幕样式与透明度设置")
        lockButton.toolTip = lang.string("锁定位置（鼠标穿透）")
        stopButton.toolTip = lang.string("停止转写")
        mainWindowButton.toolTip = lang.string("显示主窗口")
        closeButton.toolTip = lang.string("关闭字幕")
        needsLayout = true
    }

    func updateContent(
        snapshot: SubtitleContentSnapshot,
        placeholder: String,
        statusText: String,
        statusColor: NSColor,
        canStop: Bool
    ) {
        statusDot.layer?.backgroundColor = statusColor.cgColor
        statusLabel.stringValue = statusText
        stopButton.isHidden = !canStop
        textCanvas.update(snapshot: snapshot, placeholder: placeholder)
        layoutHeaderBar()
    }

    func setPopoverOpen(_ open: Bool) {
        isPopoverOpen = open
        if open {
            updateHoverChrome(animated: true)
        } else {
            syncHoverAndCursor()
        }
    }

    func setLocked(_ locked: Bool) {
        isLocked = locked
        if locked {
            isHovered = false
            isPopoverOpen = false
            NSCursor.arrow.set()
        }
        updateHoverChrome(animated: true)
    }

    func showHint(_ text: String) {
        hintAnimationGeneration += 1
        hintPill.stringValue = text
        hintPill.isHidden = false
        hintPill.alphaValue = 1
        needsLayout = true
    }

    func hideHint() {
        let gen = hintAnimationGeneration
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.2
            hintPill.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            guard let self, self.hintAnimationGeneration == gen else { return }
            self.hintPill.isHidden = true
        }
    }

    /// Re-evaluates pointer containment, hover chrome, and cursor from the authoritative screen cursor position.
    func syncHoverAndCursor() {
        guard !isLocked, let window else {
            isHovered = false
            NSCursor.arrow.set()
            updateHoverChrome(animated: true)
            return
        }
        let windowPoint = window.convertPoint(fromScreen: NSEvent.mouseLocation)
        let localPoint = convert(windowPoint, from: nil)
        let inside = bounds.contains(localPoint)
        isHovered = inside
        updateHoverChrome(animated: true)
        updateCursor(at: localPoint)
    }

    // MARK: - Mouse Hover, Drag, and 8-Way Resize

    override func mouseEntered(with event: NSEvent) {
        guard !isLocked else { return }
        isHovered = true
        updateHoverChrome(animated: true)
        updateCursor(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        if activeResizeEdge.isEmpty {
            NSCursor.arrow.set()
            updateHoverChrome(animated: true)
        }
    }

    override func mouseMoved(with event: NSEvent) {
        guard !isLocked, activeResizeEdge.isEmpty else { return }
        updateCursor(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseDown(with event: NSEvent) {
        guard !isLocked, let window else { return }
        if event.modifierFlags.contains(.control) {
            if let menu = menu(for: event) {
                NSMenu.popUpContextMenu(menu, with: event, for: self)
            }
            return
        }
        let point = convert(event.locationInWindow, from: nil)
        let edge = SubtitleFrameGeometry.hitTestEdge(point: point, in: bounds)
        if !edge.isEmpty {
            activeResizeEdge = edge
            dragStartScreenPoint = NSEvent.mouseLocation
            dragStartFrame = window.frame
            // Lock starting display visibleFrame so crossing monitors during edge drag never jumps.
            dragStartVisibleFrame = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame
            updateVisualAppearance(animated: false)
            return
        }
        window.performDrag(with: event)
        // `performDrag` runs a modal tracking loop; commit final frame and resync hover/cursor upon return.
        onFrameCommitted?(window.frame)
        syncHoverAndCursor()
    }

    override func mouseDragged(with event: NSEvent) {
        guard !activeResizeEdge.isEmpty, let window else { return }
        let current = NSEvent.mouseLocation
        let delta = CGVector(
            dx: current.x - dragStartScreenPoint.x,
            dy: current.y - dragStartScreenPoint.y
        )
        let nextFrame = SubtitleFrameGeometry.resizedFrame(
            from: dragStartFrame,
            edge: activeResizeEdge,
            delta: delta,
            visibleFrame: dragStartVisibleFrame
        )
        window.setFrame(nextFrame, display: true)
        textCanvas.needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard !activeResizeEdge.isEmpty, let window else { return }
        activeResizeEdge = []
        dragStartVisibleFrame = nil
        onFrameCommitted?(window.frame)
        syncHoverAndCursor()
    }

    private func hitsVisibleHeaderControl(at point: NSPoint) -> Bool {
        guard !headerBar.isHidden, headerBar.alphaValue >= 0.05 else { return false }
        let headerPoint = headerBar.convert(point, from: self)
        guard let hit = headerBar.hitTest(headerPoint) else { return false }
        return hit is NSControl
    }

    private func updateCursor(at point: NSPoint) {
        guard !isLocked, bounds.contains(point) else {
            NSCursor.arrow.set()
            return
        }
        // Check visible header controls FIRST so cursor matches click action with zero mismatch.
        if hitsVisibleHeaderControl(at: point) {
            NSCursor.arrow.set()
            return
        }
        let edge = SubtitleFrameGeometry.hitTestEdge(point: point, in: bounds)
        if !edge.isEmpty {
            Self.cursor(for: edge).set()
            return
        }
        NSCursor.openHand.set()
    }

    private static func cursor(for edge: SubtitleResizeEdge) -> NSCursor {
        if #available(macOS 15.0, *) {
            switch edge {
            case [.left, .top]: return .frameResize(position: .topLeft, directions: .all)
            case [.right, .top]: return .frameResize(position: .topRight, directions: .all)
            case [.left, .bottom]: return .frameResize(position: .bottomLeft, directions: .all)
            case [.right, .bottom]: return .frameResize(position: .bottomRight, directions: .all)
            case .left: return .frameResize(position: .left, directions: .all)
            case .right: return .frameResize(position: .right, directions: .all)
            case .top: return .frameResize(position: .top, directions: .all)
            case .bottom: return .frameResize(position: .bottom, directions: .all)
            default: return .arrow
            }
        }
        if edge == .left || edge == .right { return .resizeLeftRight }
        if edge == .top || edge == .bottom { return .resizeUpDown }
        return .crosshair
    }

    // MARK: - Subviews & Styling

    private func setupSubviews() {
        visualEffectView.material = .hudWindow
        visualEffectView.blendingMode = .behindWindow
        visualEffectView.state = .active
        visualEffectView.wantsLayer = true
        visualEffectView.maskImage = Self.roundedMaskImage(cornerRadius: cornerRadius)
        visualEffectView.appearance = NSAppearance(named: .darkAqua)
        addSubview(visualEffectView)

        tintView.wantsLayer = true
        tintView.layer?.cornerRadius = cornerRadius
        tintView.layer?.masksToBounds = true
        addSubview(tintView)

        borderView.wantsLayer = true
        borderView.layer?.cornerRadius = cornerRadius
        borderView.layer?.borderWidth = 1
        borderView.layer?.backgroundColor = NSColor.clear.cgColor
        addSubview(borderView)

        addSubview(textCanvas)

        headerBar.wantsLayer = true
        headerBar.alphaValue = 0
        headerBar.isHidden = true
        addSubview(headerBar)

        statusDot.wantsLayer = true
        statusDot.layer?.cornerRadius = 3.5
        statusDot.layer?.backgroundColor = NSColor(srgbRed: 0.57, green: 0.84, blue: 0.76, alpha: 1).cgColor
        headerBar.addSubview(statusDot)

        statusLabel.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        statusLabel.textColor = NSColor.white.withAlphaComponent(0.82)
        statusLabel.lineBreakMode = .byTruncatingTail
        headerBar.addSubview(statusLabel)

        configurePillButton(modeButton, action: #selector(handleCycleMode))
        configureIconButton(styleButton, symbol: "slider.horizontal.3", action: #selector(handleStylePopover))
        configureIconButton(lockButton, symbol: "lock.open", action: #selector(handleToggleLock))
        configureIconButton(stopButton, symbol: "stop.fill", tint: NSColor(srgbRed: 1.0, green: 0.56, blue: 0.62, alpha: 1), action: #selector(handleStop))
        configureIconButton(mainWindowButton, symbol: "macwindow", action: #selector(handleMainWindow))
        configureIconButton(closeButton, symbol: "xmark", action: #selector(handleClose))

        for button in [modeButton, styleButton, lockButton, stopButton, mainWindowButton, closeButton] {
            headerBar.addSubview(button)
        }

        resizeGrip.alphaValue = 0
        addSubview(resizeGrip)

        hintPill.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        hintPill.textColor = NSColor.white.withAlphaComponent(0.92)
        hintPill.alignment = .center
        hintPill.wantsLayer = true
        hintPill.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.72).cgColor
        hintPill.layer?.cornerRadius = 11
        hintPill.layer?.masksToBounds = true
        hintPill.isHidden = true
        addSubview(hintPill)

        refreshLocalization()
    }

    private static func roundedMaskImage(cornerRadius: CGFloat) -> NSImage {
        let edge = cornerRadius * 2 + 2
        let size = NSSize(width: edge, height: edge)
        let image = NSImage(size: size, flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: cornerRadius, yRadius: cornerRadius).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: cornerRadius, left: cornerRadius, bottom: cornerRadius, right: cornerRadius)
        image.resizingMode = .stretch
        return image
    }

    private func configurePillButton(_ button: NSButton, action: Selector) {
        button.bezelStyle = .regularSquare
        button.isBordered = false
        button.wantsLayer = true
        button.layer?.cornerRadius = 6
        button.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.14).cgColor
        button.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        button.contentTintColor = NSColor.white.withAlphaComponent(0.95)
        button.lineBreakMode = .byTruncatingTail
        button.target = self
        button.action = action
    }

    private func configureIconButton(
        _ button: NSButton,
        symbol: String,
        tint: NSColor = NSColor.white.withAlphaComponent(0.88),
        action: Selector
    ) {
        button.bezelStyle = .regularSquare
        button.isBordered = false
        button.imagePosition = .imageOnly
        let config = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(config)
        button.contentTintColor = tint
        button.wantsLayer = true
        button.layer?.cornerRadius = 6
        button.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
        button.target = self
        button.action = action
    }

    private func layoutHeaderBar() {
        let width = headerBar.bounds.width
        let height = headerBar.bounds.height
        let iconSize: CGFloat = 22
        let spacing: CGFloat = 5
        var rightX = width

        let iconButtons: [NSButton] = [closeButton, mainWindowButton, stopButton, lockButton, styleButton]
            .filter { !$0.isHidden }
        for button in iconButtons {
            rightX -= iconSize
            button.frame = NSRect(x: max(0, rightX), y: ((height - iconSize) / 2).rounded(), width: iconSize, height: iconSize)
            rightX -= spacing
        }

        modeButton.sizeToFit()
        let maxAllowedModeWidth = max(44, rightX - 18)
        let modeW = min(maxAllowedModeWidth, max(44, modeButton.frame.width + 14))
        rightX -= modeW
        modeButton.frame = NSRect(x: max(14, rightX), y: ((height - iconSize) / 2).rounded(), width: modeW, height: iconSize)
        rightX -= 8

        let dotSize: CGFloat = 7
        statusDot.frame = NSRect(x: 2, y: ((height - dotSize) / 2).rounded(), width: dotSize, height: dotSize)
        let labelX = statusDot.frame.maxX + 6
        let labelW = max(0, rightX - labelX)
        statusLabel.frame = NSRect(x: labelX, y: ((height - 15) / 2).rounded(), width: labelW, height: 15)
        statusLabel.isHidden = labelW < 36
    }

    private func updateHoverChrome(animated: Bool) {
        let showControls = !isLocked && (isHovered || isPopoverOpen || !activeResizeEdge.isEmpty)
        let targetAlpha: CGFloat = showControls ? 1 : 0
        let duration: TimeInterval = animated ? 0.16 : 0
        chromeAnimationGeneration += 1
        let gen = chromeAnimationGeneration

        if showControls {
            headerBar.isHidden = false
        }

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = duration
            headerBar.animator().alphaValue = targetAlpha
            resizeGrip.animator().alphaValue = showControls ? 0.85 : 0
        } completionHandler: { [weak self] in
            guard let self, self.chromeAnimationGeneration == gen else { return }
            if !showControls {
                self.headerBar.isHidden = true
            }
        }
        updateVisualAppearance(animated: animated)
    }

    private func updateVisualAppearance(animated: Bool) {
        let showHoverFrame = !isLocked && (isHovered || isPopoverOpen || !activeResizeEdge.isEmpty)
        let opacity = CGFloat(prefs.backgroundOpacity)
        let darkSlate = NSColor(srgbRed: 0.06, green: 0.09, blue: 0.08, alpha: 1)

        let effectAlpha: CGFloat
        let tintAlpha: CGFloat
        let borderAlpha: CGFloat

        switch prefs.backdropStyle {
        case .frosted:
            if opacity <= 0.02 {
                effectAlpha = 0
                tintAlpha = showHoverFrame ? 0.24 : 0
                borderAlpha = showHoverFrame ? 0.34 : 0
            } else {
                effectAlpha = min(1.0, opacity * 1.15)
                tintAlpha = opacity * 0.58
                borderAlpha = showHoverFrame ? 0.30 : max(0.08, opacity * 0.18)
            }
        case .tinted:
            effectAlpha = 0
            if opacity <= 0.02 {
                tintAlpha = showHoverFrame ? 0.24 : 0
                borderAlpha = showHoverFrame ? 0.34 : 0
            } else {
                tintAlpha = opacity
                borderAlpha = showHoverFrame ? 0.30 : max(0.08, opacity * 0.18)
            }
        case .textOnly:
            effectAlpha = 0
            tintAlpha = showHoverFrame ? 0.24 : 0
            borderAlpha = showHoverFrame ? 0.34 : 0
        }

        visualAnimationGeneration += 1
        let gen = visualAnimationGeneration
        if effectAlpha > 0.005 {
            visualEffectView.isHidden = false
        }

        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.16
                ctx.allowsImplicitAnimation = true
                self.visualEffectView.animator().alphaValue = effectAlpha
                self.tintView.layer?.backgroundColor = darkSlate.withAlphaComponent(tintAlpha).cgColor
                self.borderView.layer?.borderColor = NSColor.white.withAlphaComponent(borderAlpha).cgColor
            } completionHandler: { [weak self] in
                guard let self, self.visualAnimationGeneration == gen else { return }
                self.visualEffectView.isHidden = effectAlpha <= 0.005
            }
        } else {
            visualEffectView.alphaValue = effectAlpha
            visualEffectView.isHidden = effectAlpha <= 0.005
            tintView.layer?.backgroundColor = darkSlate.withAlphaComponent(tintAlpha).cgColor
            borderView.layer?.borderColor = NSColor.white.withAlphaComponent(borderAlpha).cgColor
        }
    }

    // MARK: - Actions

    @objc private func handleCycleMode() { onCycleDisplayMode?() }
    @objc private func handleStylePopover(_ sender: NSButton) { onToggleStylePopover?(sender) }
    @objc private func handleToggleLock() { onToggleLock?() }
    @objc private func handleStop() { onStopRecording?() }
    @objc private func handleMainWindow() { onOpenMainWindow?() }
    @objc private func handleClose() { onCloseRequested?() }
}

// MARK: - Native CoreText Subtitle Renderer

private final class SubtitleTextCanvas: NSView {
    private var snapshot = SubtitleContentSnapshot(previous: nil, current: nil)
    private var placeholder = ""
    private var fontSize: Double = SubtitleStyle.defaultFontSize
    private var useTextShadow = false

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    func update(snapshot: SubtitleContentSnapshot, placeholder: String) {
        guard self.snapshot != snapshot || self.placeholder != placeholder else { return }
        self.snapshot = snapshot
        self.placeholder = placeholder
        needsDisplay = true
    }

    func applyStyle(fontSize: Double, useTextShadow: Bool) {
        guard self.fontSize != fontSize || self.useTextShadow != useTextShadow else { return }
        self.fontSize = fontSize
        self.useTextShadow = useTextShadow
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let width = bounds.width
        let height = bounds.height
        guard width > 20, height > 12 else { return }

        // Slight horizontal safety margin keeps stroked/shadowed glyphs strictly inside bounds.
        let layoutWidth = max(40, width - 8)
        let lines = SubtitleLayout.layoutLines(
            snapshot: snapshot,
            placeholder: placeholder,
            fontSize: fontSize,
            width: layoutWidth,
            availableHeight: height
        )
        guard !lines.isEmpty else { return }

        let blockHeight = SubtitleLayout.blockHeight(of: lines)

        // Bottom-anchor live captions; vertically center idle/empty placeholder.
        var cursorY: CGFloat = snapshot.isEmpty
            ? max(0, (height - blockHeight) / 2)
            : max(0, height - blockHeight)

        for (idx, line) in lines.enumerated() {
            let (color, weight) = style(for: line.role)
            let font = NSFont.systemFont(ofSize: CGFloat(line.fontSize), weight: weight)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: color
            ]
            let attrString = NSAttributedString(string: line.text, attributes: attrs)
            let ctLine = CTLineCreateWithAttributedString(attrString)
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            var leading: CGFloat = 0
            let typographicWidth = CGFloat(CTLineGetTypographicBounds(ctLine, &ascent, &descent, &leading))

            let drawX = max(4, ((width - min(typographicWidth, width - 8)) / 2).rounded())
            let baselineY = cursorY + ((line.lineHeight + ascent - descent) / 2).rounded()

            ctx.saveGState()
            // Flip text matrix back upright inside our flipped NSView so CoreText draws right-side up.
            ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
            ctx.textPosition = CGPoint(x: drawX, y: baselineY)

            if useTextShadow {
                ctx.setShadow(offset: CGSize(width: 0, height: 1.5), blur: 4.5, color: NSColor.black.withAlphaComponent(0.95).cgColor)
                CTLineDraw(ctLine, ctx)
                // Second crisp pass for high legibility over bright backgrounds without stroke width inflation.
                ctx.setShadow(offset: CGSize(width: 0, height: 0), blur: 1.5, color: NSColor.black.withAlphaComponent(0.85).cgColor)
                ctx.textPosition = CGPoint(x: drawX, y: baselineY)
                CTLineDraw(ctLine, ctx)
            } else {
                ctx.setShadow(offset: CGSize(width: 0, height: 0.5), blur: 1.5, color: NSColor.black.withAlphaComponent(0.45).cgColor)
                CTLineDraw(ctLine, ctx)
            }
            ctx.restoreGState()

            cursorY += line.lineHeight
            if idx + 1 < lines.count {
                let next = lines[idx + 1]
                let transitionsEntry = line.role.isPrevious && !next.role.isPrevious
                cursorY += transitionsEntry ? SubtitleLayout.entryGap : SubtitleLayout.lineGap
            }
        }
    }

    private func style(for role: SubtitleLayout.StyledLine.Role) -> (NSColor, NSFont.Weight) {
        let mint = NSColor(srgbRed: 0.57, green: 0.84, blue: 0.76, alpha: 1) // Shengjian dark primary #91D5C3
        switch role {
        case .currentSource:
            return (NSColor(srgbRed: 0.96, green: 0.98, blue: 0.97, alpha: 0.98), .medium)
        case .currentTranslation:
            return (mint, .semibold)
        case .previousSource:
            return (NSColor.white.withAlphaComponent(0.56), .regular)
        case .previousTranslation:
            return (mint.withAlphaComponent(0.62), .medium)
        case .placeholder:
            return (NSColor.white.withAlphaComponent(0.72), .regular)
        }
    }
}

// MARK: - Corner Resize Grip Visual Indicator

private final class SubtitleResizeGripView: NSView {
    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.55).cgColor)
        ctx.setLineWidth(1.2)
        ctx.setLineCap(.round)
        let offsets: [CGFloat] = [3, 7, 11]
        for offset in offsets {
            ctx.move(to: CGPoint(x: bounds.maxX - offset, y: bounds.minY + 1))
            ctx.addLine(to: CGPoint(x: bounds.maxX - 1, y: bounds.minY + offset))
        }
        ctx.strokePath()
    }
}

// MARK: - Native AppKit Style Popover

private final class SubtitleStylePopoverController: NSViewController {
    var onChangeDisplayMode: ((SubtitleDisplayMode) -> Void)?
    var onChangeBackdropStyle: ((SubtitleBackdropStyle) -> Void)?
    var onChangeOpacity: ((Double) -> Void)?
    var onChangeFontSize: ((Double) -> Void)?
    var onToggleAutoShowSystem: ((Bool) -> Void)?
    var onToggleHideInScreenShare: ((Bool) -> Void)?
    var onToggleClickThrough: ((Bool) -> Void)?
    var onResetFrame: (() -> Void)?

    private var prefs: SubtitlePreferences
    private var clickThroughLocked: Bool

    private let popoverWidth: CGFloat = 344
    private let horizontalPadding: CGFloat = 16
    private var contentWidth: CGFloat { popoverWidth - horizontalPadding * 2 }

    private let displayModeLabel = NSTextField(labelWithString: "")
    private let displayModeControl = NSSegmentedControl()
    private let backdropLabel = NSTextField(labelWithString: "")
    private let backdropControl = NSSegmentedControl()
    private let opacityTitleLabel = NSTextField(labelWithString: "")
    private let opacityValueLabel = NSTextField(labelWithString: "")
    private let opacitySlider = NSSlider(value: 78, minValue: 0, maxValue: 100, target: nil, action: nil)
    private let fontSizeTitleLabel = NSTextField(labelWithString: "")
    private let fontSizeValueLabel = NSTextField(labelWithString: "")
    private let fontSizeSlider = NSSlider(value: 22, minValue: SubtitleStyle.minFontSize, maxValue: SubtitleStyle.maxFontSize, target: nil, action: nil)
    private let autoShowCheckbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let hideShareCheckbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let lockCheckbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let lockHintLabel = NSTextField(wrappingLabelWithString: "")
    private let resetButton = NSButton()

    init(prefs: SubtitlePreferences, clickThroughLocked: Bool) {
        self.prefs = prefs
        self.clickThroughLocked = clickThroughLocked
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: popoverWidth, height: 340))
        root.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 14, left: horizontalPadding, bottom: 14, right: horizontalPadding)
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)

        NSLayoutConstraint.activate([
            root.widthAnchor.constraint(equalToConstant: popoverWidth),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            stack.topAnchor.constraint(equalTo: root.topAnchor),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])

        styleSectionLabel(displayModeLabel)
        configureSegmentedControl(displayModeControl, count: SubtitleDisplayMode.allCases.count, action: #selector(handleDisplayModeChanged))

        styleSectionLabel(backdropLabel)
        configureSegmentedControl(backdropControl, count: SubtitleBackdropStyle.allCases.count, action: #selector(handleBackdropChanged))

        styleSectionLabel(opacityTitleLabel)
        styleValueLabel(opacityValueLabel)
        opacitySlider.isContinuous = true
        opacitySlider.target = self
        opacitySlider.action = #selector(handleOpacityChanged)
        opacitySlider.translatesAutoresizingMaskIntoConstraints = false

        styleSectionLabel(fontSizeTitleLabel)
        styleValueLabel(fontSizeValueLabel)
        fontSizeSlider.isContinuous = true
        fontSizeSlider.target = self
        fontSizeSlider.action = #selector(handleFontSizeChanged)
        fontSizeSlider.translatesAutoresizingMaskIntoConstraints = false

        configureWrappingCheckbox(autoShowCheckbox, action: #selector(handleAutoShowChanged))
        configureWrappingCheckbox(hideShareCheckbox, action: #selector(handleHideShareChanged))
        configureWrappingCheckbox(lockCheckbox, action: #selector(handleLockChanged))

        lockHintLabel.font = NSFont.systemFont(ofSize: 10.5)
        lockHintLabel.textColor = NSColor.secondaryLabelColor
        lockHintLabel.lineBreakMode = .byWordWrapping
        lockHintLabel.maximumNumberOfLines = 0
        lockHintLabel.preferredMaxLayoutWidth = contentWidth
        lockHintLabel.translatesAutoresizingMaskIntoConstraints = false

        resetButton.bezelStyle = .rounded
        resetButton.controlSize = .small
        resetButton.target = self
        resetButton.action = #selector(handleReset)

        let opacityHeader = makeHeaderRow(title: opacityTitleLabel, value: opacityValueLabel)
        let fontHeader = makeHeaderRow(title: fontSizeTitleLabel, value: fontSizeValueLabel)

        stack.addArrangedSubview(displayModeLabel)
        stack.addArrangedSubview(displayModeControl)
        stack.addArrangedSubview(backdropLabel)
        stack.addArrangedSubview(backdropControl)
        stack.addArrangedSubview(opacityHeader)
        stack.addArrangedSubview(opacitySlider)
        stack.addArrangedSubview(fontHeader)
        stack.addArrangedSubview(fontSizeSlider)

        let sep1 = NSBox()
        sep1.boxType = .separator
        sep1.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(sep1)

        stack.addArrangedSubview(autoShowCheckbox)
        stack.addArrangedSubview(hideShareCheckbox)
        stack.addArrangedSubview(lockCheckbox)
        stack.addArrangedSubview(lockHintLabel)

        let sep2 = NSBox()
        sep2.boxType = .separator
        sep2.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(sep2)

        stack.addArrangedSubview(resetButton)

        for fullWidthView in [
            displayModeControl, backdropControl, opacityHeader, opacitySlider,
            fontHeader, fontSizeSlider, autoShowCheckbox, hideShareCheckbox,
            lockCheckbox, lockHintLabel, sep1, sep2
        ] as [NSView] {
            fullWidthView.widthAnchor.constraint(equalToConstant: contentWidth).isActive = true
        }

        self.view = root
        refreshLocalization()
        sync(prefs: prefs, clickThroughLocked: clickThroughLocked)
    }

    func refreshLocalization() {
        let lang = InterfaceLanguageSettings.shared
        displayModeLabel.stringValue = lang.string("显示内容")
        for (i, mode) in SubtitleDisplayMode.allCases.enumerated() {
            displayModeControl.setLabel(lang.string(mode.titleKey), forSegment: i)
        }
        backdropLabel.stringValue = lang.string("背景风格")
        for (i, style) in SubtitleBackdropStyle.allCases.enumerated() {
            backdropControl.setLabel(lang.string(style.titleKey), forSegment: i)
        }
        opacityTitleLabel.stringValue = lang.string("背景不透明度")
        fontSizeTitleLabel.stringValue = lang.string("字号")
        autoShowCheckbox.title = lang.string("系统声音录制时自动打开")
        hideShareCheckbox.title = lang.string("屏幕共享时隐藏字幕")
        lockCheckbox.title = lang.string("锁定位置（鼠标穿透）")
        lockHintLabel.stringValue = lang.string("锁定后可从顶部菜单栏一键解锁")
        resetButton.title = lang.string("回到默认位置与大小")
    }

    func sync(prefs: SubtitlePreferences, clickThroughLocked: Bool) {
        self.prefs = prefs
        self.clickThroughLocked = clickThroughLocked
        if let idx = SubtitleDisplayMode.allCases.firstIndex(of: prefs.displayMode) {
            displayModeControl.selectedSegment = idx
        }
        if let idx = SubtitleBackdropStyle.allCases.firstIndex(of: prefs.backdropStyle) {
            backdropControl.selectedSegment = idx
        }
        let opacityPct = (prefs.backgroundOpacity * 100).rounded()
        opacitySlider.doubleValue = opacityPct
        opacityValueLabel.stringValue = "\(Int(opacityPct))%"
        let sizePt = prefs.fontSize.rounded()
        fontSizeSlider.doubleValue = sizePt
        fontSizeValueLabel.stringValue = "\(Int(sizePt)) pt"
        autoShowCheckbox.state = prefs.autoShowOnSystemAudio ? .on : .off
        hideShareCheckbox.state = prefs.hideInScreenShare ? .on : .off
        lockCheckbox.state = clickThroughLocked ? .on : .off
    }

    private func configureSegmentedControl(_ control: NSSegmentedControl, count: Int, action: Selector) {
        control.segmentCount = count
        control.segmentStyle = .rounded
        control.segmentDistribution = .fillProportionally
        control.controlSize = .small
        control.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        control.trackingMode = .selectOne
        control.target = self
        control.action = action
        control.translatesAutoresizingMaskIntoConstraints = false
    }

    private func configureWrappingCheckbox(_ checkbox: NSButton, action: Selector) {
        checkbox.font = NSFont.systemFont(ofSize: 12)
        checkbox.lineBreakMode = .byWordWrapping
        checkbox.cell?.wraps = true
        checkbox.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        checkbox.target = self
        checkbox.action = action
        checkbox.translatesAutoresizingMaskIntoConstraints = false
    }

    private func styleSectionLabel(_ label: NSTextField) {
        label.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        label.textColor = NSColor.labelColor
    }

    private func styleValueLabel(_ label: NSTextField) {
        label.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        label.textColor = NSColor.secondaryLabelColor
        label.alignment = .right
    }

    private func makeHeaderRow(title: NSTextField, value: NSTextField) -> NSStackView {
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let row = NSStackView(views: [title, spacer, value])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.translatesAutoresizingMaskIntoConstraints = false
        return row
    }

    @objc private func handleDisplayModeChanged() {
        let idx = displayModeControl.selectedSegment
        guard SubtitleDisplayMode.allCases.indices.contains(idx) else { return }
        onChangeDisplayMode?(SubtitleDisplayMode.allCases[idx])
    }

    @objc private func handleBackdropChanged() {
        let idx = backdropControl.selectedSegment
        guard SubtitleBackdropStyle.allCases.indices.contains(idx) else { return }
        onChangeBackdropStyle?(SubtitleBackdropStyle.allCases[idx])
    }

    @objc private func handleOpacityChanged() {
        let value = opacitySlider.doubleValue / 100.0
        opacityValueLabel.stringValue = "\(Int(opacitySlider.doubleValue.rounded()))%"
        onChangeOpacity?(value)
    }

    @objc private func handleFontSizeChanged() {
        let size = fontSizeSlider.doubleValue.rounded()
        fontSizeValueLabel.stringValue = "\(Int(size)) pt"
        onChangeFontSize?(size)
    }

    @objc private func handleAutoShowChanged() {
        onToggleAutoShowSystem?(autoShowCheckbox.state == .on)
    }

    @objc private func handleHideShareChanged() {
        onToggleHideInScreenShare?(hideShareCheckbox.state == .on)
    }

    @objc private func handleLockChanged() {
        onToggleClickThrough?(lockCheckbox.state == .on)
    }

    @objc private func handleReset() {
        onResetFrame?()
    }
}
