#if canImport(Darwin)
import Darwin
#elseif canImport(Musl)
import Musl
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

// MARK: - Control Plane

extension MuxServer {
    private static let viewerUnsupportedMessage = "attached GUI does not support live workspace sync"

    func sendControlError(
        requestID: UUID,
        code: String,
        message: String,
        to candidate: Client
    ) {
        send(.controlError(
            requestID: requestID,
            error: MuxErrorPayload(code: code, message: message)
        ), to: candidate)
    }

    func requireViewerSupportsWorkspaceSync(requestID: UUID, to candidate: Client) -> Bool {
        guard viewerSupportsWorkspaceSync() else {
            sendControlError(
                requestID: requestID,
                code: "viewerUnsupported",
                message: Self.viewerUnsupportedMessage,
                to: candidate
            )
            return false
        }
        return true
    }

    var hasActiveEphemeralLeases: Bool {
        !pendingEphemeralRetirements.isEmpty
            || controlClients.values.contains { !$0.ephemeralPanes.isEmpty }
    }

    func viewerSupportsWorkspaceSync() -> Bool {
        guiClients.values.allSatisfy { !$0.attached || $0.closed || $0.supportsWorkspaceSync }
    }

    func commitControlManifest(
        _ next: MuxWorkspaceManifest,
        requestID: UUID,
        to candidate: Client,
        retiring: Set<MuxPaneID> = [],
        requestFocus: Bool = false
    ) {
        guard manifestFitsProtocolFrame(next) else {
            sendControlError(
                requestID: requestID,
                code: "manifestTooLarge",
                message: "workspace manifest would exceed protocol frame limit",
                to: candidate
            )
            return
        }
        guard (try? MuxManifestValidator.validate(next)) == Set(panes.keys).subtracting(retiring) else {
            sendControlError(
                requestID: requestID,
                code: "commit",
                message: "invalid workspace layout",
                to: candidate
            )
            return
        }
        let nextRevision = manifestRevision &+ 1
        do {
            try commitDurableState(
                manifest: next,
                revision: nextRevision,
                ephemeralPaneIDs: activeEphemeralPaneIDs.subtracting(retiring)
            )
        } catch {
            sendControlError(
                requestID: requestID,
                code: "statePersist",
                message: error.localizedDescription,
                to: candidate
            )
            return
        }
        withControlDrainDeferred {
            manifest = next
            manifestRevision = nextRevision
            if !retiring.isEmpty {
                _ = retirePanes(retiring)
            }
            send(.controlOk(requestID: requestID), to: candidate)
            for gui in Array(guiClients.values) where gui.attached && !gui.closed {
                send(
                    .workspaceSync(
                        manifest: manifest,
                        revision: manifestRevision,
                        requestFocus: requestFocus ? true : nil
                    ),
                    to: gui
                )
            }
            if !retiring.isEmpty {
                scheduleIdleExitIfNeeded()
            }
        }
    }

    func handleControlMessage(_ message: MuxMessage, from candidate: Client) {
        switch message {
        case .controlList(let requestID):
            handleControlList(requestID: requestID, from: candidate)
        case .controlCreateTab(let requestID, let windowID, let title, let launch, let focus, let subscribe, let ephemeral):
            enqueueControlMutation(requestID: requestID, owner: candidate) { [weak self, weak candidate] in
                guard let self, let candidate, !candidate.closed else { return }
                self.executeControlCreateTab(
                    requestID: requestID,
                    windowID: windowID,
                    title: title,
                    launch: launch,
                    focus: focus,
                    subscribe: subscribe,
                    ephemeral: ephemeral,
                    from: candidate
                )
            }
        case .controlSplitPane(let requestID, let targetPaneID, let axis, let ratio, let launch, let focus, let subscribe, let ephemeral):
            enqueueControlMutation(requestID: requestID, owner: candidate) { [weak self, weak candidate] in
                guard let self, let candidate, !candidate.closed else { return }
                self.executeControlSplitPane(
                    requestID: requestID,
                    targetPaneID: targetPaneID,
                    axis: axis,
                    ratio: ratio,
                    launch: launch,
                    focus: focus,
                    subscribe: subscribe,
                    ephemeral: ephemeral,
                    from: candidate
                )
            }
        case .controlFocus(let requestID, let paneID):
            enqueueControlMutation(requestID: requestID, owner: candidate) { [weak self, weak candidate] in
                guard let self, let candidate, !candidate.closed else { return }
                self.executeControlFocus(requestID: requestID, paneID: paneID, from: candidate)
            }
        case .controlRenameTab(let requestID, let tabID, let title):
            enqueueControlMutation(requestID: requestID, owner: candidate) { [weak self, weak candidate] in
                guard let self, let candidate, !candidate.closed else { return }
                self.executeControlRenameTab(requestID: requestID, tabID: tabID, title: title, from: candidate)
            }
        case .controlClose(let requestID, let paneIDs):
            enqueueControlMutation(requestID: requestID, owner: candidate) { [weak self, weak candidate] in
                guard let self, let candidate, !candidate.closed else { return }
                self.executeControlClose(requestID: requestID, paneIDs: paneIDs, from: candidate)
            }
        case .controlSend(let requestID, let paneID, let data):
            handleControlSend(requestID: requestID, paneID: paneID, data: data, from: candidate)
        case .controlReadScreen(let requestID, let paneID, let format, let scrollback, let lines):
            handleControlReadScreen(
                requestID: requestID,
                paneID: paneID,
                format: format,
                scrollback: scrollback,
                lines: lines,
                from: candidate
            )
        case .controlSubscribe(let requestID, let paneID, let includeScreen):
            handleControlSubscribe(requestID: requestID, paneID: paneID, includeScreen: includeScreen, from: candidate)
        case .controlFileUploadBegin(let requestID, let transferID, let path, let sourceName, let size, let mode, let overwrite):
            handleControlFileUploadBegin(
                requestID: requestID,
                transferID: transferID,
                path: path,
                sourceName: sourceName,
                size: size,
                mode: mode,
                overwrite: overwrite,
                from: candidate
            )
        case .controlFileUploadFinish(let requestID, let transferID):
            handleControlFileUploadFinish(requestID: requestID, transferID: transferID, from: candidate)
        case .controlFileDownloadBegin(let requestID, let transferID, let path):
            handleControlFileDownloadBegin(requestID: requestID, transferID: transferID, path: path, from: candidate)
        case .controlFileChunkAck(let transferID, let receivedBytes):
            handleControlFileChunkAck(transferID: transferID, receivedBytes: receivedBytes, from: candidate)
        case .controlFileTransferCancel(let transferID):
            handleControlFileTransferCancel(transferID: transferID, from: candidate)
        default:
            break
        }
    }

    func enqueueControlMutation(
        requestID: UUID,
        owner: Client,
        work: @escaping () -> Void
    ) {
        if inFlightTransaction == nil && !deferControlDrain && pendingEphemeralRetirements.isEmpty && pendingControlMutations.isEmpty {
            work()
            return
        }
        guard pendingControlMutations.count < Self.maxPendingControlMutations else {
            sendControlError(
                requestID: requestID,
                code: "busy",
                message: "too many queued control requests",
                to: owner
            )
            return
        }
        pendingControlMutations.append((owner: ObjectIdentifier(owner), work: work))
        if inFlightTransaction == nil && !deferControlDrain {
            drainPendingControlWork()
        }
    }

    func drainPendingControlWork() {
        guard !shuttingDown, inFlightTransaction == nil, !deferControlDrain else { return }
        while !shuttingDown && inFlightTransaction == nil && !deferControlDrain {
            if !pendingEphemeralRetirements.isEmpty {
                let toRetire = pendingEphemeralRetirements.intersection(Set(panes.keys))
                pendingEphemeralRetirements.removeAll()
                if !toRetire.isEmpty {
                    // Purely ephemeral panes are already excluded from durable state; skip disk rewrite.
                    deferControlDrain = true
                    manifest = manifest.removing(paneIDs: toRetire)
                    manifestRevision &+= 1
                    _ = retirePanes(toRetire)
                    for gui in Array(guiClients.values) where gui.attached && !gui.closed {
                        if gui.supportsWorkspaceSync {
                            send(.workspaceSync(manifest: manifest, revision: manifestRevision), to: gui)
                        } else {
                            // Defense-in-depth: force a legacy viewer to reconnect cleanly rather than keep dead panes.
                            closeClient(gui)
                        }
                    }
                    scheduleIdleExitIfNeeded()
                    deferControlDrain = false
                    continue
                }
            }
            guard !pendingControlMutations.isEmpty else { break }
            let next = pendingControlMutations.removeFirst()
            if let ownerID = next.owner {
                guard let owner = controlClients[ownerID], !owner.closed else { continue }
            }
            next.work()
        }
    }

    private func handleControlList(requestID: UUID, from candidate: Client) {
        for pane in panes.values {
            pane.refreshProcessMetadata()
        }
        let summaries: [MuxPaneSummary] = manifest.paneIDs.compactMap { paneID in
            guard let pane = panes[paneID] else { return nil }
            return MuxPaneSummary(
                paneID: pane.id,
                title: pane.retainedTitle,
                workingDirectory: pane.metadata.workingDirectory,
                executableBasename: pane.metadata.executableBasename,
                foregroundPID: pane.metadata.foregroundPID,
                size: pane.size,
                exitedStatus: pane.exitedStatus,
                keepOpen: pane.keepOpen,
                atPrompt: pane.atPrompt,
                lastOutputAgeMs: pane.lastOutputAgeMs
            )
        }
        do {
            let frame = try MuxFrameEncoder.control(.controlListResult(
                requestID: requestID,
                manifest: manifest,
                panes: summaries
            ))
            queueLiveEvent(.control(frame), to: candidate)
        } catch MuxProtocolError.oversizedFrame {
            sendControlError(
                requestID: requestID,
                code: "manifestTooLarge",
                message: "workspace listing exceeds protocol frame limit",
                to: candidate
            )
        } catch {
            sendControlError(
                requestID: requestID,
                code: "list",
                message: error.localizedDescription,
                to: candidate
            )
        }
    }

    private func launchControlPane(
        requestID: UUID,
        launch: MuxPaneLaunch,
        focus: Bool,
        subscribe: Bool,
        ephemeral: Bool,
        from candidate: Client,
        notFoundCode: String = "commit",
        notFoundMessage: String = "could not apply pane creation to workspace",
        applyDelta: @escaping @Sendable (MuxWorkspaceManifest) -> (manifest: MuxWorkspaceManifest, windowID: MuxWindowID, tabID: MuxTabID)?
    ) {
        guard requireViewerSupportsWorkspaceSync(requestID: requestID, to: candidate) else { return }
        guard panes[launch.paneID] == nil else {
            sendControlError(requestID: requestID, code: "commit", message: "pane ID already exists", to: candidate)
            return
        }
        if launch.command != nil && launch.shellCommand != nil {
            sendControlError(
                requestID: requestID,
                code: "commit",
                message: "command and shellCommand are mutually exclusive",
                to: candidate
            )
            return
        }
        if let cmd = launch.command, cmd.isEmpty {
            sendControlError(requestID: requestID, code: "commit", message: "command cannot be empty", to: candidate)
            return
        }
        guard let initial = applyDelta(manifest) else {
            sendControlError(requestID: requestID, code: notFoundCode, message: notFoundMessage, to: candidate)
            return
        }
        guard manifestFitsProtocolFrame(initial.manifest) else {
            sendControlError(
                requestID: requestID,
                code: "manifestTooLarge",
                message: "workspace manifest would exceed protocol frame limit",
                to: candidate
            )
            return
        }
        let commit = MuxStructuralCommit(
            id: UUID(),
            manifest: initial.manifest,
            launches: [launch],
            destroy: []
        )
        runWorkspaceTransaction(
            commit: commit,
            capturePrePublish: subscribe,
            retainAfterExit: ephemeral
        ) { [weak self, weak candidate] result in
            guard let self else { return }
            switch result {
            case .failure(let error):
                if let candidate, !candidate.closed {
                    self.sendControlError(
                        requestID: requestID,
                        code: "commit",
                        message: error.localizedDescription,
                        to: candidate
                    )
                }
            case .success(let stagedPanes):
                guard let pane = stagedPanes.first else { return }
                let committed = applyDelta(self.manifest)
                self.commitControlCreatedPane(
                    requestID: requestID,
                    pane: pane,
                    windowID: committed?.windowID ?? initial.windowID,
                    tabID: committed?.tabID ?? initial.tabID,
                    committedManifest: committed?.manifest,
                    focus: focus,
                    subscribe: subscribe,
                    ephemeral: ephemeral,
                    candidate: candidate
                )
            }
        }
    }

    private func commitControlCreatedPane(
        requestID: UUID,
        pane: MuxPaneHandle,
        windowID: MuxWindowID,
        tabID: MuxTabID,
        committedManifest: MuxWorkspaceManifest?,
        focus: Bool,
        subscribe: Bool,
        ephemeral: Bool,
        candidate: Client?
    ) {
        guard let candidate, !candidate.closed else {
            pane.terminate()
            return
        }
        if pane.prePublishOverflowed {
            pane.terminate()
            sendControlError(
                requestID: requestID,
                code: "captureOverflow",
                message: "initial pane output exceeded capture buffer",
                to: candidate
            )
            return
        }
        guard requireViewerSupportsWorkspaceSync(requestID: requestID, to: candidate) else {
            pane.terminate()
            return
        }
        guard let committedManifest,
              let validatedPanes = try? MuxManifestValidator.validate(committedManifest),
              validatedPanes == Set(panes.keys).union([pane.id]) else {
            pane.terminate()
            sendControlError(
                requestID: requestID,
                code: "commit",
                message: "workspace changed incompatibly while staging pane",
                to: candidate
            )
            return
        }
        guard manifestFitsProtocolFrame(committedManifest) else {
            pane.terminate()
            sendControlError(
                requestID: requestID,
                code: "manifestTooLarge",
                message: "workspace manifest would exceed protocol frame limit",
                to: candidate
            )
            return
        }

        let nextRevision = manifestRevision &+ 1
        let proposedEphemeral = ephemeral
            ? activeEphemeralPaneIDs.union([pane.id])
            : activeEphemeralPaneIDs
        do {
            try commitDurableState(
                manifest: committedManifest,
                revision: nextRevision,
                ephemeralPaneIDs: proposedEphemeral
            )
        } catch {
            pane.terminate()
            sendControlError(
                requestID: requestID,
                code: "statePersist",
                message: error.localizedDescription,
                to: candidate
            )
            return
        }

        installCallbacks(for: pane)
        manifest = committedManifest
        manifestRevision = nextRevision
        if subscribe {
            paneSubscribers[pane.id, default: []].insert(ObjectIdentifier(candidate))
            candidate.subscribedPanes.insert(pane.id)
            syncPtyOutputSubscription(for: pane.id)
        }
        if ephemeral {
            candidate.ephemeralPanes.insert(pane.id)
        }
        send(.controlCreateResult(
            requestID: requestID,
            windowID: windowID,
            tabID: tabID,
            paneID: pane.id
        ), to: candidate)
        var activeGUIs: [Client] = []
        for gui in Array(guiClients.values) where gui.attached && !gui.closed {
            send(
                .workspaceSync(
                    manifest: manifest,
                    revision: manifestRevision,
                    requestFocus: focus ? true : nil
                ),
                to: gui
            )
            gui.pendingPanes.insert(pane.id)
            gui.bootstrapQueue.append(pane.id)
            activeGUIs.append(gui)
        }
        // Publish before requesting GUI snapshots so `.publish` precedes `.requestSnapshot`
        // on the holder's FIFO command stream.
        pane.publish(replayPrePublishTo: subscribe ? { [weak self, weak candidate] buffered in
            guard let self, let candidate, !candidate.closed else { return }
            self.queueLiveEvent(.display(pane.id, buffered), to: candidate)
        } : nil)
        for gui in activeGUIs where !gui.closed {
            startNextBootstrap(for: gui)
        }
    }

    private func executeControlCreateTab(
        requestID: UUID,
        windowID: MuxWindowID?,
        title: String?,
        launch: MuxPaneLaunch,
        focus: Bool,
        subscribe: Bool,
        ephemeral: Bool,
        from candidate: Client
    ) {
        if let requestedWindowID = windowID {
            guard let targetWindow = manifest.windows.first(where: { $0.id == requestedWindowID }) else {
                sendControlError(requestID: requestID, code: "notFound", message: "target window not found", to: candidate)
                return
            }
            if targetWindow.isQuickOmp == true {
                sendControlError(
                    requestID: requestID,
                    code: "unsupported",
                    message: "cannot create tabs in quick omp window",
                    to: candidate
                )
                return
            }
        }

        let newPaneID = launch.paneID
        let trimmedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let customTitle = (trimmedTitle?.isEmpty == false) ? trimmedTitle : nil
        let tabID = MuxTabID()
        let fallbackWindowID = MuxWindowID()

        launchControlPane(
            requestID: requestID,
            launch: launch,
            focus: focus,
            subscribe: subscribe,
            ephemeral: ephemeral,
            from: candidate,
            notFoundMessage: "could not apply tab creation to workspace"
        ) { base in
            var next = base
            let newTab = MuxTabManifest(
                id: tabID,
                customTitle: customTitle,
                root: .pane(newPaneID),
                focusedPaneID: newPaneID,
                zoomedPaneID: nil
            )
            let resolvedWindowID: MuxWindowID?
            if let windowID {
                guard let idx = next.windows.firstIndex(where: { $0.id == windowID }),
                      next.windows[idx].isQuickOmp != true else { return nil }
                resolvedWindowID = windowID
            } else if let active = next.effectiveActiveWindowID,
                      let idx = next.windows.firstIndex(where: { $0.id == active }),
                      next.windows[idx].isQuickOmp != true {
                resolvedWindowID = active
            } else {
                resolvedWindowID = next.windows.first(where: { $0.isQuickOmp != true })?.id
            }

            if let targetID = resolvedWindowID,
               let idx = next.windows.firstIndex(where: { $0.id == targetID }) {
                next.windows[idx].tabs.append(newTab)
                if focus {
                    next.windows[idx].selectedTabID = tabID
                    next.activeWindowID = targetID
                }
                return (next, targetID, tabID)
            } else {
                let newWindow = MuxWindowManifest(
                    id: fallbackWindowID,
                    frame: MuxRect(x: 100, y: 100, width: 920, height: 620),
                    tabs: [newTab],
                    selectedTabID: tabID,
                    isQuickOmp: nil
                )
                next.windows.append(newWindow)
                next.activeWindowID = fallbackWindowID
                return (next, fallbackWindowID, tabID)
            }
        }
    }

    private func executeControlSplitPane(
        requestID: UUID,
        targetPaneID: MuxPaneID,
        axis: MuxSplitAxis,
        ratio: Double?,
        launch rawLaunch: MuxPaneLaunch,
        focus: Bool,
        subscribe: Bool,
        ephemeral: Bool,
        from candidate: Client
    ) {
        let resolvedRatio = ratio ?? 0.5
        guard resolvedRatio.isFinite, resolvedRatio > 0, resolvedRatio < 1 else {
            sendControlError(
                requestID: requestID,
                code: "commit",
                message: "split ratio must be between 0 and 1",
                to: candidate
            )
            return
        }
        var foundTarget = false
        for window in manifest.windows {
            if window.tabs.contains(where: { $0.root.paneIDs.contains(targetPaneID) }) {
                if window.isQuickOmp == true {
                    sendControlError(
                        requestID: requestID,
                        code: "unsupported",
                        message: "cannot split panes in quick omp window",
                        to: candidate
                    )
                    return
                }
                foundTarget = true
                break
            }
        }
        guard foundTarget, panes[targetPaneID] != nil else {
            sendControlError(requestID: requestID, code: "notFound", message: "target pane not found", to: candidate)
            return
        }

        var launch = rawLaunch
        if launch.workingDirectory == nil {
            launch.inheritWorkingDirectoryFrom = targetPaneID
        }
        let newPaneID = launch.paneID

        launchControlPane(
            requestID: requestID,
            launch: launch,
            focus: focus,
            subscribe: subscribe,
            ephemeral: ephemeral,
            from: candidate,
            notFoundCode: "notFound",
            notFoundMessage: "target pane not found"
        ) { base in
            var next = base
            for wIdx in next.windows.indices {
                guard next.windows[wIdx].isQuickOmp != true else { continue }
                for tIdx in next.windows[wIdx].tabs.indices {
                    guard next.windows[wIdx].tabs[tIdx].root.paneIDs.contains(targetPaneID) else { continue }
                    let replacement = MuxPaneNode.split(
                        axis: axis,
                        firstFraction: resolvedRatio,
                        first: .pane(targetPaneID),
                        second: .pane(newPaneID)
                    )
                    next.windows[wIdx].tabs[tIdx].root =
                        next.windows[wIdx].tabs[tIdx].root.replacing(targetPaneID, with: replacement)
                    if focus {
                        next.windows[wIdx].tabs[tIdx].focusedPaneID = newPaneID
                        next.windows[wIdx].tabs[tIdx].zoomedPaneID = nil
                        next.windows[wIdx].selectedTabID = next.windows[wIdx].tabs[tIdx].id
                        next.activeWindowID = next.windows[wIdx].id
                    }
                    return (next, next.windows[wIdx].id, next.windows[wIdx].tabs[tIdx].id)
                }
            }
            return nil
        }
    }

    // MARK: - Daemon-Hosted OMP /fork

    func handleOmpForkRequest(
        _ request: OmpForkRequest,
        reply: @escaping @Sendable (OmpForkResponse) -> Void
    ) {
        guard !shuttingDown else {
            reply(.error(kind: "failed", message: "cTerm mux is shutting down"))
            return
        }
        let work = { [weak self] in
            guard let self, !self.shuttingDown else {
                reply(.error(kind: "failed", message: "cTerm mux is shutting down"))
                return
            }
            self.executeOmpForkRequest(request, reply: reply)
        }
        if inFlightTransaction == nil && !deferControlDrain && pendingEphemeralRetirements.isEmpty && pendingControlMutations.isEmpty {
            work()
            return
        }
        guard pendingControlMutations.count < Self.maxPendingControlMutations else {
            reply(.error(kind: "busy", message: "cTerm is applying too many workspace changes"))
            return
        }
        pendingControlMutations.append((owner: nil, work: work))
        if inFlightTransaction == nil && !deferControlDrain {
            drainPendingControlWork()
        }
    }

    private func executeOmpForkRequest(
        _ request: OmpForkRequest,
        reply: @escaping @Sendable (OmpForkResponse) -> Void
    ) {
        var located: (windowIndex: Int, tabIndex: Int, sourcePaneID: MuxPaneID)?
        for wIdx in manifest.windows.indices {
            for tIdx in manifest.windows[wIdx].tabs.indices {
                if let match = manifest.windows[wIdx].tabs[tIdx].root.paneIDs.first(
                    where: { $0.ompPaneNumber == request.block }
                ) {
                    located = (wIdx, tIdx, match)
                    break
                }
            }
            if located != nil { break }
        }
        guard let located, let sourcePane = panes[located.sourcePaneID] else {
            reply(.error(kind: "not_found", message: "Pane \(request.block) was not found"))
            return
        }
        guard manifest.windows[located.windowIndex].isQuickOmp != true else {
            reply(.error(kind: "unsupported", message: "Fork is disabled in the quick omp window"))
            return
        }
        guard viewerSupportsWorkspaceSync() else {
            reply(.error(kind: "unsupported", message: Self.viewerUnsupportedMessage))
            return
        }
        guard sourcePane.exitedStatus == nil,
              let sessionFile = sourcePane.ompSessionFile,
              !sessionFile.isEmpty else {
            reply(.error(kind: "not_agent", message: "Pane \(request.block) has no active omp session"))
            return
        }

        let sourcePaneID = located.sourcePaneID
        let newPaneID = MuxPaneID()
        let newTabID = MuxTabID()
        let axis: MuxSplitAxis = request.direction == "down" ? .stacked : .sideBySide
        let openInNewTab = request.openInNewTab

        let applyDelta: @Sendable (MuxWorkspaceManifest) -> (manifest: MuxWorkspaceManifest, tabNumber: Int?)? = { base in
            var next = base
            for wIdx in next.windows.indices {
                guard next.windows[wIdx].isQuickOmp != true else { continue }
                for tIdx in next.windows[wIdx].tabs.indices {
                    guard next.windows[wIdx].tabs[tIdx].root.paneIDs.contains(sourcePaneID) else { continue }
                    if openInNewTab {
                        let insertAt = min(tIdx + 1, next.windows[wIdx].tabs.count)
                        let newTab = MuxTabManifest(
                            id: newTabID,
                            customTitle: nil,
                            root: .pane(newPaneID),
                            focusedPaneID: newPaneID,
                            zoomedPaneID: nil
                        )
                        next.windows[wIdx].tabs.insert(newTab, at: insertAt)
                        next.windows[wIdx].selectedTabID = newTabID
                        next.activeWindowID = next.windows[wIdx].id
                        return (next, insertAt + 1)
                    } else {
                        let replacement = MuxPaneNode.split(
                            axis: axis,
                            firstFraction: 0.5,
                            first: .pane(sourcePaneID),
                            second: .pane(newPaneID)
                        )
                        next.windows[wIdx].tabs[tIdx].root =
                            next.windows[wIdx].tabs[tIdx].root.replacing(sourcePaneID, with: replacement)
                        next.windows[wIdx].tabs[tIdx].focusedPaneID = newPaneID
                        next.windows[wIdx].tabs[tIdx].zoomedPaneID = nil
                        next.windows[wIdx].selectedTabID = next.windows[wIdx].tabs[tIdx].id
                        next.activeWindowID = next.windows[wIdx].id
                        return (next, nil)
                    }
                }
            }
            return nil
        }

        guard let initial = applyDelta(manifest) else {
            reply(.error(kind: "not_found", message: "Pane \(request.block) was not found"))
            return
        }
        guard manifestFitsProtocolFrame(initial.manifest) else {
            reply(.error(kind: "failed", message: "workspace manifest would exceed protocol frame limit"))
            return
        }

        let launch = MuxPaneLaunch(
            paneID: newPaneID,
            inheritWorkingDirectoryFrom: sourcePaneID,
            initialSize: .initial,
            forkSocketPath: forkSocketPath
        )
        let commit = MuxStructuralCommit(
            id: UUID(),
            manifest: initial.manifest,
            launches: [launch],
            destroy: []
        )
        let initialInput = OmpForkCommand.shellCommand(sessionFile: sessionFile)

        runWorkspaceTransaction(
            commit: commit,
            capturePrePublish: false,
            retainAfterExit: false
        ) { [weak self] result in
            guard let self else {
                reply(.error(kind: "failed", message: "cTerm mux is shutting down"))
                return
            }
            switch result {
            case .failure(let error):
                reply(.error(kind: "failed", message: error.localizedDescription))
            case .success(let stagedPanes):
                guard let pane = stagedPanes.first else {
                    reply(.error(kind: "failed", message: "failed to stage forked pane"))
                    return
                }
                guard !self.shuttingDown else {
                    pane.terminate()
                    reply(.error(kind: "failed", message: "cTerm mux is shutting down"))
                    return
                }
                guard pane.linkState == .connected else {
                    pane.terminate()
                    reply(.error(kind: "failed", message: "forked pane holder disconnected before publish"))
                    return
                }
                guard self.viewerSupportsWorkspaceSync() else {
                    pane.terminate()
                    reply(.error(kind: "unsupported", message: Self.viewerUnsupportedMessage))
                    return
                }
                guard let committed = applyDelta(self.manifest),
                      let validatedPanes = try? MuxManifestValidator.validate(committed.manifest),
                      validatedPanes == Set(self.panes.keys).union([pane.id]) else {
                    pane.terminate()
                    reply(.error(kind: "failed", message: "workspace changed incompatibly while staging forked pane"))
                    return
                }
                guard self.manifestFitsProtocolFrame(committed.manifest) else {
                    pane.terminate()
                    reply(.error(kind: "failed", message: "workspace manifest would exceed protocol frame limit"))
                    return
                }
                let nextRevision = self.manifestRevision &+ 1
                do {
                    try self.commitDurableState(
                        manifest: committed.manifest,
                        revision: nextRevision,
                        ephemeralPaneIDs: self.activeEphemeralPaneIDs
                    )
                } catch {
                    pane.terminate()
                    reply(.error(kind: "failed", message: error.localizedDescription))
                    return
                }
                self.installCallbacks(for: pane)
                self.manifest = committed.manifest
                self.manifestRevision = nextRevision

                var activeGUIs: [Client] = []
                for gui in Array(self.guiClients.values) where gui.attached && !gui.closed {
                    self.send(
                        .workspaceSync(
                            manifest: self.manifest,
                            revision: self.manifestRevision,
                            requestFocus: true
                        ),
                        to: gui
                    )
                    gui.pendingPanes.insert(pane.id)
                    gui.bootstrapQueue.append(pane.id)
                    activeGUIs.append(gui)
                }
                pane.publish()
                pane.input(Data(initialInput.utf8), queued: true)
                for gui in activeGUIs where !gui.closed {
                    self.startNextBootstrap(for: gui)
                }
                reply(.ok(block: pane.id.ompPaneNumber, tab: committed.tabNumber))
            }
        }
    }

    private func executeControlFocus(requestID: UUID, paneID: MuxPaneID, from candidate: Client) {
        guard requireViewerSupportsWorkspaceSync(requestID: requestID, to: candidate) else { return }
        var next = manifest
        var found = false
        for wIdx in next.windows.indices {
            for tIdx in next.windows[wIdx].tabs.indices {
                guard next.windows[wIdx].tabs[tIdx].root.paneIDs.contains(paneID) else { continue }
                if next.windows[wIdx].isQuickOmp == true {
                    sendControlError(
                        requestID: requestID,
                        code: "unsupported",
                        message: "cannot focus quick omp pane",
                        to: candidate
                    )
                    return
                }
                next.windows[wIdx].tabs[tIdx].focusedPaneID = paneID
                if let zoomed = next.windows[wIdx].tabs[tIdx].zoomedPaneID, zoomed != paneID {
                    next.windows[wIdx].tabs[tIdx].zoomedPaneID = nil
                }
                next.windows[wIdx].selectedTabID = next.windows[wIdx].tabs[tIdx].id
                next.activeWindowID = next.windows[wIdx].id
                found = true
                break
            }
            if found { break }
        }
        guard found else {
            sendControlError(requestID: requestID, code: "notFound", message: "pane not found", to: candidate)
            return
        }
        commitControlManifest(next, requestID: requestID, to: candidate, requestFocus: true)
    }

    private func executeControlRenameTab(
        requestID: UUID,
        tabID: MuxTabID,
        title: String?,
        from candidate: Client
    ) {
        guard requireViewerSupportsWorkspaceSync(requestID: requestID, to: candidate) else { return }
        var next = manifest
        var found = false
        for wIdx in next.windows.indices {
            for tIdx in next.windows[wIdx].tabs.indices {
                guard next.windows[wIdx].tabs[tIdx].id == tabID else { continue }
                if next.windows[wIdx].isQuickOmp == true {
                    sendControlError(
                        requestID: requestID,
                        code: "unsupported",
                        message: "cannot rename quick omp tab",
                        to: candidate
                    )
                    return
                }
                let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines)
                next.windows[wIdx].tabs[tIdx].customTitle = (trimmed?.isEmpty == false) ? trimmed : nil
                found = true
                break
            }
            if found { break }
        }
        guard found else {
            sendControlError(requestID: requestID, code: "notFound", message: "tab not found", to: candidate)
            return
        }
        commitControlManifest(next, requestID: requestID, to: candidate)
    }

    private func executeControlClose(
        requestID: UUID,
        paneIDs: [MuxPaneID],
        from candidate: Client
    ) {
        guard requireViewerSupportsWorkspaceSync(requestID: requestID, to: candidate) else { return }
        let targetSet = Set(paneIDs).intersection(Set(panes.keys))
        guard !targetSet.isEmpty else {
            sendControlError(requestID: requestID, code: "notFound", message: "pane not found", to: candidate)
            return
        }
        let next = manifest.removing(paneIDs: targetSet)
        commitControlManifest(next, requestID: requestID, to: candidate, retiring: targetSet)
    }

    private func handleControlSend(
        requestID: UUID,
        paneID: MuxPaneID,
        data: Data,
        from candidate: Client
    ) {
        guard let pane = panes[paneID] else {
            sendControlError(requestID: requestID, code: "notFound", message: "pane not found", to: candidate)
            return
        }
        if pane.exitedStatus != nil {
            sendControlError(requestID: requestID, code: "paneExited", message: "pane process has exited", to: candidate)
            return
        }
        if data.isEmpty {
            send(.controlOk(requestID: requestID, outputSeq: pane.outputSequence), to: candidate)
            return
        }
        pane.controlSend(data) { [weak self, weak candidate] result in
            guard let self, let candidate, !candidate.closed else { return }
            switch result {
            case .success(let reply):
                switch reply.status {
                case "accepted":
                    self.send(.controlOk(requestID: requestID, outputSeq: reply.outputSequence), to: candidate)
                case "backpressured":
                    self.sendControlError(
                        requestID: requestID,
                        code: "paneInputBackpressure",
                        message: "pane input queue is full; input was rejected",
                        to: candidate
                    )
                default:
                    self.sendControlError(
                        requestID: requestID,
                        code: "paneExited",
                        message: "pane process has exited",
                        to: candidate
                    )
                }
            case .failure:
                self.sendControlError(
                    requestID: requestID,
                    code: "paneExited",
                    message: "pane process has exited",
                    to: candidate
                )
            }
        }
    }

    private func handleControlReadScreen(
        requestID: UUID,
        paneID: MuxPaneID,
        format: MuxScreenFormat,
        scrollback: Bool,
        lines: Int?,
        from candidate: Client
    ) {
        guard let pane = panes[paneID] else {
            sendControlError(requestID: requestID, code: "notFound", message: "pane not found", to: candidate)
            return
        }
        pane.readScreen(format: format, scrollback: scrollback, lines: lines) { [weak self, weak candidate] result in
            guard let self, let candidate, !candidate.closed else { return }
            switch result {
            case .success(let screen):
                do {
                    let frame = try MuxFrameEncoder.control(.controlReadScreenResult(
                        requestID: requestID,
                        paneID: paneID,
                        data: screen.data,
                        rows: screen.rows,
                        columns: screen.columns,
                        scrollbackRows: screen.scrollbackRows,
                        exitedStatus: screen.exitedStatus
                    ))
                    self.queueLiveEvent(.control(frame), to: candidate)
                } catch MuxProtocolError.oversizedFrame {
                    self.sendControlError(
                        requestID: requestID,
                        code: "screenTooLarge",
                        message: "screen output exceeds protocol frame limit",
                        to: candidate
                    )
                } catch {
                    self.sendControlError(
                        requestID: requestID,
                        code: "readScreen",
                        message: error.localizedDescription,
                        to: candidate
                    )
                }
            case .failure(let error):
                self.sendControlError(
                    requestID: requestID,
                    code: error.code,
                    message: error.message,
                    to: candidate
                )
            }
        }
    }

    private func handleControlSubscribe(
        requestID: UUID,
        paneID: MuxPaneID,
        includeScreen: Bool,
        from candidate: Client
    ) {
        guard let pane = panes[paneID] else {
            sendControlError(requestID: requestID, code: "notFound", message: "pane not found", to: candidate)
            return
        }
        if !includeScreen {
            paneSubscribers[paneID, default: []].insert(ObjectIdentifier(candidate))
            candidate.subscribedPanes.insert(paneID)
            syncPtyOutputSubscription(for: paneID)
            send(.controlSubscribeResult(
                requestID: requestID,
                paneID: paneID,
                exitedStatus: pane.exitedStatus,
                atPrompt: pane.atPrompt,
                lastOutputAgeMs: pane.lastOutputAgeMs,
                awaitingOutputAfterInput: pane.awaitingOutputAfterInput,
                outputSeq: pane.outputSequence
            ), to: candidate)
            if let status = pane.exitedStatus {
                send(
                    .paneExit(paneID: paneID, status: status, keepOpen: pane.shouldRetainInViewerOnExit ? true : nil),
                    to: candidate
                )
            }
            return
        }
        // Track pending screen subscribe so a concurrent disconnect of another subscriber
        // cannot send `.setPtyOutputEnabled(false)` while capture is in flight.
        pendingScreenSubscribes[paneID, default: 0] += 1
        func finishPendingScreenSubscribe() {
            let remaining = (self.pendingScreenSubscribes[paneID] ?? 1) - 1
            if remaining <= 0 {
                self.pendingScreenSubscribes.removeValue(forKey: paneID)
            } else {
                self.pendingScreenSubscribes[paneID] = remaining
            }
        }
        // Request the screen boundary before inserting into `paneSubscribers` so pre-capture
        // live events are ignored and post-capture live events flow strictly after the screen.
        pane.controlSubscribeBoundary(includeScreen: true) { [weak self, weak candidate, weak pane] result in
            guard let self else { return }
            guard let candidate, !candidate.closed else {
                finishPendingScreenSubscribe()
                // Holder armed ptyOutputEnabled at capture; turn it back off if no subscribers remain.
                self.panePtyOutputEnabled[paneID] = true
                self.syncPtyOutputSubscription(for: paneID)
                return
            }
            guard let pane, self.panes[paneID] === pane else {
                finishPendingScreenSubscribe()
                self.sendControlError(requestID: requestID, code: "notFound", message: "pane not found", to: candidate)
                return
            }
            switch result {
            case .success(let boundary):
                self.send(.controlSubscribeResult(
                    requestID: requestID,
                    paneID: paneID,
                    exitedStatus: boundary.state.exitedStatus,
                    atPrompt: boundary.state.atPrompt,
                    lastOutputAgeMs: boundary.state.lastOutputAgeMs,
                    awaitingOutputAfterInput: boundary.state.awaitingOutputAfterInput,
                    outputSeq: boundary.state.outputSequence
                ), to: candidate)
                if let screenData = boundary.screenData, !screenData.isEmpty {
                    self.queueLiveEvent(.display(paneID, screenData), to: candidate)
                }
                if let status = boundary.state.exitedStatus {
                    self.send(
                        .paneExit(
                            paneID: paneID,
                            status: status,
                            keepOpen: boundary.state.shouldRetainInViewerOnExit ? true : nil
                        ),
                        to: candidate
                    )
                }
                self.paneSubscribers[paneID, default: []].insert(ObjectIdentifier(candidate))
                candidate.subscribedPanes.insert(paneID)
                finishPendingScreenSubscribe()
                // Holder already armed ptyOutputEnabled at the exact capture boundary.
                self.panePtyOutputEnabled[paneID] = true
            case .failure(let error):
                finishPendingScreenSubscribe()
                self.panePtyOutputEnabled.removeValue(forKey: paneID)
                self.syncPtyOutputSubscription(for: paneID)
                self.sendControlError(
                    requestID: requestID,
                    code: "subscribe",
                    message: error.localizedDescription,
                    to: candidate
                )
            }
        }
    }
}

// MARK: - File Transfers

extension MuxServer {
    private static let maxConcurrentFileTransfersPerClient = 8

    final class ActiveFileUpload {
        let transferID: UUID
        let targetPath: String
        let tempPath: String
        var fd: Int32
        let expectedSize: UInt64
        let mode: UInt16?
        let overwrite: Bool
        var receivedBytes: UInt64 = 0

        init(
            transferID: UUID,
            targetPath: String,
            tempPath: String,
            fd: Int32,
            expectedSize: UInt64,
            mode: UInt16?,
            overwrite: Bool
        ) {
            self.transferID = transferID
            self.targetPath = targetPath
            self.tempPath = tempPath
            self.fd = fd
            self.expectedSize = expectedSize
            self.mode = mode
            self.overwrite = overwrite
        }

        func abort() {
            if fd >= 0 {
                _ = close(fd)
                fd = -1
            }
            _ = unlink(tempPath)
        }
    }

    final class ActiveFileDownload {
        let transferID: UUID
        let path: String
        var fd: Int32
        let totalSize: UInt64
        let chunkSize: Int
        let windowBytes: UInt64
        var sentBytes: UInt64 = 0
        var ackedBytes: UInt64 = 0
        var readBuffer: [UInt8] = []

        init(
            transferID: UUID,
            path: String,
            fd: Int32,
            totalSize: UInt64,
            chunkSize: Int,
            windowBytes: UInt64
        ) {
            self.transferID = transferID
            self.path = path
            self.fd = fd
            self.totalSize = totalSize
            self.chunkSize = chunkSize
            self.windowBytes = windowBytes
        }

        func closeFile() {
            if fd >= 0 {
                _ = close(fd)
                fd = -1
            }
            readBuffer.removeAll(keepingCapacity: false)
        }
    }

    /// Expands leading `~`/`~/` and joins relative paths against `$HOME` without resolving symlinks
    /// on the final path component (unlike `NSString.standardizingPath` on Linux).
    private func resolveFileTransferPath(_ rawPath: String) -> String? {
        guard !rawPath.isEmpty, !rawPath.utf8.contains(0) else { return nil }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let expanded: String
        if rawPath == "~" {
            expanded = home
        } else if rawPath.hasPrefix("~/") {
            expanded = (home as NSString).appendingPathComponent(String(rawPath.dropFirst(2)))
        } else if rawPath.hasPrefix("/") {
            expanded = rawPath
        } else {
            expanded = (home as NSString).appendingPathComponent(rawPath)
        }
        // Trim trailing slashes except for root "/"
        var result = expanded
        while result.count > 1 && result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }

    private func validBasename(_ name: String?) -> String? {
        guard let name, !name.isEmpty, !name.utf8.contains(0),
              !name.contains("/"), name != ".", name != ".." else {
            return nil
        }
        return name
    }

    private func writeAllFileBytes(_ fd: Int32, _ data: Data) -> Int32 {
        guard !data.isEmpty else { return 0 }
        return data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return 0 }
            var offset = 0
            while offset < data.count {
                let n = write(fd, base.advanced(by: offset), data.count - offset)
                if n > 0 {
                    offset += n
                    continue
                }
                if n < 0, errno == EINTR { continue }
                return errno != 0 ? errno : EIO
            }
            return 0
        }
    }

    func handleControlFileUploadBegin(
        requestID: UUID,
        transferID: UUID,
        path rawPath: String,
        sourceName: String?,
        size: UInt64,
        mode: UInt16?,
        overwrite: Bool,
        from candidate: Client
    ) {
        guard candidate.activeFileUploads.count + candidate.activeFileDownloads.count
                < Self.maxConcurrentFileTransfersPerClient else {
            sendControlError(
                requestID: requestID,
                code: "busy",
                message: "Too many concurrent file transfers on this connection.",
                to: candidate
            )
            return
        }
        guard candidate.activeFileUploads[transferID] == nil,
              candidate.activeFileDownloads[transferID] == nil else {
            sendControlError(
                requestID: requestID,
                code: "invalidArgument",
                message: "Duplicate file transfer ID.",
                to: candidate
            )
            return
        }
        guard let resolvedBase = resolveFileTransferPath(rawPath) else {
            sendControlError(
                requestID: requestID,
                code: "invalidPath",
                message: "Invalid destination path.",
                to: candidate
            )
            return
        }

        var targetPath = resolvedBase
        var baseStat = stat()
        let baseIsDir = rawPath.hasSuffix("/")
            || (stat(resolvedBase, &baseStat) == 0 && (baseStat.st_mode & S_IFMT) == S_IFDIR)
        if baseIsDir {
            if let filename = validBasename(sourceName) {
                targetPath = (resolvedBase as NSString).appendingPathComponent(filename)
            } else {
                sendControlError(
                    requestID: requestID,
                    code: "isDirectory",
                    message: "Destination is a directory: \(resolvedBase)",
                    to: candidate
                )
                return
            }
        }

        var targetStat = stat()
        if stat(targetPath, &targetStat) == 0, (targetStat.st_mode & S_IFMT) == S_IFDIR {
            sendControlError(
                requestID: requestID,
                code: "isDirectory",
                message: "Destination is a directory: \(targetPath)",
                to: candidate
            )
            return
        }
        if !overwrite {
            var existing = stat()
            if lstat(targetPath, &existing) == 0 {
                sendControlError(
                    requestID: requestID,
                    code: "alreadyExists",
                    message: "File already exists: \(targetPath)",
                    to: candidate
                )
                return
            }
        }

        let rawParent = (targetPath as NSString).deletingLastPathComponent
        let parentDir = rawParent.isEmpty ? "/" : rawParent
        let tempName = ".cterm-upload-\(transferID.uuidString).tmp"
        let tempPath = (parentDir as NSString).appendingPathComponent(tempName)
        let fd = open(tempPath, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else {
            let err = errno
            sendControlError(
                requestID: requestID,
                code: err == ENOENT ? "notFound" : (err == EACCES || err == EPERM ? "permissionDenied" : "io"),
                message: "Cannot create file at \(targetPath): \(String(cString: strerror(err)))",
                to: candidate
            )
            return
        }

        let upload = ActiveFileUpload(
            transferID: transferID,
            targetPath: targetPath,
            tempPath: tempPath,
            fd: fd,
            expectedSize: size,
            mode: mode,
            overwrite: overwrite
        )
        candidate.activeFileUploads[transferID] = upload
        send(
            .controlFileTransferReady(
                requestID: requestID,
                transferID: transferID,
                resolvedPath: targetPath,
                size: size,
                mode: mode,
                chunkSize: MuxLimits.fileChunkBytes,
                windowBytes: MuxLimits.fileWindowBytes
            ),
            to: candidate
        )
    }

    func handleControlFileChunk(
        transferID: UUID,
        offset: UInt64,
        bytes: Data,
        from candidate: Client
    ) {
        guard let upload = candidate.activeFileUploads[transferID] else { return }
        guard offset == upload.receivedBytes,
              UInt64(bytes.count) <= upload.expectedSize - upload.receivedBytes else {
            candidate.activeFileUploads.removeValue(forKey: transferID)
            upload.abort()
            send(
                .controlFileTransferFailed(
                    transferID: transferID,
                    error: MuxErrorPayload(
                        code: "protocol",
                        message: "Out-of-order or oversized file chunk (offset \(offset), expected \(upload.receivedBytes))."
                    )
                ),
                to: candidate
            )
            return
        }

        let writeErr = writeAllFileBytes(upload.fd, bytes)
        if writeErr != 0 {
            candidate.activeFileUploads.removeValue(forKey: transferID)
            upload.abort()
            send(
                .controlFileTransferFailed(
                    transferID: transferID,
                    error: MuxErrorPayload(
                        code: "io",
                        message: "Failed writing \(upload.targetPath): \(String(cString: strerror(writeErr)))"
                    )
                ),
                to: candidate
            )
            return
        }

        upload.receivedBytes += UInt64(bytes.count)
        send(.controlFileChunkAck(transferID: transferID, receivedBytes: upload.receivedBytes), to: candidate)
    }

    func handleControlFileUploadFinish(
        requestID: UUID,
        transferID: UUID,
        from candidate: Client
    ) {
        guard let upload = candidate.activeFileUploads.removeValue(forKey: transferID) else {
            sendControlError(
                requestID: requestID,
                code: "notFound",
                message: "No active upload for transfer \(transferID.uuidString).",
                to: candidate
            )
            return
        }
        guard upload.receivedBytes == upload.expectedSize else {
            upload.abort()
            sendControlError(
                requestID: requestID,
                code: "incomplete",
                message: "Upload incomplete: expected \(upload.expectedSize) bytes, received \(upload.receivedBytes).",
                to: candidate
            )
            return
        }
        if let mode = upload.mode {
            _ = fchmod(upload.fd, mode_t(mode & 0o777))
        }
        let fd = upload.fd
        upload.fd = -1
        if close(fd) != 0 {
            let err = errno
            _ = unlink(upload.tempPath)
            sendControlError(
                requestID: requestID,
                code: "io",
                message: "Failed closing \(upload.targetPath): \(String(cString: strerror(err)))",
                to: candidate
            )
            return
        }

        if upload.overwrite {
            if rename(upload.tempPath, upload.targetPath) != 0 {
                let err = errno
                _ = unlink(upload.tempPath)
                sendControlError(
                    requestID: requestID,
                    code: err == EACCES || err == EPERM ? "permissionDenied" : "io",
                    message: "Failed committing \(upload.targetPath): \(String(cString: strerror(err)))",
                    to: candidate
                )
                return
            }
        } else {
            if link(upload.tempPath, upload.targetPath) == 0 {
                _ = unlink(upload.tempPath)
            } else {
                let linkErr = errno
                if linkErr == EEXIST {
                    _ = unlink(upload.tempPath)
                    sendControlError(
                        requestID: requestID,
                        code: "alreadyExists",
                        message: "File already exists: \(upload.targetPath)",
                        to: candidate
                    )
                    return
                }
                #if canImport(Darwin)
                if linkErr == EXDEV || linkErr == EPERM || linkErr == ENOTSUP || linkErr == ENOSYS || linkErr == EOPNOTSUPP {
                    if renamex_np(upload.tempPath, upload.targetPath, UInt32(RENAME_EXCL)) != 0 {
                        let err = errno
                        _ = unlink(upload.tempPath)
                        sendControlError(
                            requestID: requestID,
                            code: err == EEXIST ? "alreadyExists" : (err == EACCES || err == EPERM ? "permissionDenied" : "io"),
                            message: err == EEXIST
                                ? "File already exists: \(upload.targetPath)"
                                : "Failed committing \(upload.targetPath): \(String(cString: strerror(err)))",
                            to: candidate
                        )
                        return
                    }
                } else {
                    _ = unlink(upload.tempPath)
                    sendControlError(
                        requestID: requestID,
                        code: linkErr == EACCES || linkErr == EPERM ? "permissionDenied" : "io",
                        message: "Failed committing \(upload.targetPath): \(String(cString: strerror(linkErr)))",
                        to: candidate
                    )
                    return
                }
                #else
                _ = unlink(upload.tempPath)
                sendControlError(
                    requestID: requestID,
                    code: linkErr == EACCES || linkErr == EPERM ? "permissionDenied" : "io",
                    message: "Failed committing \(upload.targetPath) with --no-clobber: \(String(cString: strerror(linkErr)))",
                    to: candidate
                )
                return
                #endif
            }
        }

        send(
            .controlFileUploadResult(
                requestID: requestID,
                path: upload.targetPath,
                bytesWritten: upload.receivedBytes
            ),
            to: candidate
        )
    }

    func handleControlFileDownloadBegin(
        requestID: UUID,
        transferID: UUID,
        path rawPath: String,
        from candidate: Client
    ) {
        guard candidate.activeFileUploads.count + candidate.activeFileDownloads.count
                < Self.maxConcurrentFileTransfersPerClient else {
            sendControlError(
                requestID: requestID,
                code: "busy",
                message: "Too many concurrent file transfers on this connection.",
                to: candidate
            )
            return
        }
        guard candidate.activeFileUploads[transferID] == nil,
              candidate.activeFileDownloads[transferID] == nil else {
            sendControlError(
                requestID: requestID,
                code: "invalidArgument",
                message: "Duplicate file transfer ID.",
                to: candidate
            )
            return
        }
        guard let resolvedPath = resolveFileTransferPath(rawPath) else {
            sendControlError(
                requestID: requestID,
                code: "invalidPath",
                message: "Invalid source path.",
                to: candidate
            )
            return
        }

        // Open with O_NONBLOCK so opening a FIFO cannot block the daemon's shared serial queue.
        let fd = open(resolvedPath, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else {
            let err = errno
            sendControlError(
                requestID: requestID,
                code: err == ENOENT ? "notFound" : (err == EACCES || err == EPERM ? "permissionDenied" : "io"),
                message: "Cannot open \(resolvedPath): \(String(cString: strerror(err)))",
                to: candidate
            )
            return
        }

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            let err = errno
            _ = close(fd)
            sendControlError(
                requestID: requestID,
                code: "io",
                message: "Cannot stat \(resolvedPath): \(String(cString: strerror(err)))",
                to: candidate
            )
            return
        }
        let fileType = st.st_mode & S_IFMT
        if fileType == S_IFDIR {
            _ = close(fd)
            sendControlError(
                requestID: requestID,
                code: "isDirectory",
                message: "Source is a directory: \(resolvedPath)",
                to: candidate
            )
            return
        }
        guard fileType == S_IFREG else {
            _ = close(fd)
            sendControlError(
                requestID: requestID,
                code: "notRegularFile",
                message: "Source is not a regular file: \(resolvedPath)",
                to: candidate
            )
            return
        }

        let size = UInt64(max(0, st.st_size))
        let mode = UInt16(st.st_mode & 0o777)
        let download = ActiveFileDownload(
            transferID: transferID,
            path: resolvedPath,
            fd: fd,
            totalSize: size,
            chunkSize: MuxLimits.fileChunkBytes,
            windowBytes: UInt64(MuxLimits.fileWindowBytes)
        )
        candidate.activeFileDownloads[transferID] = download

        send(
            .controlFileTransferReady(
                requestID: requestID,
                transferID: transferID,
                resolvedPath: resolvedPath,
                size: size,
                mode: mode,
                chunkSize: download.chunkSize,
                windowBytes: Int(download.windowBytes)
            ),
            to: candidate
        )
        drainFileDownloads(for: candidate)
    }

    func handleControlFileChunkAck(
        transferID: UUID,
        receivedBytes: UInt64,
        from candidate: Client
    ) {
        guard let download = candidate.activeFileDownloads[transferID] else { return }
        download.ackedBytes = max(download.ackedBytes, min(receivedBytes, download.sentBytes))
        drainFileDownloads(for: candidate)
    }

    func handleControlFileTransferCancel(transferID: UUID, from candidate: Client) {
        if let upload = candidate.activeFileUploads.removeValue(forKey: transferID) {
            upload.abort()
        }
        if let download = candidate.activeFileDownloads.removeValue(forKey: transferID) {
            download.closeFile()
        }
    }

    func drainFileDownloads(for candidate: Client) {
        guard !candidate.closed, !candidate.activeFileDownloads.isEmpty else { return }
        let queueBudget = MuxLimits.serverQueueBytes / 2

        while !candidate.closed,
              !candidate.activeFileDownloads.isEmpty,
              candidate.outbound.count + candidate.liveBudget.waitingBytes < queueBudget {
            var progressed = false
            for download in Array(candidate.activeFileDownloads.values) {
                guard !candidate.closed else { return }
                guard candidate.outbound.count + candidate.liveBudget.waitingBytes < queueBudget else {
                    return
                }
                if download.totalSize == 0 {
                    download.closeFile()
                    candidate.activeFileDownloads.removeValue(forKey: download.transferID)
                    send(
                        .controlFileDownloadComplete(transferID: download.transferID, bytesSent: 0),
                        to: candidate
                    )
                    progressed = true
                    continue
                }
                guard download.sentBytes < download.totalSize else {
                    download.closeFile()
                    candidate.activeFileDownloads.removeValue(forKey: download.transferID)
                    send(
                        .controlFileDownloadComplete(
                            transferID: download.transferID,
                            bytesSent: download.sentBytes
                        ),
                        to: candidate
                    )
                    progressed = true
                    continue
                }
                guard download.sentBytes - download.ackedBytes < download.windowBytes else {
                    continue
                }

                let remaining = download.totalSize - download.sentBytes
                let toRead = Int(min(UInt64(download.chunkSize), remaining))
                if download.readBuffer.count < toRead {
                    download.readBuffer = [UInt8](repeating: 0, count: toRead)
                }

                var bytesRead = 0
                while true {
                    let n = read(download.fd, &download.readBuffer, toRead)
                    if n >= 0 {
                        bytesRead = n
                        break
                    }
                    if errno == EINTR { continue }
                    let err = errno
                    download.closeFile()
                    candidate.activeFileDownloads.removeValue(forKey: download.transferID)
                    send(
                        .controlFileTransferFailed(
                            transferID: download.transferID,
                            error: MuxErrorPayload(
                                code: "io",
                                message: "Failed reading \(download.path): \(String(cString: strerror(err)))"
                            )
                        ),
                        to: candidate
                    )
                    bytesRead = -1
                    break
                }
                if bytesRead < 0 {
                    progressed = true
                    continue
                }
                if bytesRead == 0 {
                    download.closeFile()
                    candidate.activeFileDownloads.removeValue(forKey: download.transferID)
                    send(
                        .controlFileTransferFailed(
                            transferID: download.transferID,
                            error: MuxErrorPayload(
                                code: "io",
                                message: "Unexpected EOF while reading \(download.path)."
                            )
                        ),
                        to: candidate
                    )
                    progressed = true
                    continue
                }

                let offset = download.sentBytes
                let chunkData = Data(download.readBuffer.prefix(bytesRead))
                guard let frame = try? MuxFrameEncoder.fileChunk(
                    transferID: download.transferID,
                    offset: offset,
                    bytes: chunkData
                ) else {
                    closeClient(candidate)
                    return
                }
                guard enqueueLiveEvent(.control(frame), to: candidate) else { return }
                download.sentBytes += UInt64(bytesRead)
                progressed = true

                if download.sentBytes >= download.totalSize {
                    download.closeFile()
                    candidate.activeFileDownloads.removeValue(forKey: download.transferID)
                    send(
                        .controlFileDownloadComplete(
                            transferID: download.transferID,
                            bytesSent: download.sentBytes
                        ),
                        to: candidate
                    )
                }
            }
            if !progressed { break }
        }
    }
}
