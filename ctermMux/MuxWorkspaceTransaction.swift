import Foundation

nonisolated enum MuxManifestValidationError: LocalizedError, Equatable {
    case duplicateWindow
    case duplicateTab
    case duplicatePane
    case danglingSelectedTab
    case danglingFocusedPane
    case danglingZoomedPane
    case paneSetMismatch
    case invalidFraction

    var errorDescription: String? {
        switch self {
        case .duplicateWindow: "workspace contains a duplicate window ID"
        case .duplicateTab: "workspace contains a duplicate tab ID"
        case .duplicatePane: "workspace contains a duplicate pane ID"
        case .danglingSelectedTab: "window selected-tab ID is not present"
        case .danglingFocusedPane: "tab focused-pane ID is not present"
        case .danglingZoomedPane: "tab zoomed-pane ID is not present"
        case .paneSetMismatch: "structural launch/destroy set does not match the manifest"
        case .invalidFraction: "split fraction must be greater than zero and less than one"
        }
    }
}

nonisolated enum MuxManifestValidator {
    static func validate(_ manifest: MuxWorkspaceManifest) throws -> Set<MuxPaneID> {
        var windows = Set<MuxWindowID>()
        var tabs = Set<MuxTabID>()
        var panes = Set<MuxPaneID>()
        for window in manifest.windows {
            guard windows.insert(window.id).inserted else { throw MuxManifestValidationError.duplicateWindow }
            guard window.tabs.contains(where: { $0.id == window.selectedTabID }) else {
                throw MuxManifestValidationError.danglingSelectedTab
            }
            for tab in window.tabs {
                guard tabs.insert(tab.id).inserted else { throw MuxManifestValidationError.duplicateTab }
                try validateFractions(tab.root)
                let tabPanes = tab.root.paneIDs
                guard tabPanes.contains(tab.focusedPaneID) else { throw MuxManifestValidationError.danglingFocusedPane }
                if let zoomed = tab.zoomedPaneID, !tabPanes.contains(zoomed) {
                    throw MuxManifestValidationError.danglingZoomedPane
                }
                for pane in tabPanes {
                    guard panes.insert(pane).inserted else { throw MuxManifestValidationError.duplicatePane }
                }
            }
        }
        return panes
    }

    private static func validateFractions(_ node: MuxPaneNode) throws {
        guard case let .split(_, fraction, first, second) = node else { return }
        guard fraction > 0, fraction < 1, fraction.isFinite else {
            throw MuxManifestValidationError.invalidFraction
        }
        try validateFractions(first)
        try validateFractions(second)
    }
}

nonisolated final class MuxStagedPane: @unchecked Sendable {
    let id: MuxPaneID
    let value: AnyObject
    private let rollbackBody: @Sendable () -> Void

    init(id: MuxPaneID, value: AnyObject, rollback: @escaping @Sendable () -> Void) {
        self.id = id
        self.value = value
        self.rollbackBody = rollback
    }

    func rollback() { rollbackBody() }
}

nonisolated final class MuxWorkspaceTransaction: @unchecked Sendable {
    typealias Launch = @Sendable (
        MuxPaneLaunch,
        @escaping @Sendable (Result<MuxStagedPane, Error>) -> Void
    ) -> (@Sendable () -> Void)?
    typealias Completion = @Sendable (Result<[MuxStagedPane], Error>) -> Void

    private let queue: DispatchQueue
    private let oldManifest: MuxWorkspaceManifest
    private let commit: MuxStructuralCommit
    private let existingPaneIDs: Set<MuxPaneID>
    private let launch: Launch
    private let completion: Completion
    private var staged: [MuxPaneID: MuxStagedPane] = [:]
    private var cancelStaging: [MuxPaneID: @Sendable () -> Void] = [:]
    private var remaining = 0
    private var finished = false

    init(
        queue: DispatchQueue,
        oldManifest: MuxWorkspaceManifest,
        existingPaneIDs: Set<MuxPaneID>,
        commit: MuxStructuralCommit,
        launch: @escaping Launch,
        completion: @escaping Completion
    ) {
        self.queue = queue
        self.oldManifest = oldManifest
        self.existingPaneIDs = existingPaneIDs
        self.commit = commit
        self.launch = launch
        self.completion = completion
    }

    func start() {
        do {
            let proposed = try MuxManifestValidator.validate(commit.manifest)
            let launches = Set(commit.launches.map(\.paneID))
            let destroy = Set(commit.destroy)
            guard launches.count == commit.launches.count,
                  destroy.count == commit.destroy.count,
                  launches.isDisjoint(with: existingPaneIDs),
                  destroy.isSubset(of: existingPaneIDs),
                  proposed == existingPaneIDs.subtracting(destroy).union(launches) else {
                throw MuxManifestValidationError.paneSetMismatch
            }
        } catch {
            finished = true
            completion(.failure(error))
            return
        }

        remaining = commit.launches.count
        guard remaining > 0 else {
            finished = true
            completion(.success([]))
            return
        }
        for item in commit.launches {
            if let cancelFn = launch(item, { [self] result in
                self.queue.async { self.didStage(item.paneID, result: result) }
            }) {
                cancelStaging[item.paneID] = cancelFn
            }
        }
    }

    func cancel() {
        guard !finished else { return }
        finished = true
        let cancels = Array(cancelStaging.values)
        cancelStaging.removeAll()
        for fn in cancels { fn() }
        for pane in staged.values { pane.rollback() }
        staged.removeAll()
    }

    private func didStage(_ paneID: MuxPaneID, result: Result<MuxStagedPane, Error>) {
        cancelStaging.removeValue(forKey: paneID)
        guard !finished else {
            if case .success(let pane) = result { pane.rollback() }
            return
        }
        switch result {
        case .failure(let error):
            finished = true
            let cancels = Array(cancelStaging.values)
            cancelStaging.removeAll()
            for fn in cancels { fn() }
            for pane in staged.values { pane.rollback() }
            staged.removeAll()
            completion(.failure(error))
        case .success(let pane):
            guard pane.id == paneID, staged[paneID] == nil else {
                pane.rollback()
                finished = true
                let cancels = Array(cancelStaging.values)
                cancelStaging.removeAll()
                for fn in cancels { fn() }
                for prior in staged.values { prior.rollback() }
                staged.removeAll()
                completion(.failure(MuxManifestValidationError.paneSetMismatch))
                return
            }
            staged[paneID] = pane
            remaining -= 1
            if remaining == 0 {
                finished = true
                cancelStaging.removeAll()
                completion(.success(commit.launches.compactMap { staged[$0.paneID] }))
            }
        }
    }
}
