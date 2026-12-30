import AppKit
import GhosttyKit

@MainActor
final class TerminalWindow: NSWindow {
    /// Origin for `--no-activate` (agent/test) windows: off every screen, so they never show on the
    /// user's desktop or in Mission Control. Control-socket input and `view` screenshots still work.
    static let offscreenOrigin = NSPoint(x: -20000, y: -20000)

    var onHeaderDoubleClick: (() -> Void)?
    var shouldIgnoreHeaderDoubleClick: ((NSPoint) -> Bool)?
    var keepsOffscreen = false

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        keepsOffscreen ? frameRect : super.constrainFrameRect(frameRect, to: screen)
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown,
           event.clickCount == 2,
           event.locationInWindow.y >= contentLayoutRect.maxY,
           !isTrafficLightPoint(event.locationInWindow),
           shouldIgnoreHeaderDoubleClick?(event.locationInWindow) != true {
            onHeaderDoubleClick?()
            return
        }
        super.sendEvent(event)
    }

    private func isTrafficLightPoint(_ windowPoint: NSPoint) -> Bool {
        for type: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
            if let btn = standardWindowButton(type) {
                let rectInWindow = btn.convert(btn.bounds, to: nil)
                if rectInWindow.contains(windowPoint) {
                    return true
                }
            }
        }
        return false
    }
}

/// Subtle light border pinned to the window's frame view (`NSThemeFrame`) so pure-black cTerm
/// windows stay visibly separated from other dark windows and wallpapers.
@MainActor
private final class WindowBorderView: NSView {
    private static let activeColor = NSColor(white: 1.0, alpha: 0.18).cgColor
    private static let inactiveColor = NSColor(white: 1.0, alpha: 0.12).cgColor

    var isWindowActive = true {
        didSet {
            guard isWindowActive != oldValue else { return }
            needsDisplay = true
        }
    }

    override var wantsUpdateLayer: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        autoresizingMask = [.width, .height]
        layer?.cornerCurve = .continuous
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        updateCornerRadius()
    }

    override func updateLayer() {
        updateCornerRadius()
        let scale = max(
            window?.screen?.backingScaleFactor
                ?? NSScreen.main?.backingScaleFactor
                ?? window?.backingScaleFactor
                ?? 2.0,
            1.0
        )
        layer?.borderWidth = 1.0 / scale
        layer?.borderColor = isWindowActive ? Self.activeColor : Self.inactiveColor
    }

    private func updateCornerRadius() {
        let radius = Self.resolvedCornerRadius(for: superview)
        if layer?.cornerRadius != radius {
            layer?.cornerRadius = radius
        }
    }

    private static func resolvedCornerRadius(for frameView: NSView?) -> CGFloat {
        if let radius = frameView?.layer?.cornerRadius, radius > 0 {
            return radius
        }
        if let frameView {
            let selector = Selector(("_cornerRadius"))
            if frameView.responds(to: selector),
               let number = frameView.value(forKey: "_cornerRadius") as? NSNumber,
               number.doubleValue > 0 {
                return CGFloat(number.doubleValue)
            }
        }
        if #available(macOS 26.0, *) {
            return 16.0
        }
        return 10.0
    }
}

/// Translucent black wash over the pane area of a non-key window. Ignores hits so clicks still
/// reach (and focus) the panes underneath.
@MainActor
private final class InactiveWindowDimmingView: NSView {
    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = NSColor(white: 0, alpha: 0.22).cgColor
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// In-window placeholder shown when another client displaces this session.
@MainActor
private final class DisplacedSessionView: NSView {
    private let messageLabel: NSTextField
    private let reattachButton: NSButton
    private let onReattach: () -> Void

    init(message: String, onReattach: @escaping () -> Void) {
        self.onReattach = onReattach
        messageLabel = NSTextField(wrappingLabelWithString: message)
        messageLabel.font = .systemFont(ofSize: 14, weight: .regular)
        messageLabel.textColor = NSColor(white: 0.78, alpha: 1.0)
        messageLabel.alignment = .center
        messageLabel.maximumNumberOfLines = 0
        messageLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        reattachButton = NSButton(title: "Reattach", target: nil, action: nil)
        reattachButton.bezelStyle = .rounded
        reattachButton.controlSize = .large
        reattachButton.keyEquivalent = "\r"
        reattachButton.identifier = NSUserInterfaceItemIdentifier("displaced.reattach")

        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor

        reattachButton.target = self
        reattachButton.action = #selector(reattachClicked)

        let stack = NSStackView(views: [messageLabel, reattachButton])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 32),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -32),
            stack.widthAnchor.constraint(lessThanOrEqualToConstant: 420),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func setReattaching(_ reattaching: Bool) {
        reattachButton.isEnabled = !reattaching
        reattachButton.title = reattaching ? "Reattaching…" : "Reattach"
    }

    @objc private func reattachClicked(_ sender: Any?) {
        setReattaching(true)
        onReattach()
    }
}

/// Hosts mounted tab root views inside `TabHostView`s using manual frame sizing for
/// the active tab only, so switching tabs is an O(1) `CALayer.isHidden` flip and
/// resizing the window never lays out inactive tabs.
@MainActor
private final class TabContainerView: NSView {
    weak var activeHostView: TabHostView?

    override func layout() {
        super.layout()
        if let activeHostView, activeHostView.frame != bounds {
            activeHostView.frame = bounds
        }
    }
}

@MainActor
final class TerminalWindowController: NSWindowController, NSWindowDelegate, NSMenuItemValidation {
    @MainActor
    final class TerminalTab {
        let id: MuxTabID
        let paneTree: PaneTree<GhosttySurfaceView>
        weak var focusedSurface: GhosttySurfaceView?
        var autoTitle: String
        var customTitle: String?
        var title: String { customTitle ?? autoTitle }

        init(id: MuxTabID = MuxTabID(), surface: GhosttySurfaceView) {
            self.id = id
            paneTree = PaneTree(root: surface)
            focusedSurface = surface
            autoTitle = surface.displayTitle
        }

        init(id: MuxTabID, paneTree: PaneTree<GhosttySurfaceView>, focused: GhosttySurfaceView?, title: String?) {
            self.id = id
            self.paneTree = paneTree
            focusedSurface = focused
            customTitle = title
            autoTitle = focused?.displayTitle ?? "Terminal"
        }
    }

    let muxWindowID: MuxWindowID
    /// Global-hotkey quick omp window: one omp pane, no tab bar, no new tabs, splits, or forks.
    let isQuickOmp: Bool
    unowned let session: MuxWorkspaceSession
    let runtime: GhosttyRuntime
    private(set) var tabs: [TerminalTab]
    private(set) var selectedTabIndex: Int = 0

    private let rootViewController: NSViewController
    private let paneContainerController: NSViewController
    private let tabContainerView: TabContainerView
    private let tabBarView: TabBarView
    private let tabBarAccessory: TabBarAccessoryViewController
    private let topSeparator: NSView

    private func formattedWindowTitle(_ title: String) -> String {
        session.formattedWindowTitle(title, isQuickOmp: isQuickOmp)
    }

    func refreshServerLabel() {
        let serverLabel = session.serverLabel
        tabBarView.serverName = serverLabel?.text
        tabBarView.serverToolTip = serverLabel?.toolTip
        tabBarView.serverRoute = session.muxClient.route
        tabBarView.serverNeedsUpdate = session.anyServerOutdated
        applyServerTint()
        refreshTabBar()
    }

    /// Tints the tab bar and title strip (behind and between tabs) with the remote host's color.
    private func applyServerTint() {
        let tint = session.remoteHost.map(TabBarPalette.tint(forHost:))
        tabBarView.serverTint = tint
        rootViewController.view.layer?.backgroundColor = TabBarPalette.barBackground(tint: tint)
        topSeparator.layer?.backgroundColor = TabBarPalette.contentSeparator(tint: tint)
    }

    var controlTabBarView: TabBarView { tabBarView }
    var controlPaneContainerView: NSView { paneContainerController.view }


    private static var nextCreationOrder = 0
    /// Stable window number source for cmd+1…9.
    let creationOrder: Int

    /// cmd+1…9 window number overlaid large in the window center while cmd alone is held; `nil` hides it.
    var windowNumberHint: Int? {
        didSet {
            guard windowNumberHint != oldValue else { return }
            windowNumberBadge.setNumber(windowNumberHint)
        }
    }
    private let windowNumberBadge = WindowNumberBadgeView()
    /// Dims the pane area while the window is not key, so the focused window stands out.
    private let inactiveWindowDimmingView = InactiveWindowDimmingView()
    /// Lighter outer hairline so dark windows stay separated from other dark backgrounds.
    private let windowBorderView = WindowBorderView(frame: .zero)

    private var shortcutHintMonitor: Any?
    private var shortcutHintTimer: Timer?
    private static let shortcutHintDelay: TimeInterval = 0.5

    private var focusDwellTimer: Timer?
    private var focusDwellSurfaceID: UUID?
    private static let focusDwellSeconds: TimeInterval = 1.0
    private var baseTrafficLightOrigin: [NSWindow.ButtonType: NSPoint] = [:]
    private var trafficLightObservers: [NSObjectProtocol] = []
    private var adjustingTrafficLights = false
    private var isMountingTab = false
    private var preMaximizeWindowFrame: NSRect?
    private var tabHostViews: [ObjectIdentifier: TabHostView] = [:]
    private weak var lastActiveTab: TerminalTab?
    private var displacedView: DisplacedSessionView?

    var isDisplaced: Bool { displacedView != nil }


    var selectedTab: TerminalTab { tabs[selectedTabIndex] }

    var canMutatePanes: Bool {
        session.structuralMutationEnabled
            && !tabs.isEmpty
            && selectedTab.focusedSurface != nil
    }

    convenience init(
        runtime: GhosttyRuntime,
        session: MuxWorkspaceSession,
        initialContext: ghostty_surface_context_e,
        isQuickOmp: Bool = false
    ) throws {
        let surface = try GhosttySurfaceView(
            runtime: runtime,
            muxClient: session.muxClient,
            paneID: MuxPaneID()
        )
        self.init(
            runtime: runtime, session: session,
            existingTab: TerminalTab(surface: surface), windowOrigin: nil,
            isQuickOmp: isQuickOmp
        )
    }

    init(
        runtime: GhosttyRuntime,
        session: MuxWorkspaceSession,
        existingTab initialTab: TerminalTab,
        windowOrigin: NSPoint?,
        muxWindowID: MuxWindowID = MuxWindowID(),
        isQuickOmp: Bool = false
    ) {
        self.runtime = runtime
        self.session = session
        self.muxWindowID = muxWindowID
        self.isQuickOmp = isQuickOmp
        Self.nextCreationOrder += 1
        creationOrder = Self.nextCreationOrder
        tabs = [initialTab]

        let initialSize = isQuickOmp ? QuickOmp.windowSize : NSSize(width: 920, height: 620)
        let rootViewController = NSViewController()
        let rootView = NSView(frame: NSRect(origin: .zero, size: initialSize))
        rootView.wantsLayer = true
        rootView.layer?.backgroundColor = NSColor.black.cgColor
        rootViewController.view = rootView
        self.rootViewController = rootViewController

        let paneContainerController = NSViewController()
        let tabContainerView = TabContainerView(frame: NSRect(origin: .zero, size: initialSize))
        paneContainerController.view = tabContainerView
        self.paneContainerController = paneContainerController
        self.tabContainerView = tabContainerView

        let tabBarView = TabBarView(frame: NSRect(x: 0, y: 0, width: TabBarView.maxTabWidth, height: 28))
        let serverLabel = session.serverLabel
        tabBarView.serverName = serverLabel?.text
        tabBarView.serverToolTip = serverLabel?.toolTip
        tabBarView.serverRoute = session.muxClient.route
        tabBarView.serverNeedsUpdate = session.anyServerOutdated
        tabBarView.serverTint = session.remoteHost.map(TabBarPalette.tint(forHost:))
        self.tabBarView = tabBarView
        self.tabBarAccessory = TabBarAccessoryViewController(tabBarView: tabBarView)

        let noActivate = session.appDelegate.noActivate
        let window: NSWindow
        if isQuickOmp {
            let quickWindow = QuickOmpWindow(
                contentRect: NSRect(origin: .zero, size: initialSize),
                styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            quickWindow.keepsOffscreen = noActivate
            window = quickWindow
        } else {
            let terminalWindow = TerminalWindow(
                contentRect: NSRect(origin: .zero, size: initialSize),
                styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            terminalWindow.keepsOffscreen = noActivate
            window = terminalWindow
        }
        window.appearance = NSAppearance(named: .darkAqua)
        window.title = session.formattedWindowTitle(initialTab.title, isQuickOmp: isQuickOmp)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.backgroundColor = .black
        window.tabbingMode = .disallowed
        window.isRestorable = false
        window.minSize = NSSize(width: 360, height: 240)
        window.contentViewController = rootViewController
        window.setContentSize(initialSize)
        if noActivate {
            window.setFrameOrigin(TerminalWindow.offscreenOrigin)
        } else if let windowOrigin {
            window.setFrameOrigin(windowOrigin)
        } else if let visibleFrame = (NSApp.keyWindow?.screen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame {
            let frameSize = window.frame.size
            let origin = NSPoint(
                x: floor(visibleFrame.midX - frameSize.width / 2),
                y: floor(visibleFrame.midY - frameSize.height / 2)
            )
            window.setFrameOrigin(origin)
        } else {
            window.center()
        }
        window.setFrameAutosaveName("")
        // `--no-activate` (agent/test) windows: let real clicks and scrolls pass through so they can
        // never activate the app or land in it. Control-socket input is delivered with `sendEvent`
        // and is unaffected.
        window.ignoresMouseEvents = session.appDelegate.noActivate
        let titlebarHeightSpacer = NSTitlebarAccessoryViewController()
        titlebarHeightSpacer.layoutAttribute = .bottom
        titlebarHeightSpacer.automaticallyAdjustsSize = false
        titlebarHeightSpacer.view = NSView(frame: NSRect(x: 0, y: 0, width: initialSize.width, height: 1))
        window.addTitlebarAccessoryViewController(titlebarHeightSpacer)
        let quickOmpButtons = isQuickOmp ? Self.makeQuickOmpButtons() : []
        if !quickOmpButtons.isEmpty {
            let accessory = NSTitlebarAccessoryViewController()
            accessory.layoutAttribute = .trailing
            let height = max(28, quickOmpButtons.map(\.frame.height).max() ?? 0)
            let container = NSView()
            var x: CGFloat = 0
            for button in quickOmpButtons {
                button.setFrameOrigin(NSPoint(x: x, y: floor((height - button.frame.height) / 2)))
                container.addSubview(button)
                x += button.frame.width + 12
            }
            container.frame = NSRect(x: 0, y: 0, width: x, height: height)
            accessory.view = container
            window.addTitlebarAccessoryViewController(accessory)
        } else {
            window.addTitlebarAccessoryViewController(tabBarAccessory)
        }
        let topSeparator = NSView()
        topSeparator.wantsLayer = true
        topSeparator.translatesAutoresizingMaskIntoConstraints = false
        self.topSeparator = topSeparator
        rootView.addSubview(topSeparator)

        rootViewController.addChild(paneContainerController)
        paneContainerController.view.translatesAutoresizingMaskIntoConstraints = false
        rootView.addSubview(paneContainerController.view)
        inactiveWindowDimmingView.translatesAutoresizingMaskIntoConstraints = false
        inactiveWindowDimmingView.wantsLayer = true
        inactiveWindowDimmingView.isHidden = session.appDelegate.noActivate
        rootView.addSubview(inactiveWindowDimmingView)
        rootView.addSubview(windowNumberBadge)
        NSLayoutConstraint.activate([
            inactiveWindowDimmingView.topAnchor.constraint(equalTo: paneContainerController.view.topAnchor),
            inactiveWindowDimmingView.leadingAnchor.constraint(equalTo: paneContainerController.view.leadingAnchor),
            inactiveWindowDimmingView.trailingAnchor.constraint(equalTo: paneContainerController.view.trailingAnchor),
            inactiveWindowDimmingView.bottomAnchor.constraint(equalTo: paneContainerController.view.bottomAnchor),
            windowNumberBadge.centerXAnchor.constraint(equalTo: paneContainerController.view.centerXAnchor),
            windowNumberBadge.centerYAnchor.constraint(equalTo: paneContainerController.view.centerYAnchor),
        ])

        if let contentGuide = window.contentLayoutGuide as? NSLayoutGuide {
            NSLayoutConstraint.activate([
                topSeparator.topAnchor.constraint(equalTo: contentGuide.topAnchor),
                topSeparator.leadingAnchor.constraint(equalTo: contentGuide.leadingAnchor),
                topSeparator.trailingAnchor.constraint(equalTo: contentGuide.trailingAnchor),
                topSeparator.heightAnchor.constraint(equalToConstant: 1),
                paneContainerController.view.topAnchor.constraint(equalTo: topSeparator.bottomAnchor),
                paneContainerController.view.leadingAnchor.constraint(equalTo: contentGuide.leadingAnchor),
                paneContainerController.view.trailingAnchor.constraint(equalTo: contentGuide.trailingAnchor),
                paneContainerController.view.bottomAnchor.constraint(equalTo: contentGuide.bottomAnchor),
            ])
        } else {
            NSLayoutConstraint.activate([
                topSeparator.topAnchor.constraint(equalTo: rootView.topAnchor),
                topSeparator.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
                topSeparator.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
                topSeparator.heightAnchor.constraint(equalToConstant: 1),
                paneContainerController.view.topAnchor.constraint(equalTo: topSeparator.bottomAnchor),
                paneContainerController.view.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
                paneContainerController.view.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
                paneContainerController.view.bottomAnchor.constraint(equalTo: rootView.bottomAnchor),
            ])
        }

        super.init(window: window)
        applyServerTint()
        if let terminalWindow = window as? TerminalWindow {
            terminalWindow.shouldIgnoreHeaderDoubleClick = { [weak tabBarView] point in
                tabBarView?.containsTab(atWindowPoint: point) == true
            }
            terminalWindow.onHeaderDoubleClick = { [weak self] in
                self?.toggleMaximizeWindowToVisibleFrame()
            }
        }
        if let quickWindow = window as? QuickOmpWindow {
            quickWindow.onEscape = { [weak self] in self?.hideQuickOmpOnEscape() ?? false }
        }
        for button in quickOmpButtons {
            button.target = self
        }
        tabBarView.onSelectTab = { [weak self] index in
            self?.selectTab(at: index)
        }
        tabBarView.onCloseTab = { [weak self] index in
            self?.closeTab(at: index)
        }
        tabBarView.onMoveTab = { [weak self] from, to in
            self?.moveTab(from: from, to: to)
        }
        tabBarView.onDragUpdate = { [weak self] _, screenPoint in
            guard let self else { return }
            self.session.updateTabDrag(from: self, screenPoint: screenPoint)
        }
        tabBarView.onDragEnd = { [weak self] index, screenPoint, detached in
            guard let self else { return }
            self.session.finishTabDrag(from: self, tabIndex: index, screenPoint: screenPoint, detached: detached)
        }
        for surface in initialTab.paneTree.leaves {
            surface.owner = self
            attachTspOverlay(to: surface, in: initialTab.paneTree)
        }
        installPaneRoot()
        window.delegate = self
        window.layoutIfNeeded()
        installWindowBorder()
        installTrafficLightObservers()
        installShortcutHintMonitor()
        adjustTrafficLights()
        refreshTabBar()
    }

    private func installWindowBorder() {
        guard let frameView = window?.contentView?.superview else { return }
        windowBorderView.frame = frameView.bounds
        frameView.addSubview(windowBorderView, positioned: .above, relativeTo: nil)
        updateWindowBorder()
    }

    private func updateWindowBorder() {
        guard let window else { return }
        let isFullScreen = window.styleMask.contains(.fullScreen)
        windowBorderView.isHidden = isFullScreen
        windowBorderView.isWindowActive = isEffectivelyActiveWindow
        if !isFullScreen,
           let frameView = window.contentView?.superview,
           windowBorderView.superview === frameView,
           frameView.subviews.last !== windowBorderView {
            frameView.addSubview(windowBorderView, positioned: .above, relativeTo: nil)
        }
    }

    /// Reveals tab numbers after cmd+option alone is held for `shortcutHintDelay`; a key chord cancels the pending reveal.
    private func installShortcutHintMonitor() {
        shortcutHintMonitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { [weak self] event in
            MainActor.assumeIsolated { self?.handleShortcutHintEvent(event) }
            return event
        }
    }

    private func handleShortcutHintEvent(_ event: NSEvent) {
        guard event.window === window else {
            hideShortcutHints()
            return
        }
        if event.type == .keyDown {
            shortcutHintTimer?.invalidate()
            shortcutHintTimer = nil
            return
        }
        guard event.modifierFlags.intersection([.command, .shift, .option, .control]) == [.command, .option] else {
            hideShortcutHints()
            return
        }
        guard shortcutHintTimer == nil, !tabBarView.showsShortcutHints else { return }
        shortcutHintTimer = Timer.scheduledTimer(withTimeInterval: Self.shortcutHintDelay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.shortcutHintTimer = nil
                self.tabBarView.showsShortcutHints = true
            }
        }
    }

    private func hideShortcutHints() {
        shortcutHintTimer?.invalidate()
        shortcutHintTimer = nil
        tabBarView.showsShortcutHints = false
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    // MARK: - Quick omp window

    private static func makeQuickOmpButtons() -> [NSButton] {
        [
            makeQuickOmpButton(
                title: "New", symbol: "plus", toolTip: "Start a new omp session",
                action: #selector(newQuickOmpSession(_:))
            ),
            makeQuickOmpButton(
                title: "History", symbol: "clock.arrow.circlepath", toolTip: "Resume a previous omp session",
                action: #selector(showQuickOmpHistory(_:))
            ),
        ]
    }

    private static func makeQuickOmpButton(title: String, symbol: String, toolTip: String, action: Selector) -> NSButton {
        let button = NSButton(title: title, target: nil, action: action)
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        button.imagePosition = .imageLeading
        button.isBordered = false
        button.contentTintColor = .secondaryLabelColor
        button.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        button.toolTip = toolTip
        button.sizeToFit()
        return button
    }

    @objc func newQuickOmpSession(_ sender: Any?) {
        replaceQuickOmpSession(resume: false)
    }

    @objc func showQuickOmpHistory(_ sender: Any?) {
        replaceQuickOmpSession(resume: true)
    }

    /// Replaces the quick window's pane (ending its omp) with a fresh one running `omp`, or
    /// `omp -r` (the session picker) when `resume` is true.
    func replaceQuickOmpSession(resume: Bool) {
        guard isQuickOmp, session.structuralMutationEnabled,
              let oldTabID = tabs.first?.id,
              structuralProposal() != nil else { return }
        let paneID = MuxPaneID()
        let tabID = MuxTabID()
        do {
            let surface = try makeSurface(context: GHOSTTY_SURFACE_CONTEXT_WINDOW, paneID: paneID)
            surface.queueInitialInput(QuickOmp.launchCommand(resume: resume))
            session.proposeStructuralChange(proposal: { [weak self] in
                guard var (workspace, windowIndex) = self?.structuralProposal() else { return nil }
                workspace.windows[windowIndex].tabs = [MuxTabManifest(
                    id: tabID,
                    customTitle: nil,
                    root: .pane(paneID),
                    focusedPaneID: paneID,
                    zoomedPaneID: nil
                )]
                workspace.windows[windowIndex].selectedTabID = tabID
                return workspace
            }) { [weak self, surface] _ in
                guard let self else {
                    surface.shutdown()
                    return
                }
                let tab = TerminalTab(id: tabID, surface: surface)
                self.attachTspOverlay(to: surface, in: tab.paneTree)
                self.tabs.append(tab)
                self.selectTab(at: self.tabs.count - 1)
                self.applyCloseTab(id: oldTabID)
                self.focusInitialSurface()
            } reject: { [surface] in
                surface.owner = nil
                surface.shutdown()
            }
        } catch {
            presentSurfaceError(error)
        }
    }

    /// Hotkey: hides the quick window when it is showing and focused, else shows and focuses it.
    func toggleQuickOmpVisibility() {
        guard let window else { return }
        if window.isVisible && isEffectivelyActiveWindow {
            hideQuickOmp()
        } else {
            showQuickOmp()
        }
    }

    func showQuickOmp() {
        orderWindowRespectingNoActivate(activateApp: true)
        focusInitialSurface()
    }

    private func hideQuickOmp() {
        window?.orderOut(nil)
        synchronizeSurfaceState()
    }

    /// Escape first closes an enlarged image; otherwise it hides the quick window only when omp
    /// would ignore it: empty composer, nothing open on top (pickers, menus, find), and no running
    /// or blocked agent turn.
    private func hideQuickOmpOnEscape() -> Bool {
        guard !tabs.isEmpty else { return false }
        let tab = selectedTab
        if let viewer = tab.focusedSurface?.tspOverlayView?.imageViewer {
            viewer.onDismiss?()
            return true
        }
        if let surface = tab.focusedSurface {
            if tab.paneTree.isSearchVisible(for: surface) { return false }
            switch surface.attentionTracker.currentState {
            case .working, .waiting: return false
            case .idle, .finished, .failed: break
            }
            let tspSession = surface.tspSession
            if tspSession.hasCaretAnchoredOverlay || tspSession.hasModalLayerOverlay { return false }
            if let editor = surface.tspOverlayView?.nativeEditorView,
               !editor.string.isEmpty || editor.hasMarkedText() {
                return false
            }
        }
        hideQuickOmp()
        return true
    }

    private func makeSurface(
        context: ghostty_surface_context_e,
        paneID: MuxPaneID = MuxPaneID()
    ) throws -> GhosttySurfaceView {
        let surface = try GhosttySurfaceView(
            runtime: runtime,
            muxClient: session.muxClient,
            paneID: paneID
        )
        surface.owner = self
        return surface
    }

    private func structuralProposal(forTabID tabID: MuxTabID? = nil) -> (MuxWorkspaceManifest, Int)? {
        var workspace = session.authoritativeWorkspaceManifest
        let index: Int?
        if let tabID {
            index = workspace.windows.firstIndex(where: { $0.tabs.contains { $0.id == tabID } })
        } else {
            index = workspace.windows.firstIndex(where: { $0.id == muxWindowID })
                ?? (session.isSingleWindow ? workspace.windows.indices.first : nil)
        }
        guard let index else { return nil }
        if !session.isSingleWindow || workspace.windows.count <= 1 {
            guard let current = manifest() else { return nil }
            workspace.windows[index] = current
        }
        return (workspace, index)
    }

    convenience init(
        runtime: GhosttyRuntime,
        session: MuxWorkspaceSession,
        manifest: MuxWindowManifest,
        reusableSurfaces: [MuxPaneID: GhosttySurfaceView] = [:]
    ) throws {
        var surfaces: [MuxPaneID: GhosttySurfaceView] = [:]
        for paneID in manifest.tabs.flatMap({ $0.root.paneIDs }) {
            if let existing = reusableSurfaces[paneID] {
                existing.removeFromSuperview()
                existing.tspOverlayView?.removeFromSuperview()
                surfaces[paneID] = existing
            } else {
                surfaces[paneID] = try GhosttySurfaceView(
                    runtime: runtime, muxClient: session.muxClient, paneID: paneID
                )
            }
        }
        let tabs = manifest.tabs.map { Self.buildTab(from: $0, surfaces: surfaces) }
        guard let first = tabs.first else { throw GhosttySurfaceView.SurfaceError.allocationFailed }
        self.init(
            runtime: runtime, session: session, existingTab: first,
            windowOrigin: NSPoint(x: manifest.frame.x, y: manifest.frame.y),
            muxWindowID: manifest.id,
            isQuickOmp: manifest.isQuickOmp == true
        )
        self.tabs = tabs
        self.selectedTabIndex = max(0, tabs.firstIndex { $0.id == manifest.selectedTabID } ?? 0)
        for (tab, tabManifest) in zip(tabs, manifest.tabs) {
            self.configureTab(tab, manifest: tabManifest, surfaces: surfaces)
        }
        if let window = self.window {
            window.setFrame(
                NSRect(x: manifest.frame.x, y: manifest.frame.y, width: manifest.frame.width, height: manifest.frame.height),
                display: false
            )
        }
        self.mountSelectedTab()
    }

    func addNewTab() {
        guard !isQuickOmp, session.structuralMutationEnabled,
              structuralProposal() != nil else { return }
        let paneID = MuxPaneID()
        let tabID = MuxTabID()
        do {
            let surface = try makeSurface(context: GHOSTTY_SURFACE_CONTEXT_TAB, paneID: paneID)
            session.proposeStructuralChange(proposal: { [weak self] in
                guard let self, var (workspace, windowIndex) = self.structuralProposal() else { return nil }
                workspace.windows[windowIndex].tabs.append(MuxTabManifest(
                    id: tabID,
                    customTitle: nil,
                    root: .pane(paneID),
                    focusedPaneID: paneID,
                    zoomedPaneID: nil
                ))
                workspace.windows[windowIndex].selectedTabID = tabID
                return workspace
            }) { [weak self, surface] _ in
                guard let self else {
                    surface.shutdown()
                    return
                }
                let tab = TerminalTab(id: tabID, surface: surface)
                self.attachTspOverlay(to: surface, in: tab.paneTree)
                self.tabs.append(tab)
                self.selectTab(at: self.tabs.count - 1)
            } reject: { [surface] in
                surface.owner = nil
                surface.shutdown()
            }
        } catch {
            presentSurfaceError(error)
        }
    }

    func selectTab(at index: Int) {
        guard tabs.indices.contains(index) else { return }
        if index == selectedTabIndex,
           let root = tabs[index].paneTree.rootViewController,
           let host = tabHostViews[ObjectIdentifier(root)],
           tabContainerView.activeHostView === host,
           host.isTabActive {
            return
        }
        selectedTabIndex = index
        mountSelectedTab()
        publishLayout()
    }

    func closeTab(at index: Int) {
        guard session.structuralMutationEnabled,
              tabs.indices.contains(index),
              structuralProposal() != nil else { return }
        let tabID = tabs[index].id
        session.proposeStructuralChange(proposal: { [weak self] in
            guard let self,
                  var (workspace, windowIndex) = self.structuralProposal(forTabID: tabID),
                  let tabIdx = workspace.windows[windowIndex].tabs.firstIndex(where: { $0.id == tabID }) else { return nil }
            workspace.windows[windowIndex].tabs.remove(at: tabIdx)
            if workspace.windows[windowIndex].tabs.isEmpty {
                workspace.windows.remove(at: windowIndex)
            } else if workspace.windows[windowIndex].selectedTabID == tabID {
                workspace.windows[windowIndex].selectedTabID =
                    workspace.windows[windowIndex].tabs[min(tabIdx, workspace.windows[windowIndex].tabs.count - 1)].id
            }
            return workspace
        }) { [weak self] _ in
            self?.applyCloseTab(id: tabID)
        }
    }

    private func applyCloseTab(id: MuxTabID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        let tab = tabs[index]
        unmountPaneRoot(tab.paneTree.rootViewController)
        if lastActiveTab === tab { lastActiveTab = nil }
        for surface in tab.paneTree.leaves {
            session.withdrawNotification(surfaceID: surface.id)
            surface.cancelPendingClipboardRequest()
            surface.owner = nil
            surface.shutdown()
        }
        tab.focusedSurface = nil
        let wasSelected = index == selectedTabIndex
        tabs.remove(at: index)

        if tabs.isEmpty {
            window?.close()
            return
        }
        if wasSelected {
            selectedTabIndex = min(index, tabs.count - 1)
            mountSelectedTab()
        } else {
            if index < selectedTabIndex { selectedTabIndex -= 1 }
            refreshTabBar()
            session.updateDockBadge()
        }
        publishLayout()
    }

    func moveTab(from sourceIndex: Int, to destinationIndex: Int) {
        guard session.structuralMutationEnabled,
              tabs.indices.contains(sourceIndex),
              tabs.indices.contains(destinationIndex),
              sourceIndex != destinationIndex else { return }
        let moved = tabs.remove(at: sourceIndex)
        tabs.insert(moved, at: destinationIndex)
        selectedTabIndex = destinationIndex
        refreshTabBar()
        publishLayout()
    }

    func detachTab(id: MuxTabID) -> TerminalTab? {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return nil }
        let wasSelected = index == selectedTabIndex
        let tab = tabs.remove(at: index)
        unmountPaneRoot(tab.paneTree.rootViewController)
        if lastActiveTab === tab { lastActiveTab = nil }

        if !tabs.isEmpty {
            if wasSelected {
                selectedTabIndex = min(index, tabs.count - 1)
                mountSelectedTab()
            } else {
                if index < selectedTabIndex {
                    selectedTabIndex -= 1
                }
                refreshTabBar()
            }
        }
        publishLayout()
        return tab
    }

    func insertExistingTab(_ tab: TerminalTab, at index: Int) {
        let clamped = max(0, min(tabs.count, index))
        for surface in tab.paneTree.leaves {
            surface.owner = self
        }
        tabs.insert(tab, at: clamped)
        selectedTabIndex = clamped
        mountSelectedTab()
        orderWindowRespectingNoActivate()
        publishLayout()
    }

    func dropInsertionIndex(at screenPoint: NSPoint) -> Int? {
        guard let window, window.isVisible else { return nil }
        let frame = window.frame
        guard screenPoint.x >= frame.minX,
              screenPoint.x <= frame.maxX,
              screenPoint.y >= frame.maxY - 44,
              screenPoint.y <= frame.maxY + 12 else { return nil }
        return tabBarView.insertionIndex(for: screenPoint)
    }

    func setDropIndicator(at index: Int?) {
        tabBarView.setDropIndicator(at: index)
    }

    @IBAction func selectPreviousTab(_ sender: Any?) {
        guard tabs.count > 1 else { return }
        selectTab(at: (selectedTabIndex - 1 + tabs.count) % tabs.count)
    }

    @IBAction func selectNextTab(_ sender: Any?) {
        guard tabs.count > 1 else { return }
        selectTab(at: (selectedTabIndex + 1) % tabs.count)
    }

    /// Menu items tagged 1…9: cmd+option+1…8 select that tab, cmd+option+9 the last tab.
    @IBAction func selectTabByNumber(_ sender: NSMenuItem) {
        guard let index = TabBarView.tabIndex(forShortcutNumber: sender.tag, count: tabs.count) else { return }
        selectTab(at: index)
    }

    @IBAction func renameTab(_ sender: Any?) {
        guard !tabs.isEmpty, let window else { return }
        let tab = selectedTab
        let alert = NSAlert()
        alert.messageText = "Rename Tab"
        alert.informativeText = "Leave blank to use the automatic title."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")

        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        input.stringValue = tab.customTitle ?? ""
        input.placeholderString = tab.autoTitle
        alert.accessoryView = input
        alert.window.initialFirstResponder = input

        alert.beginSheetModal(for: window) { [weak self, weak tab] response in
            MainActor.assumeIsolated {
                guard let self, let tab, response == .alertFirstButtonReturn else { return }
                let trimmed = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                tab.customTitle = trimmed.isEmpty ? nil : trimmed
                if !self.tabs.isEmpty, self.selectedTab === tab {
                    self.window?.title = self.formattedWindowTitle(tab.title)
                }
                self.refreshTabBar()
                self.publishLayout()
            }
        }
    }

    @IBAction func splitRight(_ sender: Any?) {
        splitFocusedPane(axis: .sideBySide)
    }

    @IBAction func splitDown(_ sender: Any?) {
        splitFocusedPane(axis: .stacked)
    }

    private func splitFocusedPane(axis: PaneTree<GhosttySurfaceView>.Axis) {
        let targetTab = selectedTab
        let targetTabID = targetTab.id
        guard !isQuickOmp, canMutatePanes,
              let focused = targetTab.focusedSurface,
              structuralProposal() != nil
        else { return }
        let focusedPaneID = focused.paneID
        let paneID = MuxPaneID()
        let muxAxis: MuxSplitAxis = axis == .sideBySide ? .sideBySide : .stacked
        do {
            let surface = try makeSurface(context: GHOSTTY_SURFACE_CONTEXT_SPLIT, paneID: paneID)
            session.proposeStructuralChange(proposal: { [weak self] in
                guard let self,
                      var (workspace, windowIndex) = self.structuralProposal(forTabID: targetTabID),
                      let tabIndex = workspace.windows[windowIndex].tabs.firstIndex(where: { $0.id == targetTabID }),
                      workspace.windows[windowIndex].tabs[tabIndex].root.paneIDs.contains(focusedPaneID)
                else { return nil }
                let replacement = MuxPaneNode.split(
                    axis: muxAxis,
                    firstFraction: 0.5,
                    first: .pane(focusedPaneID),
                    second: .pane(paneID)
                )
                workspace.windows[windowIndex].tabs[tabIndex].root =
                    workspace.windows[windowIndex].tabs[tabIndex].root.replacing(focusedPaneID, with: replacement)
                workspace.windows[windowIndex].tabs[tabIndex].focusedPaneID = paneID
                workspace.windows[windowIndex].tabs[tabIndex].zoomedPaneID = nil
                return workspace
            }) { [weak self, weak focused, surface] _ in
                guard let self, let focused,
                      let tab = self.tabs.first(where: { $0.id == targetTabID }) else {
                    surface.shutdown()
                    return
                }
                if tab.paneTree.zoomedLeaf != nil { self.restoreZoom(in: tab) }
                switch tab.paneTree.split(focused, with: surface, axis: axis) {
                case .notFound:
                    surface.owner = nil
                    surface.shutdown()
                case .updated:
                    self.attachTspOverlay(to: surface, in: tab.paneTree)
                    self.installPaneRoot()
                    tab.focusedSurface = surface
                    tab.autoTitle = surface.displayTitle
                    self.window?.contentView?.layoutSubtreeIfNeeded()
                    self.window?.makeFirstResponder(surface)
                    self.synchronizeSurfaceState()
                    tab.paneTree.updateDimming(activeLeaf: surface, enabled: true)
                    self.window?.title = self.formattedWindowTitle(tab.title)
                    self.refreshTabBar()
                    self.publishLayout()
                }
            } reject: { [surface] in
                surface.owner = nil
                surface.shutdown()
            }
        } catch {
            presentSurfaceError(error)
        }
    }

    /// Handles an `omp` `/fork` request for `paneNumber`, opening a split pane (or a new tab
    /// right after the source tab when `openInNewTab` is true) running `omp --fork <sessionFile>`.
    func forkPane(paneNumber: Int, openInNewTab: Bool, direction: String?) -> OmpForkResponse? {
        guard let tabIndex = tabs.firstIndex(where: { tab in
            tab.paneTree.leaves.contains(where: { $0.paneNumber == paneNumber })
        }),
              let source = tabs[tabIndex].paneTree.leaves.first(where: { $0.paneNumber == paneNumber }) else {
            return nil
        }
        guard !isQuickOmp else {
            return .error(kind: "unsupported", message: "Fork is disabled in the quick omp window")
        }
        guard session.structuralMutationEnabled else {
            return .error(kind: "busy", message: "cTerm is applying another workspace change")
        }
        guard let sessionFile = source.ompSessionFile, !sessionFile.isEmpty else {
            return .error(kind: "not_agent", message: "Pane \(paneNumber) has no active omp session")
        }
        guard structuralProposal() != nil else {
            return .error(kind: "failed", message: "Workspace is not attached")
        }

        let paneID = MuxPaneID()
        let initialInput = OmpForkCommand.shellCommand(sessionFile: sessionFile)
        do {
            let context = openInNewTab ? GHOSTTY_SURFACE_CONTEXT_TAB : GHOSTTY_SURFACE_CONTEXT_SPLIT
            let newSurface = try makeSurface(context: context, paneID: paneID)
            newSurface.queueInitialInput(initialInput)

            if openInNewTab {
                let tabID = MuxTabID()
                let insertAt = tabIndex + 1
                let sourcePaneID = source.paneID
                session.proposeStructuralChange(
                    launchSources: [paneID: sourcePaneID],
                    proposal: { [weak self] in
                        guard var (workspace, windowIndex) = self?.structuralProposal() else { return nil }
                        let clampedIndex = min(insertAt, workspace.windows[windowIndex].tabs.count)
                        workspace.windows[windowIndex].tabs.insert(MuxTabManifest(
                            id: tabID,
                            customTitle: nil,
                            root: .pane(paneID),
                            focusedPaneID: paneID,
                            zoomedPaneID: nil
                        ), at: clampedIndex)
                        workspace.windows[windowIndex].selectedTabID = tabID
                        return workspace
                    }
                ) { [weak self, newSurface] _ in
                    guard let self else {
                        newSurface.shutdown()
                        return
                    }
                    let newTab = TerminalTab(id: tabID, surface: newSurface)
                    self.attachTspOverlay(to: newSurface, in: newTab.paneTree)
                    self.tabs.insert(newTab, at: min(insertAt, self.tabs.count))
                    self.selectTab(at: min(insertAt, self.tabs.count - 1))
                    self.orderWindowRespectingNoActivate(activateApp: true)
                } reject: { [newSurface] in
                    newSurface.owner = nil
                    newSurface.shutdown()
                }
                return .ok(block: newSurface.paneNumber, tab: insertAt + 1)
            }

            let targetTabID = tabs[tabIndex].id
            let sourcePaneID = source.paneID
            let axis: PaneTree<GhosttySurfaceView>.Axis =
                direction == "down" ? .stacked : .sideBySide
            let muxAxis: MuxSplitAxis = axis == .sideBySide ? .sideBySide : .stacked
            let replacement = MuxPaneNode.split(
                axis: muxAxis,
                firstFraction: 0.5,
                first: .pane(sourcePaneID),
                second: .pane(paneID)
            )
            session.proposeStructuralChange(
                launchSources: [paneID: sourcePaneID],
                proposal: { [weak self] in
                guard var (workspace, windowIndex) = self?.structuralProposal(forTabID: targetTabID),
                      let manifestTabIndex = workspace.windows[windowIndex].tabs.firstIndex(
                        where: { $0.id == targetTabID }
                      ),
                      workspace.windows[windowIndex].tabs[manifestTabIndex].root.paneIDs.contains(sourcePaneID)
                else { return nil }
                workspace.windows[windowIndex].tabs[manifestTabIndex].root =
                    workspace.windows[windowIndex].tabs[manifestTabIndex].root.replacing(
                        sourcePaneID,
                        with: replacement
                    )
                workspace.windows[windowIndex].tabs[manifestTabIndex].focusedPaneID = paneID
                workspace.windows[windowIndex].tabs[manifestTabIndex].zoomedPaneID = nil
                return workspace
            }) { [weak self, weak source, newSurface] _ in
                guard let self, let source,
                      let tab = self.tabs.first(where: { $0.id == targetTabID }) else {
                    newSurface.shutdown()
                    return
                }
                if tab.paneTree.zoomedLeaf != nil { self.restoreZoom(in: tab) }
                switch tab.paneTree.split(source, with: newSurface, axis: axis) {
                case .notFound:
                    newSurface.owner = nil
                    newSurface.shutdown()
                case .updated:
                    self.attachTspOverlay(to: newSurface, in: tab.paneTree)
                    self.installPaneRoot()
                    tab.focusedSurface = newSurface
                    tab.autoTitle = newSurface.displayTitle
                    self.window?.contentView?.layoutSubtreeIfNeeded()
                    self.window?.makeFirstResponder(newSurface)
                    self.synchronizeSurfaceState()
                    tab.paneTree.updateDimming(activeLeaf: newSurface, enabled: true)
                    self.window?.title = self.formattedWindowTitle(tab.title)
                    self.refreshTabBar()
                    self.publishLayout()
                    self.orderWindowRespectingNoActivate(activateApp: true)
                }
            } reject: { [newSurface] in
                newSurface.owner = nil
                newSurface.shutdown()
            }
            return .ok(block: newSurface.paneNumber, tab: nil)
        } catch {
            return .error(kind: "failed", message: error.localizedDescription)
        }
    }

    @IBAction func toggleMaximizePane(_ sender: Any?) {
        guard !tabs.isEmpty else { return }
        let tab = selectedTab
        guard let focused = tab.focusedSurface,
              tab.paneTree.leaves.count > 1 || tab.paneTree.zoomedLeaf != nil else {
            return
        }
        if tab.paneTree.zoomedLeaf != nil {
            restoreZoom()
        } else {
            tab.paneTree.setZoomed(focused)
            synchronizeSurfaceState()
            tab.paneTree.updateDimming(activeLeaf: focused, enabled: true)
            refreshTabBar()
        }
    }

    @IBAction func equalizePanes(_ sender: Any?) {
        guard !tabs.isEmpty else { return }
        let tab = selectedTab
        guard tab.paneTree.leaves.count > 1, tab.paneTree.zoomedLeaf == nil else { return }
        tab.paneTree.equalizeAllPanes()
        publishLayout()
    }

    @IBAction func findInPane(_ sender: Any?) {
        guard !tabs.isEmpty, let surface = selectedTab.focusedSurface else { return }
        surface.beginSearchAction()
    }

    @IBAction func findNext(_ sender: Any?) {
        guard !tabs.isEmpty, let surface = selectedTab.focusedSurface else { return }
        surface.navigateSearchNext()
    }

    @IBAction func findPrevious(_ sender: Any?) {
        guard !tabs.isEmpty, let surface = selectedTab.focusedSurface else { return }
        surface.navigateSearchPrevious()
    }

    @IBAction func useSelectionForFind(_ sender: Any?) {
        guard !tabs.isEmpty, let surface = selectedTab.focusedSurface else { return }
        surface.searchSelectionAction()
    }

    private func restoreZoom(in targetTab: TerminalTab? = nil) {
        guard !tabs.isEmpty else { return }
        let tab = targetTab ?? selectedTab
        tab.paneTree.setZoomed(nil)
        synchronizeSurfaceState()
        tab.paneTree.updateDimming(activeLeaf: tab.focusedSurface, enabled: true)
        refreshTabBar()
    }

    @IBAction func focusPaneLeft(_ sender: Any?) { focusPane(direction: .left) }
    @IBAction func focusPaneRight(_ sender: Any?) { focusPane(direction: .right) }
    @IBAction func focusPaneUp(_ sender: Any?) { focusPane(direction: .up) }
    @IBAction func focusPaneDown(_ sender: Any?) { focusPane(direction: .down) }

    func focusNextPane() { cycleFocusedPane(delta: 1) }
    func focusPreviousPane() { cycleFocusedPane(delta: -1) }

    private func cycleFocusedPane(delta: Int) {
        guard !tabs.isEmpty else { return }
        let tab = selectedTab
        let leaves = tab.paneTree.leaves
        guard tab.paneTree.zoomedLeaf == nil, leaves.count > 1, let window else { return }
        let currentIdx = tab.focusedSurface.flatMap { cur in leaves.firstIndex(where: { $0 === cur }) } ?? 0
        let nextIdx = (currentIdx + delta + leaves.count) % leaves.count
        window.makeFirstResponder(leaves[nextIdx])
    }

    func setSelectedTabCustomTitle(_ title: String?) {
        guard !tabs.isEmpty else { return }
        let tab = selectedTab
        let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        tab.customTitle = trimmed.isEmpty ? nil : trimmed
        window?.title = formattedWindowTitle(tab.title)
        refreshTabBar()
        publishLayout()
    }

    private func focusPane(direction: PaneTree<GhosttySurfaceView>.Direction) {
        guard !tabs.isEmpty else { return }
        let tab = selectedTab
        guard tab.paneTree.zoomedLeaf == nil,
              let focused = tab.focusedSurface,
              let window else { return }
        var rects: [ObjectIdentifier: CGRect] = [:]
        for surface in tab.paneTree.leaves {
            rects[ObjectIdentifier(surface)] = surface.convert(surface.bounds, to: nil)
        }
        guard let neighbor = tab.paneTree.neighbor(of: focused, direction: direction, rects: rects) else {
            return
        }
        window.makeFirstResponder(neighbor)
    }

    func focusInitialSurface() {
        guard !tabs.isEmpty,
              let surface = selectedTab.focusedSurface ?? selectedTab.paneTree.leaves.first else { return }
        selectedTab.focusedSurface = surface
        window?.makeFirstResponder(surface)
        surfaceDidFocus(surface)
        synchronizeSurfaceState()
        refreshTabBar()
    }

    func closeFocusedPane(_ sender: Any?) {
        guard canMutatePanes, let surface = selectedTab.focusedSurface else { return }
        requestRemoveSurface(surface)
    }

    func showDisplaced(message: String, onReattach: @escaping () -> Void) {
        cancelFocusDwell()
        hideShortcutHints()
        for tab in tabs {
            for surface in tab.paneTree.leaves {
                session.withdrawNotification(surfaceID: surface.id)
                surface.owner = nil
                surface.shutdown()
            }
            tab.focusedSurface = nil
        }
        for child in paneContainerController.children {
            unmountPaneRoot(child)
        }
        for host in tabHostViews.values {
            host.removeFromSuperview()
        }
        tabHostViews.removeAll()
        tabContainerView.activeHostView = nil
        tabs.removeAll()
        selectedTabIndex = 0
        lastActiveTab = nil

        refreshTabBar()
        window?.title = formattedWindowTitle("Disconnected")

        displacedView?.removeFromSuperview()
        let view = DisplacedSessionView(message: message, onReattach: onReattach)
        view.translatesAutoresizingMaskIntoConstraints = false
        tabContainerView.addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: tabContainerView.topAnchor),
            view.leadingAnchor.constraint(equalTo: tabContainerView.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: tabContainerView.trailingAnchor),
            view.bottomAnchor.constraint(equalTo: tabContainerView.bottomAnchor),
        ])
        displacedView = view
        window?.makeFirstResponder(view)
    }

    func setReattaching(_ reattaching: Bool) {
        displacedView?.setReattaching(reattaching)
    }

    func shutdown() {
        cancelFocusDwell()
        hideShortcutHints()
        if let shortcutHintMonitor {
            NSEvent.removeMonitor(shortcutHintMonitor)
            self.shortcutHintMonitor = nil
        }
        for observer in trafficLightObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        trafficLightObservers.removeAll()
        for tab in tabs {
            for surface in tab.paneTree.leaves {
                session.withdrawNotification(surfaceID: surface.id)
                surface.owner = nil
                surface.shutdown()
            }
            tab.focusedSurface = nil
        }
    }

    func surfaceDidRequestClose(_ surface: GhosttySurfaceView, processAlive: Bool) {
        requestRemoveSurface(surface)
    }

    private func requestRemoveSurface(_ surface: GhosttySurfaceView) {
        guard session.structuralMutationEnabled,
              let localTabIndex = tabIndex(containing: surface),
              structuralProposal() != nil else { return }
        let tabID = tabs[localTabIndex].id
        let paneID = surface.paneID
        session.proposeStructuralChange(proposal: { [weak self] in
            guard let self,
                  var (workspace, windowIndex) = self.structuralProposal(forTabID: tabID),
                  let workspaceTabIndex = workspace.windows[windowIndex].tabs.firstIndex(where: { $0.id == tabID }),
                  workspace.windows[windowIndex].tabs[workspaceTabIndex].root.paneIDs.contains(paneID)
            else { return nil }
            if let root = workspace.windows[windowIndex].tabs[workspaceTabIndex].root.removing(paneID) {
                workspace.windows[windowIndex].tabs[workspaceTabIndex].root = root
                let fallback = root.paneIDs.first!
                if workspace.windows[windowIndex].tabs[workspaceTabIndex].focusedPaneID == paneID {
                    workspace.windows[windowIndex].tabs[workspaceTabIndex].focusedPaneID = fallback
                }
                if workspace.windows[windowIndex].tabs[workspaceTabIndex].zoomedPaneID == paneID {
                    workspace.windows[windowIndex].tabs[workspaceTabIndex].zoomedPaneID = nil
                }
            } else {
                workspace.windows[windowIndex].tabs.remove(at: workspaceTabIndex)
                if workspace.windows[windowIndex].tabs.isEmpty {
                    workspace.windows.remove(at: windowIndex)
                } else if workspace.windows[windowIndex].selectedTabID == tabID {
                    workspace.windows[windowIndex].selectedTabID =
                        workspace.windows[windowIndex].tabs[
                            min(workspaceTabIndex, workspace.windows[windowIndex].tabs.count - 1)
                        ].id
                }
            }
            return workspace
        }) { [weak self, weak surface] _ in
            guard let self, let surface else { return }
            self.applyRemoveSurface(surface)
        }
    }

    func applyAcceptedPaneRemoval(_ paneIDs: Set<MuxPaneID>) {
        for paneID in paneIDs {
            guard let surface = allSurfaces.first(where: { $0.paneID == paneID }) else { continue }
            applyRemoveSurface(surface)
        }
    }

    func applyAcceptedWindowClose() {
        window?.close()
    }

    /// Removes tabs whose panes are moving to another window so `shutdown()` on this closing
    /// window does not destroy live mirrors that another window is adopting.
    func detachSurfacesForMove(keeping paneIDs: Set<MuxPaneID>) {
        for tab in tabs {
            unmountPaneRoot(tab.paneTree.rootViewController)
            if lastActiveTab === tab { lastActiveTab = nil }
            for surface in tab.paneTree.leaves where paneIDs.contains(surface.paneID) {
                surface.removeFromSuperview()
                surface.tspOverlayView?.removeFromSuperview()
                surface.owner = nil
            }
        }
        tabs.removeAll { tab in
            tab.paneTree.leaves.contains { paneIDs.contains($0.paneID) }
        }
    }

    func applyWorkspaceSync(
        _ manifest: MuxWindowManifest,
        requestFocus: Bool = false,
        workspaceSurfaces: inout [MuxPaneID: GhosttySurfaceView]
    ) throws {
        var surfacesByID: [MuxPaneID: GhosttySurfaceView] = [:]
        var existingTabsByID: [MuxTabID: TerminalTab] = [:]
        for tab in tabs {
            existingTabsByID[tab.id] = tab
            for surface in tab.paneTree.leaves {
                surfacesByID[surface.paneID] = surface
            }
        }

        let previousSelectedTab: TerminalTab? = tabs.indices.contains(selectedTabIndex) ? tabs[selectedTabIndex] : nil
        let previousSelectedRoot = previousSelectedTab?.paneTree.rootViewController
        let previousFocusedSurface = previousSelectedTab?.focusedSurface

        var newlyCreated: [GhosttySurfaceView] = []
        do {
            for tabManifest in manifest.tabs {
                for paneID in tabManifest.root.paneIDs where surfacesByID[paneID] == nil {
                    if let moved = workspaceSurfaces[paneID] {
                        moved.removeFromSuperview()
                        moved.tspOverlayView?.removeFromSuperview()
                        moved.owner = self
                        surfacesByID[paneID] = moved
                    } else {
                        let surface = try makeSurface(context: GHOSTTY_SURFACE_CONTEXT_SPLIT, paneID: paneID)
                        newlyCreated.append(surface)
                        surfacesByID[paneID] = surface
                        workspaceSurfaces[paneID] = surface
                    }
                }
            }
        } catch {
            for surface in newlyCreated {
                workspaceSurfaces.removeValue(forKey: surface.paneID)
                surface.owner = nil
                surface.shutdown()
            }
            throw error
        }

        let manifestTabIDs = Set(manifest.tabs.map(\.id))
        for oldTab in tabs where !manifestTabIDs.contains(oldTab.id) {
            unmountPaneRoot(oldTab.paneTree.rootViewController)
            if lastActiveTab === oldTab { lastActiveTab = nil }
        }

        var nextTabs: [TerminalTab] = []
        nextTabs.reserveCapacity(manifest.tabs.count)
        for tabManifest in manifest.tabs {
            if let existingTab = existingTabsByID[tabManifest.id],
               existingTab.paneTree.muxNode(paneID: { $0.paneID })?.hasSameTopology(as: tabManifest.root) == true {
                existingTab.customTitle = tabManifest.customTitle
                existingTab.paneTree.applySplitFractionsIfChanged(from: tabManifest.root)
                let focused: GhosttySurfaceView?
                if !requestFocus,
                   let currentFocused = existingTab.focusedSurface,
                   existingTab.paneTree.leaves.contains(where: { $0 === currentFocused }) {
                    focused = currentFocused
                } else {
                    focused = surfacesByID[tabManifest.focusedPaneID] ?? existingTab.paneTree.leaves.first
                }
                existingTab.focusedSurface = focused
                if let focused {
                    existingTab.autoTitle = focused.displayTitle
                }
                if requestFocus {
                    let targetZoomed = tabManifest.zoomedPaneID.flatMap { surfacesByID[$0] }
                    if existingTab.paneTree.zoomedLeaf !== targetZoomed {
                        existingTab.paneTree.setZoomed(targetZoomed)
                    }
                } else if let currentZoomed = existingTab.paneTree.zoomedLeaf,
                          !existingTab.paneTree.leaves.contains(where: { $0 === currentZoomed }) {
                    existingTab.paneTree.setZoomed(nil)
                }
                nextTabs.append(existingTab)
            } else {
                if let existingTab = existingTabsByID[tabManifest.id] {
                    unmountPaneRoot(existingTab.paneTree.rootViewController)
                    if lastActiveTab === existingTab { lastActiveTab = nil }
                }
                for paneID in tabManifest.root.paneIDs {
                    if let surface = surfacesByID[paneID] {
                        surface.removeFromSuperview()
                        surface.tspOverlayView?.removeFromSuperview()
                    }
                }
                nextTabs.append(makeTab(from: tabManifest, surfaces: surfacesByID))
            }
        }

        tabs = nextTabs
        if tabs.isEmpty {
            window?.close()
            return
        }
        if !requestFocus,
           let previousSelectedTab,
           let preservedIndex = tabs.firstIndex(where: { $0.id == previousSelectedTab.id }) {
            selectedTabIndex = preservedIndex
        } else {
            selectedTabIndex = max(0, tabs.firstIndex { $0.id == manifest.selectedTabID } ?? 0)
        }
        let nextSelectedTab = tabs[selectedTabIndex]
        let nextSelectedRoot = nextSelectedTab.paneTree.rootViewController

        if nextSelectedTab !== previousSelectedTab || nextSelectedRoot !== previousSelectedRoot {
            mountSelectedTab()
        } else {
            if let focused = nextSelectedTab.focusedSurface ?? nextSelectedTab.paneTree.leaves.first {
                nextSelectedTab.focusedSurface = focused
                nextSelectedTab.paneTree.updateDimming(activeLeaf: focused, enabled: true)
                let currentResponder = window?.firstResponder
                let responderDetached: Bool
                if let responderView = currentResponder as? NSView {
                    responderDetached = responderView.window !== window
                } else {
                    responderDetached = currentResponder == nil
                }
                let focusChanged = focused !== previousFocusedSurface
                if (focusChanged || responderDetached || requestFocus), window?.firstResponder !== focused {
                    if focused.tspOverlayView?.focusNativeEditorIfEligible() == true {
                        focused.markFocusedForTspEditor()
                    } else {
                        window?.makeFirstResponder(focused)
                    }
                }
                synchronizeSurfaceState()
            }
            window?.title = formattedWindowTitle(nextSelectedTab.title)
            refreshTabBar()
            refreshPaneAttentionDots()
        }
        session.updateDockBadge()
    }

    private static func buildTab(
        from tabManifest: MuxTabManifest,
        surfaces: [MuxPaneID: GhosttySurfaceView]
    ) -> TerminalTab {
        let tree = PaneTree<GhosttySurfaceView>(muxNode: tabManifest.root) { surfaces[$0]! }
        let focused = surfaces[tabManifest.focusedPaneID] ?? tree.leaves.first
        return TerminalTab(
            id: tabManifest.id,
            paneTree: tree,
            focused: focused,
            title: tabManifest.customTitle
        )
    }

    private func configureTab(
        _ tab: TerminalTab,
        manifest tabManifest: MuxTabManifest,
        surfaces: [MuxPaneID: GhosttySurfaceView]
    ) {
        for surface in tab.paneTree.leaves {
            surface.owner = self
            attachTspOverlay(to: surface, in: tab.paneTree)
        }
        tab.paneTree.onDividerTrackingEnded = { [weak self] in self?.publishLayout() }
        if let zoomedID = tabManifest.zoomedPaneID, let zoomed = surfaces[zoomedID] {
            tab.paneTree.setZoomed(zoomed)
        }
    }

    private func makeTab(
        from tabManifest: MuxTabManifest,
        surfaces: [MuxPaneID: GhosttySurfaceView]
    ) -> TerminalTab {
        let tab = Self.buildTab(from: tabManifest, surfaces: surfaces)
        configureTab(tab, manifest: tabManifest, surfaces: surfaces)
        return tab
    }

    private func applyRemoveSurface(_ surface: GhosttySurfaceView) {
        guard let tabIdx = tabIndex(containing: surface) else { return }
        surface.cancelPendingClipboardRequest()
        session.withdrawNotification(surfaceID: surface.id)
        let tab = tabs[tabIdx]
        let wasSelectedTab = tabIdx == selectedTabIndex
        let previouslyFocused = tab.focusedSurface
        let previousRoot = tab.paneTree.rootViewController
        if tab.paneTree.zoomedLeaf != nil { tab.paneTree.setZoomed(nil) }
        switch tab.paneTree.remove(surface) {
        case .notFound:
            return
        case .emptied:
            unmountPaneRoot(previousRoot)
            if lastActiveTab === tab { lastActiveTab = nil }
            surface.owner = nil
            surface.shutdown()
            tab.focusedSurface = nil
            tabs.remove(at: tabIdx)
            if tabs.isEmpty {
                window?.close()
                return
            }
            if wasSelectedTab {
                selectedTabIndex = min(tabIdx, tabs.count - 1)
                mountSelectedTab()
            } else {
                if tabIdx < selectedTabIndex { selectedTabIndex -= 1 }
                refreshTabBar()
                session.updateDockBadge()
            }
        case .surviving(let survivor):
            surface.owner = nil
            surface.shutdown()
            let nextFocus: GhosttySurfaceView
            if let previouslyFocused,
               previouslyFocused !== surface,
               tab.paneTree.contains(previouslyFocused) {
                nextFocus = previouslyFocused
            } else {
                nextFocus = survivor
            }
            tab.focusedSurface = nextFocus
            tab.autoTitle = nextFocus.displayTitle
            if wasSelectedTab {
                installPaneRoot()
                window?.contentView?.layoutSubtreeIfNeeded()
                window?.makeFirstResponder(nextFocus)
                synchronizeSurfaceState()
                tab.paneTree.updateDimming(activeLeaf: nextFocus, enabled: true)
                window?.title = formattedWindowTitle(tab.title)
            }
        }
        refreshTabBar()
        session.updateDockBadge()
        publishLayout()
    }

    func surfaceDidFocus(_ surface: GhosttySurfaceView) {
        guard let tabIdx = tabIndex(containing: surface) else { return }
        let tab = tabs[tabIdx]
        tab.focusedSurface = surface
        tab.autoTitle = surface.displayTitle
        if isMountingTab { return }
        tab.paneTree.updateDimming(activeLeaf: surface, enabled: true)
        if tabIdx == selectedTabIndex {
            window?.title = formattedWindowTitle(tab.title)
        }
        refreshTabBar()
        scheduleFocusDwellIfNeeded(for: surface)
        refreshPaneAttentionDots()
    }


    func surfaceTitleDidChange(_ surface: GhosttySurfaceView) {
        guard let tabIdx = tabIndex(containing: surface) else { return }
        let tab = tabs[tabIdx]
        (tab.paneTree.tspOverlay(for: surface) as? TspSurfaceView)?.refreshComposerMetadata()
        guard tab.focusedSurface === surface else { return }
        tab.autoTitle = surface.displayTitle
        if tabIdx == selectedTabIndex {
            window?.title = formattedWindowTitle(tab.title)
        }
        refreshTabBar()
    }

    func surfaceHoveredURLDidChange(_ surface: GhosttySurfaceView, url: String?) {
        guard let tabIdx = tabIndex(containing: surface) else { return }
        tabs[tabIdx].paneTree.setLinkPreview(url, for: surface)
    }

    func surfaceDidStartSearch(_ surface: GhosttySurfaceView, needle: String?) {
        guard let tabIdx = tabIndex(containing: surface),
              let bar = tabs[tabIdx].paneTree.searchBar(for: surface) else { return }
        let wasHidden = bar.isHidden
        bar.onQueryChanged = { [weak surface] query in
            let findPasteboard = NSPasteboard(name: .find)
            findPasteboard.clearContents()
            findPasteboard.setString(query, forType: .string)
            surface?.scheduleSearch(query)
        }
        bar.onNext = { [weak surface] in surface?.navigateSearchNext() }
        bar.onPrevious = { [weak surface] in surface?.navigateSearchPrevious() }
        bar.onClose = { [weak surface] in surface?.endSearchAction() }

        if let needle, !needle.isEmpty {
            bar.setQuery(needle)
            let findPasteboard = NSPasteboard(name: .find)
            findPasteboard.clearContents()
            findPasteboard.setString(needle, forType: .string)
        } else if wasHidden, bar.query.isEmpty,
                  let saved = NSPasteboard(name: .find).string(forType: .string),
                  !saved.isEmpty {
            bar.setQuery(saved)
            surface.scheduleSearch(saved)
        } else if wasHidden, !bar.query.isEmpty, surface.routesSearchToTsp {
            // The transcript's find ended with the bar; reopening re-runs the kept query.
            surface.scheduleSearch(bar.query)
        }

        bar.isHidden = false
        bar.focusField(selectAll: true)
    }

    func surfaceDidEndSearch(_ surface: GhosttySurfaceView) {
        guard let tabIdx = tabIndex(containing: surface),
              let bar = tabs[tabIdx].paneTree.searchBar(for: surface) else { return }
        let hadFocus = bar.containsFirstResponder(in: window)
        bar.isHidden = true
        bar.setTotal(nil)
        bar.setSelected(nil)
        if hadFocus, tabIdx == selectedTabIndex {
            if let tsp = tabs[tabIdx].paneTree.tspOverlay(for: surface) as? TspSurfaceView, !tsp.isHidden {
                tsp.restoreAppropriateFirstResponder()
            } else {
                window?.makeFirstResponder(surface)
            }
        }
    }

    func surfaceSearchTotalDidChange(_ surface: GhosttySurfaceView, total: Int?) {
        guard let tabIdx = tabIndex(containing: surface),
              let bar = tabs[tabIdx].paneTree.searchBar(for: surface) else { return }
        bar.setTotal(total)
    }

    func surfaceSearchSelectedDidChange(_ surface: GhosttySurfaceView, selected: Int?) {
        guard let tabIdx = tabIndex(containing: surface),
              let bar = tabs[tabIdx].paneTree.searchBar(for: surface) else { return }
        bar.setSelected(selected)
    }

    func surfaceScrollbarDidChange(
        _ surface: GhosttySurfaceView,
        total: UInt64,
        offset: UInt64,
        len: UInt64
    ) {
        guard let tabIdx = tabIndex(containing: surface),
              let scroller = tabs[tabIdx].paneTree.scroller(for: surface) else { return }
        scroller.onScrollToRow = { [weak surface] row in
            surface?.scrollToRow(row)
        }
        scroller.update(total: total, offset: offset, len: len)
    }

    func surfaceProgressDidChange(_ surface: GhosttySurfaceView, state: PaneProgressState) {
        guard let tabIdx = tabIndex(containing: surface) else { return }
        tabs[tabIdx].paneTree.setProgress(state, for: surface)
        if let transition = surface.attentionTracker.handleProgressReport(state, fallbackTitle: surface.displayTitle) {
            handleAttentionTransition(transition, for: surface)
        }
    }

    func surfaceDidUpdateProgramStatus(_ surface: GhosttySurfaceView, data: Data) {
        let hint = AgentAttentionTracker.extractTspPromptHint(from: surface.tspSession.activeSurface?.document)
        if let transition = surface.attentionTracker.handleOsc7501(
            data,
            tspPromptHint: hint,
            fallbackTitle: surface.displayTitle
        ) {
            handleAttentionTransition(transition, for: surface)
        }
    }

    func surfaceDidReceiveUserInput(_ surface: GhosttySurfaceView) {
        if surface.attentionTracker.handleUserInput() {
            session.withdrawNotification(surfaceID: surface.id)
            refreshTabBar()
            refreshPaneAttentionDots()
            session.updateDockBadge()
        }
    }

    func surfacePromptDidStart(_ surface: GhosttySurfaceView) {
        if surface.attentionTracker.handlePromptStartOrProcessExit(resetOsc7501Flag: true) {
            if surface.attentionTracker.unreadAlert == nil {
                session.withdrawNotification(surfaceID: surface.id)
            }
            refreshTabBar()
            refreshPaneAttentionDots()
            session.updateDockBadge()
        }
    }

    func surfaceProcessDidExit(_ surface: GhosttySurfaceView) {
        if surface.attentionTracker.handlePromptStartOrProcessExit(resetOsc7501Flag: false) {
            if surface.attentionTracker.unreadAlert == nil {
                session.withdrawNotification(surfaceID: surface.id)
            }
            refreshTabBar()
            refreshPaneAttentionDots()
            session.updateDockBadge()
        }
    }

    func surfaceDidFullReset(_ surface: GhosttySurfaceView) {
        if surface.attentionTracker.handleFullReset() {
            session.withdrawNotification(surfaceID: surface.id)
            refreshTabBar()
            refreshPaneAttentionDots()
            session.updateDockBadge()
        }
    }

    private func handleAttentionTransition(_ transition: AgentTransition, for surface: GhosttySurfaceView) {
        if transition.alertCleared {
            session.withdrawNotification(surfaceID: surface.id)
            refreshTabBar()
            refreshPaneAttentionDots()
            session.updateDockBadge()
            return
        }
        guard let alert = transition.alert else {
            refreshTabBar()
            refreshPaneAttentionDots()
            return
        }
        let seenNow = NSApp.isActive && isActivelyFocused(surfaceID: surface.id)
        if seenNow {
            return
        }
        surface.attentionTracker.recordUnreadAlert(alert)
        refreshTabBar()
        refreshPaneAttentionDots()
        session.updateDockBadge()
        if !surface.isApplyingCheckpoint {
            session.postDesktopNotification(title: alert.title, body: alert.body, surfaceID: surface.id)
        }
    }

    func handleApplicationDidBecomeActive() {
        guard !tabs.isEmpty, let focused = selectedTab.focusedSurface else { return }
        scheduleFocusDwellIfNeeded(for: focused)
    }

    func unreadAttentionCounts() -> (waiting: Int, other: Int) {
        var waiting = 0
        var other = 0
        for tab in tabs {
            for surface in tab.paneTree.leaves {
                guard let alert = surface.attentionTracker.unreadAlert else { continue }
                if alert.state == .waiting {
                    waiting += 1
                } else {
                    other += 1
                }
            }
        }
        return (waiting, other)
    }

    func highestUrgencyUnreadSurface() -> (surface: GhosttySurfaceView, urgency: Int)? {
        var best: (surface: GhosttySurfaceView, urgency: Int)?
        for tab in tabs {
            for surface in tab.paneTree.leaves {
                guard let alert = surface.attentionTracker.unreadAlert else { continue }
                let u = alert.state.alertUrgency
                if best == nil || u > best!.urgency {
                    best = (surface, u)
                }
            }
        }
        return best
    }

    private func highestUnreadAttention(in tab: TerminalTab) -> AgentAttentionState? {
        var best: AgentAttentionState?
        for surface in tab.paneTree.leaves {
            guard let alert = surface.attentionTracker.unreadAlert else { continue }
            if best == nil || alert.state.alertUrgency > best!.alertUrgency {
                best = alert.state
            }
        }
        return best
    }

    private func refreshPaneAttentionDots() {
        for tab in tabs {
            let multiPane = tab.paneTree.leaves.count > 1 && tab.paneTree.zoomedLeaf == nil
            for surface in tab.paneTree.leaves {
                let showDot = multiPane && tab.focusedSurface !== surface
                let state = showDot ? surface.attentionTracker.unreadAlert?.state : nil
                tab.paneTree.setAttention(state, for: surface)
            }
        }
    }

    private func cancelFocusDwell() {
        focusDwellTimer?.invalidate()
        focusDwellTimer = nil
        focusDwellSurfaceID = nil
    }

    private func scheduleFocusDwellIfNeeded(for surface: GhosttySurfaceView) {
        guard NSApp.isActive, isActivelyFocused(surfaceID: surface.id) else {
            cancelFocusDwell()
            return
        }
        guard surface.attentionTracker.unreadAlert != nil else {
            cancelFocusDwell()
            return
        }
        if focusDwellSurfaceID == surface.id, focusDwellTimer?.isValid == true {
            return
        }
        cancelFocusDwell()
        let targetID = surface.id
        focusDwellSurfaceID = targetID
        focusDwellTimer = Timer.scheduledTimer(withTimeInterval: Self.focusDwellSeconds, repeats: false) { [weak self, weak surface] _ in
            MainActor.assumeIsolated {
                guard let self, let surface, self.focusDwellSurfaceID == targetID else { return }
                self.cancelFocusDwell()
                guard NSApp.isActive, self.isActivelyFocused(surfaceID: targetID) else { return }
                if surface.attentionTracker.markRead() {
                    self.session.withdrawNotification(surfaceID: targetID)
                    self.refreshTabBar()
                    self.refreshPaneAttentionDots()
                    self.session.updateDockBadge()
                }
            }
        }
    }

    private var sttController: SttController {
        session.appDelegate.sttController
    }

    private func attachTspOverlay(
        to surface: GhosttySurfaceView,
        in paneTree: PaneTree<GhosttySurfaceView>
    ) {
        let paneID = surface.paneID
        surface.onShutdown = { [weak stt = sttController] in
            stt?.invalidateIfTargeting(paneID: paneID)
        }
        if let hud = paneTree.dictationHud(for: surface) {
            hud.onStop = { [weak stt = sttController] in
                stt?.stop()
            }
            hud.onCancel = { [weak stt = sttController] in
                stt?.cancel()
            }
        }
        let overlay: TspSurfaceView
        if let existing = surface.tspOverlayView {
            overlay = existing
        } else {
            overlay = TspSurfaceView(session: surface.tspSession)
            surface.tspOverlayView = overlay
        }
        overlay.isActivePaneProvider = { [weak self, weak surface] in
            guard let self, let surface, !self.tabs.isEmpty else { return false }
            return self.selectedTab.focusedSurface === surface
        }
        overlay.onRequestTerminalFirstResponder = { [weak self, weak surface] in
            guard let self, let surface, self.window?.firstResponder !== surface else { return }
            self.window?.makeFirstResponder(surface)
        }
        overlay.onEditorDidFocus = { [weak surface] in
            surface?.markFocusedForTspEditor()
        }
        overlay.onForwardKeyToTerminal = { [weak surface] event in
            surface?.keyDown(with: event)
        }
        overlay.onPasteTextToTerminal = { [weak surface] text in
            surface?.pasteText(text)
        }
        overlay.onForwardPasteAction = { [weak surface] in
            surface?.paste(nil)
        }
        overlay.onForwardTerminalAction = { [weak surface] action in
            guard let surface else { return }
            switch action {
            case .clearTerminal: surface.clearTerminal(nil)
            case .increaseFontSize: surface.increaseFontSize(nil)
            case .decreaseFontSize: surface.decreaseFontSize(nil)
            }
        }
        overlay.workingDirectoryProvider = { [weak surface] in
            surface?.formattedWorkingDirectory ?? ""
        }
        overlay.rawWorkingDirectoryProvider = { [weak surface] in
            surface?.workingDirectory ?? ""
        }
        overlay.gitRemoteURLProvider = { [weak surface] in
            surface?.gitRemoteURL
        }
        overlay.sessionNameProvider = { [weak surface] in
            surface?.tspSessionName ?? ""
        }
        overlay.geometryProvider = { [weak surface] in
            surface?.currentTspGeometry() ?? (80, 8, 16)
        }
        overlay.nativeDictationEnabled = true
        overlay.onToggleNativeDictation = { [weak self, weak surface, weak overlay] sf, inc, editorId in
            guard let self, let surface, let overlay else { return }
            let target = SttController.Target.tsp(
                paneID: surface.paneID,
                surfaceId: sf,
                surfaceIncarnation: inc,
                editorNodeId: editorId
            )
            let callbacks = self.makeTspDictationCallbacks(for: surface, overlay: overlay, target: target)
            self.sttController.toggle(target: target, callbacks: callbacks)
        }
        overlay.onStopNativeDictation = { [weak self] in
            self?.sttController.stop()
        }
        overlay.onCancelNativeDictation = { [weak self] in
            self?.sttController.cancel()
        }
        overlay.onNativeSpaceHoldStart = { [weak self, weak surface, weak overlay] sf, inc, editorId in
            guard let self, let surface, let overlay else { return nil }
            let target = SttController.Target.tsp(
                paneID: surface.paneID,
                surfaceId: sf,
                surfaceIncarnation: inc,
                editorNodeId: editorId
            )
            let callbacks = self.makeTspDictationCallbacks(for: surface, overlay: overlay, target: target)
            return self.sttController.start(target: target, callbacks: callbacks, isSpaceHold: true)
        }
        overlay.onNativeSpaceHoldEnd = { [weak self] token in
            self?.sttController.releaseSpaceHold(token: token)
        }
        overlay.onSettleDictationBeforeSubmit = { [weak self, weak surface] in
            guard let self, let surface else { return }
            self.sttController.settleAndDetachForSubmit(paneID: surface.paneID)
        }
        overlay.onDictationAnchorInvalidated = { [weak self] sessionID in
            self?.sttController.invalidateIfTargeting(sessionID: sessionID)
        }
        overlay.onNativeDictationTargetLost = { [weak self, weak surface] in
            guard let self, let surface else { return }
            self.sttController.invalidateIfTargeting(paneID: surface.paneID)
        }
        overlay.onVisibilityChanged = { [weak surface] _ in
            surface?.updateGhosttyOcclusion()
        }
        paneTree.installTspOverlay(overlay, for: surface)
        surface.updateGhosttyOcclusion()
        // The quick window shows only omp's TSP overlay; the raw terminal underneath (the launch
        // command, the gap between omp's picker and the resumed session) stays black.
        if isQuickOmp {
            surface.alphaValue = 0
        }
    }

    func surfaceDidPostNotification(_ surface: GhosttySurfaceView, title: String, body: String) {
        if let transition = surface.attentionTracker.handleDesktopNotification(
            title: title,
            body: body,
            fallbackTitle: surface.displayTitle
        ) {
            handleAttentionTransition(transition, for: surface)
        }
    }

    var isNoActivateMode: Bool { session.appDelegate.noActivate }

    var isEffectivelyActiveWindow: Bool {
        guard let window else { return false }
        return window.isKeyWindow || isNoActivateMode
    }

    private func orderWindowRespectingNoActivate(activateApp: Bool = false) {
        if isNoActivateMode {
            window?.orderBack(nil)
            return
        }
        window?.makeKeyAndOrderFront(nil)
        if activateApp {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func isActivelyFocused(surfaceID: UUID) -> Bool {
        guard isEffectivelyActiveWindow, !tabs.isEmpty else { return false }
        return selectedTab.focusedSurface?.id == surfaceID
    }

    func focusSurface(id: UUID) -> Bool {
        for (index, tab) in tabs.enumerated() {
            if let surface = tab.paneTree.leaves.first(where: { $0.id == id }) {
                if selectedTabIndex != index {
                    selectTab(at: index)
                }
                if let zoomed = tab.paneTree.zoomedLeaf, zoomed !== surface {
                    restoreZoom()
                }
                tab.focusedSurface = surface
                orderWindowRespectingNoActivate()
                window?.makeFirstResponder(surface)
                surfaceDidFocus(surface)
                return true
            }
        }
        return false
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        // The close button only hides the quick window; its omp keeps running for the next summon.
        if isQuickOmp {
            hideQuickOmp()
            return false
        }
        if isDisplaced {
            if session.isSingleWindow {
                session.detachAndClose()
                return false
            }
            shutdown()
            return true
        }
        if session.isSingleWindow {
            session.requestCloseWindow(self)
            return false
        }
        guard session.structuralMutationEnabled else { return false }
        let needsConfirmation = tabs.flatMap(\.paneTree.leaves).contains(where: \.needsConfirmQuit)
        guard needsConfirmation else {
            session.requestCloseWindow(self)
            return false
        }
        let alert = NSAlert()
        alert.messageText = "Close this terminal window?"
        alert.informativeText = "Running programs in this window will be terminated."
        alert.addButton(withTitle: "Close")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: sender) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            self.session.requestCloseWindow(self)
        }
        return false
    }

    private lazy var defaultFieldEditor: NSTextView = {
        let editor = NSTextView(usingTextLayoutManager: false)
        editor.isFieldEditor = true
        return editor
    }()

    func windowWillReturnFieldEditor(_ sender: NSWindow, to client: Any?) -> Any? {
        if client is TspSelectableLabel || client is NSSecureTextField { return nil }
        return defaultFieldEditor
    }

    func windowDidBecomeKey(_ notification: Notification) {
        inactiveWindowDimmingView.isHidden = true
        updateWindowBorder()
        adjustTrafficLights()
        synchronizeSurfaceState()
        if !tabs.isEmpty, let focused = selectedTab.focusedSurface {
            selectedTab.paneTree.updateDimming(activeLeaf: focused, enabled: true)
            scheduleFocusDwellIfNeeded(for: focused)
        }
        if !isQuickOmp {
            publishLayout()
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        inactiveWindowDimmingView.isHidden = isEffectivelyActiveWindow
        updateWindowBorder()
        synchronizeSurfaceState()
        cancelFocusDwell()
        hideShortcutHints()
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        synchronizeSurfaceState()
    }

    func windowDidResize(_ notification: Notification) {
        adjustTrafficLights()
        refreshTabBar()
        publishLayout()
    }

    func windowWillUseStandardFrame(_ window: NSWindow, defaultFrame newFrame: NSRect) -> NSRect {
        (window.screen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? newFrame
    }

    private func toggleMaximizeWindowToVisibleFrame() {
        guard let window, !window.styleMask.contains(.fullScreen) else { return }
        guard let visibleFrame = (window.screen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame else { return }
        let current = window.frame
        let isAlreadyMaximized = abs(current.origin.x - visibleFrame.origin.x) <= 2
            && abs(current.origin.y - visibleFrame.origin.y) <= 2
            && abs(current.width - visibleFrame.width) <= 2
            && abs(current.height - visibleFrame.height) <= 2
        if isAlreadyMaximized, let restored = preMaximizeWindowFrame {
            preMaximizeWindowFrame = nil
            window.setFrame(restored, display: true, animate: true)
        } else {
            preMaximizeWindowFrame = current
            window.setFrame(visibleFrame, display: true, animate: true)
        }
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        updateWindowBorder()
        refreshTabBar()
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        updateWindowBorder()
        adjustTrafficLights()
        DispatchQueue.main.async { [weak self] in
            self?.updateWindowBorder()
            self?.adjustTrafficLights()
        }
        refreshTabBar()
    }

    func windowWillClose(_ notification: Notification) {
        shutdown()
        session.unregister(self)
    }

    private func tabIndex(containing surface: GhosttySurfaceView) -> Int? {
        tabs.firstIndex { $0.paneTree.contains(surface) }
    }

    private func mountSelectedTab() {
        guard !tabs.isEmpty else { return }
        let previousTab = lastActiveTab
        let tab = selectedTab
        lastActiveTab = tab
        isMountingTab = true
        installPaneRoot()
        if let root = tab.paneTree.rootViewController,
           let host = tabHostViews[ObjectIdentifier(root)] {
            let targetBounds = tabContainerView.bounds
            if host.frame != targetBounds {
                host.frame = targetBounds
            }
            if root.view.frame != host.bounds {
                root.view.frame = host.bounds
            }
            if root.view.needsLayout {
                root.view.layoutSubtreeIfNeeded()
            }
        }
        // Restored split ratios wait for the tab's first real size; this is the first point it has one.
        tab.paneTree.applyPendingFractions()
        synchronizeSurfaceState()
        if let target = tab.focusedSurface ?? tab.paneTree.leaves.first {
            tab.focusedSurface = target
            if target.tspOverlayView?.focusNativeEditorIfEligible() == true {
                target.markFocusedForTspEditor()
            } else {
                window?.makeFirstResponder(target)
            }
            tab.paneTree.updateDimming(activeLeaf: target, enabled: true)
        }
        isMountingTab = false
        if let window, previousTab !== tab {
            invalidateCursorRects(for: previousTab, in: window)
            invalidateCursorRects(for: tab, in: window)
        }
        window?.title = formattedWindowTitle(tab.title)
        refreshTabBar()
        refreshPaneAttentionDots()
        if !tabs.isEmpty, let focused = selectedTab.focusedSurface {
            scheduleFocusDwellIfNeeded(for: focused)
        }
    }

    private func invalidateCursorRects(for tab: TerminalTab?, in window: NSWindow) {
        guard let tab else { return }
        for splitView in tab.paneTree.splitViews {
            window.invalidateCursorRects(for: splitView)
        }
        for surface in tab.paneTree.leaves {
            window.invalidateCursorRects(for: surface)
            if let editor = surface.tspOverlayView?.nativeEditorView {
                window.invalidateCursorRects(for: editor)
            }
        }
    }

    private func unmountPaneRoot(_ root: NSViewController?) {
        guard let root else { return }
        let key = ObjectIdentifier(root)
        if let host = tabHostViews.removeValue(forKey: key) {
            if tabContainerView.activeHostView === host {
                tabContainerView.activeHostView = nil
            }
            host.removeFromSuperview()
        }
        if root.parent === paneContainerController {
            root.view.isHidden = false
            root.view.removeFromSuperview()
            root.removeFromParent()
        }
    }



    /// The quick omp panel has no tab bar to align with, and its titlebar re-lays out the traffic
    /// lights after each nudge (the panel ends up with one button left behind), so it keeps the
    /// native positions.
    private func installTrafficLightObservers() {
        guard !isQuickOmp, let window else { return }
        var observedViews: [NSView] = []
        for type: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
            if let button = window.standardWindowButton(type) {
                observedViews.append(button)
            }
        }
        if let titlebarView = window.standardWindowButton(.closeButton)?.superview {
            observedViews.append(titlebarView)
        }
        if let clipView = tabBarView.superview {
            observedViews.append(clipView)
        }
        for view in observedViews {
            view.postsFrameChangedNotifications = true
            let observer = NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification,
                object: view,
                queue: nil
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.adjustTrafficLights()
                }
            }
            trafficLightObservers.append(observer)
        }
    }

    private func adjustTrafficLights() {
        guard !isQuickOmp, !adjustingTrafficLights, let window else { return }
        adjustingTrafficLights = true
        defer { adjustingTrafficLights = false }

        adjustTabBarHeight()

        guard !window.styleMask.contains(.fullScreen) else { return }
        for type: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
            guard let button = window.standardWindowButton(type) else { continue }
            let baseOrigin: NSPoint
            if let recorded = baseTrafficLightOrigin[type] {
                baseOrigin = recorded
            } else {
                baseOrigin = button.frame.origin
                baseTrafficLightOrigin[type] = baseOrigin
            }
            let deltaY: CGFloat = (button.superview?.isFlipped ?? false) ? 1 : -1
            let targetOrigin = NSPoint(x: baseOrigin.x + 4, y: baseOrigin.y + deltaY)
            if abs(button.frame.origin.x - targetOrigin.x) > 0.1
                || abs(button.frame.origin.y - targetOrigin.y) > 0.1 {
                button.setFrameOrigin(targetOrigin)
            }
        }
    }

    private func adjustTabBarHeight() {
        guard let clipView = tabBarView.superview,
              let titlebarView = clipView.superview else { return }
        let targetHeight = titlebarView.bounds.height
        guard targetHeight > 0 else { return }
        if abs(clipView.frame.origin.y) > 0.1 || abs(clipView.frame.size.height - targetHeight) > 0.1 {
            var frame = clipView.frame
            frame.origin.y = 0
            frame.size.height = targetHeight
            clipView.frame = frame
        }
        if abs(tabBarView.frame.origin.y) > 0.1 || abs(tabBarView.frame.size.height - targetHeight) > 0.1 {
            var frame = tabBarView.frame
            frame.origin.y = 0
            frame.size.height = targetHeight
            tabBarView.frame = frame
            tabBarView.needsLayout = true
            tabBarView.layoutSubtreeIfNeeded()
        }
    }
    private func refreshTabBar() {
        let items = tabs.enumerated().map { index, tab in
            TabBarView.Item(
                title: tab.title,
                isSelected: index == selectedTabIndex,
                isMaximized: tab.paneTree.zoomedLeaf != nil,
                attention: highestUnreadAttention(in: tab)
            )
        }
        let widthChanged = tabBarView.update(items: items, availableWidth: availableTabBarWidth())
        if widthChanged {
            adjustTrafficLights()
        }
    }

    private func availableTabBarWidth() -> CGFloat {
        guard let window else { return TabBarView.maxTabWidth }
        let leadingInset: CGFloat
        if window.styleMask.contains(.fullScreen) {
            leadingInset = 12
        } else {
            let zoomMaxX = window.standardWindowButton(.zoomButton)?.frame.maxX ?? 72
            leadingInset = zoomMaxX + 16
        }
        return max(80, window.frame.width - leadingInset - 16)
    }

    private func synchronizeSurfaceState() {
        guard let window else { return }
        // Offscreen `--no-activate` windows are never `.visible` to the window server; they exist to
        // be driven and captured, so render them as if shown.
        let windowOccluded = !window.isVisible
            || (!isNoActivateMode && !window.occlusionState.contains(.visible))
        for (index, tab) in tabs.enumerated() {
            guard index != selectedTabIndex else { continue }
            for surface in tab.paneTree.leaves {
                surface.setOccluded(true)
                surface.synchronizeWindowFocus(false)
            }
        }
        guard tabs.indices.contains(selectedTabIndex) else { return }
        let tab = tabs[selectedTabIndex]
        let focused = tab.focusedSurface ?? tab.paneTree.leaves.first
        var stagger = 1
        // Un-occlude focused pane first (staggerIndex 0) so its catch-up render runs first.
        if let focused {
            let hiddenByZoom = tab.paneTree.zoomedLeaf != nil && tab.paneTree.zoomedLeaf !== focused
            focused.setOccluded(windowOccluded || hiddenByZoom, catchUpStaggerIndex: 0)
            focused.synchronizeWindowFocus(isEffectivelyActiveWindow)
        }
        for surface in tab.paneTree.leaves where surface !== focused {
            let hiddenByZoom = tab.paneTree.zoomedLeaf != nil && tab.paneTree.zoomedLeaf !== surface
            let occluded = windowOccluded || hiddenByZoom
            surface.setOccluded(occluded, catchUpStaggerIndex: occluded ? 0 : stagger)
            if !occluded { stagger += 1 }
            surface.synchronizeWindowFocus(isEffectivelyActiveWindow)
        }
    }

    // MARK: - Native Dictation (TSP & Raw Terminal Panes)

    private func makeTspDictationCallbacks(
        for surface: GhosttySurfaceView,
        overlay: TspSurfaceView,
        target: SttController.Target
    ) -> SttController.TargetCallbacks {
        guard case .tsp(_, let targetSf, let targetInc, let targetEditorId) = target else {
            preconditionFailure("Expected .tsp target")
        }
        return SttController.TargetCallbacks(
            validateLiveTarget: { [weak surface, weak overlay] in
                guard let surface, let overlay,
                      surface.owner != nil,
                      !overlay.isHidden,
                      let live = overlay.session.activeSurface,
                      live.id == targetSf,
                      live.incarnation == targetInc,
                      overlay.isUsingNativeEditor,
                      overlay.nativeEditorView.activeSurfaceId == targetSf,
                      overlay.nativeEditorView.activeNodeId == targetEditorId,
                      overlay.eligibleNativeDictationEditor(in: live.document, surface: live)?.id == targetEditorId else {
                    return false
                }
                return true
            },
            onStateChanged: { [weak overlay] state in
                overlay?.applyNativeDictationState(state)
            },
            onPartial: { [weak overlay] sid, text in
                overlay?.nativeEditorView.applyDictationPartial(sessionID: sid, text: text)
            },
            onSegment: { [weak overlay] sid, text in
                overlay?.nativeEditorView.commitDictationFinal(sessionID: sid, text: text)
            },
            onSessionEnded: { [weak overlay] sid, cancelled in
                overlay?.nativeEditorView.clearDictationAnchor(sessionID: sid, discardPartial: cancelled)
                overlay?.applyNativeDictationState(.idle)
            }
        )
    }

    private func makeRawPaneDictationCallbacks(for surface: GhosttySurfaceView) -> SttController.TargetCallbacks {
        var hasCommittedSegment = false
        return SttController.TargetCallbacks(
            validateLiveTarget: { [weak self, weak surface] in
                guard let self, let surface, surface.owner != nil, !surface.hasExited else { return false }
                guard surface.tspOverlayView?.blocksRawPaneDictation != true else { return false }
                return self.allSurfaces.contains(where: { $0 === surface })
            },
            onStateChanged: { [weak self, weak surface] state in
                guard let self, let surface else { return }
                for tab in self.tabs {
                    if tab.paneTree.dictationHud(for: surface) != nil {
                        tab.paneTree.setDictationState(state, for: surface)
                        break
                    }
                }
            },
            onPartial: { _, _ in
                // Raw terminal partials stay strictly in the HUD pill (`state.recording.partialPreview`).
            },
            onSegment: { [weak surface] _, text in
                guard let surface else { return }
                let trimmed = text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
                guard !trimmed.isEmpty else { return }
                let formatted = hasCommittedSegment ? " \(trimmed)" : trimmed
                hasCommittedSegment = true
                surface.pasteText(formatted)
            },
            onSessionEnded: { [weak self, weak surface] _, _ in
                guard let self, let surface else { return }
                for tab in self.tabs {
                    if tab.paneTree.dictationHud(for: surface) != nil {
                        tab.paneTree.setDictationState(.idle, for: surface)
                        break
                    }
                }
            }
        )
    }

    @IBAction func toggleDictation(_ sender: Any?) {
        guard !tabs.isEmpty, let surface = selectedTab.focusedSurface else { return }
        if let overlay = surface.tspOverlayView {
            if let tspTarget = overlay.activeNativeDictationTarget() {
                let target = SttController.Target.tsp(
                    paneID: surface.paneID,
                    surfaceId: tspTarget.surfaceId,
                    surfaceIncarnation: tspTarget.surfaceIncarnation,
                    editorNodeId: tspTarget.editorNodeId
                )
                let callbacks = makeTspDictationCallbacks(for: surface, overlay: overlay, target: target)
                sttController.toggle(target: target, callbacks: callbacks)
                return
            }
            if overlay.blocksRawPaneDictation {
                return
            }
        }
        let target = SttController.Target.rawPane(paneID: surface.paneID)
        let callbacks = makeRawPaneDictationCallbacks(for: surface)
        sttController.toggle(target: target, callbacks: callbacks)
    }

    func handleDictationKeyDown(_ event: NSEvent, for surface: GhosttySurfaceView) -> Bool {
        let mods = event.modifierFlags.intersection([.shift, .control, .option, .command])
        guard mods.isEmpty, event.keyCode == 0x35 else { return false }
        if sttController.activeTarget == .rawPane(paneID: surface.paneID) {
            sttController.cancel()
            return true
        }
        return false
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard !tabs.isEmpty else { return false }
        let tab = selectedTab
        switch menuItem.action {
        case #selector(toggleDictation(_:)):
            guard let surface = tab.focusedSurface else {
                menuItem.title = "Start Dictation"
                return false
            }
            menuItem.title = sttController.isActive(for: surface.paneID) ? "Stop Dictation" : "Start Dictation"
            return true
        case #selector(splitRight(_:)), #selector(splitDown(_:)):
            return canMutatePanes && !isQuickOmp
        case #selector(toggleMaximizePane(_:)):
            return tab.paneTree.leaves.count > 1 || tab.paneTree.zoomedLeaf != nil
        case #selector(equalizePanes(_:)):
            return tab.paneTree.leaves.count > 1 && tab.paneTree.zoomedLeaf == nil
        case #selector(focusPaneLeft(_:)), #selector(focusPaneRight(_:)),
             #selector(focusPaneUp(_:)), #selector(focusPaneDown(_:)):
            return tab.paneTree.leaves.count > 1 && tab.paneTree.zoomedLeaf == nil
        case #selector(selectPreviousTab(_:)), #selector(selectNextTab(_:)):
            return tabs.count > 1
        case #selector(findInPane(_:)):
            return tab.focusedSurface != nil
        case #selector(findNext(_:)), #selector(findPrevious(_:)):
            guard let surface = tab.focusedSurface else { return false }
            return tab.paneTree.isSearchVisible(for: surface)
        case #selector(useSelectionForFind(_:)):
            return tab.focusedSurface?.hasSelection ?? false
        default:
            return true
        }
    }

    var allSurfaces: [GhosttySurfaceView] {
        tabs.flatMap { $0.paneTree.leaves }
    }

    func manifest() -> MuxWindowManifest? {
        guard !tabs.isEmpty, let window else { return nil }
        let tabManifests = tabs.compactMap { tab -> MuxTabManifest? in
            guard let root = tab.paneTree.muxNode(paneID: { $0.paneID }),
                  let focused = tab.focusedSurface ?? tab.paneTree.leaves.first else { return nil }
            return MuxTabManifest(
                id: tab.id, customTitle: tab.customTitle, root: root,
                focusedPaneID: focused.paneID, zoomedPaneID: tab.paneTree.zoomedLeaf?.paneID
            )
        }
        guard tabs.indices.contains(selectedTabIndex) else { return nil }
        let frame = window.frame
        return MuxWindowManifest(
            id: muxWindowID,
            frame: MuxRect(x: frame.minX, y: frame.minY, width: frame.width, height: frame.height),
            tabs: tabManifests,
            selectedTabID: tabs[selectedTabIndex].id,
            isQuickOmp: isQuickOmp ? true : nil
        )
    }

    fileprivate func publishLayout() {
        session.workspaceDidChange()
    }

    private func installPaneRoot() {
        guard !tabs.isEmpty, let root = selectedTab.paneTree.rootViewController else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        let validRoots = Set(tabs.compactMap { $0.paneTree.rootViewController.map(ObjectIdentifier.init) })
        for child in paneContainerController.children where !validRoots.contains(ObjectIdentifier(child)) {
            unmountPaneRoot(child)
        }
        for key in Array(tabHostViews.keys) where !validRoots.contains(key) {
            if let host = tabHostViews.removeValue(forKey: key) {
                if tabContainerView.activeHostView === host {
                    tabContainerView.activeHostView = nil
                }
                host.removeFromSuperview()
            }
        }

        let key = ObjectIdentifier(root)
        let host: TabHostView
        if let existing = tabHostViews[key], root.parent === paneContainerController {
            host = existing
            if root.view.superview !== host {
                host.mount(root.view)
            }
        } else {
            if root.parent !== paneContainerController {
                paneContainerController.addChild(root)
            }
            host = TabHostView(frame: tabContainerView.bounds)
            host.translatesAutoresizingMaskIntoConstraints = true
            host.autoresizingMask = []
            host.mount(root.view)
            tabContainerView.addSubview(host)
            tabHostViews[key] = host
        }

        if host.frame != tabContainerView.bounds {
            host.frame = tabContainerView.bounds
        }
        if root.view.frame != host.bounds {
            root.view.frame = host.bounds
        }
        if root.view.isHidden {
            root.view.isHidden = false
        }

        let previousHost = tabContainerView.activeHostView
        if previousHost !== host {
            previousHost?.isTabActive = false
        }
        host.isTabActive = true
        tabContainerView.activeHostView = host
        for (_, other) in tabHostViews where other !== host && other.isTabActive {
            other.isTabActive = false
        }
    }


    private func presentSurfaceError(_ error: Error) {
        if isNoActivateMode {
            NSLog("cterm(no-activate): surface error: %@", error.localizedDescription)
            return
        }
        let alert = NSAlert(error: error)
        if let window { alert.beginSheetModal(for: window) }
        else { alert.runModal() }
    }
}
