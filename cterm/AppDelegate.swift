import AppKit
import GhosttyKit
@preconcurrency import UserNotifications

@main
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation, UNUserNotificationCenterDelegate {
    private var runtime: GhosttyRuntime?
    var localSession: MuxWorkspaceSession?
    private var remoteSessions: [String: MuxWorkspaceSession] = [:]
    private var ompForkServer: OmpForkServer?
    private var controlServer: ControlServer?
    let launchConfig: ControlLaunchConfig
    let sttController: SttController
    var noActivate: Bool { launchConfig.noActivate }
    var forkSocketPath: String? { ompForkServer?.socketPath }
    private var notificationAuthorized = false

    private var terminationReplyPending = false
    private var terminationReplySent = false

    private var connectingPanel: NSPanel?
    private var connectingLabel: NSTextField?
    private var connectingKey: String?

    private var windowNumberHintMonitor: Any?
    private var windowNumberHintTimer: Timer?
    private static let windowNumberHintDelay: TimeInterval = 0.5

    var allSessions: [MuxWorkspaceSession] {
        var result: [MuxWorkspaceSession] = []
        if let localSession { result.append(localSession) }
        result.append(contentsOf: remoteSessions.values)
        return result
    }

    var allWindowControllers: [TerminalWindowController] {
        allSessions.flatMap { $0.windowControllers.values }
    }

    init(launchConfig: ControlLaunchConfig = ControlLaunchConfig.parse()) {
        self.launchConfig = launchConfig
        self.sttController = SttController(noActivate: launchConfig.noActivate)
        super.init()
    }

    static func main() {
        let config = ControlLaunchConfig.parse()
        let application = NSApplication.shared
        let delegate = AppDelegate(launchConfig: config)
        application.delegate = delegate
        application.setActivationPolicy(config.noActivate ? .accessory : .regular)
        application.run()
        withExtendedLifetime(delegate) {}
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSWindow.allowsAutomaticWindowTabbing = false
        NSApp.appearance = NSAppearance(named: .darkAqua)
        buildMainMenu()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        try? MuxHostStore.migrateFromUserDefaultsIfNeeded(stateDirectory: MuxPeerTransport.stateDirectory)
        if !noActivate {
            configureNotifications()
        }
        installWindowNumberHintMonitor()
        do {
            let runtime = try GhosttyRuntime()
            self.runtime = runtime

            let initialSshHost = Self.parseSshArgument(CommandLine.arguments)
            let localEndpoint = initialSshHost == nil ? (try? MuxEndpoint.resolve()) : nil
            let forkSocketPath = OmpForkServer.socketPath(for: localEndpoint, isolated: noActivate)
            let forkServer = OmpForkServer(socketPath: forkSocketPath) { [weak self] request in
                self?.handleForkRequest(request) ?? .error(kind: "failed", message: "cTerm is shutting down")
            }
            do {
                try forkServer.start()
                self.ompForkServer = forkServer
            } catch {
                NSLog("cterm: OmpForkServer failed to start: %@", error.localizedDescription)
            }

            if let controlSocketPath = launchConfig.controlSocketPath {
                let server = ControlServer(socketPath: controlSocketPath) { [weak self] command in
                    guard let self else {
                        return ["ok": false, "error": "cTerm is shutting down"]
                    }
                    return await self.handleControlCommand(command)
                }
                do {
                    try server.start()
                    self.controlServer = server
                } catch {
                    NSLog("cterm: ControlServer failed to start: %@", error.localizedDescription)
                }
            }

            if let initialSshHost {
                connectToRemoteServer(host: initialSshHost)
            } else {
                try startLocalSession(runtime: runtime)
            }
            RemoteAccess.shared.startSwarmWatcher()
            if !noActivate {
                RemoteAccess.shared.resumeHosting()
                // Test/agent instances never take the user's system-wide hotkey.
                QuickOmpHotKey.register { [weak self] in self?.toggleQuickOmp() }
                NSApp.activate(ignoringOtherApps: true)
            }
        } catch {
            if noActivate {
                NSLog("cterm(no-activate): startup error: %@", error.localizedDescription)
            } else {
                let alert = NSAlert.forError(error, title: "cTerm Could Not Start", style: .critical)
                alert.runModal()
            }
            NSApp.terminate(nil)
        }
    }

    private static func parseSshArgument(_ arguments: [String]) -> String? {
        var index = 1
        while index < arguments.count {
            if arguments[index] == "--ssh", index + 1 < arguments.count {
                let candidate = arguments[index + 1].trimmingCharacters(in: .whitespacesAndNewlines)
                return candidate.isEmpty ? nil : candidate
            }
            index += 1
        }
        return nil
    }

    private func startLocalSession(runtime: GhosttyRuntime) throws {
        guard localSession == nil else { return }
        let client = try MuxClient()
        RemoteAccess.shared.muxSocketPath = client.isDefaultLocal ? nil : client.endpoint.path
        let session = MuxWorkspaceSession(
            appDelegate: self,
            runtime: runtime,
            muxClient: client,
            remoteHost: nil
        )
        localSession = session
        session.connect()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        keyTerminalWindowController?.handleApplicationDidBecomeActive()
    }

    func applicationDidResignActive(_ notification: Notification) {
        hideWindowNumberHints()
    }

    /// Overlays each window's cmd+1…9 number after cmd alone is held for `windowNumberHintDelay`;
    /// a key chord cancels the pending reveal, any other modifier state hides it.
    private func installWindowNumberHintMonitor() {
        windowNumberHintMonitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { [weak self] event in
            MainActor.assumeIsolated { self?.handleWindowNumberHintEvent(event) }
            return event
        }
    }

    private func handleWindowNumberHintEvent(_ event: NSEvent) {
        if event.type == .keyDown {
            windowNumberHintTimer?.invalidate()
            windowNumberHintTimer = nil
            return
        }
        guard event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command else {
            hideWindowNumberHints()
            return
        }
        guard windowNumberHintTimer == nil else { return }
        // A global hotkey or event tap (Shorty's cmd+tab switcher) can take a cmd chord's key before
        // it reaches us, so cmd looks held alone. The HID counter still counts that key press.
        let keyDownsAtCommand = Self.hidKeyDownCount
        windowNumberHintTimer = Timer.scheduledTimer(withTimeInterval: Self.windowNumberHintDelay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard Self.hidKeyDownCount == keyDownsAtCommand else { return }
                self?.showWindowNumberHints()
            }
        }
    }

    private static var hidKeyDownCount: UInt32 {
        CGEventSource.counterForEventType(.hidSystemState, eventType: .keyDown)
    }

    private func showWindowNumberHints() {
        let controllers = numberedWindowControllers
        for (index, controller) in controllers.enumerated() {
            controller.windowNumberHint = TabBarView.shortcutNumber(forTabAt: index, count: controllers.count)
        }
        localSession?.quickOmpController?.windowNumberHint = 0
    }

    private func hideWindowNumberHints() {
        windowNumberHintTimer?.invalidate()
        windowNumberHintTimer = nil
        for controller in allWindowControllers {
            controller.windowNumberHint = nil
        }
    }

    /// Windows reachable by cmd+1…9, in creation order.
    private var numberedWindowControllers: [TerminalWindowController] {
        allWindowControllers.filter { !$0.isQuickOmp }
            .sorted { $0.creationOrder < $1.creationOrder }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !terminationReplyPending else { return .terminateLater }
        terminationReplyPending = true
        dismissConnectingPanel()
        let sessions = allSessions
        guard !sessions.isEmpty else {
            replyToTerminationOnce()
            return .terminateNow
        }
        var remaining = sessions.count
        for session in sessions {
            session.beginDetachForTermination { [weak self] in
                remaining -= 1
                if remaining <= 0 {
                    self?.replyToTerminationOnce()
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.replyToTerminationOnce()
        }
        return .terminateLater
    }

    private func replyToTerminationOnce() {
        guard !terminationReplySent else { return }
        terminationReplySent = true
        NSApp.reply(toApplicationShouldTerminate: true)
    }

    func applicationWillTerminate(_ notification: Notification) {
        sttController.shutdown()
        QuickOmpHotKey.unregister()
        hideWindowNumberHints()
        if let windowNumberHintMonitor {
            NSEvent.removeMonitor(windowNumberHintMonitor)
            self.windowNumberHintMonitor = nil
        }
        dismissConnectingPanel()
        RemoteAccess.shared.shutdown()
        for session in allSessions {
            session.shutdownAllWindows()
        }
        remoteSessions.removeAll()
        localSession = nil
        controlServer?.stop()
        controlServer = nil
        ompForkServer?.stop()
        ompForkServer = nil
        runtime?.shutdown()
        runtime = nil
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        let busy = allSessions.contains { $0.isRebuilding || $0.isConnecting }
        return !busy && allWindowControllers.isEmpty && connectingPanel == nil
    }

    func application(_ application: NSApplication, shouldSaveApplicationState coder: NSCoder) -> Bool {
        false
    }

    func application(_ application: NSApplication, shouldRestoreApplicationState coder: NSCoder) -> Bool {
        false
    }

    // MARK: - Actions

    @IBAction func newWindow(_ sender: Any?) {
        if localSession == nil, let runtime {
            try? startLocalSession(runtime: runtime)
            return
        }
        if let localSession, localSession.muxClient.state == .displaced, localSession.windowControllers.isEmpty {
            localSession.reattach()
            return
        }
        guard let localSession, localSession.structuralMutationEnabled else { return }
        localSession.createTerminalWindow(context: GHOSTTY_SURFACE_CONTEXT_WINDOW)
    }

    /// ⌃⌥O: toggles the quick omp window, which always lives on the local server.
    func toggleQuickOmp() {
        guard let localSession, localSession.muxAttachReady else {
            NSSound.beep()
            return
        }
        localSession.toggleQuickOmpWindow()
    }

    /// cmd+0: shows the quick omp window, which always lives on the local server.
    @objc func showQuickOmp(_ sender: Any?) {
        guard let localSession, localSession.muxAttachReady else {
            NSSound.beep()
            return
        }
        localSession.showQuickOmpWindow()
    }

    @IBAction func newTab(_ sender: Any?) {
        if let existing = keyTerminalWindowController {
            guard existing.session.structuralMutationEnabled else { return }
            existing.addNewTab()
            return
        }
        newWindow(sender)
    }

    internal var connectPanelController: ConnectToServerWindowController?

    internal func ensureConnectPanelController() -> ConnectToServerWindowController {
        if let existing = connectPanelController { return existing }
        let controller = ConnectToServerWindowController(
            recentHosts: { [weak self] in self?.recentRemoteHosts ?? [] },
            onConnectPeer: { [weak self] peer in self?.connectToPeerHost(peer) },
            onConnectSsh: { [weak self] host in self?.connectToRemoteServer(host: host) },
            onOpenLocal: { [weak self] in self?.newWindow(nil) },
            onJoinSwarm: { [weak self] in self?.joinSwarmPrompt() }
        )
        connectPanelController = controller
        return controller
    }

    @IBAction func connectToServer(_ sender: Any?) {
        if noActivate {
            NSLog("cterm(no-activate): ignoring modal connectToServer dialog")
            return
        }
        ensureConnectPanelController().present()
    }

    /// Asks for a `v=2` join URL shown on a hosting Mac's Remote Access window and joins the swarm.
    private func joinSwarmPrompt() {
        Task { @MainActor in
            guard let req = await RemoteAccessWindowController.promptJoinSwarmRequest() else { return }
            connectPanelController?.setJoiningSwarm(true)
            defer { connectPanelController?.setJoiningSwarm(false) }
            do {
                _ = try await RemoteAccess.shared.joinSwarm(
                    code: req.code,
                    expectedInviterID: req.expectedInviterID,
                    serves: req.serves
                )
                ensureConnectPanelController().present()
            } catch {
                let failure = NSAlert.forError(error, title: "Could Not Join Mesh")
                failure.runModal()
            }
        }
    }

    @objc func showRemoteAccess(_ sender: Any?) {
        RemoteAccessWindowController.show()
    }

    /// Hosts that reached a ready multiplexer, most recent first.
    private var recentRemoteHosts: [String] {
        (try? MuxHostStore.load(stateDirectory: MuxPeerTransport.stateDirectory).recentSshHosts) ?? []
    }

    private func rememberRemoteHost(_ host: String) {
        do {
            var registry = try MuxHostStore.load(stateDirectory: MuxPeerTransport.stateDirectory)
            var hosts = registry.recentSshHosts.filter { $0 != host }
            hosts.insert(host, at: 0)
            registry.recentSshHosts = Array(hosts.prefix(10))
            try MuxHostStore.save(registry, stateDirectory: MuxPeerTransport.stateDirectory)
        } catch {
            NSLog("cterm: could not persist recent host %@: %@", host, error.localizedDescription)
        }
    }

    @IBAction func disconnectFromServer(_ sender: Any?) {
        guard let controller = keyTerminalWindowController,
              controller.session.remoteHost != nil else { return }
        controller.session.detachAndClose()
    }

    /// File-menu restart: the key window's remote server when it has one, else the local server.
    @IBAction func restartServer(_ sender: Any?) {
        guard let session = keyTerminalWindowController?.session, let host = session.remoteHost else {
            restartLocalServer(sender)
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Restart the Terminal Server on \(host)?"
        alert.informativeText = """
        All terminals on \(host) and the processes running in them will be closed, and \(host) \
        starts \(MuxProtocolVersion.daemonBuildTag). Local and other remote sessions are not affected.
        """
        alert.addButton(withTitle: "Restart")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task { @MainActor in
            do {
                try await session.muxClient.restartRemoteDaemon()
            } catch {
                let alert = NSAlert.forError(error, title: "Could Not Restart the Terminal Server on \(host)")
                alert.runModal()
            }
        }
    }

    /// Restarts the local `cterm-mux` daemon so it runs the installed app's build. Every local
    /// terminal and its processes end; the workspace reopens with one fresh window.
    @IBAction func restartLocalServer(_ sender: Any?) {
        guard let session = localSession, session.muxClient.isDefaultLocal else { return }
        if !noActivate {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Restart the Terminal Server?"
            alert.informativeText = "All local terminals and the processes running in them will be closed. Remote sessions are not affected."
            alert.addButton(withTitle: "Restart")
            alert.addButton(withTitle: "Cancel")
            NSApp.activate(ignoringOtherApps: true)
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        Task { @MainActor [noActivate] in
            do {
                try await session.muxClient.restartLocalDaemon()
            } catch {
                if noActivate {
                    NSLog("cterm(no-activate): restart server failed: %@", error.localizedDescription)
                    return
                }
                let alert = NSAlert.forError(error, title: "Could Not Restart the Terminal Server")
                alert.runModal()
            }
        }
    }

    /// File-menu net server restart: the key window's remote server when it has one, else the local server.
    @IBAction func restartNetServer(_ sender: Any?) {
        if let session = keyTerminalWindowController?.session, let host = session.remoteHost {
            guard session.canRestartRemoteNetServer else { return }
            if !noActivate {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "Restart the Net Server on \(host)?"
                alert.informativeText = "Active mesh connections to \(host) will briefly disconnect and reconnect while cterm-net updates and restarts. Running terminals on \(host) are not affected."
                alert.addButton(withTitle: "Restart")
                alert.addButton(withTitle: "Cancel")
                NSApp.activate(ignoringOtherApps: true)
                guard alert.runModal() == .alertFirstButtonReturn else { return }
            }
            Task { @MainActor [noActivate] in
                do {
                    try await session.muxClient.restartRemoteNetServer()
                    session.refreshRemoteNetInfo()
                } catch {
                    if noActivate {
                        NSLog("cterm(no-activate): restart net server on %@ failed: %@", host, error.localizedDescription)
                        return
                    }
                    let alert = NSAlert.forError(error, title: "Could Not Restart the Net Server on \(host)")
                    alert.runModal()
                }
            }
            return
        }
        guard RemoteAccess.shared.canRestartNetServer else { return }
        if !noActivate {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Restart the Net Server?"
            alert.informativeText = "Active remote connections to this Mac and mesh sessions using the local proxy will be disconnected while cterm-net restarts. Local terminals are not affected."
            alert.addButton(withTitle: "Restart")
            alert.addButton(withTitle: "Cancel")
            NSApp.activate(ignoringOtherApps: true)
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        Task { @MainActor [noActivate] in
            do {
                try await RemoteAccess.shared.restartServe()
            } catch {
                if noActivate {
                    NSLog("cterm(no-activate): restart net server failed: %@", error.localizedDescription)
                    return
                }
                let alert = NSAlert.forError(error, title: "Could Not Restart the Net Server")
                alert.runModal()
            }
        }
    }

    func connectToRemoteServer(host rawHost: String) {
        let host: String
        do {
            host = try MuxHostValidation.validateSshHost(rawHost)
        } catch {
            if noActivate {
                NSLog("cterm(no-activate): invalid hostname '%@': %@", rawHost, error.localizedDescription)
                return
            }
            let alert = NSAlert.forError(error, title: "Invalid Hostname")
            alert.runModal()
            return
        }

        openRemoteSession(key: host, name: host, client: MuxClient(sshHost: host)) { [weak self] in
            self?.rememberRemoteHost(host)
        }
    }

    /// Opens a window on a host paired for remote access, reached through `cterm-net`.
    func connectToPeerHost(_ peer: MuxPeerHost) {
        openRemoteSession(key: "peer:\(peer.id)", name: peer.name, client: MuxClient(peer: peer), onReady: nil)
    }

    /// `key` identifies the remote server among open sessions; `name` is what windows and the
    /// connecting panel show.
    private func openRemoteSession(key: String, name: String, client: MuxClient, onReady: (() -> Void)?) {
        guard let runtime else { return }
        if let existing = remoteSessions[key] {
            existing.bringToFront()
            return
        }

        let session = MuxWorkspaceSession(
            appDelegate: self,
            runtime: runtime,
            muxClient: client,
            remoteHost: name
        )
        remoteSessions[key] = session
        if !noActivate {
            showConnectingPanel(key: key, title: name, status: "Connecting to \(name)…")
        }

        session.onConnectionStatus = { [weak self] status in
            guard let self, self.connectingKey == key else { return }
            self.connectingLabel?.stringValue = status
        }
        session.onAttachReady = { [weak self, weak session] in
            guard let self else { return }
            if session?.muxAttachReady == true { onReady?() }
            guard self.connectingKey == key else { return }
            self.dismissConnectingPanel()
        }
        session.onDidClose = { [weak self] in
            guard let self else { return }
            if self.connectingKey == key {
                self.dismissConnectingPanel()
            }
            self.remoteSessions.removeValue(forKey: key)
            self.updateDockBadge()
        }
        session.connect()
    }

    private func showConnectingPanel(key: String, title: String, status: String) {
        dismissConnectingPanel()
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 112),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        panel.title = "Connecting to \(title)"
        panel.isFloatingPanel = true
        panel.center()

        let content = NSView(frame: panel.contentRect(forFrameRect: panel.frame))
        let spinner = NSProgressIndicator(frame: NSRect(x: 20, y: 60, width: 20, height: 20))
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.startAnimation(nil)
        content.addSubview(spinner)

        let label = NSTextField(labelWithString: status)
        label.frame = NSRect(x: 48, y: 48, width: 312, height: 34)
        label.maximumNumberOfLines = 2
        label.lineBreakMode = .byTruncatingTail
        label.cell?.wraps = true
        content.addSubview(label)

        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancelRemoteConnect(_:)))
        cancel.frame = NSRect(x: 280, y: 16, width: 80, height: 28)
        cancel.keyEquivalent = "\u{1b}"
        content.addSubview(cancel)

        panel.contentView = content
        connectingPanel = panel
        connectingLabel = label
        connectingKey = key
        panel.makeKeyAndOrderFront(nil)
    }

    @objc private func cancelRemoteConnect(_ sender: Any?) {
        guard let host = connectingKey else {
            dismissConnectingPanel()
            return
        }
        dismissConnectingPanel()
        remoteSessions[host]?.detachAndClose()
    }

    private func dismissConnectingPanel() {
        connectingPanel?.orderOut(nil)
        connectingPanel?.close()
        connectingPanel = nil
        connectingLabel = nil
        connectingKey = nil
    }

    @IBAction func closePaneOrWindow(_ sender: Any?) {
        guard let window = NSApp.keyWindow else { return }
        if let controller = window.windowController as? TerminalWindowController {
            controller.closeFocusedPane(sender)
        } else {
            window.performClose(sender)
        }
    }

    @IBAction func jumpToNextAlert(_ sender: Any?) {
        var best: (controller: TerminalWindowController, surface: GhosttySurfaceView, urgency: Int)?
        for controller in allWindowControllers {
            guard let candidate = controller.highestUrgencyUnreadSurface() else { continue }
            if best == nil || candidate.urgency > best!.urgency {
                best = (controller, candidate.surface, candidate.urgency)
            }
        }
        guard let best else { return }
        if best.controller.focusSurface(id: best.surface.id) {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(jumpToNextAlert(_:)) {
            return allWindowControllers.contains { $0.highestUrgencyUnreadSurface() != nil }
        }
        if menuItem.action == #selector(restartServer(_:)) {
            if let session = keyTerminalWindowController?.session, let host = session.remoteHost {
                menuItem.title = session.serverOutdated
                    ? "Restart Terminal Server on \(host) for Update…"
                    : "Restart Terminal Server on \(host)…"
                return session.canRestartRemoteMux
            }
            menuItem.title = localSession?.serverOutdated == true
                ? "Restart Terminal Server for Update…"
                : "Restart Terminal Server…"
            return localSession?.muxClient.isDefaultLocal == true
        }
        if menuItem.action == #selector(restartNetServer(_:)) {
            if let session = keyTerminalWindowController?.session, let host = session.remoteHost {
                menuItem.title = session.netServerOutdated
                    ? "Restart Net Server on \(host) for Update…"
                    : "Restart Net Server on \(host)…"
                return session.canRestartRemoteNetServer
            }
            menuItem.title = RemoteAccess.shared.isNetServerOutdated
                ? "Restart Net Server for Update…"
                : "Restart Net Server…"
            return RemoteAccess.shared.canRestartNetServer
        }
        if menuItem.action == #selector(disconnectFromServer(_:)) {
            if let host = keyTerminalWindowController?.session.remoteHost {
                menuItem.title = "Disconnect from \(host)"
                return true
            }
            menuItem.title = "Disconnect from Server"
            return false
        }
        guard menuItem.action == #selector(closePaneOrWindow(_:)) else { return true }
        if let controller = NSApp.keyWindow?.windowController as? TerminalWindowController {
            menuItem.title = "Close Pane"
            return controller.canMutatePanes
        }
        menuItem.title = "Close Window"
        return NSApp.keyWindow?.styleMask.contains(.closable) == true
    }

    private var keyTerminalWindowController: TerminalWindowController? {
        if let controller = NSApp.keyWindow?.windowController as? TerminalWindowController {
            return controller
        }
        if let controller = NSApp.mainWindow?.windowController as? TerminalWindowController {
            return controller
        }
        return noActivate ? allWindowControllers.first : nil
    }


    // MARK: - Notifications & Fork

    private var canUseUserNotifications: Bool {
        Bundle.main.bundleIdentifier != nil && Bundle.main.bundleURL.pathExtension == "app"
    }

    private func configureNotifications() {
        guard canUseUserNotifications else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        Task { @MainActor [weak self] in
            let granted = (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
            self?.notificationAuthorized = granted
        }
    }

    func postDesktopNotification(title: String, body: String, surfaceID: UUID) {
        guard canUseUserNotifications else { return }
        if NSApp.isActive, isSurfaceActivelyFocused(id: surfaceID) { return }
        let idString = surfaceID.uuidString
        let requestId = Self.notificationIdentifier(for: surfaceID)
        Task { @MainActor [weak self] in
            guard let self else { return }
            let center = UNUserNotificationCenter.current()
            if !self.notificationAuthorized {
                let granted = (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
                self.notificationAuthorized = granted
                guard granted else { return }
            }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            content.userInfo = ["surfaceID": idString]
            let request = UNNotificationRequest(
                identifier: requestId,
                content: content,
                trigger: nil
            )
            try? await center.add(request)
        }
    }

    func withdrawNotification(surfaceID: UUID) {
        guard canUseUserNotifications else { return }
        let requestId = Self.notificationIdentifier(for: surfaceID)
        let center = UNUserNotificationCenter.current()
        center.removeDeliveredNotifications(withIdentifiers: [requestId])
        center.removePendingNotificationRequests(withIdentifiers: [requestId])
    }

    func updateDockBadge() {
        var totalWaiting = 0
        var totalOther = 0
        for controller in allWindowControllers {
            let counts = controller.unreadAttentionCounts()
            totalWaiting += counts.waiting
            totalOther += counts.other
        }
        if totalWaiting > 0 {
            NSApp.dockTile.badgeLabel = "\(totalWaiting)"
        } else if totalOther > 0 {
            NSApp.dockTile.badgeLabel = "•"
        } else {
            NSApp.dockTile.badgeLabel = nil
        }
    }

    private static func notificationIdentifier(for surfaceID: UUID) -> String {
        "pane:\(surfaceID.uuidString)"
    }

    private func isSurfaceActivelyFocused(id: UUID) -> Bool {
        allWindowControllers.contains { $0.isActivelyFocused(surfaceID: id) }
    }

    private func focusSurface(id: UUID) {
        for controller in allWindowControllers {
            if controller.focusSurface(id: id) {
                NSApp.activate(ignoringOtherApps: true)
                return
            }
        }
    }

    private func handleForkRequest(_ request: OmpForkRequest) -> OmpForkResponse {
        for controller in allWindowControllers {
            if let response = controller.forkPane(
                paneNumber: request.block,
                openInNewTab: request.openInNewTab,
                direction: request.direction
            ) {
                return response
            }
        }
        return .error(kind: "not_found", message: "Pane \(request.block) was not found")
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        let idString = notification.request.content.userInfo["surfaceID"] as? String
        let isFocused = await MainActor.run {
            guard let idString, let uuid = UUID(uuidString: idString) else { return false }
            return self.isSurfaceActivelyFocused(id: uuid)
        }
        return isFocused ? [] : [.banner, .sound]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let idString = response.notification.request.content.userInfo["surfaceID"] as? String
        await MainActor.run {
            guard let idString, let uuid = UUID(uuidString: idString) else { return }
            self.focusSurface(id: uuid)
        }
    }

    // MARK: - Main Menu

    private func buildMainMenu() {
        let mainMenu = NSMenu()
        NSApp.mainMenu = mainMenu

        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "cTerm"
        let appMenu = NSMenu(title: appName)
        appItem.submenu = appMenu
        appMenu.addItem(withTitle: "About \(appName)", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide \(appName)", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = appMenu.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit \(appName)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let fileItem = NSMenuItem()
        mainMenu.addItem(fileItem)
        let fileMenu = NSMenu(title: "File")
        fileItem.submenu = fileMenu
        let newWindowItem = fileMenu.addItem(withTitle: "New Window", action: #selector(newWindow(_:)), keyEquivalent: "n")
        newWindowItem.target = self
        let newTabItem = fileMenu.addItem(withTitle: "New Tab", action: #selector(newTab(_:)), keyEquivalent: "t")
        newTabItem.target = self
        fileMenu.addItem(.separator())
        let connectItem = fileMenu.addItem(withTitle: "Connect to Server…", action: #selector(connectToServer(_:)), keyEquivalent: "k")
        connectItem.keyEquivalentModifierMask = [.command, .shift]
        connectItem.target = self
        let disconnectItem = fileMenu.addItem(withTitle: "Disconnect from Server", action: #selector(disconnectFromServer(_:)), keyEquivalent: "")
        disconnectItem.target = self
        let remoteAccessItem = fileMenu.addItem(withTitle: "Configure Mesh…", action: #selector(showRemoteAccess(_:)), keyEquivalent: "")
        remoteAccessItem.target = self
        fileMenu.addItem(.separator())
        let restartItem = fileMenu.addItem(withTitle: "Restart Terminal Server…", action: #selector(restartServer(_:)), keyEquivalent: "")
        restartItem.target = self
        let restartNetItem = fileMenu.addItem(withTitle: "Restart Net Server…", action: #selector(restartNetServer(_:)), keyEquivalent: "")
        restartNetItem.target = self
        fileMenu.addItem(.separator())
        let closeItem = fileMenu.addItem(withTitle: "Close Pane", action: #selector(closePaneOrWindow(_:)), keyEquivalent: "w")
        closeItem.target = self

        let editItem = NSMenuItem()
        mainMenu.addItem(editItem)
        let editMenu = NSMenu(title: "Edit")
        editItem.submenu = editMenu
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(GhosttySurfaceView.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(GhosttySurfaceView.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(GhosttySurfaceView.selectAll(_:)), keyEquivalent: "a")
        editMenu.addItem(withTitle: "Find…", action: #selector(TerminalWindowController.findInPane(_:)), keyEquivalent: "f")
        editMenu.addItem(withTitle: "Find Next", action: #selector(TerminalWindowController.findNext(_:)), keyEquivalent: "g")
        let findPrevious = editMenu.addItem(withTitle: "Find Previous", action: #selector(TerminalWindowController.findPrevious(_:)), keyEquivalent: "g")
        findPrevious.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(withTitle: "Use Selection for Find", action: #selector(TerminalWindowController.useSelectionForFind(_:)), keyEquivalent: "e")
        editMenu.addItem(.separator())
        let dictationItem = editMenu.addItem(
            withTitle: "Start Dictation",
            action: #selector(TerminalWindowController.toggleDictation(_:)),
            keyEquivalent: "."
        )
        dictationItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Clear", action: #selector(GhosttySurfaceView.clearTerminal(_:)), keyEquivalent: "k")

        let viewItem = NSMenuItem()
        mainMenu.addItem(viewItem)
        let viewMenu = NSMenu(title: "View")
        viewItem.submenu = viewMenu
        let increaseFont = viewMenu.addItem(withTitle: "Increase Font Size", action: #selector(GhosttySurfaceView.increaseFontSize(_:)), keyEquivalent: "=")
        increaseFont.keyEquivalentModifierMask = [.command, .shift]
        let decreaseFont = viewMenu.addItem(withTitle: "Decrease Font Size", action: #selector(GhosttySurfaceView.decreaseFontSize(_:)), keyEquivalent: "-")
        decreaseFont.keyEquivalentModifierMask = [.command, .shift]
        viewMenu.addItem(.separator())
        let fullscreen = viewMenu.addItem(withTitle: "Enter Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        fullscreen.keyEquivalentModifierMask = [.command, .control]

        let paneItem = NSMenuItem()
        mainMenu.addItem(paneItem)
        let paneMenu = NSMenu(title: "Pane")
        paneItem.submenu = paneMenu
        paneMenu.addItem(withTitle: "Split Right", action: #selector(TerminalWindowController.splitRight(_:)), keyEquivalent: "d")
        let splitDown = paneMenu.addItem(withTitle: "Split Down", action: #selector(TerminalWindowController.splitDown(_:)), keyEquivalent: "d")
        splitDown.keyEquivalentModifierMask = [.command, .shift]
        let maximize = paneMenu.addItem(withTitle: "Maximize/Restore Pane", action: #selector(TerminalWindowController.toggleMaximizePane(_:)), keyEquivalent: "\r")
        maximize.keyEquivalentModifierMask = [.command, .shift]
        let equalize = paneMenu.addItem(withTitle: "Equalize Panes", action: #selector(TerminalWindowController.equalizePanes(_:)), keyEquivalent: "0")
        equalize.keyEquivalentModifierMask = [.command, .shift]
        paneMenu.addItem(.separator())
        addPaneFocusItem(to: paneMenu, title: "Focus Pane Left", action: #selector(TerminalWindowController.focusPaneLeft(_:)), key: NSLeftArrowFunctionKey)
        addPaneFocusItem(to: paneMenu, title: "Focus Pane Right", action: #selector(TerminalWindowController.focusPaneRight(_:)), key: NSRightArrowFunctionKey)
        addPaneFocusItem(to: paneMenu, title: "Focus Pane Up", action: #selector(TerminalWindowController.focusPaneUp(_:)), key: NSUpArrowFunctionKey)
        addPaneFocusItem(to: paneMenu, title: "Focus Pane Down", action: #selector(TerminalWindowController.focusPaneDown(_:)), key: NSDownArrowFunctionKey)

        let windowItem = NSMenuItem()
        mainMenu.addItem(windowItem)
        let windowMenu = NSMenu(title: "Window")
        windowItem.submenu = windowMenu
        NSApp.windowsMenu = windowMenu
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowMenu.addItem(.separator())
        let previous = windowMenu.addItem(withTitle: "Show Previous Tab", action: #selector(TerminalWindowController.selectPreviousTab(_:)), keyEquivalent: "[")
        previous.keyEquivalentModifierMask = [.command, .shift]
        let next = windowMenu.addItem(withTitle: "Show Next Tab", action: #selector(TerminalWindowController.selectNextTab(_:)), keyEquivalent: "]")
        next.keyEquivalentModifierMask = [.command, .shift]
        for number in 1...9 {
            let item = windowMenu.addItem(
                withTitle: number == 9 ? "Show Last Tab" : "Show Tab \(number)",
                action: #selector(TerminalWindowController.selectTabByNumber(_:)),
                keyEquivalent: String(number)
            )
            item.keyEquivalentModifierMask = [.command, .option]
            item.tag = number
        }
        windowMenu.addItem(.separator())
        for number in 1...9 {
            let item = windowMenu.addItem(
                withTitle: number == 9 ? "Show Last Window" : "Show Window \(number)",
                action: #selector(selectWindowByNumber(_:)),
                keyEquivalent: String(number)
            )
            item.target = self
            item.tag = number
        }
        let quickOmp = windowMenu.addItem(withTitle: "Show Quick omp Window", action: #selector(showQuickOmp(_:)), keyEquivalent: "0")
        quickOmp.target = self
        windowMenu.addItem(.separator())
        let renameTab = windowMenu.addItem(withTitle: "Rename Tab…", action: #selector(TerminalWindowController.renameTab(_:)), keyEquivalent: "i")
        renameTab.keyEquivalentModifierMask = [.command, .shift]
        let nextAlert = windowMenu.addItem(withTitle: "Jump to Next Alert", action: #selector(jumpToNextAlert(_:)), keyEquivalent: "u")
        nextAlert.target = self
        nextAlert.keyEquivalentModifierMask = [.command, .shift]
        windowMenu.addItem(.separator())
        windowMenu.addItem(withTitle: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
    }

    /// Menu items tagged 1…9: cmd+1…8 select that window in creation order, cmd+9 the last window.
    @objc func selectWindowByNumber(_ sender: NSMenuItem) {
        let controllers = numberedWindowControllers
        guard let index = TabBarView.tabIndex(forShortcutNumber: sender.tag, count: controllers.count) else { return }
        controllers[index].window?.makeKeyAndOrderFront(nil)
    }

    private func addPaneFocusItem(
        to menu: NSMenu,
        title: String,
        action: Selector,
        key: Int
    ) {
        let equivalent = String(UnicodeScalar(key)!)
        let item = menu.addItem(withTitle: title, action: action, keyEquivalent: equivalent)
        item.keyEquivalentModifierMask = [.command, .option]

        let ctrlAlternate = menu.addItem(withTitle: title, action: action, keyEquivalent: equivalent)
        ctrlAlternate.keyEquivalentModifierMask = [.command, .control]
        ctrlAlternate.isAlternate = true
    }
}

extension NSAlert {
    /// Creates an error alert with a custom title while preserving `error.localizedDescription`
    /// (and any `localizedRecoverySuggestion`) in `informativeText`.
    static func forError(_ error: Error, title: String, style: NSAlert.Style = .warning) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = style
        alert.messageText = title
        let nsError = error as NSError
        let parts = [error.localizedDescription, nsError.localizedRecoverySuggestion ?? ""]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        alert.informativeText = parts.joined(separator: "\n\n")
        return alert
    }
}
