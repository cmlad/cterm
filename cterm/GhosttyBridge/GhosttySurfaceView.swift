import AppKit
import CoreText
import GhosttyKit

@MainActor
final class GhosttySurfaceView: NSView, NSTextInputClient, NSMenuItemValidation {
    enum SurfaceError: LocalizedError {
        case allocationFailed

        var errorDescription: String? { "Ghostty could not create a terminal surface." }
    }

    private let runtime: GhosttyRuntime
    private unowned let muxClient: MuxClient
    let paneID: MuxPaneID
    private var surface: ghostty_surface_t?
    weak var owner: TerminalWindowController?
    let paneNumber: Int
    private(set) var ompSessionFile: String?
    /// Git remote URL a shell wrapper reports (`OSC 1337;SetUserVar=git_remote=<base64>`) before
    /// launching omp; resolves footer PR links when the repo is not on this Mac (ssh panes).
    private(set) var gitRemoteURL: String?
    private var pendingInitialInput: Data?
    private var lastDesiredPaneSize: MuxPaneSize?

    private(set) var terminalTitle = ""
    /// Title from the TSP surface open; shown only while the program has set no OSC title, so a
    /// restored or late surface open cannot mask the program's own title (omp: the session name).
    private var tspTitle = ""
    private(set) var workingDirectory: String
    private(set) var executableName: String
    private(set) var hasExited = false
    var onShutdown: (() -> Void)?
    private(set) var isMuxReady = false
    private var bootstrapGeneration: UInt64?

    var displayTitle: String {
        let trimmed = (terminalTitle.isEmpty ? tspTitle : terminalTitle)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let dir = Self.formatDirectory(
            workingDirectory,
            home: FileManager.default.homeDirectoryForCurrentUser.path
        )
        if !trimmed.isEmpty, trimmed != dir, trimmed != workingDirectory {
            return trimmed
        }
        guard !executableName.isEmpty else { return dir }
        return "\(executableName) \(dir)"
    }

    var formattedWorkingDirectory: String {
        Self.formatDirectory(
            workingDirectory,
            home: FileManager.default.homeDirectoryForCurrentUser.path
        )
    }

    /// Session name derived from OSC 0/2 terminal title when distinct from generic `omp`/shell names.
    var tspSessionName: String {
        var raw = terminalTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["π ", "omp - ", "omp: ", "omp — "] {
            if raw.hasPrefix(prefix) {
                raw = String(raw.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        if raw.isEmpty || raw == "omp" || raw == executableName || raw == formattedWorkingDirectory {
            return ""
        }
        return raw
    }

    private static func defaultShellName() -> String {
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        let base = (shell as NSString).lastPathComponent
        return base.isEmpty ? "zsh" : base
    }

    private static func formatDirectory(_ path: String, home: String) -> String {
        guard !path.isEmpty else { return "~" }
        if path == home { return "~" }
        if path.hasPrefix(home + "/") {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }
    private(set) var pendingClipboardRequest: GhosttyRuntime.ClipboardConfirmationRequest?
    private var markedText = NSMutableAttributedString()
    private var keyTextAccumulator: [String]?
    private var pendingClipboardAlert: NSAlert?
    private var eventMonitor: Any?
    private var screenObserver: NSObjectProtocol?
    private var cursor = NSCursor.iBeam
    private var mouseIsInside = false
    private var mouseVisible = true
    private var cellSize = NSSize.zero
    private var rendererHealthy = true
    private var hoveredURL: String?
    private var focused = false
    private var occluded = true
    private var ghosttyOccluded = true
    private var passwordInput = false
    private var suppressNextLeftMouseUp = false
    private var pressureStage = 0
    private var leadSurrogate: UInt16?
    private var lastPerformKeyEvent: TimeInterval?
    private var searchDebounceWorkItem: DispatchWorkItem?
    let id = UUID()
    let attentionTracker = AgentAttentionTracker()
    /// Starts with this pane's occlusion: a pane that is not on screen (unshown window, background
    /// tab) must not lay out its TSP transcript for every restore batch.
    weak var tspOverlayView: TspSurfaceView? {
        didSet {
            tspOverlayView?.isApplyingLazyHeader = isApplyingLazyHeader
            tspOverlayView?.setOccluded(occluded)
            updateGhosttyOcclusion()
        }
    }
    private(set) var isApplyingCheckpoint = false
    private(set) var isApplyingLazyHeader = false {
        didSet { tspOverlayView?.isApplyingLazyHeader = isApplyingLazyHeader }
    }
    private(set) lazy var tspSession: TspSession = {
        let session = TspSession(role: .mirror) { [weak self] data in
            self?.forwardExternalWrite(data)
        }
        session.onUpdate = { [weak self] in
            guard let self, !self.isApplyingLazyHeader else { return }
            self.tspOverlayView?.scheduleRender()
        }
        session.onLoadOlderHistory = { [weak self] surfaceID, incarnation, throughNodeID in
            guard let self, self.muxClient.serverSupportsTspWindow else { return }
            self.muxClient.send(.tspLoadHistory(MuxTspLoadHistory(
                paneID: self.paneID,
                surfaceID: surfaceID,
                incarnation: incarnation,
                throughNodeID: throughNodeID
            )))
        }
        session.onSearchUnloaded = { [weak self] surfaceID, incarnation, requestID, query in
            guard let self, self.muxClient.serverSupportsTspWindow else { return }
            self.muxClient.send(.tspSearch(MuxTspSearch(
                paneID: self.paneID,
                surfaceID: surfaceID,
                incarnation: incarnation,
                requestID: requestID,
                query: query
            )))
        }
        session.onTitleChange = { [weak self] title in
            guard let self else { return }
            let next = title ?? ""
            guard next != self.tspTitle else { return }
            self.tspTitle = next
            if self.terminalTitle.isEmpty {
                self.owner?.surfaceTitleDidChange(self)
            }
        }
        session.onUserInteraction = { [weak self] in
            guard let self else { return }
            self.owner?.surfaceDidReceiveUserInput(self)
        }
        session.onRendered = { [weak self] surfaceID, incarnation, sequence, consumed in
            guard let self else { return }
            self.muxClient.send(.tspRendered(MuxTspRendered(
                paneID: self.paneID,
                surfaceID: surfaceID,
                incarnation: incarnation,
                updateSequence: sequence,
                consumedTransients: consumed
            )))
        }
        session.onMirrorInteraction = { [weak self] surfaceID, incarnation, payload in
            guard let self else { return }
            self.muxClient.send(.tspInteraction(MuxTspInteraction(
                paneID: self.paneID,
                surfaceID: surfaceID,
                incarnation: incarnation,
                payload: payload
            )))
        }
        return session
    }()
    var cSurface: ghostty_surface_t? { surface }
    var needsConfirmQuit: Bool {
        !hasExited && (surface.map(ghostty_surface_needs_confirm_quit) ?? false)
    }
    var hasSelection: Bool { surface.map(ghostty_surface_has_selection) ?? false }
    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { false }

    init(
        runtime: GhosttyRuntime,
        muxClient: MuxClient,
        paneID: MuxPaneID
    ) throws {
        self.runtime = runtime
        self.muxClient = muxClient
        self.paneID = paneID
        self.workingDirectory = FileManager.default.homeDirectoryForCurrentUser.path
        self.executableName = Self.defaultShellName()
        self.paneNumber = paneID.ompPaneNumber
        super.init(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        appearance = NSAppearance(named: .darkAqua)

        var config = ghostty_surface_config_new()
        config.platform_tag = GHOSTTY_PLATFORM_MACOS
        config.platform = ghostty_platform_u(macos: ghostty_platform_macos_s(
            nsview: Unmanaged.passUnretained(self).toOpaque()
        ))
        config.userdata = Unmanaged.passUnretained(self).toOpaque()
        config.scale_factor = Double(NSScreen.main?.backingScaleFactor ?? 1)
        config.context = GHOSTTY_SURFACE_CONTEXT_WINDOW
        config.external = true

        let created = ghostty_surface_new(runtime.cApp, &config)
        guard let created else { throw SurfaceError.allocationFailed }
        surface = created
        ghostty_surface_set_color_scheme(created, GHOSTTY_COLOR_SCHEME_DARK)
        ghostty_surface_set_occlusion(created, false)

        eventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyUp, .leftMouseDown]
        ) { [weak self] event in
            let consumed = MainActor.assumeIsolated {
                self?.handleLocalEvent(event) == nil
            }
            return consumed ? nil : event
        }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeScreenNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let transferred = CBridgeTransfer(value: notification)
            MainActor.assumeIsolated { self?.windowDidChangeScreen(transferred.value) }
        }
        updateTrackingAreas()
        updateGeometry()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    isolated deinit {
        shutdown()
    }

    func shutdown() {
        let shutdownCallback = onShutdown
        onShutdown = nil
        shutdownCallback?()
        cancelPendingSearch()
        isMuxReady = false
        cancelPendingClipboardRequest()
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            self.eventMonitor = nil
        }
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
            self.screenObserver = nil
        }
        trackingAreas.forEach(removeTrackingArea)
        SecureInput.shared.removeScoped(ObjectIdentifier(self))
        if let surface {
            ghostty_surface_free(surface)
            self.surface = nil
        }
    }

    func requestClose() {
        if let surface { ghostty_surface_request_close(surface) }
    }

    func didRequestClose(processAlive: Bool) {
        if !processAlive { tspSession.handleProcessExit() }
        owner?.surfaceDidRequestClose(self, processAlive: processAlive)
    }

    func setOccluded(_ value: Bool, catchUpStaggerIndex: Int = 0) {
        guard occluded != value else { return }
        occluded = value
        // AppKit picks a drop target by registered types, not `hitTest`, so a background tab's pane
        // (hidden only by its layer) would take drops meant for the visible tab.
        if value {
            unregisterDraggedTypes()
        } else {
            registerForDraggedTypes([.fileURL, .string])
        }
        updateGhosttyOcclusion()
        tspSession.setVisible(!value)
        tspOverlayView?.setOccluded(value, catchUpStaggerIndex: catchUpStaggerIndex)
        muxClient.visibility(paneID, visible: !value)
    }

    func updateGhosttyOcclusion() {
        let effective = occluded || (tspOverlayView?.isHidden == false)
        guard ghosttyOccluded != effective else { return }
        ghosttyOccluded = effective
        if effective {
            mouseIsInside = false
            if hoveredURL != nil { setHoveredURL(nil) }
        }
        window?.invalidateCursorRects(for: self)
        if let surface { ghostty_surface_set_occlusion(surface, !effective) }
    }


    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            suppressNextLeftMouseUp = false
            applyFocus(true)
            owner?.surfaceDidFocus(self)
            if tspOverlayView?.focusNativeEditorIfEligible() == true {
                return accepted
            }
        }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let accepted = super.resignFirstResponder()
        if accepted {
            suppressNextLeftMouseUp = false
            applyFocus(false)
        }
        return accepted
    }

    func synchronizeWindowFocus(_ windowIsKey: Bool) {
        let isFocusedHere = window?.firstResponder === self
            || (tspOverlayView?.containsFirstResponder(in: window) == true)
        applyFocus(windowIsKey && isFocusedHere)
    }

    func markFocusedForTspEditor() {
        if window?.isKeyWindow == true || owner?.isEffectivelyActiveWindow == true {
            applyFocus(true)
            owner?.surfaceDidFocus(self)
        }
    }

    private func applyFocus(_ value: Bool) {
        guard focused != value else { return }
        focused = value
        if let surface { ghostty_surface_set_focus(surface, value) }
        muxClient.focus(paneID, focused: value)
        if passwordInput {
            SecureInput.shared.setScoped(ObjectIdentifier(self), focused: value)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateGeometry()
        updateDisplayID()
    }

    override func layout() {
        super.layout()
        updateGeometry()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        if let window {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer?.contentsScale = window.backingScaleFactor
            CATransaction.commit()
        }
        updateGeometry()
    }

    private func updateGeometry() {
        guard let surface else { return }
        let backingBounds = convertToBacking(bounds)
        let scaleX = bounds.width > 0 ? backingBounds.width / bounds.width : window?.backingScaleFactor ?? 1
        let scaleY = bounds.height > 0 ? backingBounds.height / bounds.height : window?.backingScaleFactor ?? 1
        ghostty_surface_set_content_scale(surface, scaleX, scaleY)
        ghostty_surface_set_size(
            surface,
            UInt32(max(1, backingBounds.width.rounded(.down))),
            UInt32(max(1, backingBounds.height.rounded(.down)))
        )
        updateTspGeometry()
    }

    private func windowDidChangeScreen(_ notification: Notification) {
        guard notification.object as? NSWindow === window else { return }
        updateDisplayID()
        viewDidChangeBackingProperties()
    }

    private func updateDisplayID() {
        guard let surface else { return }
        let number = window?.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        ghostty_surface_set_display_id(surface, number?.uint32Value ?? 0)
    }

    private func handleLocalEvent(_ event: NSEvent) -> NSEvent? {
        switch event.type {
        case .keyUp:
            guard event.modifierFlags.contains(.command), focused else { return event }
            keyUp(with: event)
            return nil
        case .leftMouseDown:
            guard let window, event.window === window,
                  let contentView = window.contentView else { return event }
            let location = contentView.convert(event.locationInWindow, from: nil)
            guard contentView.hitTest(location) === self else { return event }
            suppressNextLeftMouseUp = false
            guard window.firstResponder !== self else { return event }
            if NSApp.isActive && window.isKeyWindow {
                window.makeFirstResponder(self)
                suppressNextLeftMouseUp = true
                return nil
            }
            window.makeFirstResponder(self)
            return event
        default:
            return event
        }
    }

    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .inVisibleRect, .activeAlways],
            owner: self,
            userInfo: nil
        ))
    }

    override func resetCursorRects() {
        discardCursorRects()
        guard !ghosttyOccluded else { return }
        addCursorRect(bounds, cursor: mouseVisible ? cursor : .arrow)
    }

    override func mouseEntered(with event: NSEvent) {
        guard !ghosttyOccluded else { return }
        mouseIsInside = true
        updateMousePosition(event)
        window?.invalidateCursorRects(for: self)
    }

    override func mouseExited(with event: NSEvent) {
        guard mouseIsInside else { return }
        mouseIsInside = false
        if hoveredURL != nil { setHoveredURL(nil) }
        if NSEvent.pressedMouseButtons == 0, let surface {
            ghostty_surface_mouse_pos(surface, -1, -1, GhosttyInput.ghosttyModifiers(event.modifierFlags))
        }
    }

    override func mouseMoved(with event: NSEvent) {
        guard !ghosttyOccluded else { return }
        updateMousePosition(event)
    }
    override func mouseDragged(with event: NSEvent) { updateMousePosition(event) }
    override func rightMouseDragged(with event: NSEvent) { updateMousePosition(event) }
    override func otherMouseDragged(with event: NSEvent) { updateMousePosition(event) }

    private func updateMousePosition(_ event: NSEvent) {
        guard let surface else { return }
        let point = convert(event.locationInWindow, from: nil)
        ghostty_surface_mouse_pos(
            surface,
            point.x,
            bounds.height - point.y,
            GhosttyInput.ghosttyModifiers(event.modifierFlags)
        )
    }

    override func mouseDown(with event: NSEvent) {
        sendMouseButton(event, state: GHOSTTY_MOUSE_PRESS, button: GHOSTTY_MOUSE_LEFT)
    }

    override func mouseUp(with event: NSEvent) {
        if suppressNextLeftMouseUp {
            suppressNextLeftMouseUp = false
            return
        }
        pressureStage = 0
        sendMouseButton(event, state: GHOSTTY_MOUSE_RELEASE, button: GHOSTTY_MOUSE_LEFT)
        if let surface { ghostty_surface_mouse_pressure(surface, 0, 0) }
    }

    override func rightMouseDown(with event: NSEvent) {
        guard sendMouseButton(event, state: GHOSTTY_MOUSE_PRESS, button: GHOSTTY_MOUSE_RIGHT) else {
            super.rightMouseDown(with: event)
            return
        }
    }

    override func rightMouseUp(with event: NSEvent) {
        guard sendMouseButton(event, state: GHOSTTY_MOUSE_RELEASE, button: GHOSTTY_MOUSE_RIGHT) else {
            super.rightMouseUp(with: event)
            return
        }
    }

    override func otherMouseDown(with event: NSEvent) {
        _ = sendMouseButton(event, state: GHOSTTY_MOUSE_PRESS, button: GhosttyInput.mouseButton(event.buttonNumber))
    }

    override func otherMouseUp(with event: NSEvent) {
        _ = sendMouseButton(event, state: GHOSTTY_MOUSE_RELEASE, button: GhosttyInput.mouseButton(event.buttonNumber))
    }

    @discardableResult
    private func sendMouseButton(
        _ event: NSEvent,
        state: ghostty_input_mouse_state_e,
        button: ghostty_input_mouse_button_e
    ) -> Bool {
        guard let surface else { return false }
        return ghostty_surface_mouse_button(
            surface, state, button, GhosttyInput.ghosttyModifiers(event.modifierFlags)
        )
    }

    override func scrollWheel(with event: NSEvent) {
        guard let surface else { return }
        var x = event.scrollingDeltaX
        var y = event.scrollingDeltaY
        if event.hasPreciseScrollingDeltas {
            x *= 2
            y *= 2
        }
        ghostty_surface_mouse_scroll(surface, x, y, GhosttyInput.scrollModifiers(for: event))
    }

    override func pressureChange(with event: NSEvent) {
        guard let surface else { return }
        pressureStage = event.stage
        ghostty_surface_mouse_pressure(surface, UInt32(event.stage), Double(event.pressure))
    }

    override func keyDown(with event: NSEvent) {
        if owner?.handleDictationKeyDown(event, for: self) == true {
            return
        }
        guard let surface else {
            interpretKeyEvents([event])
            return
        }
        // TSP §7.1 chat paging: plain PgUp/PgDn scrolls inline `main` locally when dock editor is focused.
        let plainMods = event.modifierFlags.intersection([.shift, .control, .option, .command]).isEmpty
        if tspOverlayView?.isHidden == false,
           plainMods,
           (event.keyCode == 0x74 || event.keyCode == 0x79),
           tspSession.shouldInterceptPageKey() {
            tspOverlayView?.scrollMainPage(up: event.keyCode == 0x74)
            return
        }
        if tspOverlayView?.isHidden == false,
           plainMods,
           (event.keyCode == 0x24 || event.keyCode == 0x4C),
           tspSession.acceptSelectedAutocomplete() {
            return
        }
        if tspOverlayView?.isHidden == false,
           plainMods,
           event.keyCode == 0x35,
           tspOverlayView?.handleTopmostTapeEscape() == true {
            return
        }
        if tspOverlayView?.isHidden == false,
           tspSession.isLiveOmpInput,
           event.modifierFlags.intersection([.shift, .control, .option, .command]) == .option,
           event.charactersIgnoringModifiers?.lowercased() == "a" {
            tspSession.sendRawPty(Data([0x1B, 0x61]))
            return
        }

        owner?.surfaceDidReceiveUserInput(self)
        let translatedGhostty = ghostty_surface_key_translation_mods(
            surface,
            GhosttyInput.ghosttyModifiers(event.modifierFlags)
        )
        let desired = GhosttyInput.eventModifiers(translatedGhostty)
        var translationFlags = event.modifierFlags
        for flag in [NSEvent.ModifierFlags.shift, .control, .option, .command] {
            if desired.contains(flag) { translationFlags.insert(flag) } else { translationFlags.remove(flag) }
        }
        let translationEvent: NSEvent
        if translationFlags == event.modifierFlags {
            translationEvent = event
        } else {
            translationEvent = NSEvent.keyEvent(
                with: event.type,
                location: event.locationInWindow,
                modifierFlags: translationFlags,
                timestamp: event.timestamp,
                windowNumber: event.windowNumber,
                context: nil,
                characters: event.characters(byApplyingModifiers: translationFlags) ?? "",
                charactersIgnoringModifiers: event.charactersIgnoringModifiers ?? "",
                isARepeat: event.isARepeat,
                keyCode: event.keyCode
            ) ?? event
        }

        let action = event.isARepeat ? GHOSTTY_ACTION_REPEAT : GHOSTTY_ACTION_PRESS
        let hadMarkedText = hasMarkedText()
        keyTextAccumulator = []
        lastPerformKeyEvent = nil
        interpretKeyEvents([translationEvent])
        let committed = keyTextAccumulator ?? []
        keyTextAccumulator = nil
        syncPreedit(clearIfNeeded: hadMarkedText)
        let composing = hasMarkedText() || hadMarkedText

        if hadMarkedText, !committed.isEmpty {
            for text in committed where !Self.shouldSuppressComposingControlInput(text, composing: composing) {
                _ = committedTextAction(action, text: text)
            }
            if shouldReplayCommittedPreeditKey(translationEvent) {
                _ = sendKeyEvent(
                    action,
                    event: event,
                    translationEvent: translationEvent
                )
            }
            return
        }

        if committed.isEmpty {
            if !Self.shouldSuppressComposingControlInput(translationEvent.characters, composing: composing) {
                _ = sendKeyEvent(
                    action,
                    event: event,
                    translationEvent: translationEvent,
                    text: translationEvent.ghosttyCharacters,
                    composing: composing
                )
            }
        } else {
            for text in committed where !Self.shouldSuppressComposingControlInput(text, composing: composing) {
                _ = sendKeyEvent(
                    action,
                    event: event,
                    translationEvent: translationEvent,
                    text: text
                )
            }
        }
    }

    override func keyUp(with event: NSEvent) {
        _ = sendKeyEvent(GHOSTTY_ACTION_RELEASE, event: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder !== self {
            return super.performKeyEquivalent(with: event)
        }
        guard event.type == .keyDown, focused else { return false }

        let equivalent: String
        switch event.charactersIgnoringModifiers {
        case "\r":
            guard event.modifierFlags.contains(.control) else { return false }
            equivalent = "\r"
        case "/":
            guard event.modifierFlags.contains(.control),
                  event.modifierFlags.isDisjoint(with: [.shift, .command, .option]) else {
                return false
            }
            equivalent = "_"
        default:
            guard event.timestamp != 0 else { return false }
            guard event.modifierFlags.contains(.command)
                    || event.modifierFlags.contains(.control) else {
                lastPerformKeyEvent = nil
                return false
            }
            if lastPerformKeyEvent == event.timestamp {
                lastPerformKeyEvent = nil
                equivalent = event.characters ?? ""
            } else {
                lastPerformKeyEvent = event.timestamp
                return false
            }
        }

        guard let finalEvent = NSEvent.keyEvent(
            with: .keyDown,
            location: event.locationInWindow,
            modifierFlags: event.modifierFlags,
            timestamp: event.timestamp,
            windowNumber: event.windowNumber,
            context: nil,
            characters: equivalent,
            charactersIgnoringModifiers: equivalent,
            isARepeat: event.isARepeat,
            keyCode: event.keyCode
        ) else { return false }
        keyDown(with: finalEvent)
        return true
    }

    override func flagsChanged(with event: NSEvent) {
        if hasMarkedText() { return }
        guard let pressed = ModifierKeyState.isPressed(
            keyCode: event.keyCode,
            flags: event.modifierFlags
        ) else { return }
        _ = sendKeyEvent(
            pressed ? GHOSTTY_ACTION_PRESS : GHOSTTY_ACTION_RELEASE,
            event: event
        )
    }

    private func sendKeyEvent(
        _ action: ghostty_input_action_e,
        event: NSEvent,
        translationEvent: NSEvent? = nil,
        text: String? = nil,
        composing: Bool = false
    ) -> Bool {
        guard let surface else { return false }
        var input = event.ghosttyKeyEvent(action, translationMods: translationEvent?.modifierFlags)
        input.composing = composing
        if let text, !text.isEmpty,
           let first = text.unicodeScalars.first,
           first.value >= 0x20, first.value != 0x7F {
            return text.withCString { pointer in
                input.text = pointer
                return ghostty_surface_key(surface, input)
            }
        }
        return ghostty_surface_key(surface, input)
    }

    private func committedTextAction(_ action: ghostty_input_action_e, text: String) -> Bool {
        guard let surface else { return false }
        var input = ghostty_input_key_s()
        input.action = action
        input.keycode = 0
        input.mods = GHOSTTY_MODS_NONE
        input.consumed_mods = GHOSTTY_MODS_NONE
        return text.withCString { pointer in
            input.text = pointer
            return ghostty_surface_key(surface, input)
        }
    }

    private func shouldReplayCommittedPreeditKey(_ event: NSEvent) -> Bool {
        switch event.keyCode {
        case 0x7D, 0x7C, 0x7E:
            return true
        case 0x7B:
            // Don't replay plain left-arrow because AppKit already leaves
            // the caret in place after Korean IMEs commit preedit text.
            return !event.modifierFlags.isDisjoint(with: [.shift, .control, .option, .command])
        default:
            return false
        }
    }

    private static func shouldSuppressComposingControlInput(_ text: String?, composing: Bool) -> Bool {
        guard composing, let text else { return false }
        let scalars = text.unicodeScalars
        guard let scalar = scalars.first,
              scalars.index(after: scalars.startIndex) == scalars.endIndex else { return false }
        return scalar.value < 0x20
    }

    func hasMarkedText() -> Bool { markedText.length > 0 }

    func markedRange() -> NSRange {
        markedText.length > 0 ? NSRange(location: 0, length: markedText.length) : NSRange(location: NSNotFound, length: 0)
    }

    func selectedRange() -> NSRange {
        guard let surface else { return NSRange(location: NSNotFound, length: 0) }
        var text = ghostty_text_s()
        guard ghostty_surface_read_selection(surface, &text) else {
            return NSRange(location: NSNotFound, length: 0)
        }
        defer { ghostty_surface_free_text(surface, &text) }
        return NSRange(location: Int(text.offset_start), length: Int(text.offset_len))
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        if let attributed = string as? NSAttributedString {
            markedText = NSMutableAttributedString(attributedString: attributed)
        } else if let value = string as? String {
            markedText = NSMutableAttributedString(string: value)
        }
        if keyTextAccumulator == nil { syncPreedit() }
    }

    func unmarkText() {
        guard markedText.length > 0 else { return }
        markedText.mutableString.setString("")
        syncPreedit()
    }

    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }

    func attributedSubstring(
        forProposedRange range: NSRange,
        actualRange: NSRangePointer?
    ) -> NSAttributedString? {
        guard range.length > 0, let surface else { return nil }
        var text = ghostty_text_s()
        guard ghostty_surface_read_selection(surface, &text) else { return nil }
        defer { ghostty_surface_free_text(surface, &text) }
        actualRange?.pointee = NSRange(location: Int(text.offset_start), length: Int(text.offset_len))
        var attributes: [NSAttributedString.Key: Any] = [:]
        if let rawFont = ghostty_surface_quicklook_font(surface) {
            let font = Unmanaged<CTFont>.fromOpaque(rawFont)
            attributes[.font] = font.takeUnretainedValue()
            font.release()
        }
        return NSAttributedString(string: String(cString: text.text), attributes: attributes)
    }

    func characterIndex(for point: NSPoint) -> Int { 0 }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        if let rect = tspOverlayView?.focusedCaretScreenRect() {
            return rect
        }
        guard let surface else { return window?.convertToScreen(convert(bounds, to: nil)) ?? bounds }
        var x = 0.0
        var y = 0.0
        var width = Double(cellSize.width)
        var height = Double(cellSize.height)
        ghostty_surface_ime_point(surface, &x, &y, &width, &height)
        let rect = NSRect(
            x: x,
            y: bounds.height - y,
            width: range.length == 0 ? 0 : width,
            height: max(height, cellSize.height)
        )
        let windowRect = convert(rect, to: nil)
        return window?.convertToScreen(windowRect) ?? windowRect
    }

    func insertText(_ string: Any, replacementRange: NSRange) {
        var value = ""
        if let attributed = string as? NSAttributedString {
            value = attributed.string
        } else if let string = string as? NSString {
            if string.length == 1 {
                let unit = string.character(at: 0)
                if (0xD800...0xDBFF).contains(unit) {
                    leadSurrogate = unit
                } else if (0xDC00...0xDFFF).contains(unit), let leadSurrogate {
                    let scalar = 0x10000 + ((UInt32(leadSurrogate) - 0xD800) << 10) + (UInt32(unit) - 0xDC00)
                    value = UnicodeScalar(scalar).map(String.init) ?? ""
                    self.leadSurrogate = nil
                } else {
                    value = string as String
                    leadSurrogate = nil
                }
            } else {
                value = string as String
                leadSurrogate = nil
            }
        } else if let string = string as? String {
            value = string
            leadSurrogate = nil
        }
        unmarkText()
        if keyTextAccumulator != nil {
            keyTextAccumulator?.append(value)
        } else if !value.isEmpty {
            _ = committedTextAction(GHOSTTY_ACTION_PRESS, text: value)
        }
    }

    override func doCommand(by selector: Selector) {
        if let lastPerformKeyEvent,
           let current = NSApp.currentEvent,
           lastPerformKeyEvent == current.timestamp {
            NSApp.sendEvent(current)
        }
    }

    private func syncPreedit(clearIfNeeded: Bool = true) {
        guard let surface else { return }
        tspOverlayView?.preeditText = markedText.length > 0 ? markedText.string : ""
        if markedText.length > 0 {
            let value = markedText.string
            value.withCString { pointer in
                ghostty_surface_preedit(surface, pointer, UInt(value.lengthOfBytes(using: .utf8)))
            }
        } else if clearIfNeeded {
            ghostty_surface_preedit(surface, nil, 0)
        }
    }

    @IBAction func copy(_ sender: Any?) { performBinding("copy_to_clipboard") }
    @IBAction func paste(_ sender: Any?) { performBinding("paste_from_clipboard") }
    @IBAction override func selectAll(_ sender: Any?) { performBinding("select_all") }
    @IBAction func increaseFontSize(_ sender: Any?) { performBinding("increase_font_size:1") }
    @IBAction func decreaseFontSize(_ sender: Any?) { performBinding("decrease_font_size:1") }
    @IBAction func resetFontSize(_ sender: Any?) { performBinding("reset_font_size") }
    @IBAction func clearTerminal(_ sender: Any?) { performBinding("clear_screen") }

    /// Reads terminal text directly from Ghostty's screen buffer (bypasses Metal GPU capture).
    /// `scope`: `"viewport"` (default), `"active"`, `"screen"`, or `"selection"`.
    func readTerminalText(scope: String = "viewport") -> String? {
        guard let surface else { return nil }
        var text = ghostty_text_s()
        if scope == "selection" {
            guard ghostty_surface_read_selection(surface, &text) else { return "" }
            defer { ghostty_surface_free_text(surface, &text) }
            guard let ptr = text.text else { return "" }
            return String(cString: ptr)
        }
        let tag: ghostty_point_tag_e
        switch scope {
        case "screen": tag = GHOSTTY_POINT_SCREEN
        case "active": tag = GHOSTTY_POINT_ACTIVE
        default: tag = GHOSTTY_POINT_VIEWPORT
        }
        let selection = ghostty_selection_s(
            top_left: ghostty_point_s(tag: tag, coord: GHOSTTY_POINT_COORD_TOP_LEFT, x: 0, y: 0),
            bottom_right: ghostty_point_s(tag: tag, coord: GHOSTTY_POINT_COORD_BOTTOM_RIGHT, x: 0, y: 0),
            rectangle: false
        )
        guard ghostty_surface_read_text(surface, selection, &text) else { return nil }
        defer { ghostty_surface_free_text(surface, &text) }
        guard let ptr = text.text else { return "" }
        if text.text_len > 0 {
            let bytes = UnsafeBufferPointer(start: ptr, count: Int(text.text_len))
            return String(decoding: bytes.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
        return String(cString: ptr)
    }

    func terminalGridMetrics() -> [String: Any] {
        guard let surface else { return [:] }
        let s = ghostty_surface_size(surface)
        return [
            "columns": Int(s.columns),
            "rows": Int(s.rows),
            "width_px": Int(s.width_px),
            "height_px": Int(s.height_px),
            "cell_width_px": Int(s.cell_width_px),
            "cell_height_px": Int(s.cell_height_px),
            "focused": focused,
            "has_selection": hasSelection,
        ]
    }

    /// The omp overlay that takes find instead of the grid it covers while its surface is up.
    private var tspFindTarget: TspSurfaceView? {
        guard let tsp = tspOverlayView, tspSession.activeSurface != nil else { return nil }
        if tsp.onFindResultsChanged == nil {
            tsp.onFindResultsChanged = { [weak self] total, selected in
                self?.handleSearchTotal(total)
                self?.handleSearchSelected(selected)
            }
        }
        return tsp
    }

    /// Whether the search bar searches the omp transcript rather than the terminal grid.
    var routesSearchToTsp: Bool { tspFindTarget != nil }

    func beginSearchAction() {
        if tspFindTarget != nil {
            handleStartSearch(needle: nil)
            return
        }
        performBinding("start_search")
    }
    func endSearchAction() {
        cancelPendingSearch()
        if let tsp = tspOverlayView, tsp.isFindActive || tspFindTarget != nil {
            tsp.endFind()
            handleEndSearch()
            return
        }
        performBinding("end_search")
    }
    func searchSelectionAction() { performBinding("search_selection") }

    func scheduleSearch(_ needle: String) {
        cancelPendingSearch()
        if let tsp = tspFindTarget {
            tsp.updateFind(query: needle)
            return
        }
        if needle.isEmpty || needle.count >= 3 {
            performBinding("search:\(needle)")
            return
        }
        let work = DispatchWorkItem { [weak self] in
            self?.searchDebounceWorkItem = nil
            self?.performBinding("search:\(needle)")
        }
        searchDebounceWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(300), execute: work)
    }

    /// Next match: older, like the grid's `navigate_search:next`.
    func navigateSearchNext() {
        if let tsp = tspFindTarget {
            tsp.stepFind(back: true)
            return
        }
        flushPendingSearch()
        performBinding("navigate_search:next")
    }

    func navigateSearchPrevious() {
        if let tsp = tspFindTarget {
            tsp.stepFind(back: false)
            return
        }
        flushPendingSearch()
        performBinding("navigate_search:previous")
    }

    func handleStartSearch(needle: String?) {
        owner?.surfaceDidStartSearch(self, needle: needle)
    }

    func handleEndSearch() {
        cancelPendingSearch()
        owner?.surfaceDidEndSearch(self)
    }

    func handleSearchTotal(_ total: Int?) {
        owner?.surfaceSearchTotalDidChange(self, total: total)
    }

    func handleSearchSelected(_ selected: Int?) {
        owner?.surfaceSearchSelectedDidChange(self, selected: selected)
    }

    func scrollToRow(_ row: UInt64) {
        performBinding("scroll_to_row:\(row)")
    }

    func handleScrollbar(total: UInt64, offset: UInt64, len: UInt64) {
        owner?.surfaceScrollbarDidChange(self, total: total, offset: offset, len: len)
    }

    func handleDesktopNotification(title: String, body: String) {
        guard !isApplyingCheckpoint else { return }
        owner?.surfaceDidPostNotification(self, title: title, body: body)
    }

    func handleProgressReport(_ state: PaneProgressState) {
        owner?.surfaceProgressDidChange(self, state: state)
    }

    func handleProgramStatus(_ data: Data) {
        owner?.surfaceDidUpdateProgramStatus(self, data: data)
    }

    func handleUserVar(_ data: Data) {
        guard let parsed = OmpUserVar.parse(data) else { return }
        switch parsed.key {
        case "omp_session_file":
            ompSessionFile = parsed.value.isEmpty ? nil : parsed.value
        case "git_remote":
            gitRemoteURL = parsed.value.isEmpty ? nil : parsed.value
        default:
            break
        }
    }

    func handleTspApplied(_ update: MuxTspApplied, payload: Data) {
        let removedBlobIDs = update.removedBlobIDs ?? []
        let lazyHeader = update.lazyHeader == true
        if lazyHeader { isApplyingLazyHeader = true }
        guard !payload.isEmpty || update.reset == true || !removedBlobIDs.isEmpty else { return }
        tspSession.handleAppliedPayload(TspAppliedUpdate(
            payload: payload,
            surfaceID: update.surfaceID,
            incarnation: update.incarnation,
            producerSequence: update.producerSequence,
            updateSequence: update.updateSequence,
            transient: update.transient,
            reset: update.reset == true,
            removedBlobIDs: removedBlobIDs,
            lazyHeader: lazyHeader
        ))
    }

    func handleTspWindow(_ window: MuxTspWindow) {
        isApplyingLazyHeader = false
        tspSession.applyWindowState(
            surfaceID: window.surfaceID,
            incarnation: window.incarnation,
            olderCount: window.olderCount
        )
        tspOverlayView?.scheduleRender()
        tspOverlayView?.handleTspWindowUpdated()
    }

    func handleTspSearchResult(_ result: MuxTspSearchResult) {
        tspOverlayView?.handleRemoteFindResult(
            requestID: result.requestID,
            total: result.total,
            hits: result.hits.map { ($0.nodeID, $0.count) }
        )
    }

    func handleTspPromptStart() {
        ompSessionFile = nil
        gitRemoteURL = nil
        owner?.surfacePromptDidStart(self)
    }

    func handleTspFullReset() {
        ompSessionFile = nil
        owner?.surfaceDidFullReset(self)
    }


    func forwardExternalWrite(_ data: Data) {
        guard isMuxReady, !hasExited, !data.isEmpty else { return }
        guard muxClient.sendInput(data, paneID: paneID) else {
            NSSound.beep()
            return
        }
        owner?.surfaceDidReceiveUserInput(self)
    }

    func forwardExternalResize(_ size: MuxPaneSize) {
        lastDesiredPaneSize = size
        guard !hasExited else { return }
        muxClient.send(.paneResize(paneID: paneID, size: size))
    }

    /// Republishes this mirror's visibility, focus, and locally measured desired size on a fresh
    /// connection or reconnect (when `canReuseMirrors` skips AppKit re-layout).
    func republishConnectionState() {
        muxClient.visibility(paneID, visible: !occluded)
        muxClient.focus(paneID, focused: focused)
        if !hasExited, let size = lastDesiredPaneSize {
            muxClient.resize(paneID, size: size)
        }
    }

    func beginBootstrap(generation: UInt64) {
        bootstrapGeneration = generation
        isMuxReady = false
        hasExited = false
        isApplyingCheckpoint = true
        isApplyingLazyHeader = false
        // Bootstrap is a replacement snapshot. The daemon may have closed an
        // overlay while this same mirror was disconnected.
        tspSession.handleFullReset()
    }

    func applyBootstrapReset(generation: UInt64) -> Bool {
        runtime.drainPendingActionsBeforeExternalEnqueue()
        guard bootstrapGeneration == generation else { return true }
        guard let surface else { return true }
        return ghostty_surface_external_reset(surface)
    }

    func applyBootstrapGrid(generation: UInt64, size: MuxPaneSize) -> Bool {
        runtime.drainPendingActionsBeforeExternalEnqueue()
        guard bootstrapGeneration == generation else { return true }
        guard let surface else { return true }
        let cellW = UInt32(lastDesiredPaneSize?.cellWidthPixels ?? size.cellWidthPixels)
        let cellH = UInt32(lastDesiredPaneSize?.cellHeightPixels ?? size.cellHeightPixels)
        return ghostty_surface_external_resize(
            surface, size.rows, size.columns, cellW, cellH
        )
    }

    func applyCheckpoint(generation: UInt64, data: Data) -> Bool {
        guard bootstrapGeneration == generation else { return true }
        return applyExternalInput(data, policy: GHOSTTY_EXTERNAL_INPUT_CHECKPOINT)
    }

    func applyLiveDisplay(_ data: Data) -> Bool {
        guard isMuxReady else { return true }
        return applyExternalInput(data, policy: GHOSTTY_EXTERNAL_INPUT_LIVE)
    }

    func finishBootstrapTransport(generation: UInt64) -> Bool {
        runtime.drainPendingActionsBeforeExternalEnqueue()
        guard bootstrapGeneration == generation, let surface else {
            muxClient.paneReady(paneID, generation: generation)
            return true
        }
        return ghostty_surface_external_barrier(surface, generation)
    }
    func queueInitialInput(_ input: String) {
        pendingInitialInput = Data(input.utf8)
        flushPendingInitialInput()
    }

    private func flushPendingInitialInput() {
        guard isMuxReady, let pendingInitialInput else { return }
        if muxClient.sendInput(pendingInitialInput, paneID: paneID) {
            self.pendingInitialInput = nil
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(10)) { [weak self] in
            self?.flushPendingInitialInput()
        }
    }


    func externalInputDidComplete(generation: UInt64) {
        guard bootstrapGeneration == generation else { return }
        isMuxReady = true
        isApplyingCheckpoint = false
        muxClient.send(.paneBootstrapReady(paneID: paneID, generation: generation))
        flushPendingInitialInput()
    }

    func applyAuthoritativeResize(_ size: MuxPaneSize) -> Bool {
        runtime.drainPendingActionsBeforeExternalEnqueue()
        guard let surface else { return true }
        let cellW = UInt32(lastDesiredPaneSize?.cellWidthPixels ?? size.cellWidthPixels)
        let cellH = UInt32(lastDesiredPaneSize?.cellHeightPixels ?? size.cellHeightPixels)
        return ghostty_surface_external_resize(
            surface, size.rows, size.columns, cellW, cellH
        )
    }

    func applyAuthoritativeClear(_ kind: MuxClearKind) -> Bool {
        runtime.drainPendingActionsBeforeExternalEnqueue()
        guard let surface else { return true }
        return ghostty_surface_external_clear(surface, kind == .history)
    }

    func applyProcessMetadata(_ metadata: MuxProcessMetadata) {
        var displayChanged = false
        if let cwd = metadata.workingDirectory, cwd != workingDirectory {
            workingDirectory = cwd
            displayChanged = true
        }
        if let executable = metadata.executableBasename, executable != executableName {
            executableName = executable
            displayChanged = true
        }
        passwordInput = !metadata.echoEnabled
        updateSecureInput()
        if displayChanged {
            owner?.surfaceTitleDidChange(self)
        }
    }

    func applyExit(status: Int32) {
        guard !hasExited else { return }
        hasExited = true
        isApplyingCheckpoint = false
        isApplyingLazyHeader = false
        isMuxReady = false
        passwordInput = false
        updateSecureInput()
        tspSession.handleProcessExit()
        ompSessionFile = nil
        owner?.surfaceProcessDidExit(self)
    }

    private func applyExternalInput(
        _ data: Data,
        policy: ghostty_external_input_policy_e
    ) -> Bool {
        // Action handlers can release this surface, so drain before looking up
        // the pointer. The nonblocking enqueue lets the client retain and retry
        // the mux frame if Ghostty's bounded termio mailbox is still full.
        runtime.drainPendingActionsBeforeExternalEnqueue()
        guard !data.isEmpty else { return true }
        guard let surface else { return true }
        return data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: CChar.self).baseAddress else { return true }
            return ghostty_surface_external_input(surface, base, UInt(data.count), policy)
        }
    }

    func currentTspGeometry() -> (cols: Int, cellW: Double, cellH: Double) {
        let cw = cellSize.width > 0 ? Double(cellSize.width) : 8.0
        let ch = cellSize.height > 0 ? Double(cellSize.height) : 16.0
        let cols = max(1, Int((Double(bounds.width) / cw).rounded(.down)))
        return (cols, cw, ch)
    }

    private func updateTspGeometry() {
        let g = currentTspGeometry()
        tspSession.updateGeometry(cols: g.cols, cellW: g.cellW, cellH: g.cellH)
    }

    func pasteText(_ text: String) {
        guard let surface, !text.isEmpty else { return }
        owner?.surfaceDidReceiveUserInput(self)
        text.withCString { pointer in
            ghostty_surface_paste_text(surface, pointer, UInt(text.lengthOfBytes(using: .utf8)))
        }
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard let types = sender.draggingPasteboard.types else { return [] }
        if types.contains(.fileURL) || types.contains(.string) {
            return .copy
        }
        return []
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard let joined = TspSurfaceView.pasteText(from: sender.draggingPasteboard), !joined.isEmpty else {
            return false
        }
        DispatchQueue.main.async { [weak self] in
            self?.pasteText(joined)
        }
        return true
    }

    private func flushPendingSearch() {
        guard let work = searchDebounceWorkItem else { return }
        searchDebounceWorkItem = nil
        work.perform()
        work.cancel()
    }

    private func cancelPendingSearch() {
        searchDebounceWorkItem?.cancel()
        searchDebounceWorkItem = nil
    }
    private func performBinding(_ action: String) {
        guard let surface else { return }
        action.withCString { pointer in
            _ = ghostty_surface_binding_action(surface, pointer, UInt(action.lengthOfBytes(using: .utf8)))
        }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(copy(_:)):
            surface.map(ghostty_surface_has_selection) ?? false
        case #selector(paste(_:)):
            GhosttyRuntime.canPasteFromGeneralPasteboard()
        case #selector(selectAll(_:)), #selector(increaseFontSize(_:)),
             #selector(decreaseFontSize(_:)), #selector(clearTerminal(_:)):
            surface != nil
        default:
            true
        }
    }

    func setTerminalTitle(_ value: String) {
        guard value != terminalTitle else { return }
        terminalTitle = value
        if let owner {
            owner.surfaceTitleDidChange(self)
        } else {
            tspOverlayView?.refreshComposerMetadata()
        }
    }

    func setWorkingDirectory(_ value: String) {
        guard !value.isEmpty, value != workingDirectory else { return }
        workingDirectory = value
        if let owner {
            owner.surfaceTitleDidChange(self)
        } else {
            tspOverlayView?.refreshComposerMetadata()
        }
    }


    private func updateSecureInput() {
        if passwordInput && focused && isMuxReady && !hasExited {
            SecureInput.shared.setScoped(ObjectIdentifier(self), focused: true)
        } else {
            SecureInput.shared.removeScoped(ObjectIdentifier(self))
        }
    }

    func setSecureInput(_ mode: ghostty_action_secure_input_e) {
        switch mode {
        case GHOSTTY_SECURE_INPUT_ON: passwordInput = true
        case GHOSTTY_SECURE_INPUT_OFF: passwordInput = false
        case GHOSTTY_SECURE_INPUT_TOGGLE: passwordInput.toggle()
        default: return
        }
        if passwordInput {
            SecureInput.shared.setScoped(ObjectIdentifier(self), focused: focused)
        } else {
            SecureInput.shared.removeScoped(ObjectIdentifier(self))
        }
    }

    func setMouseShape(_ shape: ghostty_action_mouse_shape_e) {
        switch shape {
        case GHOSTTY_MOUSE_SHAPE_TEXT: cursor = .iBeam
        case GHOSTTY_MOUSE_SHAPE_POINTER: cursor = .pointingHand
        case GHOSTTY_MOUSE_SHAPE_GRAB: cursor = .openHand
        case GHOSTTY_MOUSE_SHAPE_GRABBING: cursor = .closedHand
        case GHOSTTY_MOUSE_SHAPE_W_RESIZE, GHOSTTY_MOUSE_SHAPE_E_RESIZE,
             GHOSTTY_MOUSE_SHAPE_EW_RESIZE, GHOSTTY_MOUSE_SHAPE_COL_RESIZE:
            cursor = .resizeLeftRight
        case GHOSTTY_MOUSE_SHAPE_N_RESIZE, GHOSTTY_MOUSE_SHAPE_S_RESIZE,
             GHOSTTY_MOUSE_SHAPE_NS_RESIZE, GHOSTTY_MOUSE_SHAPE_ROW_RESIZE:
            cursor = .resizeUpDown
        case GHOSTTY_MOUSE_SHAPE_CROSSHAIR: cursor = .crosshair
        case GHOSTTY_MOUSE_SHAPE_NOT_ALLOWED, GHOSTTY_MOUSE_SHAPE_NO_DROP:
            cursor = .operationNotAllowed
        default: cursor = .arrow
        }
        if mouseIsInside { window?.invalidateCursorRects(for: self) }
    }

    func setMouseVisible(_ visible: Bool) {
        mouseVisible = visible
        // Hiding is system-wide; a background (`--no-activate`) app must not hide the user's pointer.
        if visible || NSApp.isActive {
            NSCursor.setHiddenUntilMouseMoves(!visible)
        }
        window?.invalidateCursorRects(for: self)
    }

    func setHoveredURL(_ value: String?) {
        guard hoveredURL != value else { return }
        hoveredURL = value
        owner?.surfaceHoveredURLDidChange(self, url: value)
    }

    func setCellSize(_ value: ghostty_action_cell_size_s) {
        let backing = NSSize(width: Double(value.width), height: Double(value.height))
        cellSize = convertFromBacking(backing)
        updateTspGeometry()
    }

    func setRendererHealthy(_ healthy: Bool) {
        rendererHealthy = healthy
        needsDisplay = true
    }

    func ringBell() {
        guard !isApplyingCheckpoint else { return }
        if window?.isKeyWindow == true { NSSound.beep() }
        else { NSApp.requestUserAttention(.informationalRequest) }
    }

    func installClipboardRequest(_ request: GhosttyRuntime.ClipboardConfirmationRequest) {
        cancelPendingClipboardRequest()
        pendingClipboardRequest = request
    }

    func installClipboardAlert(
        _ alert: NSAlert,
        for request: GhosttyRuntime.ClipboardConfirmationRequest
    ) -> Bool {
        guard pendingClipboardRequest === request else { return false }
        pendingClipboardAlert = alert
        return true
    }

    func resolveClipboardRequest(
        _ request: GhosttyRuntime.ClipboardConfirmationRequest,
        confirmed: Bool,
        remember: Bool
    ) {
        guard pendingClipboardRequest === request else { return }
        pendingClipboardRequest = nil
        pendingClipboardAlert = nil
        request.resolve(confirmed: confirmed, remember: remember)
    }

    func cancelPendingClipboardRequest() {
        guard let request = pendingClipboardRequest else { return }
        let alert = pendingClipboardAlert
        pendingClipboardRequest = nil
        pendingClipboardAlert = nil
        if let alert {
            if let parent = alert.window.sheetParent {
                parent.endSheet(alert.window, returnCode: .abort)
            } else {
                alert.window.close()
            }
        }
        request.resolve(confirmed: false, remember: false)
    }
}
