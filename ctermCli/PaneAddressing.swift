import Foundation

nonisolated enum PaneAddressError: LocalizedError {
    case missingSelfEnvironment
    case noActiveWorkspace
    case paneNotFound(String)
    case tabNotFound(String)
    case ambiguousPane(query: String, candidates: [(MuxPaneID, String)])
    case ambiguousTab(query: String, candidates: [(MuxTabID, String)])

    var errorDescription: String? {
        switch self {
        case .missingSelfEnvironment:
            return "@self requires CTERM_PANE_ID or CTERM_PANE to be set (run inside a cterm pane or pass an explicit pane ID)."
        case .noActiveWorkspace:
            return "No active window or pane exists in the multiplexer."
        case .paneNotFound(let selector):
            return "No pane matching '\(selector)'. Run 'cterm ls' to list panes."
        case .tabNotFound(let selector):
            return "No tab matching '\(selector)'. Run 'cterm ls' to list tabs."
        case .ambiguousPane(let query, let candidates):
            let list = candidates.map { id, label in
                let short = String(id.rawValue.uuidString.prefix(8)).lowercased()
                return label.isEmpty ? short : "\(short) (\(label))"
            }.joined(separator: ", ")
            return "Ambiguous pane selector '\(query)'; matches: \(list)"
        case .ambiguousTab(let query, let candidates):
            let list = candidates.map { id, label in
                let short = String(id.rawValue.uuidString.prefix(8)).lowercased()
                return label.isEmpty ? short : "\(short) (\(label))"
            }.joined(separator: ", ")
            return "Ambiguous tab selector '\(query)'; matches: \(list)"
        }
    }
}

nonisolated enum PaneAddressResolver {
    private static func standardWindows(in manifest: MuxWorkspaceManifest) -> [MuxWindowManifest] {
        manifest.windows.filter { $0.isQuickOmp != true }
    }

    private static func paneEntries(
        manifest: MuxWorkspaceManifest,
        panes: [MuxPaneSummary]
    ) -> [(window: MuxWindowManifest, tab: MuxTabManifest, paneID: MuxPaneID, summary: MuxPaneSummary?)] {
        let byID = Dictionary(uniqueKeysWithValues: panes.map { ($0.paneID, $0) })
        var result: [(MuxWindowManifest, MuxTabManifest, MuxPaneID, MuxPaneSummary?)] = []
        for window in standardWindows(in: manifest) {
            for tab in window.tabs {
                for paneID in tab.root.paneIDs {
                    result.append((window, tab, paneID, byID[paneID]))
                }
            }
        }
        return result
    }

    static func selfPaneID(environment: [String: String] = ProcessInfo.processInfo.environment) -> MuxPaneID? {
        for key in ["CTERM_PANE_ID", "CTERM_PANE"] {
            if let raw = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !raw.isEmpty,
               let uuid = UUID(uuidString: raw) {
                return MuxPaneID(rawValue: uuid)
            }
        }
        return nil
    }

    static func defaultWindowID(
        manifest: MuxWorkspaceManifest,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> MuxWindowID? {
        let windows = standardWindows(in: manifest)
        if let selfID = selfPaneID(environment: environment),
           let window = windows.first(where: { $0.tabs.contains(where: { $0.root.paneIDs.contains(selfID) }) }) {
            return window.id
        }
        if let activeID = manifest.effectiveActiveWindowID,
           windows.contains(where: { $0.id == activeID }) {
            return activeID
        }
        return windows.first?.id
    }

    static func resolvePane(
        _ selector: String,
        manifest: MuxWorkspaceManifest,
        panes: [MuxPaneSummary],
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> MuxPaneID {
        let trimmed = selector.trimmingCharacters(in: .whitespacesAndNewlines)
        let entries = paneEntries(manifest: manifest, panes: panes)

        if trimmed == "@self" {
            guard let id = selfPaneID(environment: environment) else {
                throw PaneAddressError.missingSelfEnvironment
            }
            guard entries.contains(where: { $0.paneID == id }) else {
                throw PaneAddressError.paneNotFound(trimmed)
            }
            return id
        }

        if trimmed == "@focused" {
            let windows = standardWindows(in: manifest)
            let activeWindow: MuxWindowManifest?
            if let activeID = manifest.effectiveActiveWindowID {
                activeWindow = windows.first(where: { $0.id == activeID }) ?? windows.first
            } else {
                activeWindow = windows.first
            }
            guard let window = activeWindow,
                  let tab = window.tabs.first(where: { $0.id == window.selectedTabID }) ?? window.tabs.first else {
                throw PaneAddressError.noActiveWorkspace
            }
            return tab.focusedPaneID
        }

        if let uuid = UUID(uuidString: trimmed) {
            let id = MuxPaneID(rawValue: uuid)
            guard entries.contains(where: { $0.paneID == id }) else {
                throw PaneAddressError.paneNotFound(trimmed)
            }
            return id
        }

        let lower = trimmed.lowercased()
        let compactHex = lower.replacingOccurrences(of: "-", with: "")
        if compactHex.count >= 4, isHex(compactHex) {
            let matches = entries.filter { entry in
                let full = entry.paneID.rawValue.uuidString.lowercased()
                let stripped = full.replacingOccurrences(of: "-", with: "")
                return full.hasPrefix(lower) || stripped.hasPrefix(compactHex)
            }
            if matches.count == 1 { return matches[0].paneID }
            if matches.count > 1 {
                throw PaneAddressError.ambiguousPane(
                    query: trimmed,
                    candidates: matches.map { ($0.paneID, $0.tab.customTitle ?? $0.summary?.title ?? "") }
                )
            }
        }

        // Exact case-insensitive tab custom title.
        var matchingTabs: [MuxTabManifest] = []
        for window in standardWindows(in: manifest) {
            for tab in window.tabs {
                if let customTitle = tab.customTitle, customTitle.lowercased() == lower {
                    matchingTabs.append(tab)
                }
            }
        }
        if matchingTabs.count == 1 {
            return matchingTabs[0].focusedPaneID
        }
        if matchingTabs.count > 1 {
            throw PaneAddressError.ambiguousPane(
                query: trimmed,
                candidates: matchingTabs.map { ($0.focusedPaneID, $0.customTitle ?? "") }
            )
        }

        throw PaneAddressError.paneNotFound(trimmed)
    }

    static func resolveTab(
        _ selector: String,
        manifest: MuxWorkspaceManifest,
        panes: [MuxPaneSummary],
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> (windowID: MuxWindowID, tab: MuxTabManifest) {
        let trimmed = selector.trimmingCharacters(in: .whitespacesAndNewlines)
        let windows = standardWindows(in: manifest)

        if trimmed == "@self" {
            let paneID = try resolvePane("@self", manifest: manifest, panes: panes, environment: environment)
            for window in windows {
                if let tab = window.tabs.first(where: { $0.root.paneIDs.contains(paneID) }) {
                    return (window.id, tab)
                }
            }
            throw PaneAddressError.tabNotFound(trimmed)
        }

        if trimmed == "@focused" {
            let activeWindow = manifest.effectiveActiveWindowID.flatMap { id in
                windows.first(where: { $0.id == id })
            } ?? windows.first
            guard let window = activeWindow,
                  let tab = window.tabs.first(where: { $0.id == window.selectedTabID }) ?? window.tabs.first else {
                throw PaneAddressError.noActiveWorkspace
            }
            return (window.id, tab)
        }

        if let uuid = UUID(uuidString: trimmed) {
            let tabID = MuxTabID(rawValue: uuid)
            for window in windows {
                if let tab = window.tabs.first(where: { $0.id == tabID }) {
                    return (window.id, tab)
                }
            }
            let paneID = MuxPaneID(rawValue: uuid)
            for window in windows {
                if let tab = window.tabs.first(where: { $0.root.paneIDs.contains(paneID) }) {
                    return (window.id, tab)
                }
            }
            throw PaneAddressError.tabNotFound(trimmed)
        }

        let lower = trimmed.lowercased()
        let compactHex = lower.replacingOccurrences(of: "-", with: "")
        if compactHex.count >= 4, isHex(compactHex) {
            var tabMatches: [(MuxWindowID, MuxTabManifest)] = []
            for window in windows {
                for tab in window.tabs {
                    let full = tab.id.rawValue.uuidString.lowercased()
                    let stripped = full.replacingOccurrences(of: "-", with: "")
                    if full.hasPrefix(lower) || stripped.hasPrefix(compactHex) {
                        tabMatches.append((window.id, tab))
                    }
                }
            }
            if tabMatches.count == 1 { return tabMatches[0] }
            if tabMatches.count > 1 {
                throw PaneAddressError.ambiguousTab(
                    query: trimmed,
                    candidates: tabMatches.map { ($0.1.id, $0.1.customTitle ?? "") }
                )
            }

            // Fall back to pane prefix resolving to its owning tab.
            if let paneID = try? resolvePane(trimmed, manifest: manifest, panes: panes, environment: environment) {
                for window in windows {
                    if let tab = window.tabs.first(where: { $0.root.paneIDs.contains(paneID) }) {
                        return (window.id, tab)
                    }
                }
            }
        }

        var titleMatches: [(MuxWindowID, MuxTabManifest)] = []
        for window in windows {
            for tab in window.tabs {
                if let customTitle = tab.customTitle, customTitle.lowercased() == lower {
                    titleMatches.append((window.id, tab))
                }
            }
        }
        if titleMatches.count == 1 { return titleMatches[0] }
        if titleMatches.count > 1 {
            throw PaneAddressError.ambiguousTab(
                query: trimmed,
                candidates: titleMatches.map { ($0.1.id, $0.1.customTitle ?? "") }
            )
        }

        throw PaneAddressError.tabNotFound(trimmed)
    }

    private static func isHex(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy { byte in
            (byte >= 48 && byte <= 57) || (byte >= 97 && byte <= 102) || (byte >= 65 && byte <= 70)
        }
    }
}
