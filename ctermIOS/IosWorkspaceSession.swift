import Foundation
import Observation
import SwiftUI

@MainActor
@Observable
final class IosWorkspaceSession {
    let host: MuxPeerHost
    private(set) var manifest: MuxWorkspaceManifest = .empty
    private(set) var panes: [MuxPaneID: IosPaneModel] = [:]
    private(set) var selectedTabID: MuxTabID
    private(set) var hasExplicitTabSelection: Bool
    private(set) var activePaneID: MuxPaneID?
    private(set) var tabDismissedByServer = false
    private(set) var isConnected = false
    private enum PendingStructuralMutation {
        case createTab(commitID: UUID, tabID: MuxTabID, paneID: MuxPaneID)
        case splitPane(commitID: UUID, newPaneID: MuxPaneID)
        case closePane(commitID: UUID, paneID: MuxPaneID)

        var commitID: UUID {
            switch self {
            case .createTab(let id, _, _), .splitPane(let id, _), .closePane(let id, _):
                return id
            }
        }
    }

    private(set) var isReady = false
    private(set) var isReconnecting = false
    private(set) var isNetworkOffline = false
    private(set) var isDisplaced = false
    private(set) var isCreatingTab = false
    private(set) var isMutatingStructure = false
    private(set) var errorMessage: String?
    private(set) var inputRejectedBanner: String?

    @ObservationIgnored let client: MuxClient
    @ObservationIgnored private let networkMonitor: IosNetworkMonitor
    @ObservationIgnored private var networkListenerID: UUID?
    @ObservationIgnored private var lastMeasuredSize: MuxPaneSize?
    @ObservationIgnored private var tspTransfers: [String: Data] = [:]
    @ObservationIgnored private var inputBannerTask: Task<Void, Never>?
    @ObservationIgnored private var pendingMutation: PendingStructuralMutation?

    /// Host-scoped continuous-sync initializer (used by `TabsListView` so all tabs and panes on a
    /// host stay continuously bootstrapped and synced across instant tab switches).
    convenience init(
        host: MuxPeerHost,
        client: MuxClient? = nil,
        stateDir: URL? = nil,
        networkMonitor: IosNetworkMonitor = .shared
    ) {
        self.init(
            host: host,
            initialTabID: MuxTabID(),
            initialPaneID: nil,
            hasExplicitTabSelection: false,
            client: client,
            stateDir: stateDir,
            networkMonitor: networkMonitor
        )
    }

    init(
        host: MuxPeerHost,
        initialTabID: MuxTabID,
        initialPaneID: MuxPaneID?,
        hasExplicitTabSelection: Bool = true,
        client: MuxClient? = nil,
        stateDir: URL? = nil,
        networkMonitor: IosNetworkMonitor = .shared
    ) {
        self.host = host
        self.selectedTabID = initialTabID
        self.hasExplicitTabSelection = hasExplicitTabSelection
        self.activePaneID = initialPaneID
        self.networkMonitor = networkMonitor
        self.isNetworkOffline = !networkMonitor.isSatisfied

        let muxClient = client ?? MuxClient(peer: host)
        if muxClient.peerDialer == nil {
            muxClient.peerDialer = { peerHost in
                let dial = try CtermNetBridge.dialMux(host: peerHost, stateDir: stateDir)
                return MuxClient.PeerDialResult(
                    socketFD: dial.socketFD,
                    cancel: { CtermNetBridge.cancel(dial.handleID) },
                    takeError: { CtermNetBridge.takeDialError(dial.handleID) }
                )
            }
        }
        self.client = muxClient
        self.client.delegate = self
        self.networkListenerID = networkMonitor.addListener { [weak self] isSatisfied, pathRestoredOrChanged in
            self?.handleNetworkPathChange(isSatisfied: isSatisfied, pathRestoredOrChanged: pathRestoredOrChanged)
        }
    }

    deinit {
        if let id = networkListenerID {
            let monitor = networkMonitor
            Task { @MainActor in
                monitor.removeListener(id)
            }
        }
    }

    var currentTab: MuxTabManifest? {
        for window in manifest.windows {
            if let tab = window.tabs.first(where: { $0.id == selectedTabID }) {
                return tab
            }
        }
        return nil
    }

    var allTabs: [MuxTabManifest] {
        manifest.windows.flatMap(\.tabs).filter { !$0.root.paneIDs.isEmpty }
    }

    var currentWindowTabs: [MuxTabManifest] {
        for window in manifest.windows {
            if window.tabs.contains(where: { $0.id == selectedTabID }) {
                return window.tabs
            }
        }
        return []
    }

    var currentTabIndex: Int? {
        allTabs.firstIndex(where: { $0.id == selectedTabID })
    }

    var canSelectPreviousTab: Bool {
        guard let idx = currentTabIndex else { return false }
        return idx > 0
    }

    var canSelectNextTab: Bool {
        guard let idx = currentTabIndex else { return false }
        return idx < allTabs.count - 1
    }

    var currentTabPaneIDs: [MuxPaneID] {
        currentTab?.root.paneIDs ?? []
    }

    var activePane: IosPaneModel? {
        guard let activePaneID else { return nil }
        return panes[activePaneID]
    }

    func tabDisplayTitle(for tab: MuxTabManifest) -> String {
        if let custom = tab.customTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !custom.isEmpty {
            return custom
        }
        let paneIDs = tab.root.paneIDs
        let targetPaneID = paneIDs.contains(tab.focusedPaneID) ? tab.focusedPaneID : paneIDs.first
        if let targetPaneID, let pane = panes[targetPaneID] {
            return pane.displayTitle
        }
        return "Terminal"
    }

    var activeTabDisplayTitle: String {
        if let pane = activePane {
            if let custom = currentTab?.customTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
               !custom.isEmpty {
                return custom
            }
            return pane.displayTitle
        }
        if let tab = currentTab {
            return tabDisplayTitle(for: tab)
        }
        return host.name
    }

    // MARK: - Lifecycle

    func connect() {
        if isConnected {
            switch client.state {
            case .connecting, .bootstrapping, .attached, .displaced:
                return
            case .disconnected:
                client.reconnectNowIfNeeded(forceIfAttached: false)
                return
            case .failed:
                break
            }
        }
        isConnected = true
        errorMessage = nil
        isDisplaced = false
        tabDismissedByServer = false
        client.connect(allowTakeover: true)
    }

    func reconnect() {
        tspTransfers.removeAll()
        pendingMutation = nil
        isCreatingTab = false
        isMutatingStructure = false
        isConnected = true
        isReady = false
        errorMessage = nil
        tabDismissedByServer = false
        if client.state == .displaced {
            isDisplaced = false
            isReconnecting = !manifest.windows.isEmpty
            client.reattach()
        } else {
            isDisplaced = false
            isReconnecting = !manifest.windows.isEmpty
            client.retryConnect()
        }
    }

    /// Forces a fresh reconnect/resync (used by pull-to-refresh on `TabsListView`) and awaits
    /// readiness, a terminal error, displacement, detach, or cancellation.
    func refresh() async {
        reconnect()
        let deadline = ContinuousClock.now + .seconds(10)
        while !Task.isCancelled && ContinuousClock.now < deadline {
            if isReady || errorMessage != nil || isDisplaced || !isConnected {
                break
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    func detachAndClose() {
        isConnected = false
        isReconnecting = false
        if let id = networkListenerID {
            networkMonitor.removeListener(id)
            networkListenerID = nil
        }
        inputBannerTask?.cancel()
        inputBannerTask = nil
        pendingMutation = nil
        isCreatingTab = false
        isMutatingStructure = false
        client.disconnectPermanently()
    }

    /// Unfocuses the active pane while keeping the mux connection live and continuously syncing
    /// every tab and pane on the host (called when returning from `PanePagerView` to `TabsListView`).
    func clearActiveFocus() {
        if let previousID = activePaneID, let previousPane = panes[previousID] {
            if client.canSendOperations {
                client.focus(previousID, focused: false)
                client.visibility(previousID, visible: false)
            }
            previousPane.tspSession.setVisible(false)
        }
        hasExplicitTabSelection = false
        activePaneID = nil
        tabDismissedByServer = false
    }

    func handleScenePhase(_ phase: ScenePhase) {
        switch phase {
        case .background:
            client.disconnectForBackground()
        case .active:
            let resumed = client.resumeFromBackground()
            if !resumed && isConnected && !isDisplaced && errorMessage == nil && client.state == .disconnected {
                client.reconnectNowIfNeeded(forceIfAttached: false)
            }
        default:
            break
        }
    }

    private func handleNetworkPathChange(isSatisfied: Bool, pathRestoredOrChanged: Bool) {
        isNetworkOffline = !isSatisfied
        guard isSatisfied, pathRestoredOrChanged, isConnected, !isDisplaced, errorMessage == nil else {
            return
        }
        client.reconnectNowIfNeeded(forceIfAttached: true)
    }

    func reattach() {
        tspTransfers.removeAll()
        pendingMutation = nil
        isCreatingTab = false
        isMutatingStructure = false
        isDisplaced = false
        errorMessage = nil
        isReconnecting = !manifest.windows.isEmpty
        client.reattach()
    }

    // MARK: - Pane Selection, Focus, Visibility & Resize

    func selectPane(_ nextID: MuxPaneID) {
        guard currentTabPaneIDs.contains(nextID) else { return }
        let previousID = activePaneID
        if previousID == nextID { return }

        if let previousID, let previousPane = panes[previousID] {
            if client.canSendOperations {
                client.focus(previousID, focused: false)
                client.visibility(previousID, visible: false)
            }
            previousPane.tspSession.setVisible(false)
        }

        activePaneID = nextID
        if let nextPane = panes[nextID] {
            nextPane.tspSession.setVisible(true)
            if client.canSendOperations {
                publishActivePaneState(nextID)
            }
        }
    }

    func selectAdjacentPane(delta: Int) {
        let ids = currentTabPaneIDs
        guard ids.count > 1, let activePaneID, let idx = ids.firstIndex(of: activePaneID) else { return }
        let nextIdx = max(0, min(ids.count - 1, idx + delta))
        if nextIdx != idx {
            selectPane(ids[nextIdx])
        }
    }

    func selectAdjacentTab(delta: Int) {
        let tabs = allTabs
        guard let idx = currentTabIndex else { return }
        let nextIdx = idx + delta
        guard nextIdx >= 0, nextIdx < tabs.count, nextIdx != idx else { return }
        selectTab(tabs[nextIdx])
    }

    func selectTab(_ nextTab: MuxTabManifest) {
        let alreadySelected = hasExplicitTabSelection && nextTab.id == selectedTabID && activePaneID != nil
        guard !alreadySelected else { return }
        let previousID = activePaneID
        if let previousID, let previousPane = panes[previousID] {
            if client.canSendOperations {
                client.focus(previousID, focused: false)
                client.visibility(previousID, visible: false)
            }
            previousPane.tspSession.setVisible(false)
        }

        hasExplicitTabSelection = true
        tabDismissedByServer = false
        selectedTabID = nextTab.id
        let tabPaneIDs = nextTab.root.paneIDs
        let nextPaneID = tabPaneIDs.contains(nextTab.focusedPaneID)
            ? nextTab.focusedPaneID
            : tabPaneIDs.first
        activePaneID = nextPaneID
        for (paneID, pane) in panes {
            pane.tspSession.setVisible(paneID == nextPaneID)
        }
        if let nextPaneID, client.canSendOperations {
            publishActivePaneState(nextPaneID)
        }
    }

    func createTab() {
        guard client.canSendOperations, !isMutatingStructure else { return }

        let newPaneID = MuxPaneID()
        let newTabID = MuxTabID()
        let newTab = MuxTabManifest(
            id: newTabID,
            customTitle: nil,
            root: .pane(newPaneID),
            focusedPaneID: newPaneID,
            zoomedPaneID: nil
        )

        var nextManifest = manifest
        let targetWindowIdx: Int? = {
            if let idx = nextManifest.windows.firstIndex(where: {
                $0.isQuickOmp != true && $0.tabs.contains(where: { $0.id == selectedTabID })
            }) {
                return idx
            }
            if let activeID = nextManifest.effectiveActiveWindowID,
               let idx = nextManifest.windows.firstIndex(where: { $0.id == activeID && $0.isQuickOmp != true }) {
                return idx
            }
            return nextManifest.windows.firstIndex(where: { $0.isQuickOmp != true })
        }()

        if let idx = targetWindowIdx {
            nextManifest.windows[idx].tabs.append(newTab)
            nextManifest.windows[idx].selectedTabID = newTabID
            nextManifest.activeWindowID = nextManifest.windows[idx].id
        } else {
            let newWindowID = MuxWindowID()
            let newWindow = MuxWindowManifest(
                id: newWindowID,
                frame: MuxRect(x: 100, y: 100, width: 920, height: 620),
                tabs: [newTab],
                selectedTabID: newTabID,
                isQuickOmp: nil
            )
            nextManifest.windows.append(newWindow)
            nextManifest.activeWindowID = newWindowID
        }

        let commitID = UUID()
        let launch = MuxPaneLaunch(
            paneID: newPaneID,
            inheritWorkingDirectoryFrom: activePaneID,
            initialSize: lastMeasuredSize ?? .initial
        )
        pendingMutation = .createTab(commitID: commitID, tabID: newTabID, paneID: newPaneID)
        isCreatingTab = true
        isMutatingStructure = true
        client.commit(MuxStructuralCommit(
            id: commitID,
            manifest: nextManifest,
            launches: [launch],
            destroy: []
        ))
    }

    func splitActivePane() {
        guard client.canSendOperations, !isMutatingStructure else { return }

        var nextManifest = manifest
        var foundLocation: (windowIdx: Int, tabIdx: Int)?
        for (wIdx, window) in nextManifest.windows.enumerated() {
            if let tIdx = window.tabs.firstIndex(where: { $0.id == selectedTabID }) {
                foundLocation = (wIdx, tIdx)
                break
            }
        }
        guard let loc = foundLocation else { return }

        let targetPaneID = activePaneID ?? nextManifest.windows[loc.windowIdx].tabs[loc.tabIdx].focusedPaneID
        guard nextManifest.windows[loc.windowIdx].tabs[loc.tabIdx].root.paneIDs.contains(targetPaneID) else { return }

        let newPaneID = MuxPaneID()
        let replacement: MuxPaneNode = .split(
            axis: .sideBySide,
            firstFraction: 0.5,
            first: .pane(targetPaneID),
            second: .pane(newPaneID)
        )
        nextManifest.windows[loc.windowIdx].tabs[loc.tabIdx].root =
            nextManifest.windows[loc.windowIdx].tabs[loc.tabIdx].root.replacing(targetPaneID, with: replacement)
        nextManifest.windows[loc.windowIdx].tabs[loc.tabIdx].focusedPaneID = newPaneID
        nextManifest.windows[loc.windowIdx].tabs[loc.tabIdx].zoomedPaneID = nil

        let commitID = UUID()
        let launch = MuxPaneLaunch(
            paneID: newPaneID,
            inheritWorkingDirectoryFrom: targetPaneID,
            initialSize: lastMeasuredSize ?? .initial
        )
        pendingMutation = .splitPane(commitID: commitID, newPaneID: newPaneID)
        isMutatingStructure = true
        client.commit(MuxStructuralCommit(
            id: commitID,
            manifest: nextManifest,
            launches: [launch],
            destroy: []
        ))
    }

    func closeActivePane() {
        guard client.canSendOperations, !isMutatingStructure, let paneID = activePaneID else { return }
        guard currentTabPaneIDs.contains(paneID) else { return }

        let nextManifest = manifest.removing(paneIDs: [paneID])
        let commitID = UUID()
        pendingMutation = .closePane(commitID: commitID, paneID: paneID)
        isMutatingStructure = true
        client.commit(MuxStructuralCommit(
            id: commitID,
            manifest: nextManifest,
            launches: [],
            destroy: [paneID]
        ))
    }

    func requestResize(paneID: MuxPaneID, size: MuxPaneSize) {
        guard size.columns > 0, size.rows > 0 else { return }
        lastMeasuredSize = size
        guard client.canSendOperations, paneID == activePaneID else { return }
        client.visibility(paneID, visible: true)
        client.focus(paneID, focused: true)
        client.resize(paneID, size: size)
    }

    private func publishActivePaneState(_ activeID: MuxPaneID) {
        for paneID in panes.keys where paneID != activeID {
            client.focus(paneID, focused: false)
            client.visibility(paneID, visible: false)
        }
        client.focus(activeID, focused: true)
        client.visibility(activeID, visible: true)
        if let size = lastMeasuredSize {
            client.resize(activeID, size: size)
        }
    }

    // MARK: - Workspace Convergence

    private func reconcileWorkspace(_ nextManifest: MuxWorkspaceManifest) {
        manifest = nextManifest
        let validPaneIDs = Set(nextManifest.paneIDs)

        for paneID in nextManifest.paneIDs where panes[paneID] == nil {
            panes[paneID] = makePaneModel(id: paneID)
        }
        for existingID in Array(panes.keys) where !validPaneIDs.contains(existingID) {
            panes.removeValue(forKey: existingID)
        }

        guard hasExplicitTabSelection else {
            // Host-scoped browse mode (`TabsListView`): keep all panes continuously bootstrapped
            // and synced without stealing focus or dismissing the view.
            for pane in panes.values {
                pane.tspSession.setVisible(false)
            }
            return
        }

        guard let tab = currentTab else {
            tabDismissedByServer = true
            return
        }
        let previousActiveID = activePaneID
        let tabPaneIDs = tab.root.paneIDs
        let nextActiveID: MuxPaneID?
        if let current = previousActiveID, tabPaneIDs.contains(current) {
            nextActiveID = current
        } else if tabPaneIDs.contains(tab.focusedPaneID) {
            nextActiveID = tab.focusedPaneID
        } else {
            nextActiveID = tabPaneIDs.first
        }

        activePaneID = nextActiveID
        for (paneID, pane) in panes {
            pane.tspSession.setVisible(paneID == nextActiveID)
        }

        // If the server replaced/removed the active pane while attached, sync focus/visibility/resize.
        if client.canSendOperations, previousActiveID != nextActiveID {
            if let previousActiveID, panes[previousActiveID] != nil {
                client.focus(previousActiveID, focused: false)
                client.visibility(previousActiveID, visible: false)
            }
            if let nextActiveID {
                publishActivePaneState(nextActiveID)
            }
        }
    }

    private func makePaneModel(id: MuxPaneID) -> IosPaneModel {
        let model = IosPaneModel(id: id)
        model.onBootstrapReady = { [weak self] generation in
            self?.client.paneReady(id, generation: generation)
        }
        model.onSendInput = { [weak self] data in
            self?.client.sendInput(data, paneID: id) ?? false
        }
        model.onInputRejected = { [weak self] in
            self?.showInputRejectedBanner("Terminal input couldn’t be sent. Check the connection and try again.")
        }
        model.onTspInteraction = { [weak self] surfaceID, incarnation, payload in
            self?.client.send(.tspInteraction(MuxTspInteraction(
                paneID: id,
                surfaceID: surfaceID,
                incarnation: incarnation,
                payload: payload
            )))
        }
        model.onLoadOlderHistory = { [weak self] surfaceID, incarnation, throughNodeID in
            guard let self, self.client.serverSupportsTspWindow else { return }
            self.client.send(.tspLoadHistory(MuxTspLoadHistory(
                paneID: id,
                surfaceID: surfaceID,
                incarnation: incarnation,
                throughNodeID: throughNodeID
            )))
        }
        model.onTspRendered = { [weak self] surfaceID, incarnation, updateSequence, consumedTransients in
            guard let self, id == self.activePaneID else { return }
            self.client.send(.tspRendered(MuxTspRendered(
                paneID: id,
                surfaceID: surfaceID,
                incarnation: incarnation,
                updateSequence: updateSequence,
                consumedTransients: consumedTransients
            )))
        }
        model.onFatalError = { [weak self] message in
            self?.isReady = false
            self?.errorMessage = message
            self?.client.disconnectForRetry(reason: message)
        }
        return model
    }

    private func showInputRejectedBanner(_ text: String) {
        inputRejectedBanner = text
        inputBannerTask?.cancel()
        inputBannerTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled else { return }
            self?.inputRejectedBanner = nil
        }
    }
}

extension IosWorkspaceSession: MuxClientDelegate {
    func muxClient(_ client: MuxClient, attached manifest: MuxWorkspaceManifest) {
        tspTransfers.removeAll()
        pendingMutation = nil
        isCreatingTab = false
        isMutatingStructure = false
        isReady = false
        isReconnecting = false
        isDisplaced = false
        errorMessage = nil
        for pane in panes.values {
            pane.setConnectionReady(false)
        }
        reconcileWorkspace(manifest)
        if let activePaneID {
            publishActivePaneState(activePaneID)
        }
    }

    func muxClientReady(_ client: MuxClient) {
        isReady = true
        isReconnecting = false
        errorMessage = nil
        if let activePaneID {
            publishActivePaneState(activePaneID)
        }
        for pane in panes.values {
            pane.setConnectionReady(true)
        }
    }

    func muxClient(_ client: MuxClient, received message: MuxMessage) -> Bool {
        switch message {
        case .workspaceSync(let synced, _, _):
            reconcileWorkspace(synced)
        case .structuralResult(let commitID, let authoritative, let error, _):
            var paneToSelectAfterReconcile: MuxPaneID?
            if let pending = pendingMutation, pending.commitID == commitID {
                pendingMutation = nil
                isCreatingTab = false
                isMutatingStructure = false
                switch pending {
                case .createTab(_, let tabID, _):
                    if let error {
                        showInputRejectedBanner("Couldn't create tab: \(error.message)")
                    } else {
                        hasExplicitTabSelection = true
                        selectedTabID = tabID
                    }
                case .splitPane(_, let newPaneID):
                    if let error {
                        showInputRejectedBanner("Couldn't split pane: \(error.message)")
                    } else {
                        paneToSelectAfterReconcile = newPaneID
                    }
                case .closePane:
                    if let error {
                        showInputRejectedBanner("Couldn't close pane: \(error.message)")
                    }
                }
            }
            reconcileWorkspace(authoritative)
            if let paneToSelectAfterReconcile {
                selectPane(paneToSelectAfterReconcile)
            }
        case .paneBootstrapBegin(let paneID, let generation):
            panes[paneID]?.beginBootstrap(generation: generation)
        case .paneReset(let paneID, let generation):
            panes[paneID]?.applyBootstrapReset(generation: generation)
        case .paneBootstrapGrid(let paneID, let generation, let size):
            panes[paneID]?.applyBootstrapGrid(generation: generation, size: size)
        case .paneBootstrapEnd(let paneID, let generation):
            if let pane = panes[paneID] {
                pane.finishBootstrapTransport(
                    generation: generation,
                    expectLazyTsp: client.serverSupportsTspWindow
                )
            } else {
                client.paneReady(paneID, generation: generation)
            }
        case .paneResizeApplied(let paneID, let size):
            panes[paneID]?.applyAuthoritativeResize(size)
        case .paneClearApplied(let paneID, let kind):
            panes[paneID]?.applyAuthoritativeClear(kind)
        case .paneProcessSnapshot(let paneID, let metadata),
             .paneProcessMetadata(let paneID, let metadata):
            panes[paneID]?.applyProcessMetadata(metadata)
        case .paneExit(let paneID, let status, _):
            panes[paneID]?.applyExit(status: status)
        case .tspApplied(let update):
            let key = "\(update.paneID.rawValue.uuidString):\(update.updateSequence)"
            var payload = tspTransfers.removeValue(forKey: key) ?? Data()
            guard payload.count == update.offset else {
                return true
            }
            payload.append(update.payload)
            if update.final {
                panes[update.paneID]?.handleTspApplied(update, payload: payload)
            } else {
                tspTransfers[key] = payload
            }
        case .tspWindow(let window):
            panes[window.paneID]?.handleTspWindow(window)
        case .tspSearchResult:
            return true
        case .error(let error) where error.code == "paneInputBackpressure":
            showInputRejectedBanner("The host rejected terminal input. Update the host’s cTerm and retry.")
        default:
            break
        }
        return true
    }

    func muxClient(_ client: MuxClient, paneID: MuxPaneID, generation: UInt64, checkpoint: Data) -> Bool {
        panes[paneID]?.applyCheckpoint(generation: generation, data: checkpoint)
        return true
    }

    func muxClient(_ client: MuxClient, paneID: MuxPaneID, liveDisplay: Data) -> Bool {
        panes[paneID]?.applyLiveDisplay(liveDisplay)
        return true
    }

    func muxClient(_ client: MuxClient, failed error: Error) {
        pendingMutation = nil
        isCreatingTab = false
        isMutatingStructure = false
        isConnected = false
        isReconnecting = false
        isReady = false
        errorMessage = error.localizedDescription
    }

    func muxClientWasDisplaced(_ client: MuxClient) {
        tspTransfers.removeAll()
        pendingMutation = nil
        isCreatingTab = false
        isMutatingStructure = false
        isReconnecting = false
        isReady = false
        isDisplaced = true
    }

    func muxClientTransportClosed(_ client: MuxClient) {
        tspTransfers.removeAll()
        pendingMutation = nil
        isCreatingTab = false
        isMutatingStructure = false
        isReady = false
        for pane in panes.values {
            pane.setConnectionReady(false)
        }
        if isConnected && !isDisplaced && errorMessage == nil {
            isReconnecting = true
        }
    }
}
