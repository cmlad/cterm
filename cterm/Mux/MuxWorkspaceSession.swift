import AppKit
import GhosttyKit

@MainActor
final class MuxWorkspaceSession: MuxClientDelegate {
    unowned let appDelegate: AppDelegate
    let runtime: GhosttyRuntime
    let muxClient: MuxClient
    let remoteHost: String?
    var isSingleWindow: Bool { remoteHost != nil }
    var onConnectionStatus: ((String) -> Void)?
    var onAttachReady: (() -> Void)?
    var onDidClose: (() -> Void)?

    private(set) var windowControllers: [ObjectIdentifier: TerminalWindowController] = [:]
    private weak var activeDropTarget: TerminalWindowController?

    private struct PendingStructuralCommit {
        var id: UUID
        var launchSources: [MuxPaneID: MuxPaneID]
        var recompute: () -> MuxWorkspaceManifest?
        var retriesRemaining: Int
        var apply: (MuxWorkspaceManifest) -> Void
        var reject: () -> Void
    }
    private var pendingStructuralCommit: PendingStructuralCommit?
    private var latestWorkspaceProjection: MuxWorkspaceManifest?
    private var workspaceProjectionScheduled = false
    private var exitedPaneIDs = Set<MuxPaneID>()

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
    private var isDetaching = false
    private var isRebuildingWorkspace = false
    private(set) var muxAttachReady = false
    private var hasCompletedAttach = false
    private var tspTransfers: [String: Data] = [:]
    private var terminationDetachPending = false
    private var terminationDetachStarted = false
    private var terminationDetachCompletion: (() -> Void)?

    var isConnecting: Bool {
        switch muxClient.state {
        case .connecting, .bootstrapping: true
        default: false
        }
    }

    var structuralMutationEnabled: Bool {
        !terminationDetachPending
            && !isDetaching
            && pendingStructuralCommit == nil
            && !isRebuildingWorkspace
            && muxClient.canSendOperations
    }

    var authoritativeWorkspaceManifest: MuxWorkspaceManifest {
        muxClient.manifest
    }

    var isRebuilding: Bool { isRebuildingWorkspace }

    var forkSocketPath: String? {
        muxClient.isLocalUnixSocket ? appDelegate.forkSocketPath : nil
    }

    init(
        appDelegate: AppDelegate,
        runtime: GhosttyRuntime,
        muxClient: MuxClient,
        remoteHost: String? = nil
    ) {
        self.appDelegate = appDelegate
        self.runtime = runtime
        self.muxClient = muxClient
        self.remoteHost = remoteHost
        muxClient.delegate = self
        muxClient.onConnectionStatus = { [weak self] status in
            self?.onConnectionStatus?(status)
        }
        muxClient.onRouteChange = { [weak self] in
            self?.windowControllers.values.forEach { $0.refreshServerLabel() }
        }
    }

    func connect() {
        muxClient.connect()
    }

    func reattach() {
        guard muxClient.state == .displaced else { return }
        for controller in windowControllers.values {
            controller.setReattaching(true)
        }
        muxClient.reattach()
    }

    func formattedWindowTitle(_ title: String) -> String {
        guard let remoteHost else { return title }
        return "[\(remoteHost)] \(title)"
    }

    var hasPendingStructuralCommit: Bool { pendingStructuralCommit != nil }

    private func presentWindow(_ controller: TerminalWindowController, makeKey: Bool = true) {
        if appDelegate.noActivate {
            controller.window?.orderBack(nil)
            return
        }
        if makeKey {
            controller.showWindow(nil)
            controller.window?.makeKeyAndOrderFront(nil)
        } else if let keyWindow = NSApp.keyWindow {
            controller.window?.order(.below, relativeTo: keyWindow.windowNumber)
        } else {
            controller.window?.orderFront(nil)
        }
    }

    func bringToFront() {
        guard let controller = windowControllers.values.first else { return }
        presentWindow(controller, makeKey: true)
        if !appDelegate.noActivate {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func createTerminalWindow(context: ghostty_surface_context_e) {
        if isSingleWindow, let existing = windowControllers.values.first {
            existing.addNewTab()
            presentWindow(existing, makeKey: true)
            return
        }
        do {
            let controller = try TerminalWindowController(
                runtime: runtime,
                session: self,
                initialContext: context
            )
            workspaceDidChange()
            guard controller.window != nil, controller.manifest() != nil else {
                controller.shutdown()
                controller.close()
                return
            }
            proposeStructuralChange(proposal: { [weak self, weak controller] in
                guard let self, let controller, let currentWindow = controller.manifest() else { return nil }
                var proposed = self.authoritativeWorkspaceManifest
                proposed.windows.append(currentWindow)
                return proposed
            }) { [weak self, controller] _ in
                guard let self else { return }
                self.windowControllers[ObjectIdentifier(controller)] = controller
                if self.muxAttachReady {
                    self.presentWindow(controller, makeKey: true)
                }
            } reject: { [controller] in
                controller.shutdown()
                controller.close()
            }
        } catch {
            if appDelegate.noActivate {
                NSLog("cterm(no-activate): could not create terminal: %@", error.localizedDescription)
                return
            }
            let alert = NSAlert(error: error)
            alert.messageText = "Could Not Create Terminal"
            if let window = NSApp.keyWindow { alert.beginSheetModal(for: window) }
            else { alert.runModal() }
        }
    }

    /// The live quick omp window; one left over from a previous launch (awaiting cleanup) is ignored.
    var quickOmpController: TerminalWindowController? {
        windowControllers.values.first { controller in
            controller.isQuickOmp && !controller.allSurfaces.contains { exitedPaneIDs.contains($0.paneID) }
        }
    }

    /// Global hotkey: toggles the quick omp window, creating it when none exists.
    func toggleQuickOmpWindow() {
        if let existing = quickOmpController {
            existing.toggleQuickOmpVisibility()
            return
        }
        createQuickOmpWindow()
    }

    /// cmd+0: shows and focuses the quick omp window, creating it when none exists.
    func showQuickOmpWindow() {
        if let existing = quickOmpController {
            existing.showQuickOmp()
            return
        }
        createQuickOmpWindow()
    }

    /// Creates the quick omp window, running `omp` in `QuickOmp.directory`.
    private func createQuickOmpWindow() {
        guard structuralMutationEnabled else {
            NSSound.beep()
            return
        }
        do {
            let controller = try TerminalWindowController(
                runtime: runtime,
                session: self,
                initialContext: GHOSTTY_SURFACE_CONTEXT_WINDOW,
                isQuickOmp: true
            )
            controller.allSurfaces.first?.queueInitialInput(QuickOmp.launchCommand(resume: false))
            guard controller.window != nil, controller.manifest() != nil else {
                controller.shutdown()
                controller.close()
                return
            }
            proposeStructuralChange(proposal: { [weak self, weak controller] in
                guard let self, let controller, let currentWindow = controller.manifest() else { return nil }
                var proposed = self.authoritativeWorkspaceManifest
                proposed.windows.append(currentWindow)
                return proposed
            }) { [weak self, controller] _ in
                guard let self else { return }
                self.windowControllers[ObjectIdentifier(controller)] = controller
                controller.showQuickOmp()
            } reject: { [controller] in
                controller.shutdown()
                controller.close()
            }
        } catch {
            NSLog("cterm: could not create quick omp window: %@", error.localizedDescription)
            NSSound.beep()
        }
    }

    func detachAndClose() {
        guard !isDetaching else { return }
        isDetaching = true
        invalidateMuxClipboardRequests()
        let finalManifest = workspaceManifest()
        var finished = false
        let finalize = { [weak self] in
            guard !finished, let self else { return }
            finished = true
            self.muxClient.disconnectPermanently()
            self.shutdownAllWindows()
            self.onDidClose?()
        }
        if muxClient.canSendOperations {
            muxClient.detach(finalManifest: finalManifest) { finalize() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { finalize() }
        } else {
            finalize()
        }
    }

    func beginDetachForTermination(completion: @escaping () -> Void) {
        guard !terminationDetachPending else {
            completion()
            return
        }
        terminationDetachPending = true
        terminationDetachCompletion = completion
        beginTerminationDetachIfPossible()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.beginTerminationDetach(force: true)
        }
    }

    private func beginTerminationDetachIfPossible() {
        beginTerminationDetach(force: false)
    }

    private func beginTerminationDetach(force: Bool) {
        guard terminationDetachPending, !terminationDetachStarted,
              force || pendingStructuralCommit == nil else { return }
        terminationDetachStarted = true
        var replied = false
        let finish = { [weak self] in
            guard !replied, let self else { return }
            replied = true
            let callback = self.terminationDetachCompletion
            self.terminationDetachCompletion = nil
            callback?()
        }
        muxClient.detach(finalManifest: workspaceManifest()) { finish() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { finish() }
    }

    func shutdownAllWindows() {
        let controllers = Array(windowControllers.values)
        windowControllers.removeAll()
        controllers.forEach {
            $0.shutdown()
            $0.close()
        }
        appDelegate.updateDockBadge()
    }

    func unregister(_ controller: TerminalWindowController) {
        if activeDropTarget === controller {
            activeDropTarget = nil
        }
        guard windowControllers.removeValue(forKey: ObjectIdentifier(controller)) != nil else { return }
        if isSingleWindow && windowControllers.isEmpty && !isRebuildingWorkspace && !isDetaching {
            detachAndClose()
            return
        }
        workspaceDidChange()
        appDelegate.updateDockBadge()
    }

    func updateTabDrag(from source: TerminalWindowController, screenPoint: NSPoint) {
        guard !isSingleWindow else {
            activeDropTarget?.setDropIndicator(at: nil)
            activeDropTarget = nil
            return
        }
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
        guard structuralMutationEnabled, !isSingleWindow else { return }
        activeDropTarget?.setDropIndicator(at: nil)
        activeDropTarget = nil
        guard detached else { return }

        guard let sourceWindow = source.manifest(),
              sourceWindow.tabs.indices.contains(tabIndex) else { return }
        let movedManifest = sourceWindow.tabs[tabIndex]

        if let hit = tabDropTarget(at: screenPoint, excluding: source) {
            let sourceWindowID = sourceWindow.id
            let destinationWindowID = hit.controller.muxWindowID
            let movedTabID = movedManifest.id
            let requestedIndex = hit.index
            proposeStructuralChange(proposal: { [weak self, weak source, weak destination = hit.controller] in
                guard let self, let source, let destination,
                      let currentSource = source.manifest(),
                      let currentDestination = destination.manifest() else { return nil }
                var proposed = self.authoritativeWorkspaceManifest
                guard let sourceIndex = proposed.windows.firstIndex(where: { $0.id == sourceWindowID }),
                      let destinationIndex = proposed.windows.firstIndex(where: { $0.id == destinationWindowID })
                else { return nil }
                proposed.windows[sourceIndex] = currentSource
                proposed.windows[destinationIndex] = currentDestination
                guard let currentTabIndex = proposed.windows[sourceIndex].tabs.firstIndex(where: { $0.id == movedTabID }) else {
                    return nil
                }
                let moving = proposed.windows[sourceIndex].tabs.remove(at: currentTabIndex)
                if proposed.windows[sourceIndex].tabs.isEmpty {
                    proposed.windows.remove(at: sourceIndex)
                } else if proposed.windows[sourceIndex].selectedTabID == movedTabID {
                    proposed.windows[sourceIndex].selectedTabID =
                        proposed.windows[sourceIndex].tabs[
                            min(currentTabIndex, proposed.windows[sourceIndex].tabs.count - 1)
                        ].id
                }
                guard let adjustedDestinationIndex = proposed.windows.firstIndex(
                    where: { $0.id == destinationWindowID }
                ) else { return nil }
                let insertion = min(requestedIndex, proposed.windows[adjustedDestinationIndex].tabs.count)
                proposed.windows[adjustedDestinationIndex].tabs.insert(moving, at: insertion)
                proposed.windows[adjustedDestinationIndex].selectedTabID = movedTabID
                return proposed
            }) { [weak self, weak source, weak destination = hit.controller] _ in
                guard let self, let source, let destination,
                      let tab = source.detachTab(id: movedTabID) else { return }
                destination.insertExistingTab(tab, at: min(requestedIndex, destination.tabs.count))
                if source.tabs.isEmpty { source.window?.close() }
                self.workspaceDidChange()
            }
            return
        }

        guard source.tabs.count > 1 else { return }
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
        let sourceWindowID = sourceWindow.id
        let movedTabID = movedManifest.id
        let finalOrigin = origin
        proposeStructuralChange(proposal: { [weak self, weak source] in
            guard let self, let source, let currentSource = source.manifest() else { return nil }
            var proposed = self.authoritativeWorkspaceManifest
            guard let sourceIndex = proposed.windows.firstIndex(where: { $0.id == sourceWindowID }) else { return nil }
            proposed.windows[sourceIndex] = currentSource
            guard let currentTabIndex = proposed.windows[sourceIndex].tabs.firstIndex(where: { $0.id == movedTabID }),
                  proposed.windows[sourceIndex].tabs.count > 1 else { return nil }
            let moving = proposed.windows[sourceIndex].tabs.remove(at: currentTabIndex)
            if proposed.windows[sourceIndex].selectedTabID == movedTabID {
                proposed.windows[sourceIndex].selectedTabID =
                    proposed.windows[sourceIndex].tabs[
                        min(currentTabIndex, proposed.windows[sourceIndex].tabs.count - 1)
                    ].id
            }
            proposed.windows.append(MuxWindowManifest(
                id: newWindowID,
                frame: MuxRect(x: finalOrigin.x, y: finalOrigin.y, width: windowSize.width, height: windowSize.height),
                tabs: [moving],
                selectedTabID: movedTabID
            ))
            return proposed
        }) { [weak self, weak source] _ in
            guard let self, let source, let tab = source.detachTab(id: movedTabID) else { return }
            let controller = TerminalWindowController(
                runtime: self.runtime,
                session: self,
                existingTab: tab,
                windowOrigin: finalOrigin,
                muxWindowID: newWindowID
            )
            guard controller.window != nil else { return }
            self.windowControllers[ObjectIdentifier(controller)] = controller
            self.presentWindow(controller, makeKey: true)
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
                  controller.session === self,
                  controller !== source,
                  let index = controller.dropInsertionIndex(at: screenPoint) else { continue }
            return (controller, index)
        }
        return nil
    }

    func workspaceDidChange() {
        guard !isRebuildingWorkspace, !isDetaching else { return }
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
        guard !isDetaching, pendingStructuralCommit == nil,
              let proposed = latestWorkspaceProjection else { return }
        latestWorkspaceProjection = nil
        let current = muxClient.manifest
        let oldPanes = Set(current.paneIDs)
        let newPanes = Set(proposed.paneIDs)
        guard oldPanes != newPanes else {
            muxClient.updateLayout(proposed)
            return
        }
    }

    func proposeStructuralChange(
        launchSources: [MuxPaneID: MuxPaneID] = [:],
        proposal: @escaping () -> MuxWorkspaceManifest?,
        apply: @escaping (MuxWorkspaceManifest) -> Void,
        reject: @escaping () -> Void = {}
    ) {
        guard !isDetaching, pendingStructuralCommit == nil, let initial = proposal() else {
            reject()
            return
        }
        submitStructuralChange(
            proposed: initial,
            launchSources: launchSources,
            recompute: proposal,
            retriesRemaining: 2,
            apply: apply,
            reject: reject
        )
    }

    private func submitStructuralChange(
        proposed: MuxWorkspaceManifest,
        launchSources: [MuxPaneID: MuxPaneID],
        recompute: @escaping () -> MuxWorkspaceManifest?,
        retriesRemaining: Int,
        apply: @escaping (MuxWorkspaceManifest) -> Void,
        reject: @escaping () -> Void
    ) {
        latestWorkspaceProjection = nil
        let authoritative = muxClient.manifest
        let oldPanes = Set(authoritative.paneIDs)
        let newPanes = Set(proposed.paneIDs)
        let commitID = UUID()
        pendingStructuralCommit = PendingStructuralCommit(
            id: commitID,
            launchSources: launchSources,
            recompute: recompute,
            retriesRemaining: retriesRemaining,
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
                forkSocketPath: forkSocketPath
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
        if isSingleWindow {
            detachAndClose()
            return
        }
        let targetWindowID = controller.muxWindowID
        proposeStructuralChange(proposal: { [weak self] in
            guard let self else { return nil }
            var proposed = self.muxClient.manifest
            proposed.windows.removeAll { $0.id == targetWindowID }
            return proposed
        }) { [weak controller] _ in
            controller?.applyAcceptedWindowClose()
        }
    }

    func postDesktopNotification(title: String, body: String, surfaceID: UUID) {
        let labeledTitle = remoteHost.map { "[\($0)] \(title)" } ?? title
        appDelegate.postDesktopNotification(title: labeledTitle, body: body, surfaceID: surfaceID)
    }

    func withdrawNotification(surfaceID: UUID) {
        appDelegate.withdrawNotification(surfaceID: surfaceID)
    }

    func updateDockBadge() {
        appDelegate.updateDockBadge()
    }

    private func scheduleExitedPaneCleanup() {
        guard muxAttachReady, !isDetaching, pendingStructuralCommit == nil else { return }
        exitedPaneIDs.formIntersection(Set(muxClient.manifest.paneIDs))
        guard !exitedPaneIDs.isEmpty else {
            if latestWorkspaceProjection != nil { flushWorkspaceProjection() }
            return
        }
        let removing = exitedPaneIDs
        proposeStructuralChange(proposal: { [weak self] in
            self?.muxClient.manifest.removing(paneIDs: removing)
        }) { [weak self] _ in
            self?.applyAcceptedPaneRemoval(removing)
        }
    }

    private func activeNonQuickWindowID() -> MuxWindowID? {
        if let key = NSApp.keyWindow?.windowController as? TerminalWindowController,
           key.session === self, !key.isQuickOmp {
            return key.muxWindowID
        }
        if let main = NSApp.mainWindow?.windowController as? TerminalWindowController,
           main.session === self, !main.isQuickOmp {
            return main.muxWindowID
        }
        return windowControllers.values.first(where: { !$0.isQuickOmp })?.muxWindowID
    }

    func workspaceManifest() -> MuxWorkspaceManifest {
        let controllers = Array(windowControllers.values)
        return MuxWorkspaceManifest(
            windows: controllers.compactMap { $0.manifest() },
            activeWindowID: activeNonQuickWindowID()
        )
    }

    private func surface(for paneID: MuxPaneID) -> GhosttySurfaceView? {
        windowControllers.values.lazy.flatMap(\.allSurfaces).first { $0.paneID == paneID }
    }

    private func applyAcceptedPaneRemoval(_ paneIDs: Set<MuxPaneID>) {
        for controller in Array(windowControllers.values) {
            controller.applyAcceptedPaneRemoval(paneIDs)
        }
    }

    private func normalizedManifestForDisplay(_ manifest: MuxWorkspaceManifest) -> MuxWorkspaceManifest {
        guard isSingleWindow, manifest.windows.count > 1 else { return manifest }
        guard var primary = manifest.windows.first else { return manifest }
        for extra in manifest.windows.dropFirst() {
            primary.tabs.append(contentsOf: extra.tabs)
        }
        if let activeID = manifest.effectiveActiveWindowID,
           let activeWindow = manifest.windows.first(where: { $0.id == activeID }),
           primary.tabs.contains(where: { $0.id == activeWindow.selectedTabID }) {
            primary.selectedTabID = activeWindow.selectedTabID
        } else if !primary.tabs.contains(where: { $0.id == primary.selectedTabID }),
                  let first = primary.tabs.first {
            primary.selectedTabID = first.id
        }
        return MuxWorkspaceManifest(windows: [primary], activeWindowID: primary.id)
    }

    private func rebuildWorkspace(_ manifest: MuxWorkspaceManifest) {
        isRebuildingWorkspace = true
        defer { isRebuildingWorkspace = false }
        let controllers = Array(windowControllers.values)
        controllers.forEach { $0.shutdown(); $0.close() }
        windowControllers.removeAll()
        let displayManifest = normalizedManifestForDisplay(manifest)
        do {
            for windowManifest in displayManifest.windows {
                let controller = try TerminalWindowController(
                    runtime: runtime, session: self, manifest: windowManifest
                )
                windowControllers[ObjectIdentifier(controller)] = controller
            }
        } catch {
            muxClient(muxClient, failed: error)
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
        let displayManifest = normalizedManifestForDisplay(manifest)
        let local = workspaceManifest()
        // A fresh attach (app launch) never restores quick omp windows. They still get hidden
        // mirrors (bootstrap needs one per pane); the exited-pane cleanup ends them once ready.
        let prunesQuickOmp = local.windows.isEmpty && !hasCompletedAttach
        if prunesQuickOmp {
            exitedPaneIDs.formUnion(
                manifest.windows.filter { $0.isQuickOmp == true }
                    .flatMap(\.tabs).flatMap { $0.root.paneIDs }
            )
        }
        let canReuseMirrors = !client.replacedServerInstance
            && !local.windows.isEmpty
            && local.windows == displayManifest.windows
        if canReuseMirrors {
            windowControllers.values.forEach { $0.window?.orderOut(nil) }
        } else {
            rebuildWorkspace(displayManifest)
        }
        let keepsWindow = displayManifest.windows.contains { !prunesQuickOmp || $0.isQuickOmp != true }
        if !keepsWindow {
            createTerminalWindow(context: GHOSTTY_SURFACE_CONTEXT_WINDOW)
        } else if isSingleWindow, manifest.windows.count > 1 {
            muxClient.updateLayout(displayManifest)
        }
    }

    /// The attached daemon runs a different build than this cTerm ships; restarting it updates it.
    var serverOutdated: Bool {
        muxAttachReady && muxClient.serverBuild != MuxProtocolVersion.daemonBuildTag
    }

    /// Tab-bar server label; a trailing `*` marks a remote server that needs a restart to update.
    var serverLabel: (text: String, toolTip: String?)? {
        guard let remoteHost else { return nil }
        guard serverOutdated else { return (remoteHost, nil) }
        return (
            "\(remoteHost) *",
            """
            \(remoteHost) is running \(muxClient.serverBuild ?? "an older cterm-mux"); \
            this cTerm ships \(MuxProtocolVersion.daemonBuildTag). cTerm never restarts a running \
            server on its own. Use File > Restart Server on \(remoteHost) to update; that ends its sessions.
            """
        )
    }

    func muxClientReady(_ client: MuxClient) {
        muxAttachReady = true
        hasCompletedAttach = true
        onAttachReady?()
        // A quick omp window that survived a reconnect stays hidden until its hotkey.
        for controller in windowControllers.values where !controller.isQuickOmp {
            controller.refreshServerLabel()
            presentWindow(controller, makeKey: false)
        }
        let preferred = client.manifest.windows.first(where: { $0.isQuickOmp != true }).flatMap { window in
            windowControllers.values.first { $0.muxWindowID == window.id }
        } ?? windowControllers.values.first { !$0.isQuickOmp }
        if let preferred {
            presentWindow(preferred, makeKey: true)
            preferred.focusInitialSurface()
        }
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
        case .structuralResult(let id, let manifest, let error, _):
            guard let pending = pendingStructuralCommit, pending.id == id else { return true }
            pendingStructuralCommit = nil
            if error == nil {
                pending.apply(manifest)
                scheduleExitedPaneCleanup()
                flushWorkspaceProjection()
            } else if error?.code == "staleManifest",
                      pending.retriesRemaining > 0,
                      !isDetaching,
                      let retried = pending.recompute() {
                submitStructuralChange(
                    proposed: retried,
                    launchSources: pending.launchSources,
                    recompute: pending.recompute,
                    retriesRemaining: pending.retriesRemaining - 1,
                    apply: pending.apply,
                    reject: pending.reject
                )
                return true
            } else {
                pending.reject()
                latestWorkspaceProjection = nil
            }
            beginTerminationDetachIfPossible()
        case .workspaceSync(let syncedManifest, _, let requestFocus):
            applyWorkspaceSync(syncedManifest, requestFocus: requestFocus == true)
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
        case .paneExit(let paneID, let status, let keepOpen):
            invalidateMuxClipboardRequests(paneID: paneID)
            surface(for: paneID)?.applyExit(status: status)
            if keepOpen != true {
                exitedPaneIDs.insert(paneID)
                scheduleExitedPaneCleanup()
            }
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
            guard let window = windowControllers.values.first?.window ?? NSApp.keyWindow ?? NSApp.mainWindow else {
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

    private func applyWorkspaceSync(_ syncedManifest: MuxWorkspaceManifest, requestFocus: Bool) {
        latestWorkspaceProjection = nil
        exitedPaneIDs.formIntersection(Set(syncedManifest.paneIDs))

        isRebuildingWorkspace = true
        defer { isRebuildingWorkspace = false }

        let displayManifest = normalizedManifestForDisplay(syncedManifest)
        let targetWindowIDs = Set(displayManifest.windows.map(\.id))

        for (key, controller) in Array(windowControllers) where !targetWindowIDs.contains(controller.muxWindowID) {
            windowControllers.removeValue(forKey: key)
            controller.shutdown()
            controller.close()
        }

        let nextActiveWindowID = displayManifest.effectiveActiveWindowID
        do {
            for windowManifest in displayManifest.windows {
                if let existing = windowControllers.values.first(where: { $0.muxWindowID == windowManifest.id }) {
                    let focusThisWindow = requestFocus && windowManifest.id == nextActiveWindowID
                    try existing.applyWorkspaceSync(windowManifest, requestFocus: focusThisWindow)
                } else {
                    let controller = try TerminalWindowController(
                        runtime: runtime,
                        session: self,
                        manifest: windowManifest
                    )
                    windowControllers[ObjectIdentifier(controller)] = controller
                    if muxAttachReady && !controller.isQuickOmp {
                        presentWindow(controller, makeKey: false)
                    }
                }
            }
        } catch {
            muxClient(muxClient, failed: error)
            return
        }

        if requestFocus,
           muxAttachReady,
           let nextActiveWindowID,
           let controller = windowControllers.values.first(where: {
               $0.muxWindowID == nextActiveWindowID && !$0.isQuickOmp
           }) {
            presentWindow(controller, makeKey: true)
        }
        appDelegate.updateDockBadge()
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
        if !pending.request.requiresPrompt {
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
        guard let pending = pendingClipboardRequests[id] else {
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
        onAttachReady?()
        guard !isDetaching else { return }
        if appDelegate.noActivate {
            NSLog("cterm(no-activate): muxClient failed: %@", error.localizedDescription)
            if remoteHost != nil {
                detachAndClose()
            } else {
                NSApp.terminate(nil)
            }
            return
        }
        let alert = NSAlert(error: error)
        alert.alertStyle = .warning
        if let remoteHost {
            alert.messageText = "Could Not Connect to \(remoteHost)"
            alert.addButton(withTitle: "Retry")
            alert.addButton(withTitle: "Close")
        } else {
            alert.messageText = "Multiplexer Connection Failed"
            alert.addButton(withTitle: "Retry")
            alert.addButton(withTitle: "Quit")
        }
        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            client.retryConnect()
        } else if remoteHost != nil {
            detachAndClose()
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
        onAttachReady?()
        let message = if let remoteHost {
            "The session on \(remoteHost) was opened by another client."
        } else {
            "This session was opened by another client."
        }
        for controller in windowControllers.values {
            if controller.isQuickOmp {
                controller.window?.orderOut(nil)
            }
            controller.showDisplaced(message: message) { [weak self] in
                self?.reattach()
            }
        }
        appDelegate.updateDockBadge()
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
}
