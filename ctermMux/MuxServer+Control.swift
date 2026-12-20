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
        guard let gui = client else { return true }
        return gui.supportsWorkspaceSync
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
        let previousDefer = deferControlDrain
        deferControlDrain = true
        manifest = next
        manifestRevision &+= 1
        if !retiring.isEmpty {
            _ = retirePanes(retiring)
        }
        send(.controlOk(requestID: requestID, manifest: manifest), to: candidate)
        if let gui = client, gui.attached {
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
        deferControlDrain = previousDefer
        if !deferControlDrain {
            drainPendingControlWork()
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
        guard inFlightTransaction == nil, !deferControlDrain else { return }
        while inFlightTransaction == nil && !deferControlDrain {
            if !pendingEphemeralRetirements.isEmpty {
                let toRetire = pendingEphemeralRetirements.intersection(Set(panes.keys))
                pendingEphemeralRetirements.removeAll()
                if !toRetire.isEmpty {
                    deferControlDrain = true
                    manifest = manifest.removing(paneIDs: toRetire)
                    manifestRevision &+= 1
                    _ = retirePanes(toRetire)
                    if let gui = client, gui.attached {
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
            guard let owner = controlClients[next.owner], !owner.closed else { continue }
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
        pane: MuxPane,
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

        installCallbacks(for: pane)
        manifest = committedManifest
        manifestRevision &+= 1
        if subscribe {
            paneSubscribers[pane.id, default: []].insert(ObjectIdentifier(candidate))
            candidate.subscribedPanes.insert(pane.id)
        }
        if ephemeral {
            candidate.ephemeralPanes.insert(pane.id)
        }
        send(.controlCreateResult(
            requestID: requestID,
            windowID: windowID,
            tabID: tabID,
            paneID: pane.id,
            manifest: manifest
        ), to: candidate)
        if let gui = client, gui.attached {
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
            startNextBootstrap(for: gui)
        }
        pane.publish { [weak self, weak candidate] buffered in
            guard let self, let candidate, !candidate.closed, subscribe else { return }
            self.queueLiveEvent(.display(pane.id, buffered), to: candidate)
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
        let seqBeforeSend = pane.outputSequence
        if data.isEmpty {
            send(.controlOk(requestID: requestID, manifest: nil, outputSeq: seqBeforeSend), to: candidate)
            return
        }
        switch pane.input(data) {
        case .accepted:
            send(.controlOk(requestID: requestID, manifest: nil, outputSeq: seqBeforeSend), to: candidate)
        case .backpressured:
            sendControlError(
                requestID: requestID,
                code: "paneInputBackpressure",
                message: "pane input queue is full; input was rejected",
                to: candidate
            )
        case .closed:
            sendControlError(requestID: requestID, code: "paneExited", message: "pane process has exited", to: candidate)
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
        do {
            let screen = try pane.readScreen(format: format, scrollback: scrollback, lines: lines)
            let frame = try MuxFrameEncoder.control(.controlReadScreenResult(
                requestID: requestID,
                paneID: paneID,
                data: screen.data,
                rows: screen.rows,
                columns: screen.columns,
                scrollbackRows: screen.scrollbackRows,
                exitedStatus: pane.exitedStatus
            ))
            queueLiveEvent(.control(frame), to: candidate)
        } catch MuxPane.PaneError.screenTooLarge, MuxProtocolError.oversizedFrame {
            sendControlError(
                requestID: requestID,
                code: "screenTooLarge",
                message: "screen output exceeds protocol frame limit",
                to: candidate
            )
        } catch {
            sendControlError(
                requestID: requestID,
                code: "readScreen",
                message: error.localizedDescription,
                to: candidate
            )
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
        paneSubscribers[paneID, default: []].insert(ObjectIdentifier(candidate))
        candidate.subscribedPanes.insert(paneID)
        send(.controlSubscribeResult(
            requestID: requestID,
            paneID: paneID,
            exitedStatus: pane.exitedStatus,
            atPrompt: pane.atPrompt,
            lastOutputAgeMs: pane.lastOutputAgeMs,
            awaitingOutputAfterInput: pane.awaitingOutputAfterInput,
            outputSeq: pane.outputSequence
        ), to: candidate)
        if includeScreen,
           let screen = try? pane.readScreen(format: .vt, scrollback: false, lines: nil),
           !screen.data.isEmpty {
            queueLiveEvent(.display(paneID, screen.data), to: candidate)
        }
        if let status = pane.exitedStatus {
            send(
                .paneExit(paneID: paneID, status: status, keepOpen: pane.shouldRetainInViewerOnExit ? true : nil),
                to: candidate
            )
        }
    }
}
