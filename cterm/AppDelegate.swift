import AppKit
import GhosttyKit
@preconcurrency import UserNotifications

@main
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation, UNUserNotificationCenterDelegate, MuxClientDelegate {
    private var runtime: GhosttyRuntime?
    private(set) var muxClient: MuxClient!
    private var windowControllers: [ObjectIdentifier: TerminalWindowController] = [:]
    private var ompForkServer: OmpForkServer?
    var forkSocketPath: String? { ompForkServer?.socketPath }
    private struct PendingStructuralCommit {
        var id: UUID
        var apply: (MuxWorkspaceManifest) -> Void
        var reject: () -> Void
    }
    private var pendingStructuralCommit: PendingStructuralCommit?
    private var latestWorkspaceProjection: MuxWorkspaceManifest?
    private var workspaceProjectionScheduled = false
    private var exitedPaneIDs = Set<MuxPaneID>()
    var structuralMutationEnabled: Bool {
        !terminationReplyPending
            && pendingStructuralCommit == nil
            && !isRebuildingWorkspace
            && muxClient?.canSendOperations == true
    }
    private var notificationAuthorized = false
    private struct PendingClipboardRequest {
        var request: MuxClipboardRequest
        var attachmentID: UUID
        var payloads: [Int: Data] = [:]
        var inFlight = false
    }
    private var pendingClipboardRequests: [UUID: PendingClipboardRequest] = [:]
    private var activeMuxClipboardAlerts: [UUID: NSAlert] = [:]
    private var muxClipboardPromptQueue = MuxClipboardPromptQueue()
    private var paneInputBackpressureAlert: NSAlert?

    private var muxAttachmentID: UUID?
    private var terminationReplyPending = false
    private var terminationDetachStarted = false
    private var terminationReplySent = false
    private var isRebuildingWorkspace = false
    private var muxAttachReady = false
    private var tspTransfers: [String: Data] = [:]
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
            runtime = try GhosttyRuntime()
            let client = try MuxClient()
            muxClient = client
            client.delegate = self
            let forkServer = OmpForkServer { [weak self] request in
                self?.handleForkRequest(request) ?? .error(kind: "failed", message: "cterm is shutting down")
            }
            do {
                try forkServer.start()
                self.ompForkServer = forkServer
            } catch {
                NSLog("cterm: OmpForkServer failed to start: %@", error.localizedDescription)
            }
            client.connect()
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
        guard !terminationReplyPending else { return .terminateLater }
        terminationReplyPending = true
        beginTerminationDetachIfPossible()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.beginTerminationDetach(force: true)
        }
        return .terminateLater
    }

    private func beginTerminationDetachIfPossible() {
        beginTerminationDetach(force: false)
    }

    private func beginTerminationDetach(force: Bool) {
        guard terminationReplyPending, !terminationDetachStarted,
              force || pendingStructuralCommit == nil else { return }
        terminationDetachStarted = true
        guard let muxClient else {
            replyToTerminationOnce()
            return
        }
        muxClient.detach(finalManifest: workspaceManifest()) { [weak self] in
            self?.replyToTerminationOnce()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.replyToTerminationOnce()
        }
    }

    private func replyToTerminationOnce() {
        guard !terminationReplySent else { return }
        terminationReplySent = true
        NSApp.reply(toApplicationShouldTerminate: true)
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
        !isRebuildingWorkspace
    }

    func application(_ application: NSApplication, shouldSaveApplicationState coder: NSCoder) -> Bool {
        false
    }

    func application(_ application: NSApplication, shouldRestoreApplicationState coder: NSCoder) -> Bool {
        false
    }

    @IBAction func newWindow(_ sender: Any?) {
        guard structuralMutationEnabled else { return }
        createTerminalWindow(context: GHOSTTY_SURFACE_CONTEXT_WINDOW)
    }

    @IBAction func newTab(_ sender: Any?) {
        guard structuralMutationEnabled else { return }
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
        guard windowControllers.removeValue(forKey: ObjectIdentifier(controller)) != nil else { return }
        workspaceDidChange()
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
        guard structuralMutationEnabled else { return }
        activeDropTarget?.setDropIndicator(at: nil)
        activeDropTarget = nil
        guard detached else { return }

        guard let sourceWindow = source.manifest(),
              sourceWindow.tabs.indices.contains(tabIndex) else { return }
        let movedManifest = sourceWindow.tabs[tabIndex]

        if let hit = tabDropTarget(at: screenPoint, excluding: source),
           let destinationWindow = hit.controller.manifest() {
            var proposed = authoritativeWorkspaceManifest
            guard let sourceIndex = proposed.windows.firstIndex(where: { $0.id == sourceWindow.id }),
                  let destinationIndex = proposed.windows.firstIndex(where: { $0.id == destinationWindow.id })
            else { return }
            proposed.windows[sourceIndex] = sourceWindow
            proposed.windows[destinationIndex] = destinationWindow
            proposed.windows[sourceIndex].tabs.remove(at: tabIndex)
            if proposed.windows[sourceIndex].tabs.isEmpty {
                proposed.windows.remove(at: sourceIndex)
            } else if proposed.windows[sourceIndex].selectedTabID == movedManifest.id {
                proposed.windows[sourceIndex].selectedTabID =
                    proposed.windows[sourceIndex].tabs[min(tabIndex, proposed.windows[sourceIndex].tabs.count - 1)].id
            }
            guard let adjustedDestinationIndex = proposed.windows.firstIndex(
                where: { $0.id == destinationWindow.id }
            ) else { return }
            let insertion = min(hit.index, proposed.windows[adjustedDestinationIndex].tabs.count)
            proposed.windows[adjustedDestinationIndex].tabs.insert(movedManifest, at: insertion)
            proposed.windows[adjustedDestinationIndex].selectedTabID = movedManifest.id
            proposeStructuralChange(proposed) { [weak self, weak source, weak destination = hit.controller] _ in
                guard let self, let source, let destination,
                      let tab = source.detachTab(id: movedManifest.id) else { return }
                destination.insertExistingTab(tab, at: insertion)
                if source.tabs.isEmpty { source.window?.close() }
                self.workspaceDidChange()
            }
            return
        }

        guard source.tabs.count > 1, let runtime else { return }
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
        let newWindowID = MuxWindowID()
        var proposed = authoritativeWorkspaceManifest
        guard let sourceIndex = proposed.windows.firstIndex(where: { $0.id == sourceWindow.id }) else { return }
        proposed.windows[sourceIndex] = sourceWindow
        proposed.windows[sourceIndex].tabs.remove(at: tabIndex)
        if proposed.windows[sourceIndex].selectedTabID == movedManifest.id {
            proposed.windows[sourceIndex].selectedTabID =
                proposed.windows[sourceIndex].tabs[min(tabIndex, proposed.windows[sourceIndex].tabs.count - 1)].id
        }
        proposed.windows.append(MuxWindowManifest(
            id: newWindowID,
            frame: MuxRect(x: origin.x, y: origin.y, width: windowSize.width, height: windowSize.height),
            tabs: [movedManifest],
            selectedTabID: movedManifest.id
        ))
        proposeStructuralChange(proposed) { [weak self, weak source] _ in
            guard let self, let source, let tab = source.detachTab(id: movedManifest.id) else { return }
            let controller = TerminalWindowController(
                runtime: runtime,
                appDelegate: self,
                existingTab: tab,
                windowOrigin: origin,
                muxWindowID: newWindowID
            )
            guard let window = controller.window else { return }
            self.windowControllers[ObjectIdentifier(controller)] = controller
            controller.showWindow(nil)
            window.makeKeyAndOrderFront(nil)
            controller.selectTab(at: 0)
            self.workspaceDidChange()
        }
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
        guard let runtime, muxClient != nil else { return }
        do {
            let controller = try TerminalWindowController(
                runtime: runtime,
                appDelegate: self,
                initialContext: context
            )
            workspaceDidChange()
            guard controller.window != nil, let windowManifest = controller.manifest() else {
                controller.shutdown()
                controller.close()
                return
            }
            var proposed = authoritativeWorkspaceManifest
            proposed.windows.append(windowManifest)
            proposeStructuralChange(proposed) { [weak self, controller] _ in
                guard let self else { return }
                self.windowControllers[ObjectIdentifier(controller)] = controller
                if self.muxAttachReady {
                    controller.showWindow(nil)
                    controller.window?.makeKeyAndOrderFront(nil)
                }
            } reject: { [controller] in
                controller.shutdown()
                controller.close()
            }
        } catch {
            let alert = NSAlert(error: error)
            alert.messageText = "Could Not Create Terminal"
            if let window = NSApp.keyWindow { alert.beginSheetModal(for: window) }
            else { alert.runModal() }
        }
    }

    func workspaceDidChange() {
        guard !isRebuildingWorkspace else { return }
        latestWorkspaceProjection = workspaceManifest()
        guard pendingStructuralCommit == nil, !workspaceProjectionScheduled else { return }
        workspaceProjectionScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            workspaceProjectionScheduled = false
            flushWorkspaceProjection()
        }
    }

    private func flushWorkspaceProjection() {
        guard let muxClient, pendingStructuralCommit == nil,
              let proposed = latestWorkspaceProjection else { return }
        latestWorkspaceProjection = nil
        let current = muxClient.manifest
        let oldPanes = Set(current.paneIDs)
        let newPanes = Set(proposed.paneIDs)
        guard oldPanes != newPanes else {
            muxClient.updateLayout(proposed)
            return
        }
        // Structural changes are proposed explicitly before AppKit mutation.
    }

    var authoritativeWorkspaceManifest: MuxWorkspaceManifest {
        muxClient.manifest
    }

    func proposeStructuralChange(
        _ proposed: MuxWorkspaceManifest,
        launchSources: [MuxPaneID: MuxPaneID] = [:],
        apply: @escaping (MuxWorkspaceManifest) -> Void,
        reject: @escaping () -> Void = {}
    ) {
        guard let muxClient, pendingStructuralCommit == nil else {
            reject()
            return
        }
        latestWorkspaceProjection = nil
        let authoritative = muxClient.manifest
        let oldPanes = Set(authoritative.paneIDs)
        let newPanes = Set(proposed.paneIDs)
        let commitID = UUID()
        pendingStructuralCommit = PendingStructuralCommit(
            id: commitID,
            apply: apply,
            reject: reject
        )
        let launches = newPanes.subtracting(oldPanes).map { paneID in
            let source = launchSources[paneID] ?? proposed.windows.lazy.flatMap(\.tabs).first {
                $0.root.paneIDs.contains(paneID)
            }.flatMap { proposedTab in
                authoritative.windows.lazy.flatMap(\.tabs).first {
                    $0.id == proposedTab.id
                }?.focusedPaneID
            }
            return MuxPaneLaunch(
                paneID: paneID,
                inheritWorkingDirectoryFrom: source,
                initialSize: .initial,
                forkSocketPath: muxClient.endpoint.isDefault ? forkSocketPath : nil
            )
        }
        muxClient.commit(MuxStructuralCommit(
            id: commitID,
            manifest: proposed,
            launches: launches,
            destroy: Array(oldPanes.subtracting(newPanes))
        ))
    }

    func requestCloseWindow(_ controller: TerminalWindowController) {
        var proposed = muxClient.manifest
        proposed.windows.removeAll { $0.id == controller.muxWindowID }
        proposeStructuralChange(proposed) { [weak controller] _ in
            controller?.applyAcceptedWindowClose()
        }
    }

    private func manifestRemovingPanes(
        _ paneIDs: Set<MuxPaneID>,
        from manifest: MuxWorkspaceManifest
    ) -> MuxWorkspaceManifest {
        let windows = manifest.windows.compactMap { window -> MuxWindowManifest? in
            var next = window
            next.tabs = window.tabs.compactMap { tab in
                var root: MuxPaneNode? = tab.root
                for paneID in paneIDs { root = root?.removing(paneID) }
                guard let root, let fallback = root.paneIDs.first else { return nil }
                var nextTab = tab
                nextTab.root = root
                if paneIDs.contains(nextTab.focusedPaneID) { nextTab.focusedPaneID = fallback }
                if let zoomed = nextTab.zoomedPaneID, paneIDs.contains(zoomed) {
                    nextTab.zoomedPaneID = nil
                }
                return nextTab
            }
            guard let first = next.tabs.first else { return nil }
            if !next.tabs.contains(where: { $0.id == next.selectedTabID }) {
                next.selectedTabID = first.id
            }
            return next
        }
        return MuxWorkspaceManifest(windows: windows)
    }

    private func scheduleExitedPaneCleanup() {
        guard muxAttachReady, pendingStructuralCommit == nil else { return }
        exitedPaneIDs.formIntersection(Set(muxClient.manifest.paneIDs))
        guard !exitedPaneIDs.isEmpty else {
            if latestWorkspaceProjection != nil { flushWorkspaceProjection() }
            return
        }
        let removing = exitedPaneIDs
        proposeStructuralChange(
            manifestRemovingPanes(removing, from: muxClient.manifest)
        ) { [weak self] _ in
            self?.applyAcceptedPaneRemoval(removing)
        }
    }

    private func workspaceManifest() -> MuxWorkspaceManifest {
        MuxWorkspaceManifest(windows: windowControllers.values.compactMap { $0.manifest() })
    }

    private func surface(for paneID: MuxPaneID) -> GhosttySurfaceView? {
        windowControllers.values.lazy.flatMap(\.allSurfaces).first { $0.paneID == paneID }
    }

    private func applyAcceptedPaneRemoval(_ paneIDs: Set<MuxPaneID>) {
        for controller in Array(windowControllers.values) {
            controller.applyAcceptedPaneRemoval(paneIDs)
        }
    }

    private func rebuildWorkspace(_ manifest: MuxWorkspaceManifest) {
        isRebuildingWorkspace = true
        defer { isRebuildingWorkspace = false }
        let controllers = Array(windowControllers.values)
        controllers.forEach { $0.shutdown(); $0.close() }
        windowControllers.removeAll()
        guard let runtime else { return }
        do {
            for windowManifest in manifest.windows {
                let controller = try TerminalWindowController(
                    runtime: runtime, appDelegate: self, manifest: windowManifest
                )
                windowControllers[ObjectIdentifier(controller)] = controller
            }
        } catch {
            muxClient(self.muxClient, failed: error)
        }
    }

    func muxClient(_ client: MuxClient, attached manifest: MuxWorkspaceManifest) {
        muxAttachReady = false
        tspTransfers.removeAll(keepingCapacity: false)
        invalidateMuxClipboardRequests()
        muxAttachmentID = UUID()
        windowControllers.values.flatMap(\.allSurfaces).forEach { $0.cancelPendingClipboardRequest() }
        pendingStructuralCommit?.reject()
        pendingStructuralCommit = nil
        let local = workspaceManifest()
        let canReuseMirrors = !client.replacedServerInstance
            && !local.windows.isEmpty
            && local == manifest
        if canReuseMirrors {
            windowControllers.values.forEach { $0.window?.orderOut(nil) }
        } else {
            // A different daemon cannot own the processes represented by the
            // old mirrors, even if it happens to return an empty workspace.
            rebuildWorkspace(manifest)
        }
        if manifest.windows.isEmpty {
            createTerminalWindow(context: GHOSTTY_SURFACE_CONTEXT_WINDOW)
        }
    }

    func muxClientReady(_ client: MuxClient) {
        muxAttachReady = true
        for controller in windowControllers.values {
            controller.showWindow(nil)
        }
        let preferred = client.manifest.windows.first.flatMap { window in
            windowControllers.values.first { $0.muxWindowID == window.id }
        }
        preferred?.window?.makeKeyAndOrderFront(nil)
        preferred?.focusInitialSurface()
        scheduleExitedPaneCleanup()
    }

    func muxClient(
        _ client: MuxClient,
        paneID: MuxPaneID,
        generation: UInt64,
        checkpoint: Data
    ) -> Bool {
        surface(for: paneID)?.applyCheckpoint(generation: generation, data: checkpoint) ?? true
    }

    func muxClient(_ client: MuxClient, paneID: MuxPaneID, liveDisplay: Data) -> Bool {
        surface(for: paneID)?.applyLiveDisplay(liveDisplay) ?? true
    }

    func muxClient(_ client: MuxClient, received message: MuxMessage) -> Bool {
        switch message {
        case .structuralResult(let id, let manifest, let error):
            guard let pending = pendingStructuralCommit, pending.id == id else { return true }
            pendingStructuralCommit = nil
            if error == nil {
                pending.apply(manifest)
                scheduleExitedPaneCleanup()
                flushWorkspaceProjection()
            } else {
                pending.reject()
                latestWorkspaceProjection = nil
            }
            beginTerminationDetachIfPossible()
        case .paneBootstrapBegin(let paneID, let generation):
            surface(for: paneID)?.beginBootstrap(generation: generation)
        case .paneReset(let paneID, let generation):
            return surface(for: paneID)?.applyBootstrapReset(generation: generation) ?? true
        case .paneBootstrapGrid(let paneID, let generation, let size):
            return surface(for: paneID)?.applyBootstrapGrid(generation: generation, size: size) ?? true
        case .paneBootstrapEnd(let paneID, let generation):
            return surface(for: paneID)?.finishBootstrapTransport(generation: generation) ?? true
        case .paneResizeApplied(let paneID, let size):
            return surface(for: paneID)?.applyAuthoritativeResize(size) ?? true
        case .paneClearApplied(let paneID, let kind):
            return surface(for: paneID)?.applyAuthoritativeClear(kind) ?? true
        case .paneProcessSnapshot(let paneID, let metadata),
             .paneProcessMetadata(let paneID, let metadata):
            surface(for: paneID)?.applyProcessMetadata(metadata)
        case .paneExit(let paneID, let status):
            invalidateMuxClipboardRequests(paneID: paneID)
            surface(for: paneID)?.applyExit(status: status)
            exitedPaneIDs.insert(paneID)
            scheduleExitedPaneCleanup()
        case .tspApplied(let update):
            let key = "\(update.paneID.rawValue.uuidString):\(update.updateSequence)"
            var payload = tspTransfers[key, default: Data()]
            guard payload.count == update.offset else {
                tspTransfers.removeValue(forKey: key)
                return true
            }
            payload.append(update.payload)
            if update.final {
                tspTransfers.removeValue(forKey: key)
                surface(for: update.paneID)?.handleTspApplied(update, payload: payload)
            } else {
                tspTransfers[key] = payload
            }
        case .clipboardRequest(let request):
            guard let attachmentID = muxAttachmentID else { return true }
            pendingClipboardRequests[request.id] = PendingClipboardRequest(
                request: request,
                attachmentID: attachmentID
            )
            finishClipboardRequestIfComplete(request.id)
        case .clipboardChunk(let chunk):
            guard var pending = pendingClipboardRequests[chunk.requestID] else { return true }
            var payload = pending.payloads[chunk.contentIndex, default: Data()]
            guard payload.count == chunk.offset else {
                pendingClipboardRequests.removeValue(forKey: chunk.requestID)
                client.send(.clipboardResponse(.init(
                    requestID: chunk.requestID, result: .invalidData,
                    contents: [], available: [], remember: false
                )))
                return true
            }
            payload.append(chunk.data)
            pending.payloads[chunk.contentIndex] = payload
            pendingClipboardRequests[chunk.requestID] = pending
            finishClipboardRequestIfComplete(chunk.requestID)
        case .desktopNotification(let paneID, let title, let body):
            postDesktopNotification(title: title, body: body, surfaceID: paneID.rawValue)
        case .error(let error) where error.code == "paneInputBackpressure":
            guard paneInputBackpressureAlert == nil else { return true }
            guard let window = NSApp.keyWindow ?? NSApp.mainWindow else {
                NSSound.beep()
                return true
            }
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Terminal Input Rejected"
            alert.informativeText = "The terminal is not accepting input quickly enough. No part of this input operation was written."
            paneInputBackpressureAlert = alert
            alert.beginSheetModal(for: window) { [weak self, weak alert] _ in
                guard let self, self.paneInputBackpressureAlert === alert else { return }
                self.paneInputBackpressureAlert = nil
            }
        default:
            break
        }
        return true
    }

    private func finishClipboardRequestIfComplete(_ id: UUID) {
        guard var pending = pendingClipboardRequests[id], !pending.inFlight else { return }
        if pending.request.kind == .write {
            for (index, descriptor) in pending.request.contents.enumerated()
            where pending.payloads[index]?.count != descriptor.byteCount {
                return
            }
        }
        pending.inFlight = true
        pendingClipboardRequests[id] = pending
        if pending.request.granted {
            fulfillClipboardRequest(id, presentingPrompt: false)
        } else {
            muxClipboardPromptQueue.enqueue(
                requestID: id,
                paneID: pending.request.paneID
            )
            presentNextClipboardPrompt()
        }
    }

    private func presentNextClipboardPrompt() {
        while let id = muxClipboardPromptQueue.beginNext() {
            guard pendingClipboardRequests[id] != nil else {
                muxClipboardPromptQueue.complete(requestID: id)
                continue
            }
            fulfillClipboardRequest(id, presentingPrompt: true)
            return
        }
    }

    private func fulfillClipboardRequest(_ id: UUID, presentingPrompt: Bool) {
        guard let pending = pendingClipboardRequests[id], let runtime else {
            if presentingPrompt {
                muxClipboardPromptQueue.complete(requestID: id)
                presentNextClipboardPrompt()
            }
            return
        }
        let payloads = pending.request.contents.indices.map { pending.payloads[$0] ?? Data() }
        let attachmentID = pending.attachmentID
        let paneID = pending.request.paneID
        let isValid = { [weak self] in
            guard let self, self.muxAttachmentID == attachmentID,
                  let current = self.pendingClipboardRequests[id],
                  current.attachmentID == attachmentID,
                  current.request.paneID == paneID,
                  self.surface(for: paneID)?.hasExited == false else { return false }
            return true
        }
        let presenter: GhosttyRuntime.MuxClipboardPromptPresenter? = presentingPrompt
            ? { [weak self] alert, resolve in
                guard let self, isValid(),
                      let window = self.surface(for: paneID)?.owner?.window else {
                    resolve(false)
                    return
                }
                self.activeMuxClipboardAlerts[id] = alert
                alert.beginSheetModal(for: window) { response in
                    resolve(response == .alertFirstButtonReturn)
                }
            }
            : nil
        runtime.fulfillMuxClipboard(
            pending.request,
            payloads: payloads,
            isValid: isValid,
            promptPresenter: presenter
        ) { [weak self] descriptors, data, available, result in
            guard let self else { return }
            self.activeMuxClipboardAlerts.removeValue(forKey: id)
            if presentingPrompt {
                self.muxClipboardPromptQueue.complete(requestID: id)
            }
            guard isValid() else {
                self.pendingClipboardRequests.removeValue(forKey: id)
                if presentingPrompt { self.presentNextClipboardPrompt() }
                return
            }
            self.pendingClipboardRequests.removeValue(forKey: id)
            for (index, payload) in data.enumerated() {
                var offset = 0
                repeat {
                    let end = min(payload.count, offset + MuxLimits.dataChunkBytes)
                    self.muxClient.send(.clipboardChunk(.init(
                        requestID: id, contentIndex: index, offset: offset,
                        final: end == payload.count, data: payload.subdata(in: offset..<end)
                    )))
                    offset = end
                } while offset < payload.count
            }
            self.muxClient.send(.clipboardResponse(.init(
                requestID: id, result: result, contents: descriptors,
                available: available, remember: false
            )))
            if presentingPrompt { self.presentNextClipboardPrompt() }
        }
    }

    func muxClient(_ client: MuxClient, failed error: Error) {
        muxAttachReady = false
        invalidateMuxClipboardRequests()
        let alert = NSAlert(error: error)
        alert.alertStyle = .warning
        alert.messageText = "Multiplexer Connection Failed"
        alert.addButton(withTitle: "Retry")
        alert.addButton(withTitle: "Quit")
        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            client.retryConnect()
        } else {
            NSApp.terminate(nil)
        }
    }

    func muxClientTransportClosed(_ client: MuxClient) {
        muxAttachReady = false
        invalidateMuxClipboardRequests()
    }

    func muxClientWasDisplaced(_ client: MuxClient) {
        muxAttachReady = false
        invalidateMuxClipboardRequests()
        let alert = NSAlert()
        alert.messageText = "This cterm session was opened by another app instance."
        alert.runModal()
    }
    private func invalidateMuxClipboardRequests(paneID: MuxPaneID? = nil) {
        if paneID == nil { muxAttachmentID = nil }
        muxClipboardPromptQueue.cancel(paneID: paneID)
        let ids = pendingClipboardRequests.compactMap { id, pending in
            paneID == nil || pending.request.paneID == paneID ? id : nil
        }
        for id in ids {
            pendingClipboardRequests.removeValue(forKey: id)
            guard let alert = activeMuxClipboardAlerts.removeValue(forKey: id) else { continue }
            if let parent = alert.window.sheetParent {
                parent.endSheet(alert.window, returnCode: .abort)
            } else {
                alert.window.close()
            }
        }
        if paneID != nil {
            DispatchQueue.main.async { [weak self] in
                self?.presentNextClipboardPrompt()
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
