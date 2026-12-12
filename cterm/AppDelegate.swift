import AppKit
import GhosttyKit
@preconcurrency import UserNotifications

@main
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation, UNUserNotificationCenterDelegate {
    private var runtime: GhosttyRuntime?
    private var windowControllers: [ObjectIdentifier: TerminalWindowController] = [:]
    private var ompForkServer: OmpForkServer?
    var forkSocketPath: String? { ompForkServer?.socketPath }
    private var notificationAuthorized = false
    static func main() {
        let application = NSApplication.shared
        let delegate = AppDelegate()
        application.delegate = delegate
        application.setActivationPolicy(.regular)
        application.run()
        withExtendedLifetime(delegate) {}
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSWindow.allowsAutomaticWindowTabbing = false
        NSApp.appearance = NSAppearance(named: .darkAqua)
        buildMainMenu()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        configureNotifications()
        do {
            let runtime = try GhosttyRuntime()
            self.runtime = runtime
            let forkServer = OmpForkServer { [weak self] request in
                self?.handleForkRequest(request) ?? .error(kind: "failed", message: "cterm is shutting down")
            }
            do {
                try forkServer.start()
                self.ompForkServer = forkServer
            } catch {
                NSLog("cterm: OmpForkServer failed to start: %@", error.localizedDescription)
            }
            createTerminalWindow(context: GHOSTTY_SURFACE_CONTEXT_WINDOW)
            NSApp.activate(ignoringOtherApps: true)
        } catch {
            let alert = NSAlert(error: error)
            alert.alertStyle = .critical
            alert.messageText = "cterm Could Not Start"
            alert.runModal()
            NSApp.terminate(nil)
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        keyTerminalWindowController?.handleApplicationDidBecomeActive()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard runtime?.needsConfirmQuit == true else { return .terminateNow }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Quit cterm?"
        alert.informativeText = "All terminal processes will be terminated."
        alert.addButton(withTitle: "Quit")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        let controllers = Array(windowControllers.values)
        controllers.forEach { $0.shutdown() }
        windowControllers.removeAll()
        ompForkServer?.stop()
        ompForkServer = nil
        runtime?.shutdown()
        runtime = nil
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func application(_ application: NSApplication, shouldSaveApplicationState coder: NSCoder) -> Bool {
        false
    }

    func application(_ application: NSApplication, shouldRestoreApplicationState coder: NSCoder) -> Bool {
        false
    }

    @IBAction func newWindow(_ sender: Any?) {
        createTerminalWindow(context: GHOSTTY_SURFACE_CONTEXT_WINDOW)
    }

    @IBAction func newTab(_ sender: Any?) {
        guard let existing = keyTerminalWindowController else {
            createTerminalWindow(context: GHOSTTY_SURFACE_CONTEXT_WINDOW)
            return
        }
        existing.addNewTab()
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
        for controller in windowControllers.values {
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
            return windowControllers.values.contains { $0.highestUrgencyUnreadSurface() != nil }
        }
        guard menuItem.action == #selector(closePaneOrWindow(_:)) else { return true }
        if let controller = NSApp.keyWindow?.windowController as? TerminalWindowController {
            menuItem.title = "Close Pane"
            return controller.canMutatePanes
        }
        menuItem.title = "Close Window"
        return NSApp.keyWindow?.styleMask.contains(.closable) == true
    }

    private weak var activeDropTarget: TerminalWindowController?

    func unregister(_ controller: TerminalWindowController) {
        if activeDropTarget === controller {
            activeDropTarget = nil
        }
        windowControllers.removeValue(forKey: ObjectIdentifier(controller))
        updateDockBadge()
    }

    func updateTabDrag(from source: TerminalWindowController, screenPoint: NSPoint) {
        let hit = tabDropTarget(at: screenPoint, excluding: source)
        if activeDropTarget !== hit?.controller {
            activeDropTarget?.setDropIndicator(at: nil)
            activeDropTarget = hit?.controller
        }
        hit?.controller.setDropIndicator(at: hit?.index)
    }

    func finishTabDrag(
        from source: TerminalWindowController,
        tabIndex: Int,
        screenPoint: NSPoint,
        detached: Bool
    ) {
        activeDropTarget?.setDropIndicator(at: nil)
        activeDropTarget = nil
        guard detached else { return }

        if let hit = tabDropTarget(at: screenPoint, excluding: source) {
            guard let tab = source.detachTab(at: tabIndex) else { return }
            hit.controller.insertExistingTab(tab, at: hit.index)
            if source.tabs.isEmpty {
                source.window?.close()
            }
            return
        }

        guard source.tabs.count > 1,
              let runtime,
              let tab = source.detachTab(at: tabIndex) else { return }
        let screenFrame = (NSScreen.screens.first { $0.frame.contains(screenPoint) }
            ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
        let windowSize = NSSize(width: 920, height: 620)
        var origin = NSPoint(
            x: floor(screenPoint.x - 140),
            y: floor(screenPoint.y - windowSize.height + 14)
        )
        if let screenFrame {
            origin.x = max(screenFrame.minX, min(screenFrame.maxX - windowSize.width, origin.x))
            origin.y = max(screenFrame.minY, min(screenFrame.maxY - windowSize.height, origin.y))
        }
        let controller = TerminalWindowController(
            runtime: runtime,
            appDelegate: self,
            existingTab: tab,
            windowOrigin: origin
        )
        guard let window = controller.window else { return }
        windowControllers[ObjectIdentifier(controller)] = controller
        controller.showWindow(nil)
        window.makeKeyAndOrderFront(nil)
        controller.selectTab(at: 0)
    }

    private func tabDropTarget(
        at screenPoint: NSPoint,
        excluding source: TerminalWindowController
    ) -> (controller: TerminalWindowController, index: Int)? {
        for window in NSApp.orderedWindows {
            guard let controller = window.windowController as? TerminalWindowController,
                  controller !== source,
                  let index = controller.dropInsertionIndex(at: screenPoint) else { continue }
            return (controller, index)
        }
        return nil
    }
    private var keyTerminalWindowController: TerminalWindowController? {
        if let controller = NSApp.keyWindow?.windowController as? TerminalWindowController {
            return controller
        }
        return NSApp.mainWindow?.windowController as? TerminalWindowController
    }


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
        for controller in windowControllers.values {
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
        windowControllers.values.contains { $0.isActivelyFocused(surfaceID: id) }
    }

    private func focusSurface(id: UUID) {
        for controller in windowControllers.values {
            if controller.focusSurface(id: id) {
                NSApp.activate(ignoringOtherApps: true)
                return
            }
        }
    }

    private func handleForkRequest(_ request: OmpForkRequest) -> OmpForkResponse {
        for controller in windowControllers.values {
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
    private func createTerminalWindow(context: ghostty_surface_context_e) {
        guard let runtime else { return }
        do {
            let controller = try TerminalWindowController(
                runtime: runtime,
                appDelegate: self,
                initialContext: context
            )
            guard let window = controller.window else { return }
            windowControllers[ObjectIdentifier(controller)] = controller
            controller.showWindow(nil)
            window.makeKeyAndOrderFront(nil)
            controller.focusInitialSurface()
        } catch {
            let alert = NSAlert(error: error)
            alert.messageText = "Could Not Create Terminal"
            if let window = NSApp.keyWindow {
                alert.beginSheetModal(for: window)
            } else {
                alert.runModal()
            }
        }
    }

    private func buildMainMenu() {
        let mainMenu = NSMenu()
        NSApp.mainMenu = mainMenu

        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu(title: "cterm")
        appItem.submenu = appMenu
        appMenu.addItem(withTitle: "About cterm", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide cterm", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = appMenu.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit cterm", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let fileItem = NSMenuItem()
        mainMenu.addItem(fileItem)
        let fileMenu = NSMenu(title: "File")
        fileItem.submenu = fileMenu
        let newWindowItem = fileMenu.addItem(withTitle: "New Window", action: #selector(newWindow(_:)), keyEquivalent: "n")
        newWindowItem.target = self
        let newTabItem = fileMenu.addItem(withTitle: "New Tab", action: #selector(newTab(_:)), keyEquivalent: "t")
        newTabItem.target = self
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
        let renameTab = windowMenu.addItem(withTitle: "Rename Tab…", action: #selector(TerminalWindowController.renameTab(_:)), keyEquivalent: "i")
        renameTab.keyEquivalentModifierMask = [.command, .shift]
        let nextAlert = windowMenu.addItem(withTitle: "Jump to Next Alert", action: #selector(jumpToNextAlert(_:)), keyEquivalent: "u")
        nextAlert.target = self
        nextAlert.keyEquivalentModifierMask = [.command, .shift]
        windowMenu.addItem(.separator())
        windowMenu.addItem(withTitle: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
    }

    private func addPaneFocusItem(
        to menu: NSMenu,
        title: String,
        action: Selector,
        key: Int
    ) {
        let equivalent = String(UnicodeScalar(key)!)
        let item = menu.addItem(withTitle: title, action: action, keyEquivalent: equivalent)
        item.keyEquivalentModifierMask = [.command, .shift]
    }
}
