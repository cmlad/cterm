import Foundation

/// Unified per-pane agent attention state following Tern's `notifs.md` urgency hierarchy.
enum AgentAttentionState: Int, Comparable, Equatable, Sendable {
    case idle = 0
    case finished = 1
    case working = 2
    case failed = 3
    case waiting = 4

    static func < (lhs: AgentAttentionState, rhs: AgentAttentionState) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    var isAlert: Bool {
        switch self {
        case .waiting, .failed, .finished: return true
        case .idle, .working: return false
        }
    }

    /// Ordering used when picking which unread alert represents a tab or jump target.
    var alertUrgency: Int {
        switch self {
        case .waiting: return 3
        case .failed: return 2
        case .finished: return 1
        case .working, .idle: return 0
        }
    }
}

enum AgentBlockerKind: String, Equatable, Sendable {
    case permission
    case question
    case auth
}

struct Osc7501Report: Equatable, Sendable {
    enum State: String, Equatable, Sendable {
        case idle
        case working
        case done
        case blocked
        case error
        case clear
    }

    let state: State
    let id: String
    let kind: AgentBlockerKind?
    let progress: Int?
    let app: String?
    let title: String?
    let msg: String?

    static func parse(_ data: Data) -> Osc7501Report? {
        guard !data.isEmpty, data.count <= 4096,
              let raw = String(data: data, encoding: .utf8) else {
            return nil
        }

        var pairs: [String: String] = [:]
        for part in raw.split(separator: ":", omittingEmptySubsequences: true) {
            guard let eq = part.firstIndex(of: "=") else { continue }
            let key = String(part[..<eq])
            let val = String(part[part.index(after: eq)...])
            guard !key.isEmpty, key.utf8.count <= 16 else { continue }
            // Per OSC 7501 spec, last value wins on duplicate keys.
            pairs[key] = val
        }

        guard let stateRaw = pairs["state"], let state = State(rawValue: stateRaw) else {
            return nil
        }

        let id = pairs["id"] ?? ""
        if id.utf8.count > 128 { return nil }

        let kind: AgentBlockerKind? = if state == .blocked, let k = pairs["kind"] {
            AgentBlockerKind(rawValue: k)
        } else {
            nil
        }

        let progress: Int? = if (state == .working || state == .blocked),
                                let pRaw = pairs["progress"],
                                let p = Int(pRaw),
                                (0...100).contains(p) {
            p
        } else {
            nil
        }

        let app: String? = if let a = pairs["app"], !a.isEmpty, a.utf8.count <= 32 {
            a
        } else {
            nil
        }

        let title = pairs["title"].flatMap { Self.decodeBase64Text($0, maxDecodedBytes: 192) }
        let msg = pairs["msg"].flatMap { Self.decodeBase64Text($0, maxDecodedBytes: 2048) }

        return Osc7501Report(
            state: state,
            id: id,
            kind: kind,
            progress: progress,
            app: app,
            title: title,
            msg: msg
        )
    }

    private static func decodeBase64Text(_ encoded: String, maxDecodedBytes: Int) -> String? {
        guard !encoded.isEmpty else { return nil }
        var padded = encoded
        let rem = padded.count % 4
        if rem != 0 {
            padded += String(repeating: "=", count: 4 - rem)
        }
        guard let decoded = Data(base64Encoded: padded),
              decoded.count <= maxDecodedBytes,
              let text = String(data: decoded, encoding: .utf8) else {
            return nil
        }
        let cleaned = text.unicodeScalars.filter { scalar in
            let v = scalar.value
            return v >= 0x20 && v != 0x7F && !(v >= 0x80 && v <= 0x9F)
        }
        let result = String(String.UnicodeScalarView(cleaned)).trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? nil : result
    }
}

struct AgentStatusRecord: Equatable, Sendable {
    let id: String
    let state: AgentAttentionState
    let blocker: AgentBlockerKind?
    let progress: Int?
    let app: String?
    let title: String?
    let msg: String?
    let seq: UInt64
}

struct AgentAlert: Equatable, Sendable {
    let state: AgentAttentionState
    let title: String
    let body: String
    let blocker: AgentBlockerKind?
}

struct AgentTransition: Equatable, Sendable {
    let state: AgentAttentionState
    let entered: Bool
    let alert: AgentAlert?
    let alertCleared: Bool
}

struct AgentPromptHint: Equatable, Sendable {
    let title: String?
    let body: String?
}

/// Per-pane state machine combining:
/// 1. OSC 7501 Program Status Protocol (primary, hierarchical up to 64 records)
/// 2. OSC 9;4 progress reports (fallback until first OSC 7501 report in current command)
/// 3. OSC 9 / 99 / 777 desktop notifications (fallback when OSC 7501 has not reported)
/// 4. Live TSP DOM prompt enrichment (`status == "ask"`, `omp.overlay.*`)
@MainActor
final class AgentAttentionTracker {
    static let maxRecords = 64

    private var records: [String: AgentStatusRecord] = [:]
    private var seqClock: UInt64 = 0
    private var lastSelectedId: String?
    private var lastSelectedState: AgentAttentionState = .idle

    private(set) var hasOsc7501Reported = false
    private(set) var noticeWaiting = false
    private(set) var currentState: AgentAttentionState = .idle
    private(set) var unreadAlert: AgentAlert?

    func handleOsc7501(
        _ data: Data,
        tspPromptHint: AgentPromptHint? = nil,
        fallbackTitle: String
    ) -> AgentTransition? {
        guard let report = Osc7501Report.parse(data) else { return nil }
        hasOsc7501Reported = true
        noticeWaiting = false

        if report.state == .clear {
            if report.id.isEmpty {
                records.removeAll()
            } else {
                let prefix = report.id + "/"
                records = records.filter { key, _ in
                    key != report.id && !key.hasPrefix(prefix)
                }
            }
        } else {
            let mapped = Self.mapOsc7501State(report.state)
            seqClock &+= 1
            let rec = AgentStatusRecord(
                id: report.id,
                state: mapped,
                blocker: report.kind,
                progress: report.progress,
                app: report.app,
                title: report.title,
                msg: report.msg,
                seq: seqClock
            )
            records[report.id] = rec
            evictIfNeeded()
        }

        return settleFromRecords(tspPromptHint: tspPromptHint, fallbackTitle: fallbackTitle)
    }

    func handleProgressReport(
        _ state: PaneProgressState,
        fallbackTitle: String
    ) -> AgentTransition? {
        // Once a program reports OSC 7501, ignore OSC 9;4 fallback until next prompt/reset.
        guard !hasOsc7501Reported else { return nil }
        noticeWaiting = false

        switch state {
        case .hidden:
            records.removeValue(forKey: "")
        case .set(let pct):
            seqClock &+= 1
            records[""] = AgentStatusRecord(
                id: "", state: .working, blocker: nil, progress: pct,
                app: nil, title: nil, msg: nil, seq: seqClock
            )
        case .indeterminate:
            seqClock &+= 1
            records[""] = AgentStatusRecord(
                id: "", state: .working, blocker: nil, progress: nil,
                app: nil, title: nil, msg: nil, seq: seqClock
            )
        case .pause(let pct):
            seqClock &+= 1
            records[""] = AgentStatusRecord(
                id: "", state: .waiting, blocker: nil, progress: pct,
                app: nil, title: nil, msg: nil, seq: seqClock
            )
        case .error(let pct):
            seqClock &+= 1
            records[""] = AgentStatusRecord(
                id: "", state: .failed, blocker: nil, progress: pct,
                app: nil, title: nil, msg: nil, seq: seqClock
            )
        }

        return settleFromRecords(tspPromptHint: nil, fallbackTitle: fallbackTitle)
    }

    func handleDesktopNotification(
        title: String,
        body: String,
        fallbackTitle: String
    ) -> AgentTransition? {
        // Strict deduplication against OSC 7501 (notifs.md §2.4).
        guard !hasOsc7501Reported else { return nil }

        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveTitle = trimmedTitle.isEmpty ? fallbackTitle : trimmedTitle
        let effectiveBody = trimmedBody.isEmpty ? "Needs input" : trimmedBody

        let wasWaiting = noticeWaiting && currentState == .waiting
        noticeWaiting = true
        currentState = .waiting
        let alert = AgentAlert(
            state: .waiting,
            title: effectiveTitle,
            body: effectiveBody,
            blocker: nil
        )
        return AgentTransition(
            state: .waiting,
            entered: !wasWaiting,
            alert: alert,
            alertCleared: false
        )
    }

    func recordUnreadAlert(_ alert: AgentAlert) {
        unreadAlert = alert
    }

    func refreshUnreadMetadata(title: String, body: String) {
        guard let existing = unreadAlert else { return }
        unreadAlert = AgentAlert(
            state: existing.state,
            title: title,
            body: body,
            blocker: existing.blocker
        )
    }

    @discardableResult
    func markRead() -> Bool {
        guard unreadAlert != nil else { return false }
        unreadAlert = nil
        return true
    }

    /// User sent input (keyboard / paste / TSP edit or action) to this pane.
    /// Clears notification-driven waiting state and any unread alert immediately.
    @discardableResult
    func handleUserInput() -> Bool {
        var changed = false
        if noticeWaiting {
            noticeWaiting = false
            if records.isEmpty {
                currentState = .idle
            } else {
                currentState = currentRecord()?.state ?? .idle
            }
            changed = true
        }
        if unreadAlert != nil {
            unreadAlert = nil
            changed = true
        }
        return changed
    }

    /// OSC 133;A shell prompt return or child process exit:
    /// drops `idle`, `working`, and `waiting` records while preserving `finished` and `failed`.
    @discardableResult
    func handlePromptStartOrProcessExit(resetOsc7501Flag: Bool) -> Bool {
        let hadWaitingNotice = noticeWaiting
        let prevState = currentState
        noticeWaiting = false
        if resetOsc7501Flag {
            hasOsc7501Reported = false
        }
        records = records.filter { _, rec in
            rec.state == .finished || rec.state == .failed
        }
        let selected = currentRecord()
        let nextState = selected?.state ?? .idle
        let nextId = selected?.id
        currentState = nextState
        lastSelectedId = nextId
        lastSelectedState = nextState
        if unreadAlert?.state == .waiting {
            unreadAlert = nil
        }
        return hadWaitingNotice || prevState != nextState
    }

    @discardableResult
    func handleFullReset() -> Bool {
        let changed = !records.isEmpty || noticeWaiting || unreadAlert != nil || currentState != .idle || hasOsc7501Reported
        records.removeAll()
        noticeWaiting = false
        hasOsc7501Reported = false
        unreadAlert = nil
        currentState = .idle
        lastSelectedId = nil
        lastSelectedState = .idle
        return changed
    }

    func currentRecord() -> AgentStatusRecord? {
        records.values.max { a, b in
            if a.state != b.state {
                return a.state < b.state
            }
            return a.seq < b.seq
        }
    }

    /// Extract concise prompt context from a live TSP document when an agent is blocked/waiting.
    static func extractTspPromptHint(from doc: TspDocument?) -> AgentPromptHint? {
        guard let doc else { return nil }

        // 1. Check modal overlays in `layer` first (`omp.overlay.permission`, `ask`, `planReview`).
        if let layer = doc.layerNode {
            for childId in layer.children.reversed() {
                guard let node = doc.node(childId), !node.isHidden else { continue }
                let role = node.role ?? ""
                let nodeTitle = node.props["title"]?.stringValue
                if role == "omp.overlay.permission" {
                    let body = firstTextDescendant(of: node, in: doc) ?? "Permission requested"
                    return AgentPromptHint(title: nodeTitle ?? "Permission required", body: body)
                } else if role == "omp.overlay.ask" {
                    let body = firstTextDescendant(of: node, in: doc) ?? "Question waiting for your answer"
                    return AgentPromptHint(title: nodeTitle ?? "Needs your answer", body: body)
                } else if role == "omp.overlay.planReview" {
                    let body = firstTextDescendant(of: node, in: doc) ?? "Plan ready for review"
                    return AgentPromptHint(title: nodeTitle ?? "Plan review", body: body)
                }
            }
        }

        // 2. Check for any inline tool approval node (`status == "ask"`).
        if let main = doc.mainNode {
            for childId in main.children.reversed() {
                if let askNode = findAskNode(startingAt: childId, in: doc) {
                    let title = askNode.props["title"]?.stringValue ?? askNode.props["name"]?.stringValue ?? "Tool approval"
                    let target = askNode.props["target"]?.stringValue ?? askNode.props["detail"]?.stringValue
                    return AgentPromptHint(title: title, body: target ?? "Waiting for approval")
                }
            }
        }

        return nil
    }

    // MARK: - Private Helpers

    private func settleFromRecords(
        tspPromptHint: AgentPromptHint?,
        fallbackTitle: String
    ) -> AgentTransition {
        let selected = currentRecord()
        let nextId = selected?.id
        let nextState = selected?.state ?? .idle

        let entered = (nextId != lastSelectedId) || (nextState != lastSelectedState)
        let wasAlert = lastSelectedState.isAlert || unreadAlert != nil
        lastSelectedId = nextId
        lastSelectedState = nextState
        currentState = nextState

        if !nextState.isAlert {
            let cleared = wasAlert
            unreadAlert = nil
            return AgentTransition(state: nextState, entered: entered, alert: nil, alertCleared: cleared)
        }

        let alert = buildAlert(for: selected, tspPromptHint: tspPromptHint, fallbackTitle: fallbackTitle)
        if !entered {
            // Metadata-only update: refresh existing unread alert text without re-triggering OS banners.
            refreshUnreadMetadata(title: alert.title, body: alert.body)
        }
        return AgentTransition(
            state: nextState,
            entered: entered,
            alert: entered ? alert : nil,
            alertCleared: false
        )
    }

    private func buildAlert(
        for record: AgentStatusRecord?,
        tspPromptHint: AgentPromptHint?,
        fallbackTitle: String
    ) -> AgentAlert {
        let state = record?.state ?? .idle
        let blocker = record?.blocker

        let title: String
        if let recTitle = record?.title, !recTitle.isEmpty {
            title = recTitle
        } else if state == .waiting, let hintTitle = tspPromptHint?.title, !hintTitle.isEmpty {
            title = "\(fallbackTitle) — \(hintTitle)"
        } else if let app = record?.app, !app.isEmpty, !fallbackTitle.lowercased().contains(app.lowercased()) {
            title = "\(app) — \(fallbackTitle)"
        } else {
            title = fallbackTitle
        }

        let body: String
        if let recMsg = record?.msg, !recMsg.isEmpty {
            body = recMsg
        } else if state == .waiting, let hintBody = tspPromptHint?.body, !hintBody.isEmpty {
            body = hintBody
        } else {
            switch state {
            case .waiting:
                switch blocker {
                case .permission: body = "Waiting for permission"
                case .question: body = "Waiting for your answer"
                case .auth: body = "Authentication required"
                case nil: body = "Needs input"
                }
            case .finished:
                body = "Done"
            case .failed:
                body = "Error"
            case .working:
                body = "Working"
            case .idle:
                body = ""
            }
        }

        return AgentAlert(state: state, title: title, body: body, blocker: blocker)
    }

    private func evictIfNeeded() {
        while records.count > Self.maxRecords {
            if let oldest = records.min(by: { $0.value.seq < $1.value.seq })?.key {
                records.removeValue(forKey: oldest)
            } else {
                break
            }
        }
    }

    private static func mapOsc7501State(_ state: Osc7501Report.State) -> AgentAttentionState {
        switch state {
        case .idle, .clear: return .idle
        case .working: return .working
        case .done: return .finished
        case .blocked: return .waiting
        case .error: return .failed
        }
    }

    private static func findAskNode(startingAt id: String, in doc: TspDocument) -> TspNode? {
        guard let node = doc.node(id), !node.isHidden else { return nil }
        if node.props["status"]?.stringValue == "ask" {
            return node
        }
        for cid in node.children.reversed() {
            if let found = findAskNode(startingAt: cid, in: doc) {
                return found
            }
        }
        return nil
    }

    private static func firstTextDescendant(of node: TspNode, in doc: TspDocument) -> String? {
        if let text = node.props["text"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
           !text.isEmpty {
            return String(text.prefix(160))
        }
        if let spans = node.props["spans"]?.arrayValue {
            let joined = spans.compactMap { $0["t"]?.stringValue }.joined()
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty {
                return String(joined.prefix(160))
            }
        }
        for cid in node.children {
            guard let child = doc.node(cid), !child.isHidden else { continue }
            if let found = firstTextDescendant(of: child, in: doc) {
                return found
            }
        }
        return nil
    }
}
