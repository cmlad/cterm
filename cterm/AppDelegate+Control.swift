import AppKit
import Foundation
import GhosttyKit

extension AppDelegate {
    /// Handles NDJSON commands received by `ControlServer` (`--control-socket`).
    func handleControlCommand(_ command: [String: Any]) async -> [String: Any] {
        guard let cmd = command["cmd"] as? String else {
            return ["ok": false, "error": "missing string 'cmd'"]
        }

        switch cmd {
        case "ping":
            return [
                "ok": true,
                "pid": Int(getpid()),
                "no_activate": noActivate,
                "mux_ready": allSessions.contains { $0.muxAttachReady },
                "window_count": allWindowControllers.count,
            ]

        case "state":
            return buildControlState()

        case "wait_idle":
            let timeoutMs = (command["timeout_ms"] as? NSNumber)?.intValue ?? 3000
            let settled = await waitUntilIdle(timeoutMs: max(50, min(timeoutMs, 30_000)))
            return [
                "ok": settled,
                "settled": settled,
                "mux_ready": allSessions.contains { $0.muxAttachReady },
                "window_count": allWindowControllers.count,
            ]

        case "screenshot":
            return handleControlScreenshot(command)

        case "audit":
            return handleControlAudit(command)

        case "action":
            return handleControlAction(command)

        case "send_pty":
            return handleControlSendPty(command)

        case "inject_tsp":
            return handleControlInjectTsp(command)

        case "dump_tsp":
            return handleControlDumpTsp(command)

        case "key":
            return handleControlKey(command)

        case "click":
            return handleControlClick(command)

        case "hover":
            return handleControlHover(command)

        case "scroll":
            return handleControlScroll(command)

        case "drag":
            return handleControlDrag(command)

        case "read_terminal":
            return handleControlReadTerminal(command)

        case "view_tree":
            return handleControlViewTree(command)

        case "remote_access":
            return await handleControlRemoteAccess(command)

        case "connect_panel":
            return await handleControlConnectPanel(command)

        default:
            return ["ok": false, "error": "unknown cmd '\(cmd)'"]
        }
    }

    // MARK: - Remote Access & Connect Panel

    private func handleControlRemoteAccess(_ command: [String: Any]) async -> [String: Any] {
        let access = RemoteAccess.shared
        do {
            switch command["op"] as? String {
            case "status":
                if command["probe_updates"] as? Bool == true {
                    await RemoteAccessWindowController.refreshUpdatesForInspection()
                } else if command["refresh"] as? Bool == true {
                    await access.refreshSwarmStatus(refresh: true)
                } else if access.isSwarmEnabled && access.latestSwarmStatus == nil {
                    await access.refreshSwarmStatus(refresh: false)
                }
                let members: [[String: Any]] = (access.latestSwarmStatus?.members ?? []).map {
                    ["id": $0.id, "label": $0.label, "role": $0.role, "serves": $0.serves, "addrs": $0.addrs]
                }
                return [
                    "ok": true,
                    "node_id": (try? await access.nodeID()) ?? NSNull(),
                    "relay": access.relayURL ?? NSNull(),
                    "relay_admin_host": access.relayAdminHost ?? NSNull(),
                    "hosting": access.hostingEnabled,
                    "swarm_enabled": access.isSwarmEnabled,
                    "epoch": access.latestSwarmStatus?.epoch ?? NSNull(),
                    "members": members,
                    "paired_hosts": access.pairedHosts.map { ["id": $0.id, "name": $0.name, "addrs": $0.addrs] },
                ]
            case "setup_relay":
                let warning = try await access.setUpRelay(
                    sshHost: command["ssh_host"] as? String ?? "",
                    ip: command["ip"] as? String ?? ""
                ) { _ in }
                return ["ok": true, "warning": warning ?? NSNull()]
            case "hosting":
                try await access.setHostingEnabled(command["enabled"] as? Bool ?? false)
                return ["ok": true]
            case "pair_offer":
                let code = AsyncStream<String>.makeStream()
                Task { @MainActor in
                    _ = try? await access.startJoinOffer(
                        onCode: { code.continuation.yield($0) },
                        onPending: { _ in }
                    )
                    code.continuation.finish()
                }
                for await first in code.stream {
                    return ["ok": true, "code": first]
                }
                return ["ok": false, "error": "cterm-net offer printed no code"]
            case "offer_decide":
                let secret = command["secret"] as? String ?? ""
                let id = command["id"] as? String ?? ""
                let approve = command["approve"] as? Bool ?? false
                try await access.decideJoinOffer(secret: secret, id: id, approve: approve)
                return ["ok": true]
            case "offer_cancel":
                try await access.cancelPairing()
                return ["ok": true]
            case "pair_with":
                let status = try await access.joinSwarm(
                    code: command["code"] as? String ?? "",
                    serves: command["serves"] as? Bool ?? false
                )
                if let first = status.peerHosts.first {
                    connectToPeerHost(first)
                }
                return ["ok": true, "epoch": status.epoch ?? 0, "servers": status.peerHosts.map(\.name)]
            case "leave_mesh", "forget_mesh":
                try await access.removeRelayAndLeaveMesh(forgetOnly: command["op"] as? String == "forget_mesh")
                return ["ok": true]
            case "kick":
                let id = command["id"] as? String ?? ""
                let status = try await access.kickMember(id: id)
                return ["ok": true, "epoch": status.epoch ?? 0]
            case "set_label":
                let id = command["id"] as? String ?? "self"
                let label = command["label"] as? String ?? ""
                let status = try await access.setMemberLabel(id: id, label: label)
                return ["ok": true, "epoch": status.epoch ?? 0]
            case "enable_linux_host":
                let host = try await access.enableLinuxHost(sshHost: command["ssh_host"] as? String ?? "") { _ in }
                return ["ok": true, "id": host.id, "name": host.name]
            default:
                return ["ok": false, "error": "remote_access needs op: status, setup_relay, hosting, pair_offer, offer_decide, offer_cancel, pair_with, kick, set_label, leave_mesh, forget_mesh, enable_linux_host"]
            }
        } catch {
            return ["ok": false, "error": error.localizedDescription]
        }
    }

    private func handleControlConnectPanel(_ command: [String: Any]) async -> [String: Any] {
        guard noActivate else {
            return ["ok": false, "error": "connect_panel is only available under --no-activate"]
        }
        switch command["op"] as? String {
        case "open":
            let panel = ensureConnectPanelController()
            panel.openForTesting()
            var state = panel.currentStateForTesting()
            state["ok"] = true
            return state
        case "state":
            if command["refresh"] as? Bool == true {
                await RemoteAccess.shared.refreshSwarmStatus(refresh: false)
            }
            let panel = ensureConnectPanelController()
            var state = panel.currentStateForTesting()
            state["ok"] = true
            return state
        case "search":
            let panel = ensureConnectPanelController()
            let query = command["query"] as? String ?? ""
            panel.setSearchQueryForTesting(query)
            var state = panel.currentStateForTesting()
            state["ok"] = true
            return state
        case "search_key":
            let panel = ensureConnectPanelController()
            let key = command["key"] as? String ?? ""
            let handled = panel.sendSearchCommandForTesting(key)
            var state = panel.currentStateForTesting()
            state["ok"] = handled
            return state
        case "close":
            connectPanelController?.closeForTesting()
            return ["ok": true]
        default:
            return ["ok": false, "error": "connect_panel needs op: open, state, search, search_key, close"]
        }
    }

    // MARK: - Window / Pane Lookup

    private func orderedWindowControllers() -> [TerminalWindowController] {
        let all = allWindowControllers
        let orderedWindows = NSApp.orderedWindows
        return all.sorted { (a: TerminalWindowController, b: TerminalWindowController) -> Bool in
            let ia = a.window.flatMap { orderedWindows.firstIndex(of: $0) } ?? Int.max
            let ib = b.window.flatMap { orderedWindows.firstIndex(of: $0) } ?? Int.max
            if ia != ib { return ia < ib }
            return a.muxWindowID.rawValue.uuidString < b.muxWindowID.rawValue.uuidString
        }
    }

    private func resolveWindowController(_ command: [String: Any]) -> TerminalWindowController? {
        let controllers = orderedWindowControllers()
        if let index = (command["window"] as? NSNumber)?.intValue {
            guard controllers.indices.contains(index) else { return nil }
            return controllers[index]
        }
        return controllers.first
    }

    private func resolveSurface(
        _ command: [String: Any],
        in controller: TerminalWindowController
    ) -> GhosttySurfaceView? {
        if let paneNum = (command["pane"] as? NSNumber)?.intValue {
            for tab in controller.tabs {
                if let match = tab.paneTree.leaves.first(where: { $0.paneNumber == paneNum }) {
                    return match
                }
            }
            return nil
        }
        if let paneUUID = command["pane"] as? String {
            for tab in controller.tabs {
                for leaf in tab.paneTree.leaves {
                    if leaf.paneID.rawValue.uuidString.caseInsensitiveCompare(paneUUID) == .orderedSame
                        || leaf.id.uuidString.caseInsensitiveCompare(paneUUID) == .orderedSame {
                        return leaf
                    }
                }
            }
            return nil
        }
        guard !controller.tabs.isEmpty else { return nil }
        return controller.selectedTab.focusedSurface ?? controller.selectedTab.paneTree.leaves.first
    }

    // MARK: - State Inspection

    private func buildControlState() -> [String: Any] {
        let controllers = orderedWindowControllers()
        let windowsJSON: [[String: Any]] = controllers.enumerated().map { wIdx, controller in
            let win = controller.window
            let wf = win?.frame ?? .zero
            let tabsJSON: [[String: Any]] = controller.tabs.enumerated().map { tIdx, tab in
                let panesJSON: [[String: Any]] = tab.paneTree.leaves.map { surface in
                    let pf = surface.frame
                    let tspInfo: [String: Any] = surface.tspOverlayView?.debugInspectionState ?? [
                        "active": surface.tspSession.activeSurface != nil,
                        "hidden": true,
                    ]
                    return [
                        "pane_id": surface.paneID.rawValue.uuidString,
                        "surface_id": surface.id.uuidString,
                        "pane_number": surface.paneNumber,
                        "title": surface.displayTitle,
                        "terminal_title": surface.terminalTitle,
                        "cwd": surface.workingDirectory,
                        "executable": surface.executableName,
                        "is_focused": tab.focusedSurface === surface,
                        "is_mux_ready": surface.isMuxReady,
                        "has_exited": surface.hasExited,
                        "frame": [
                            "x": Double(pf.origin.x),
                            "y": Double(pf.origin.y),
                            "w": Double(pf.size.width),
                            "h": Double(pf.size.height),
                        ],
                        "tsp": tspInfo,
                    ]
                }
                return [
                    "index": tIdx,
                    "mux_id": tab.id.rawValue.uuidString,
                    "title": tab.title,
                    "custom_title": tab.customTitle ?? NSNull(),
                    "is_selected": tIdx == controller.selectedTabIndex,
                    "is_maximized": tab.paneTree.zoomedLeaf != nil,
                    "pane_count": tab.paneTree.leaves.count,
                    "focused_pane_number": tab.focusedSurface?.paneNumber ?? NSNull(),
                    "panes": panesJSON,
                ]
            }
            let firstResponderDesc: Any = win?.firstResponder.map { String(describing: type(of: $0)) } ?? NSNull()
            return [
                "index": wIdx,
                "mux_id": controller.muxWindowID.rawValue.uuidString,
                "window_number": win?.windowNumber ?? 0,
                "title": win?.title ?? "",
                "is_key": win?.isKeyWindow ?? false,
                "is_visible": win?.isVisible ?? false,
                "is_quick_omp": controller.isQuickOmp,
                "first_responder": firstResponderDesc,
                "frame": [
                    "x": Double(wf.origin.x),
                    "y": Double(wf.origin.y),
                    "w": Double(wf.size.width),
                    "h": Double(wf.size.height),
                ],
                "selected_tab_index": controller.selectedTabIndex,
                "tabs": tabsJSON,
            ]
        }

        return [
            "ok": true,
            "pid": Int(getpid()),
            "no_activate": noActivate,
            "mux_ready": allSessions.contains { $0.muxAttachReady },
            "window_count": controllers.count,
            "windows": windowsJSON,
        ]
    }

    // MARK: - Wait Idle

    private func waitUntilIdle(timeoutMs: Int) async -> Bool {
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        while Date() < deadline {
            let controllers = orderedWindowControllers()
            for controller in controllers {
                for tab in controller.tabs {
                    for surface in tab.paneTree.leaves {
                        if let tsp = surface.tspOverlayView, tsp.isRenderScheduled {
                            tsp.renderNow()
                        }
                    }
                }
                controller.window?.contentView?.layoutSubtreeIfNeeded()
            }

            let muxReady = !allSessions.isEmpty && allSessions.allSatisfy {
                $0.muxAttachReady && !$0.isRebuilding && !$0.hasPendingStructuralCommit
            }
            let hasWindow = !controllers.isEmpty
            let allPanesReady = controllers.allSatisfy { controller in
                controller.tabs.allSatisfy { tab in
                    tab.paneTree.leaves.allSatisfy { surface in
                        surface.isMuxReady && (surface.tspOverlayView?.isRenderScheduled != true)
                    }
                }
            }
            if muxReady && hasWindow && allPanesReady {
                return true
            }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        return false
    }

    // MARK: - Screenshot & Layout Audit

    private func handleControlScreenshot(_ command: [String: Any]) -> [String: Any] {
        guard let path = command["path"] as? String, !path.isEmpty else {
            return ["ok": false, "error": "screenshot requires 'path'"]
        }
        if command["target"] as? String == "remote_access" {
            do {
                let view = RemoteAccessWindowController.contentForInspection(pairingCode: command["pairing_code"] as? String)
                let scale = CGFloat((command["scale"] as? NSNumber)?.doubleValue ?? 2.0)
                let res = try ViewSnapshotter.renderView(view, to: URL(fileURLWithPath: path), scale: scale)
                return ["ok": true, "path": path, "width": res.width, "height": res.height, "method": "view"]
            } catch {
                return ["ok": false, "error": error.localizedDescription]
            }
        }
        if command["target"] as? String == "connect_panel" {
            guard let view = ensureConnectPanelController().window?.contentView else {
                return ["ok": false, "error": "connect_panel has no contentView"]
            }
            view.layoutSubtreeIfNeeded()
            do {
                let scale = CGFloat((command["scale"] as? NSNumber)?.doubleValue ?? 2.0)
                let res = try ViewSnapshotter.renderView(view, to: URL(fileURLWithPath: path), scale: scale)
                return ["ok": true, "path": path, "width": res.width, "height": res.height, "method": "view"]
            } catch {
                return ["ok": false, "error": error.localizedDescription]
            }
        }
        guard let controller = resolveWindowController(command), let window = controller.window else {
            return ["ok": false, "error": "no matching window"]
        }
        let target = (command["target"] as? String) ?? "window"
        let mode = (command["mode"] as? String) ?? "view"
        let scale = CGFloat((command["scale"] as? NSNumber)?.doubleValue ?? 2.0)
        let url = URL(fileURLWithPath: path)

        // Flush pending TSP renders before capture.
        for tab in controller.tabs {
            for surface in tab.paneTree.leaves {
                surface.tspOverlayView?.renderNow()
            }
        }
        window.contentView?.layoutSubtreeIfNeeded()

        do {
            switch target {
            case "window":
                let res = try ViewSnapshotter.renderWindow(window, mode: mode, to: url, scale: scale)
                return ["ok": true, "path": path, "width": res.width, "height": res.height, "method": res.method]
            case "content":
                let res = try ViewSnapshotter.renderWindow(window, mode: "content", to: url, scale: scale)
                return ["ok": true, "path": path, "width": res.width, "height": res.height, "method": res.method]
            case "tabbar":
                let res = try ViewSnapshotter.renderView(controller.controlTabBarView, to: url, scale: scale)
                return ["ok": true, "path": path, "width": res.width, "height": res.height, "method": "view"]
            case "tsp":
                guard let surface = resolveSurface(command, in: controller),
                      let tsp = surface.tspOverlayView else {
                    return ["ok": false, "error": "no matching TSP view"]
                }
                tsp.renderNow()
                let res = try ViewSnapshotter.renderView(tsp, to: url, scale: scale)
                return ["ok": true, "path": path, "width": res.width, "height": res.height, "method": "view"]
            case "pane":
                guard let surface = resolveSurface(command, in: controller) else {
                    return ["ok": false, "error": "no matching pane"]
                }
                let container = surface.superview ?? surface
                let res = try ViewSnapshotter.renderView(container, to: url, scale: scale)
                return ["ok": true, "path": path, "width": res.width, "height": res.height, "method": "view"]
            default:
                return ["ok": false, "error": "unknown screenshot target '\(target)'"]
            }
        } catch {
            return ["ok": false, "error": error.localizedDescription]
        }
    }

    private func resolveTargetView(
        target: String,
        command: [String: Any],
        controller: TerminalWindowController,
        window: NSWindow
    ) -> NSView? {
        switch target {
        case "window":
            return window.contentView?.superview ?? window.contentView
        case "content":
            return window.contentView
        case "tabbar":
            return controller.controlTabBarView
        case "tsp":
            return resolveSurface(command, in: controller)?.tspOverlayView
        case "pane":
            let surface = resolveSurface(command, in: controller)
            return surface?.superview ?? surface
        default:
            return nil
        }
    }

    private func handleControlAudit(_ command: [String: Any]) -> [String: Any] {
        if command["target"] as? String == "remote_access" {
            var dict = ViewLayoutAudit.audit(
                RemoteAccessWindowController.contentForInspection(pairingCode: command["pairing_code"] as? String)
            ).toDictionary()
            dict["ok"] = true
            return dict
        }
        if command["target"] as? String == "connect_panel" {
            guard let view = ensureConnectPanelController().window?.contentView else {
                return ["ok": false, "error": "connect_panel has no contentView"]
            }
            view.layoutSubtreeIfNeeded()
            var dict = ViewLayoutAudit.audit(view).toDictionary()
            dict["ok"] = true
            return dict
        }
        guard let controller = resolveWindowController(command), let window = controller.window else {
            return ["ok": false, "error": "no matching window"]
        }
        let target = (command["target"] as? String) ?? "content"
        guard let rootView = resolveTargetView(target: target, command: command, controller: controller, window: window) else {
            return ["ok": false, "error": "unknown or missing audit target '\(target)'"]
        }
        let result = ViewLayoutAudit.audit(rootView)
        var dict = result.toDictionary()
        dict["ok"] = true
        return dict
    }

    // MARK: - Actions, PTY, TSP Injection, Synthetic Input

    private func handleControlAction(_ command: [String: Any]) -> [String: Any] {
        guard let name = command["name"] as? String else {
            return ["ok": false, "error": "action requires 'name'"]
        }
        if name == "quit" {
            DispatchQueue.main.async {
                NSApp.terminate(nil)
            }
            return ["ok": true]
        }
        if name == "new_window" {
            newWindow(nil)
            return ["ok": true]
        }
        if name == "toggle_quick_omp" {
            toggleQuickOmp()
            return ["ok": true]
        }
        if name == "connect_peer" {
            guard let id = command["id"] as? String, !id.isEmpty,
                  let label = command["label"] as? String, !label.isEmpty else {
                return ["ok": false, "error": "connect_peer requires 'id' and 'label'"]
            }
            connectToPeerHost(MuxPeerHost(id: id, name: label, addrs: command["addrs"] as? [String] ?? []))
            return ["ok": true]
        }
        if name == "restart_server" {
            guard localSession?.muxClient.isDefaultLocal == true else {
                return ["ok": false, "error": "restart_server needs the default local endpoint"]
            }
            restartLocalServer(nil)
            return ["ok": true]
        }
        guard let controller = resolveWindowController(command) else {
            return ["ok": false, "error": "no matching window"]
        }

        switch name {
        case "new_tab":
            controller.addNewTab()
        case "quick_omp_history":
            controller.replaceQuickOmpSession(resume: true)
        case "close_pane":
            controller.closeFocusedPane(nil)
        case "split_right":
            controller.splitRight(nil)
        case "split_down":
            controller.splitDown(nil)
        case "toggle_maximize":
            controller.toggleMaximizePane(nil)
        case "equalize":
            controller.equalizePanes(nil)
        case "focus_left":
            controller.focusPaneLeft(nil)
        case "focus_right":
            controller.focusPaneRight(nil)
        case "focus_up":
            controller.focusPaneUp(nil)
        case "focus_down":
            controller.focusPaneDown(nil)
        case "focus_next":
            controller.focusNextPane()
        case "focus_prev":
            controller.focusPreviousPane()
        case "next_tab":
            controller.selectNextTab(nil)
        case "prev_tab":
            controller.selectPreviousTab(nil)
        case "select_tab":
            guard let tabIndex = (command["tab"] as? NSNumber)?.intValue,
                  controller.tabs.indices.contains(tabIndex) else {
                return ["ok": false, "error": "invalid tab index"]
            }
            controller.selectTab(at: tabIndex)
        case "rename_tab":
            controller.setSelectedTabCustomTitle(command["title"] as? String)
        case "focus_pane":
            guard let surface = resolveSurface(command, in: controller) else {
                return ["ok": false, "error": "pane not found"]
            }
            _ = controller.focusSurface(id: surface.id)
        case "open_search":
            guard let surface = resolveSurface(command, in: controller) else {
                return ["ok": false, "error": "pane not found"]
            }
            let needle = command["query"] as? String
            controller.surfaceDidStartSearch(surface, needle: needle)
            if let needle {
                surface.scheduleSearch(needle)
            }
        case "close_search":
            guard let surface = resolveSurface(command, in: controller) else {
                return ["ok": false, "error": "pane not found"]
            }
            surface.endSearchAction()
            controller.surfaceDidEndSearch(surface)
        case "search_query":
            guard let surface = resolveSurface(command, in: controller),
                  let query = command["query"] as? String else {
                return ["ok": false, "error": "search_query requires 'query'"]
            }
            controller.surfaceDidStartSearch(surface, needle: query)
            surface.scheduleSearch(query)
        case "search_next":
            resolveSurface(command, in: controller)?.navigateSearchNext()
        case "search_prev":
            resolveSurface(command, in: controller)?.navigateSearchPrevious()
        case "resize_window":
            guard let width = (command["width"] as? NSNumber)?.doubleValue,
                  let height = (command["height"] as? NSNumber)?.doubleValue,
                  width >= 360, height >= 240,
                  let window = controller.window else {
                return ["ok": false, "error": "resize_window requires width>=360 and height>=240"]
            }
            window.setContentSize(NSSize(width: width, height: height))
            window.contentView?.layoutSubtreeIfNeeded()
        case "clear":
            resolveSurface(command, in: controller)?.clearTerminal(nil)
        case "increase_font":
            resolveSurface(command, in: controller)?.increaseFontSize(nil)
        case "decrease_font":
            resolveSurface(command, in: controller)?.decreaseFontSize(nil)
        case "reset_font":
            resolveSurface(command, in: controller)?.resetFontSize(nil)
        default:
            return ["ok": false, "error": "unknown action '\(name)'"]
        }
        return ["ok": true]
    }

    private func handleControlSendPty(_ command: [String: Any]) -> [String: Any] {
        guard let controller = resolveWindowController(command),
              let surface = resolveSurface(command, in: controller) else {
            return ["ok": false, "error": "no matching pane"]
        }
        let data: Data
        if let text = command["text"] as? String {
            data = Data(text.utf8)
        } else if let b64 = command["base64"] as? String, let decoded = Data(base64Encoded: b64) {
            data = decoded
        } else {
            return ["ok": false, "error": "send_pty requires 'text' or 'base64'"]
        }
        surface.forwardExternalWrite(data)
        return ["ok": true, "bytes": data.count, "pane_number": surface.paneNumber]
    }

    private func handleControlInjectTsp(_ command: [String: Any]) -> [String: Any] {
        guard let controller = resolveWindowController(command),
              let surface = resolveSurface(command, in: controller) else {
            return ["ok": false, "error": "no matching pane"]
        }
        var payloads: [String] = []
        if let single = command["payload"] as? String {
            payloads.append(single)
        }
        if let array = command["payloads"] as? [String] {
            payloads.append(contentsOf: array)
        }
        if (command["reset"] as? Bool) == true {
            surface.tspSession.handleFullReset()
        }
        guard !payloads.isEmpty || (command["reset"] as? Bool) == true else {
            return ["ok": false, "error": "inject_tsp requires 'payload', 'payloads', or 'reset': true"]
        }
        for payload in payloads {
            surface.tspSession.handleApcPayload(Data(payload.utf8))
        }
        surface.tspOverlayView?.renderNow()
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        return [
            "ok": true,
            "applied": payloads.count,
            "tsp": surface.tspOverlayView?.debugInspectionState ?? [:],
        ]
    }

    /// Writes the pane's TSP surfaces as replayable `inject_tsp` payloads (`o;…` then one
    /// nested `f;…` add per root child) so live documents can become offscreen fixtures.
    private func handleControlDumpTsp(_ command: [String: Any]) -> [String: Any] {
        guard let controller = resolveWindowController(command),
              let surface = resolveSurface(command, in: controller) else {
            return ["ok": false, "error": "no matching pane"]
        }
        guard let path = command["path"] as? String, !path.isEmpty else {
            return ["ok": false, "error": "dump_tsp requires 'path'"]
        }
        let session = surface.tspSession
        var payloads: [String] = []
        func encode(_ verb: String, _ body: [String: TspValue]) {
            guard let data = try? TspValue.object(body).toJSONData(),
                  let json = String(data: data, encoding: .utf8) else { return }
            payloads.append("\(verb);\(json)")
        }
        func tree(_ node: TspNode, in doc: TspDocument) -> TspValue {
            var object: [String: TspValue] = ["id": .string(node.id), "k": .string(node.kind)]
            if !node.props.isEmpty { object["p"] = .object(node.props) }
            let children = node.children.compactMap { doc.node($0) }.map { tree($0, in: doc) }
            if !children.isEmpty { object["c"] = .array(children) }
            return .object(object)
        }
        for tsp in [session.inlineSurface, session.screenSurface].compactMap({ $0 }) {
            var open: [String: TspValue] = [
                "id": .string(tsp.id), "mode": .string(tsp.mode.rawValue),
                "chat": .bool(tsp.chat), "font": .string(tsp.font),
            ]
            if let title = tsp.title { open["title"] = .string(title) }
            if let role = tsp.role { open["role"] = .string(role) }
            if tsp.inPlaceOfInline { open["inline"] = .bool(true) }
            encode("o", open)
            let doc = tsp.document
            var ops: [TspValue] = doc.root.children.compactMap { doc.node($0) }.map {
                .array([.string("add"), .string($0.id), .string(tsp.id), .null, tree($0, in: doc)])
            }
            for node in doc.nodes.values where node.id != tsp.id && node.settled {
                ops.append(.array([.string("settle"), .string(node.id)]))
            }
            encode("f", ["sf": .string(tsp.id), "s": .number(1), "ops": .array(ops)])
        }
        guard !payloads.isEmpty else { return ["ok": false, "error": "no TSP surface"] }
        do {
            let data = try JSONSerialization.data(withJSONObject: payloads, options: [.withoutEscapingSlashes])
            try data.write(to: URL(fileURLWithPath: path))
        } catch {
            return ["ok": false, "error": "write failed: \(error.localizedDescription)"]
        }
        return ["ok": true, "path": path, "payloads": payloads.count]
    }

    private static func parseModifierFlags(_ command: [String: Any]) -> NSEvent.ModifierFlags {
        let rawList = (command["modifiers"] as? [String]) ?? (command["mods"] as? [String]) ?? []
        var mods: NSEvent.ModifierFlags = []
        for m in rawList {
            switch m.lowercased() {
            case "cmd", "command": mods.insert(.command)
            case "shift": mods.insert(.shift)
            case "ctrl", "control": mods.insert(.control)
            case "opt", "option", "alt": mods.insert(.option)
            default: break
            }
        }
        return mods
    }

    private func resolveWindowPoint(
        command: [String: Any],
        xKey: String = "x",
        yKey: String = "y",
        controller: TerminalWindowController,
        window: NSWindow
    ) -> NSPoint? {
        if let nodeId = command["node_id"] as? String, !nodeId.isEmpty {
            let targetName = (command["target"] as? String) ?? "window"
            guard let searchRoot = resolveTargetView(target: targetName, command: command, controller: controller, window: window),
                  let found = ViewTreeDumper.findView(in: searchRoot, identifier: nodeId) else {
                return nil
            }
            let centerLocal = NSPoint(x: found.bounds.midX, y: found.bounds.midY)
            return found.convert(centerLocal, to: nil)
        }
        guard let x = (command[xKey] as? NSNumber)?.doubleValue,
              let y = (command[yKey] as? NSNumber)?.doubleValue else {
            return nil
        }
        let origin = (command["origin"] as? String) ?? "top_left"
        if let targetName = command["target"] as? String, targetName != "window" {
            guard let targetView = resolveTargetView(target: targetName, command: command, controller: controller, window: window) else {
                return nil
            }
            let localY: CGFloat
            if targetView.isFlipped {
                localY = (origin == "bottom_left") ? (targetView.bounds.height - CGFloat(y)) : CGFloat(y)
            } else {
                localY = (origin == "bottom_left") ? CGFloat(y) : (targetView.bounds.height - CGFloat(y))
            }
            return targetView.convert(NSPoint(x: CGFloat(x), y: localY), to: nil)
        }
        let windowY = (origin == "bottom_left") ? CGFloat(y) : (window.frame.height - CGFloat(y))
        return NSPoint(x: CGFloat(x), y: windowY)
    }

    private func handleControlKey(_ command: [String: Any]) -> [String: Any] {
        guard let controller = resolveWindowController(command),
              let window = controller.window else {
            return ["ok": false, "error": "no matching window"]
        }
        let chars = (command["chars"] as? String) ?? ""
        let keyCode = UInt16((command["key_code"] as? NSNumber)?.intValue ?? 0)
        let mods = Self.parseModifierFlags(command)
        let ignoringMods: String
        if let explicit = command["chars_ignoring_mods"] as? String {
            ignoringMods = explicit
        } else if mods.contains(.shift) {
            ignoringMods = chars.lowercased()
        } else {
            ignoringMods = chars
        }
        let ts = ProcessInfo.processInfo.systemUptime
        guard let down = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: mods,
            timestamp: ts,
            windowNumber: window.windowNumber,
            context: nil,
            characters: chars,
            charactersIgnoringModifiers: ignoringMods,
            isARepeat: false,
            keyCode: keyCode
        ) else {
            return ["ok": false, "error": "failed to construct NSEvent"]
        }
        if mods.contains(.command), window.performKeyEquivalent(with: down) {
            return ["ok": true, "handled_key_equivalent": true]
        }
        window.sendEvent(down)
        if (command["send_key_up"] as? Bool) == true,
           let up = NSEvent.keyEvent(
               with: .keyUp,
               location: .zero,
               modifierFlags: mods,
               timestamp: ts + 0.015,
               windowNumber: window.windowNumber,
               context: nil,
               characters: chars,
               charactersIgnoringModifiers: ignoringMods,
               isARepeat: false,
               keyCode: keyCode
           ) {
            window.sendEvent(up)
        }
        return ["ok": true]
    }

    private func handleControlClick(_ command: [String: Any]) -> [String: Any] {
        guard let controller = resolveWindowController(command),
              let window = controller.window else {
            return ["ok": false, "error": "no matching window"]
        }
        guard let pt = resolveWindowPoint(command: command, controller: controller, window: window) else {
            return ["ok": false, "error": "click requires valid 'node_id' or numeric 'x' and 'y'"]
        }
        let clicks = max(1, (command["clicks"] as? NSNumber)?.intValue ?? 1)
        let button = ((command["button"] as? String) ?? "left").lowercased()
        let mods = Self.parseModifierFlags(command)
        let downType: NSEvent.EventType = (button == "right") ? .rightMouseDown : .leftMouseDown
        let upType: NSEvent.EventType = (button == "right") ? .rightMouseUp : .leftMouseUp
        let ts = ProcessInfo.processInfo.systemUptime

        guard let down = NSEvent.mouseEvent(
            with: downType,
            location: pt,
            modifierFlags: mods,
            timestamp: ts,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: clicks,
            pressure: 1.0
        ),
        let up = NSEvent.mouseEvent(
            with: upType,
            location: pt,
            modifierFlags: mods,
            timestamp: ts + 0.02,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: clicks,
            pressure: 0.0
        ) else {
            return ["ok": false, "error": "failed to construct mouse NSEvent"]
        }
        // A view that tracks the drag (text selection) waits for the up inside `sendEvent(down)`; an
        // up queued beforehand never reaches that loop from a control command, so post it from a timer
        // that fires inside the tracking run loop (or right after, for views that do not track).
        let upEvent = CBridgeTransfer(value: up)
        let postUp = Timer(timeInterval: 0.02, repeats: false) { _ in
            MainActor.assumeIsolated { NSApp.postEvent(upEvent.value, atStart: false) }
        }
        RunLoop.main.add(postUp, forMode: .common)
        window.sendEvent(down)
        return ["ok": true, "window_point": ["x": Double(pt.x), "y": Double(pt.y)]]
    }

    private func handleControlHover(_ command: [String: Any]) -> [String: Any] {
        if (command["clear"] as? Bool) == true {
            TspHoverRevealContainer.clearSimulatedHover()
            return ["ok": true, "hovered": false]
        }
        guard let controller = resolveWindowController(command),
              let window = controller.window else {
            return ["ok": false, "error": "no matching window"]
        }
        guard let pt = resolveWindowPoint(command: command, controller: controller, window: window) else {
            return ["ok": false, "error": "hover requires valid 'node_id', numeric 'x'/'y', or 'clear': true"]
        }
        let ts = ProcessInfo.processInfo.systemUptime
        if let move = NSEvent.mouseEvent(
            with: .mouseMoved,
            location: pt,
            modifierFlags: [],
            timestamp: ts,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 0,
            pressure: 0
        ) {
            window.sendEvent(move)
        }
        var revealedHoverContainer = false
        if let root = window.contentView?.superview ?? window.contentView {
            let localPt = root.convert(pt, from: nil)
            if let hit = root.hitTest(localPt),
               let container = TspHoverRevealContainer.findContainer(containing: hit) {
                revealedHoverContainer = TspHoverRevealContainer.simulateHover(on: container)
            }
        }
        return [
            "ok": true,
            "window_point": ["x": Double(pt.x), "y": Double(pt.y)],
            "hover_revealed": revealedHoverContainer,
        ]
    }

    private func handleControlScroll(_ command: [String: Any]) -> [String: Any] {
        guard let controller = resolveWindowController(command) else {
            return ["ok": false, "error": "no matching window"]
        }
        let target = (command["target"] as? String) ?? "tsp"
        let dx = CGFloat((command["dx"] as? NSNumber)?.doubleValue ?? 0)
        let dy = CGFloat((command["dy"] as? NSNumber)?.doubleValue ?? 0)
        let toY = (command["to_y"] as? NSNumber).map { CGFloat($0.doubleValue) }
        let toTop = (command["to_top"] as? Bool) == true
        let toBottom = (command["to_bottom"] as? Bool) == true

        if target == "tsp" {
            guard let surface = resolveSurface(command, in: controller),
                  let tsp = surface.tspOverlayView else {
                return ["ok": false, "error": "no matching TSP view"]
            }
            tsp.scrollMain(dx: dx, dy: dy, toY: toY, toTop: toTop, toBottom: toBottom)
            return [
                "ok": true,
                "tsp": tsp.debugInspectionState,
            ]
        }

        guard let surface = resolveSurface(command, in: controller),
              let cSurface = surface.cSurface else {
            return ["ok": false, "error": "no matching pane"]
        }
        ghostty_surface_mouse_scroll(cSurface, Double(dx), Double(dy), 0)
        return ["ok": true]
    }

    private func handleControlDrag(_ command: [String: Any]) -> [String: Any] {
        guard let controller = resolveWindowController(command),
              let window = controller.window else {
            return ["ok": false, "error": "no matching window"]
        }
        guard let fromPt = resolveWindowPoint(
            command: command,
            xKey: "from_x",
            yKey: "from_y",
            controller: controller,
            window: window
        ),
        let toPt = resolveWindowPoint(
            command: command,
            xKey: "to_x",
            yKey: "to_y",
            controller: controller,
            window: window
        ) else {
            return ["ok": false, "error": "drag requires numeric 'from_x', 'from_y', 'to_x', 'to_y'"]
        }
        let steps = max(1, min(60, (command["steps"] as? NSNumber)?.intValue ?? 8))
        let mods = Self.parseModifierFlags(command)
        let ts = ProcessInfo.processInfo.systemUptime
        guard let down = NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: fromPt,
            modifierFlags: mods,
            timestamp: ts,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1.0
        ) else {
            return ["ok": false, "error": "failed to construct drag start NSEvent"]
        }
        window.sendEvent(down)
        for i in 1...steps {
            let t = CGFloat(i) / CGFloat(steps)
            let pt = NSPoint(
                x: fromPt.x + (toPt.x - fromPt.x) * t,
                y: fromPt.y + (toPt.y - fromPt.y) * t
            )
            if let drag = NSEvent.mouseEvent(
                with: .leftMouseDragged,
                location: pt,
                modifierFlags: mods,
                timestamp: ts + Double(i) * 0.01,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 0,
                clickCount: 1,
                pressure: 1.0
            ) {
                window.sendEvent(drag)
            }
        }
        if let up = NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: toPt,
            modifierFlags: mods,
            timestamp: ts + Double(steps + 1) * 0.01,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 0.0
        ) {
            window.sendEvent(up)
        }
        return ["ok": true]
    }

    private func handleControlReadTerminal(_ command: [String: Any]) -> [String: Any] {
        guard let controller = resolveWindowController(command),
              let surface = resolveSurface(command, in: controller) else {
            return ["ok": false, "error": "no matching pane"]
        }
        let scope = (command["scope"] as? String) ?? "viewport"
        guard let text = surface.readTerminalText(scope: scope) else {
            return ["ok": false, "error": "failed to read terminal text for scope '\(scope)'"]
        }
        return [
            "ok": true,
            "scope": scope,
            "pane_number": surface.paneNumber,
            "text": text,
            "grid": surface.terminalGridMetrics(),
        ]
    }

    private func handleControlViewTree(_ command: [String: Any]) -> [String: Any] {
        let target = (command["target"] as? String) ?? "content"
        let maxDepth = max(1, min(20, (command["max_depth"] as? NSNumber)?.intValue ?? 8))
        if target == "remote_access" {
            let view = RemoteAccessWindowController.contentForInspection(pairingCode: command["pairing_code"] as? String)
            return [
                "ok": true,
                "target": target,
                "tree": ViewTreeDumper.dump(view, maxDepth: maxDepth),
            ]
        }
        if target == "connect_panel" {
            guard let view = ensureConnectPanelController().window?.contentView else {
                return ["ok": false, "error": "connect_panel has no contentView"]
            }
            view.layoutSubtreeIfNeeded()
            return [
                "ok": true,
                "target": target,
                "tree": ViewTreeDumper.dump(view, maxDepth: maxDepth),
            ]
        }
        guard let controller = resolveWindowController(command),
              let window = controller.window else {
            return ["ok": false, "error": "no matching window"]
        }
        guard let rootView = resolveTargetView(target: target, command: command, controller: controller, window: window) else {
            return ["ok": false, "error": "unknown or missing target '\(target)'"]
        }
        return [
            "ok": true,
            "target": target,
            "tree": ViewTreeDumper.dump(rootView, maxDepth: maxDepth),
        ]
    }
}
