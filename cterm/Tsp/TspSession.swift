import CryptoKit
import Foundation

/// Capabilities advertised in TSP `hello` replies (§3.2–§3.3).
nonisolated enum TspCapabilities {
    static let termName = "cterm"
    static let termVersion = "0.1.0"
    static let credits = 2
    static let apc = TspWire.advertisedApcBytes

    static let supportedKinds: [String] = [
        // Layout
        "col", "row", "card", "section", "rule", "spacer", "scroll", "empty",
        // Text & Code
        "text", "md", "code", "diff", "ansi", "rows",
        // Data & Media
        "kv", "stats", "table", "badge", "kbd", "icon", "image",
        // Lists & Nav
        "list", "item", "tabs", "picker",
        // Progress & Motion
        "spinner", "shimmer", "elapsed", "progress", "meter", "effort",
        // Inputs & Controls
        "editor", "input", "button", "buttons",
        // Chrome & Overlays
        "status", "seg", "toast", "overlay",
        // Agent & Chat
        "tool", "checklist",
    ]

    static let supportedKindsSet: Set<String> = Set(supportedKinds)

    static let supportedFeatures: [String] = [
        "blobs",
        "dock",
        "settle",
        "scroll",
        "font",
    ]

    nonisolated static func makeHelloReplyPayload(
        cols: Int,
        cellW: Double,
        cellH: Double,
        dark: Bool,
        hour12: Bool
    ) -> [String: TspValue] {
        [
            "r": .string("hello"),
            "v": .number(1),
            "term": .string(termName),
            "ver": .string(termVersion),
            "kinds": .array(supportedKinds.map { .string($0) }),
            "features": .array(supportedFeatures.map { .string($0) }),
            "apc": .number(Double(apc)),
            "credits": .number(Double(credits)),
            "cols": .number(Double(max(1, cols))),
            "cell": .object([
                "w": .number(max(1, cellW.rounded())),
                "h": .number(max(1, cellH.rounded())),
            ]),
            "dark": .bool(dark),
            "hour12": .bool(hour12),
        ]
    }

    /// Synchronous IO-thread fast path for `q;hello` (§3.2).
    /// Returns the wire-encoded `ESC _ tsp;r;... ESC \` bytes to enqueue BEFORE DA1,
    /// or `nil` if the APC is not a v1 `hello` query.
    nonisolated static func synchronousHelloReply(
        afterTspSemi data: Data,
        cols: Int,
        cellW: Double,
        cellH: Double,
        dark: Bool = true,
        hour12: Bool = false
    ) -> Data? {
        // Fast prefix check before allocating/parsing.
        guard data.count >= 2, data[data.startIndex] == 0x71 /* 'q' */,
              data[data.index(after: data.startIndex)] == 0x3B /* ';' */ else {
            return nil
        }
        guard let msg = TspWire.split(data),
              msg.verb == "q",
              msg.param("c") == nil,
              let parsed = try? TspValue.parseJSON(msg.body),
              parsed["q"]?.stringValue == "hello",
              let versions = parsed["v"]?.arrayValue,
              versions.contains(where: { $0.intValue == 1 }) else {
            return nil
        }
        let payload = makeHelloReplyPayload(
            cols: cols,
            cellW: cellW,
            cellH: cellH,
            dark: dark,
            hour12: hour12
        )
        return TspWire.encode(verb: "r", payload: payload)
    }

    nonisolated static func systemUses12HourClock() -> Bool {
        let format = DateFormatter.dateFormat(fromTemplate: "j", options: 0, locale: .current) ?? ""
        return format.contains("a")
    }
}

enum TspSurfaceMode: String, Sendable {
    case inline
    case screen
}

/// Live or retained TSP surface instance inside a pane (§4).
final class TspSurface {
    let id: String
    let mode: TspSurfaceMode
    var title: String?
    var role: String?
    var listen: Bool
    var closable: Bool
    var chat: Bool
    var font: String
    let document: TspDocument

    var highestAppliedSeq: Int?
    var lastAckedSeq: Int?
    var lastReportedCols: Int?
    var lastReportedCellW: Double?
    var lastReportedCellH: Double?

    init(
        id: String,
        mode: TspSurfaceMode,
        title: String?,
        role: String?,
        listen: Bool,
        closable: Bool,
        chat: Bool,
        font: String,
        nowMs: Double
    ) {
        self.id = id
        self.mode = mode
        self.title = title
        self.role = role
        self.listen = listen
        self.closable = closable
        self.chat = chat
        self.font = font
        self.document = TspDocument(surfaceId: id, nowMs: nowMs)
    }
}

/// Per-pane TSP protocol state machine (§3–§7).
@MainActor
final class TspSession {
    enum ProgramState: Equatable {
        case none
        case live(app: String?, version: String?, features: Set<String>)
        case quiet
    }

    static let retentionBudgetBytes = 64 * 1024 * 1024

    private let reassembler = TspReassembler()
    private let writePty: (Data) -> Void
    private let replyToHelloOnMainActor: Bool
    private let nowMsProvider: () -> Double

    private(set) var programState: ProgramState = .none
    private(set) var inlineSurface: TspSurface?
    private(set) var screenSurface: TspSurface?
    private(set) var isVisible: Bool = true
    private(set) var isDark: Bool = true
    private(set) var currentCols: Int = 80
    private(set) var currentCellW: Double = 8
    private(set) var currentCellH: Double = 16

    /// Local view-only fold overrides keyed by sibling `key` or node `id` (§7.3).
    private(set) var localFoldOverrides: [String: Bool] = [:]
    private(set) var localFoldVersion: UInt64 = 0
    /// Monotonic counter incremented whenever a binary blob (`b` verb) is stored (§6.2).
    private(set) var blobVersion: UInt64 = 0
    private struct StoredBlob {
        let data: Data
        let mime: String
        var seq: UInt64
    }
    private static let maxSingleBlobBytes = 16 * 1024 * 1024
    private static let maxTotalBlobBytes = 256 * 1024 * 1024
    private var blobs: [String: StoredBlob] = [:]
    private var totalBlobBytes: Int = 0
    private var blobSeq: UInt64 = 0
    /// Called whenever surface presence, visibility, title, or document content changes.
    var onUpdate: (() -> Void)?
    /// Called when a listening surface sets an initial title (or clears on teardown).
    var onTitleChange: ((String?) -> Void)?
    /// Called when the user interacts with a TSP surface (edit, action, select, activate, undo).
    var onUserInteraction: (() -> Void)?

    init(
        replyToHelloOnMainActor: Bool = false,
        nowMsProvider: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime * 1000 },
        writePty: @escaping (Data) -> Void
    ) {
        self.replyToHelloOnMainActor = replyToHelloOnMainActor
        self.nowMsProvider = nowMsProvider
        self.writePty = writePty
    }

    /// Topmost live, non-suspended surface that should currently own the pane.
    var activeSurface: TspSurface? {
        if let screen = screenSurface, !screen.document.suspended {
            return screen
        }
        if let inline = inlineSurface, !inline.document.suspended {
            return inline
        }
        return nil
    }

    var hasLiveSurface: Bool {
        screenSurface != nil || inlineSurface != nil
    }

    var programAppName: String? {
        if case let .live(app, _, _) = programState { return app }
        return nil
    }

    private var canSendDirectReply: Bool {
        switch programState {
        case .live:
            return true
        case .none, .quiet:
            return false
        }
    }

    private var hasListeningSurface: Bool {
        if let s = screenSurface, s.listen { return true }
        if let s = inlineSurface, s.listen { return true }
        return false
    }

    private func openSurface(id: String) -> TspSurface? {
        if let s = screenSurface, s.id == id { return s }
        if let s = inlineSurface, s.id == id { return s }
        return nil
    }

    // MARK: - Inbound APC & Lifecycle

    func handleApcPayload(_ afterTspSemi: Data) {
        guard let split = TspWire.split(afterTspSemi) else { return }
        let out = reassembler.feed(split)
        if let err = out.errorMessage {
            emitError(sf: nil, seq: nil, op: nil, msg: err)
        }
        guard let msg = out.completeMessage else { return }
        dispatchMessage(msg)
    }

    /// `OSC 133;A` shell prompt return (§4.4): discard inline & screen, reset reassembler, clear program_state.
    func handlePromptStart() {
        teardownAll()
    }

    /// `ESC c` RIS full reset (§4.4).
    func handleFullReset() {
        teardownAll()
    }

    /// Child process exited (§4.4).
    func handleProcessExit() {
        teardownAll()
    }

    private func teardownAll() {
        let hadSurface = hasLiveSurface
        reassembler.reset()
        screenSurface = nil
        inlineSurface = nil
        programState = .none
        localFoldOverrides.removeAll()
        blobs.removeAll()
        totalBlobBytes = 0
        blobVersion &+= 1
        if hadSurface {
            onTitleChange?(nil)
            onUpdate?()
        }
    }

    /// Look up a content-addressed binary blob by 64-char SHA-256 hex ID (memory first, then `$TERN_BLOB_DIR`).
    func blobData(for id: String) -> Data? {
        let normalized = id.lowercased()
        if var hit = blobs[normalized] {
            blobSeq &+= 1
            hit.seq = blobSeq
            blobs[normalized] = hit
            return hit.data
        }
        guard normalized.count == 64,
              normalized.allSatisfy({ ($0 >= "0" && $0 <= "9") || ($0 >= "a" && $0 <= "f") }),
              let dir = ProcessInfo.processInfo.environment["TERN_BLOB_DIR"],
              !dir.isEmpty else {
            return nil
        }
        let path = (dir as NSString).appendingPathComponent(normalized)
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              data.count <= Self.maxSingleBlobBytes,
              Self.sha256Hex(data) == normalized else {
            return nil
        }
        storeBlob(id: normalized, data: data, mime: "application/octet-stream")
        return data
    }

    // MARK: - Geometry, Visibility, Theme & Frame Ack

    func updateGeometry(cols: Int, cellW: Double, cellH: Double) {
        let safeCols = max(1, cols)
        let safeW = max(1, cellW.rounded())
        let safeH = max(1, cellH.rounded())
        currentCols = safeCols
        currentCellW = safeW
        currentCellH = safeH

        if let surface = activeSurface {
            emitResizeIfNeeded(for: surface)
        }
    }

    func setVisible(_ visible: Bool) {
        guard isVisible != visible else { return }
        isVisible = visible
        for surface in [inlineSurface, screenSurface].compactMap({ $0 }) {
            guard surface.listen, canSendDirectReply else { continue }
            emitEvent(sf: surface.id, ev: "visible", fields: ["visible": .bool(visible)])
            if !visible {
                flushAck(for: surface)
            }
        }
    }

    func setDarkMode(_ dark: Bool) {
        guard isDark != dark else { return }
        isDark = dark
        guard hasListeningSurface, canSendDirectReply else { return }
        emitEvent(sf: nil, ev: "theme", fields: ["dark": .bool(dark)])
    }

    /// Called by `TspSurfaceView` once per rendered display frame (§6.1).
    func didDrawFrame(cols: Int? = nil, cellW: Double? = nil, cellH: Double? = nil) {
        if let cols { currentCols = max(1, cols) }
        if let cellW { currentCellW = max(1, cellW.rounded()) }
        if let cellH { currentCellH = max(1, cellH.rounded()) }

        guard let surface = activeSurface else { return }
        emitResizeIfNeeded(for: surface)
        flushAck(for: surface)
    }

    private func emitResizeIfNeeded(for surface: TspSurface) {
        guard surface.listen, canSendDirectReply else { return }
        let changed = surface.lastReportedCols != currentCols
            || surface.lastReportedCellW != currentCellW
            || surface.lastReportedCellH != currentCellH
        guard changed else { return }
        surface.lastReportedCols = currentCols
        surface.lastReportedCellW = currentCellW
        surface.lastReportedCellH = currentCellH
        emitEvent(sf: surface.id, ev: "resize", fields: [
            "cols": .number(Double(currentCols)),
            "cell": .object([
                "w": .number(currentCellW),
                "h": .number(currentCellH),
            ]),
            "visible": .bool(isVisible),
        ])
    }

    private func flushAck(for surface: TspSurface) {
        guard surface.listen, canSendDirectReply,
              let highest = surface.highestAppliedSeq,
              surface.lastAckedSeq != highest else { return }
        surface.lastAckedSeq = highest
        emitEvent(sf: surface.id, ev: "ack", fields: ["s": .number(Double(highest))])
    }

    // MARK: - Chat Paging (§7.1)

    var supportsNativeEdit: Bool {
        if case let .live(_, _, features) = programState {
            return features.contains("edit")
        }
        return false
    }

    var supportsNativeUndo: Bool {
        if case let .live(_, _, features) = programState {
            return features.contains("undo")
        }
        return false
    }

    var hasCaretAnchoredOverlay: Bool {
        guard let layer = activeSurface?.document.layerNode else { return false }
        for childId in layer.children {
            guard let child = activeSurface?.document.node(childId), !child.isHidden else { continue }
            if child.props["anchor"]?["caret"] != nil { return true }
        }
        return false
    }

    var hasModalLayerOverlay: Bool {
        guard let layer = activeSurface?.document.layerNode else { return false }
        for childId in layer.children {
            guard let child = activeSurface?.document.node(childId), !child.isHidden else { continue }
            if child.props["anchor"]?["caret"] == nil { return true }
        }
        return false
    }

    /// If a caret-anchored `omp.autocomplete` dropdown currently highlights any skill item
    /// (`skill:` or `skill:<name>`), sends Tab (`0x09`) to autocomplete it inline (expanding `/skill:`
    /// or splicing the `💡 <skill> ` token) without submitting the prompt.
    @discardableResult
    func activateSelectedSkillAutocomplete() -> Bool {
        guard let surface = activeSurface else { return false }
        let doc = surface.document
        guard let layer = doc.layerNode else { return false }

        func findList(under node: TspNode) -> TspNode? {
            if node.kind == "list" { return node }
            for cid in node.children {
                guard let child = doc.node(cid), !child.isHidden else { continue }
                if let found = findList(under: child) { return found }
            }
            return nil
        }

        func resolveSelectedItem(in listNode: TspNode) -> TspNode? {
            if let selectedId = listNode.props["selected"]?.stringValue {
                if let direct = doc.node(selectedId), !direct.isHidden {
                    return direct
                }
                for cid in listNode.children {
                    guard let child = doc.node(cid), !child.isHidden else { continue }
                    if child.props["value"]?.stringValue == selectedId {
                        return child
                    }
                }
            }
            for cid in listNode.children {
                if let first = doc.node(cid), !first.isHidden {
                    return first
                }
            }
            return nil
        }

        for childId in layer.children {
            guard let overlay = doc.node(childId),
                  !overlay.isHidden,
                  overlay.kind == "overlay",
                  overlay.props["anchor"]?["caret"] != nil,
                  let listNode = findList(under: overlay),
                  let selectedItem = resolveSelectedItem(in: listNode) else {
                continue
            }
            let labelPlain: String = {
                if let spans = selectedItem.props["label"]?.arrayValue {
                    return spans.compactMap { $0["t"]?.stringValue }.joined()
                }
                return selectedItem.props["label"]?.stringValue ?? ""
            }()
            let isSkillItem = selectedItem.props["icon"]?.stringValue == "skill"
                || selectedItem.id.contains("/skill:")
                || labelPlain.hasPrefix("skill:")
            if isSkillItem {
                sendRawPty(Data([0x09]))
                return true
            }
        }
        return false
    }

    func shouldInterceptPageKey() -> Bool {
        guard let surface = activeSurface,
              surface.mode == .inline,
              let focusedId = surface.document.focusedId,
              let focused = surface.document.node(focusedId),
              focused.kind == "editor",
              surface.document.isDescendant(focusedId, of: "dock") else {
            return false
        }
        // Do not intercept if a caret-anchored overlay is open in `layer`.
        if let layer = surface.document.layerNode {
            for childId in layer.children {
                guard let child = surface.document.node(childId), !child.isHidden else { continue }
                if child.props["anchor"]?["caret"] != nil {
                    return false
                }
            }
        }
        return true
    }

    // MARK: - Outbound User Interaction Events (§7.3–§7.4)

    func toggleFold(surfaceId: String, nodeId: String, key: String?, currentlyCollapsed: Bool) {
        let storageKey = key ?? nodeId
        let nextCollapsed = !currentlyCollapsed
        localFoldOverrides[storageKey] = nextCollapsed
        localFoldVersion &+= 1
        onUpdate?()
        guard let surface = openSurface(id: surfaceId), surface.listen, canSendDirectReply else { return }
        var fields: [String: TspValue] = [
            "id": .string(nodeId),
            "collapsed": .bool(nextCollapsed),
        ]
        if let key { fields["key"] = .string(key) }
        emitEvent(sf: surfaceId, ev: "toggle", fields: fields)
    }

    func effectiveCollapsed(node: TspNode, defaultValue: Bool) -> Bool {
        let storageKey = node.siblingKey ?? node.id
        if let override = localFoldOverrides[storageKey] {
            return override
        }
        return node.props["collapsed"]?.boolValue ?? defaultValue
    }

    func sendFocus(surfaceId: String, nodeId: String) {
        guard let surface = openSurface(id: surfaceId), surface.listen, canSendDirectReply else { return }
        emitEvent(sf: surfaceId, ev: "focus", fields: ["id": .string(nodeId)])
    }

    func sendSelect(surfaceId: String, nodeId: String, item: TspValue) {
        guard let surface = openSurface(id: surfaceId), surface.listen, canSendDirectReply else { return }
        onUserInteraction?()
        emitEvent(sf: surfaceId, ev: "select", fields: [
            "id": .string(nodeId),
            "item": item,
        ])
    }

    func sendActivate(surfaceId: String, nodeId: String, item: TspValue) {
        guard let surface = openSurface(id: surfaceId), surface.listen, canSendDirectReply else { return }
        onUserInteraction?()
        emitEvent(sf: surfaceId, ev: "activate", fields: [
            "id": .string(nodeId),
            "item": item,
        ])
    }

    func sendAction(
        surfaceId: String,
        nodeId: String,
        rawAction: String,
        item: TspValue? = nil,
        mods: [String] = []
    ) {
        guard let surface = openSurface(id: surfaceId), surface.listen, canSendDirectReply else { return }
        onUserInteraction?()
        let act: String
        let val: String?
        if let eq = rawAction.firstIndex(of: "=") {
            act = String(rawAction[..<eq])
            val = String(rawAction[rawAction.index(after: eq)...])
        } else {
            act = rawAction
            val = nil
        }
        var fields: [String: TspValue] = [
            "id": .string(nodeId),
            "act": .string(act),
        ]
        if let val { fields["value"] = .string(val) }
        if let item { fields["item"] = item }
        if !mods.isEmpty { fields["mods"] = .array(mods.map { .string($0) }) }
        emitEvent(sf: surfaceId, ev: "action", fields: fields)
    }

    func sendEdit(
        surfaceId: String,
        nodeId: String,
        from: Int,
        to: Int,
        text: String,
        cursor: Int,
        len: Int
    ) {
        guard let surface = openSurface(id: surfaceId), surface.listen, canSendDirectReply else { return }
        onUserInteraction?()
        emitEvent(sf: surfaceId, ev: "edit", fields: [
            "id": .string(nodeId),
            "from": .number(Double(from)),
            "to": .number(Double(to)),
            "text": .string(text),
            "cursor": .number(Double(cursor)),
            "len": .number(Double(len)),
        ])
    }

    func sendUndo(surfaceId: String, nodeId: String) {
        guard let surface = openSurface(id: surfaceId), surface.listen, canSendDirectReply else { return }
        onUserInteraction?()
        emitEvent(sf: surfaceId, ev: "undo", fields: ["id": .string(nodeId)])
    }

    func sendRawPty(_ data: Data) {
        guard !data.isEmpty, canSendDirectReply else { return }
        onUserInteraction?()
        writePty(data)
    }


    // MARK: - Private Message Dispatch

    private func dispatchMessage(_ msg: TspMessage) {
        switch msg.verb {
        case "q":
            handleQuery(msg.body)
        case "o":
            handleOpen(msg.body)
        case "f":
            handleFrame(msg.body)
        case "x":
            handleClose(msg.body)
        case "b":
            handleBlob(msg)
        case "t", "s":
            // `t` is obsolete legacy theme verb (ignore per §2.3); `s` not advertised yet.
            return
        default:
            // Unknown verbs must be ignored silently (§2.3).
            return
        }
    }

    private func handleQuery(_ body: Data) {
        let parsed: TspValue
        do {
            parsed = try TspValue.parseJSON(body)
        } catch {
            emitError(sf: nil, seq: nil, op: nil, msg: "malformed q body: \(error.localizedDescription)")
            return
        }
        guard let q = parsed["q"]?.stringValue else { return }
        if q == "hello" {
            guard let versions = parsed["v"]?.arrayValue,
                  versions.contains(where: { $0.intValue == 1 }) else {
                // Version 1 not supported → send NO reply at all (§3.2).
                return
            }
            let app = parsed["app"]?.stringValue
            let ver = parsed["ver"]?.stringValue
            let feats = Set(parsed["features"]?.arrayValue?.compactMap(\.stringValue) ?? [])
            programState = .live(app: app, version: ver, features: feats)

            if replyToHelloOnMainActor {
                let payload = TspCapabilities.makeHelloReplyPayload(
                    cols: currentCols,
                    cellW: currentCellW,
                    cellH: currentCellH,
                    dark: isDark,
                    hour12: TspCapabilities.systemUses12HourClock()
                )
                if let encoded = TspWire.encode(verb: "r", payload: payload) {
                    writePty(encoded)
                }
            }
        } else if q == "blobs" {
            let ids = parsed["ids"]?.arrayValue?.compactMap(\.stringValue) ?? []
            var have: [TspValue] = []
            have.reserveCapacity(ids.count)
            for id in ids {
                if blobData(for: id) != nil {
                    have.append(.string(id))
                }
            }
            if canSendDirectReply,
               let encoded = TspWire.encode(verb: "r", payload: [
                   "r": .string("blobs"),
                   "have": .array(have),
               ]) {
                writePty(encoded)
            }
        }
    }

    private func handleBlob(_ msg: TspMessage) {
        guard let decoded = Data(base64Encoded: msg.body, options: [.ignoreUnknownCharacters]) else {
            emitError(sf: nil, seq: nil, op: nil, msg: "malformed b body: invalid base64")
            return
        }
        guard decoded.count <= Self.maxSingleBlobBytes else {
            emitError(sf: nil, seq: nil, op: nil, msg: "blob exceeds 16 MiB cap")
            return
        }
        let id = Self.sha256Hex(decoded)
        let mime = msg.param("mime") ?? "application/octet-stream"
        storeBlob(id: id, data: decoded, mime: mime)
        onUpdate?()
    }

    private func storeBlob(id: String, data: Data, mime: String) {
        blobSeq &+= 1
        if let existing = blobs[id] {
            totalBlobBytes -= existing.data.count
        }
        blobs[id] = StoredBlob(data: data, mime: mime, seq: blobSeq)
        totalBlobBytes += data.count
        while totalBlobBytes > Self.maxTotalBlobBytes, blobs.count > 1 {
            guard let victim = blobs.min(by: { $0.value.seq < $1.value.seq })?.key,
                  let removed = blobs.removeValue(forKey: victim) else { break }
            totalBlobBytes -= removed.data.count
        }
        blobVersion &+= 1
    }

    private static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func handleOpen(_ body: Data) {
        let parsed: TspValue
        do {
            parsed = try TspValue.parseJSON(body)
        } catch {
            emitError(sf: nil, seq: nil, op: nil, msg: "malformed o body: \(error.localizedDescription)")
            return
        }
        guard let id = parsed["id"]?.stringValue, !id.isEmpty else {
            emitError(sf: nil, seq: nil, op: nil, msg: "open without id")
            return
        }

        let listen = parsed["listen"]?.boolValue ?? true
        if !listen {
            programState = .quiet
        } else if programState == .none || programState == .quiet {
            // Optimistic start (or reopening a listening surface without a preceding q;hello).
            programState = .live(app: parsed["title"]?.stringValue, version: nil, features: [])
        }

        // Adopt is not advertised; if requested anyway, report `gone` (§4.2).
        if parsed["adopt"]?.boolValue == true {
            if listen && canSendDirectReply {
                emitEvent(sf: nil, ev: "gone", fields: ["ids": .array([.string(id)])])
            }
            return
        }

        let rawMode = parsed["mode"]?.stringValue ?? "inline"
        let mode: TspSurfaceMode = rawMode == "screen" ? .screen : .inline
        let title = parsed["title"]?.stringValue
        let role = parsed["role"]?.stringValue
        let closable = parsed["closable"]?.boolValue ?? false
        let chat = (parsed["chat"]?.boolValue ?? false) || (role == "omp.session")
        let font = parsed["font"]?.stringValue ?? "mono"

        let surface = TspSurface(
            id: id,
            mode: mode,
            title: title,
            role: role,
            listen: listen,
            closable: closable,
            chat: chat,
            font: font,
            nowMs: nowMsProvider()
        )

        let wasEmpty = !hasLiveSurface
        switch mode {
        case .inline:
            // New inline surface replaces any existing inline AND discards covering screen (§4.2).
            screenSurface = nil
            inlineSurface = surface
            localFoldOverrides.removeAll()
        case .screen:
            screenSurface = surface
        }

        if wasEmpty, listen, let title, !title.isEmpty {
            onTitleChange?(title)
        }
        onUpdate?()
    }

    private func handleFrame(_ body: Data) {
        let parsed: TspValue
        do {
            parsed = try TspValue.parseJSON(body)
        } catch {
            emitError(sf: nil, seq: nil, op: nil, msg: "malformed f body: \(error.localizedDescription)")
            return
        }
        let sf = parsed["sf"]?.stringValue
        let seq = parsed["s"]?.intValue
        guard let sf, let surface = openSurface(id: sf) else {
            emitError(sf: sf, seq: seq, op: nil, msg: "unknown or closed surface '\(sf ?? "")'")
            return
        }
        guard let ops = parsed["ops"]?.arrayValue else {
            emitError(sf: sf, seq: seq, op: nil, msg: "frame ops must be an array")
            return
        }

        let errors = surface.document.applyFrame(
            ops: ops,
            allowedKinds: TspCapabilities.supportedKindsSet,
            nowMs: nowMsProvider()
        )
        if surface.listen {
            for err in errors {
                emitError(sf: sf, seq: seq, op: err.opIndex, msg: err.message)
            }
        }

        if let seq {
            surface.highestAppliedSeq = seq
        }

        // Enforce 64 MiB retention budget (§6.3).
        let evicted = surface.document.evictSettledMainChildren(budgetBytes: Self.retentionBudgetBytes)
        if !evicted.isEmpty && surface.listen && canSendDirectReply {
            emitEvent(sf: sf, ev: "gone", fields: ["ids": .array(evicted.map { .string($0) })])
        }

        // Hidden panes ack immediately on apply so the program doesn't stall (§6.1).
        if !isVisible {
            flushAck(for: surface)
        }

        onUpdate?()
    }

    private func handleClose(_ body: Data) {
        let parsed: TspValue
        do {
            parsed = try TspValue.parseJSON(body)
        } catch {
            emitError(sf: nil, seq: nil, op: nil, msg: "malformed x body: \(error.localizedDescription)")
            return
        }
        guard let id = parsed["id"]?.stringValue, !id.isEmpty else { return }
        if let screen = screenSurface, screen.id == id {
            screenSurface = nil
            onUpdate?()
        } else if let inline = inlineSurface, inline.id == id {
            inline.document.closeKeepMain()
            inlineSurface = nil
            if !hasLiveSurface {
                onTitleChange?(nil)
            }
            onUpdate?()
        }
    }

    private func emitError(sf: String?, seq: Int?, op: Int?, msg: String) {
        guard canSendDirectReply else { return }
        var fields: [String: TspValue] = ["msg": .string(msg)]
        if let seq { fields["s"] = .number(Double(seq)) }
        if let op { fields["op"] = .number(Double(op)) }
        emitEvent(sf: sf, ev: "error", fields: fields)
    }

    private func emitEvent(sf: String?, ev: String, fields: [String: TspValue]) {
        var payload = fields
        payload["ev"] = .string(ev)
        if let sf { payload["sf"] = .string(sf) }
        guard let encoded = TspWire.encode(verb: "e", payload: payload) else { return }
        writePty(encoded)
    }
}
