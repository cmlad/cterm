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
    private(set) var activePaneID: MuxPaneID?
    private(set) var tabDismissedByServer = false
    private(set) var isReady = false
    private(set) var isDisplaced = false
    private(set) var isCreatingTab = false
    private(set) var errorMessage: String?
    private(set) var inputRejectedBanner: String?

    @ObservationIgnored let client: MuxClient
    @ObservationIgnored private var lastMeasuredSize: MuxPaneSize?
    @ObservationIgnored private var tspTransfers: [String: Data] = [:]
    @ObservationIgnored private var inputBannerTask: Task<Void, Never>?
    @ObservationIgnored private var pendingTabCreation: (commitID: UUID, tabID: MuxTabID, paneID: MuxPaneID)?

    init(
        host: MuxPeerHost,
        initialTabID: MuxTabID,
        initialPaneID: MuxPaneID?,
        client: MuxClient? = nil,
        stateDir: URL? = nil
    ) {
        self.host = host
        self.selectedTabID = initialTabID
        self.activePaneID = initialPaneID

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
    }

    var currentTab: MuxTabManifest? {
        for window in manifest.windows {
            if let tab = window.tabs.first(where: { $0.id == selectedTabID }) {
                return tab
            }
        }
        return nil
    }

    var currentTabPaneIDs: [MuxPaneID] {
        currentTab?.root.paneIDs ?? []
    }

    var activePane: IosPaneModel? {
        guard let activePaneID else { return nil }
        return panes[activePaneID]
    }

    // MARK: - Lifecycle

    func connect() {
        errorMessage = nil
        isDisplaced = false
        tabDismissedByServer = false
        client.connect(allowTakeover: true)
    }

    func detachAndClose() {
        inputBannerTask?.cancel()
        inputBannerTask = nil
        pendingTabCreation = nil
        isCreatingTab = false
        client.disconnectPermanently()
    }

    func handleScenePhase(_ phase: ScenePhase) {
        switch phase {
        case .background:
            client.disconnectForBackground()
        case .active:
            client.resumeFromBackground()
        default:
            break
        }
    }

    func reattach() {
        isDisplaced = false
        errorMessage = nil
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

    func createTab() {
        guard client.canSendOperations, !isCreatingTab else { return }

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
        pendingTabCreation = (commitID: commitID, tabID: newTabID, paneID: newPaneID)
        isCreatingTab = true
        client.commit(MuxStructuralCommit(
            id: commitID,
            manifest: nextManifest,
            launches: [launch],
            destroy: []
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
            self?.showInputRejectedBanner("Input queue full — terminal is busy.")
        }
        model.onTspInteraction = { [weak self] surfaceID, incarnation, payload in
            self?.client.send(.tspInteraction(MuxTspInteraction(
                paneID: id,
                surfaceID: surfaceID,
                incarnation: incarnation,
                payload: payload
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
        pendingTabCreation = nil
        isCreatingTab = false
        isReady = false
        isDisplaced = false
        errorMessage = nil
        reconcileWorkspace(manifest)
        if let activePaneID {
            publishActivePaneState(activePaneID)
        }
    }

    func muxClientReady(_ client: MuxClient) {
        isReady = true
        if let activePaneID {
            publishActivePaneState(activePaneID)
        }
    }

    func muxClient(_ client: MuxClient, received message: MuxMessage) -> Bool {
        switch message {
        case .workspaceSync(let synced, _, _):
            reconcileWorkspace(synced)
        case .structuralResult(let commitID, let authoritative, let error, _):
            if let pending = pendingTabCreation, pending.commitID == commitID {
                pendingTabCreation = nil
                isCreatingTab = false
                if let error {
                    showInputRejectedBanner("Couldn't create tab: \(error.message)")
                } else {
                    selectedTabID = pending.tabID
                }
            }
            reconcileWorkspace(authoritative)
        case .paneBootstrapBegin(let paneID, let generation):
            panes[paneID]?.beginBootstrap(generation: generation)
        case .paneReset(let paneID, let generation):
            panes[paneID]?.applyBootstrapReset(generation: generation)
        case .paneBootstrapGrid(let paneID, let generation, let size):
            panes[paneID]?.applyBootstrapGrid(generation: generation, size: size)
        case .paneBootstrapEnd(let paneID, let generation):
            panes[paneID]?.finishBootstrapTransport(generation: generation)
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
        case .error(let error) where error.code == "paneInputBackpressure":
            showInputRejectedBanner("Input queue full — terminal is busy.")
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
        pendingTabCreation = nil
        isCreatingTab = false
        isReady = false
        errorMessage = error.localizedDescription
    }

    func muxClientWasDisplaced(_ client: MuxClient) {
        tspTransfers.removeAll()
        pendingTabCreation = nil
        isCreatingTab = false
        isReady = false
        isDisplaced = true
    }

    func muxClientTransportClosed(_ client: MuxClient) {
        tspTransfers.removeAll()
        pendingTabCreation = nil
        isCreatingTab = false
        isReady = false
    }
}
