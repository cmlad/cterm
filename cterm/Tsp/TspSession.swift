#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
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
        "text", "md", "doc", "code", "shell", "diff", "ansi", "rows",
        // Data & Media
        "kv", "stats", "table", "tree", "chart", "json", "badge", "kbd", "icon", "image",
        // Lists & Nav
        "list", "item", "tabs", "picker",
        // Progress & Motion
        "spinner", "shimmer", "elapsed", "rate", "progress", "meter", "effort",

        // Inputs & Controls
        "editor", "input", "button", "buttons", "menu",
        // Chrome & Overlays
        "status", "seg", "toast", "overlay",
        // Agent & Chat
        "tool", "checklist", "agent",
    ]

    static let supportedFeatures: [String] = [
        "blobs",
        "dock",
        "settle",
        "scroll",
        "font",
        "pace",
        "jobs",
        "inline",
        "hold",
        "adopt",
        "links",
        "window",
        "tray",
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


    nonisolated static func systemUses12HourClock() -> Bool {
        let format = DateFormatter.dateFormat(fromTemplate: "j", options: 0, locale: .current) ?? ""
        return format.contains("a")
    }
}

enum TspSurfaceMode: String, Sendable {
    case inline
    case screen
}


enum TspAppliedKind: Sendable, Equatable {
    case other
    case blob(id: String)
    case open(chat: Bool)
    case frame(
        referencedBlobIDs: Set<String>,
        moves: [TspMoveSummary],
        navigationTargets: [String],
        addedMainChildren: [TspAddedMainChild]
    )
}

struct TspAppliedUpdate: Sendable {
    var payload: Data
    var surfaceID: String?
    var incarnation: UInt64?
    var producerSequence: Int?
    var updateSequence: UInt64
    var transient: Bool
    var reset = false
    var removedBlobIDs: [String] = []
    var lazyHeader = false
    var kind: TspAppliedKind = .other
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
    /// A screen surface opened with `inline:true` over the live inline surface (feature `inline`):
    /// it is drawn as the inline surface draws. Cleared when the inline surface beneath it closes.
    var inPlaceOfInline: Bool
    /// Whether this in-place surface's document has held a node, so it now stands in for the inline surface.
    var hasTakenInlinePlace = false
    let document: TspDocument
    let incarnation: UInt64
    var highestAppliedUpdateSequence: UInt64 = 0
    var lastRenderedUpdateSequence: UInt64 = 0
    var producerSequenceByUpdate: [UInt64: Int] = [:]

    var highestAppliedSeq: Int?
    var lastAckedSeq: Int?
    var lastReportedCols: Int?
    var lastReportedCellW: Double?
    var lastReportedCellH: Double?
    /// Number of unloaded older `main` children retained on the daemon (mirror only).
    var olderHistoryCount: Int = 0
    /// Whether an older-history load request is currently in flight (mirror only).
    var isLoadingOlderHistory: Bool = false

    init(
        id: String,
        mode: TspSurfaceMode,
        title: String?,
        role: String?,
        listen: Bool,
        closable: Bool,
        chat: Bool,
        font: String,
        inPlaceOfInline: Bool = false,
        incarnation: UInt64,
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
        self.inPlaceOfInline = inPlaceOfInline
        self.incarnation = incarnation
        self.document = TspDocument(surfaceId: id, nowMs: nowMs)
    }

    /// Drawn as an inline surface: in the chat column, scrolling with the pane, its composer native.
    var drawsInline: Bool { mode == .inline || inPlaceOfInline }
}

/// Per-pane TSP protocol state machine (§3–§7).
final class TspSession {
    enum Role: Sendable {
        case authoritative
        case mirror
    }

    enum ProgramState: Equatable {
        case none
        case live(app: String?, version: String?, features: Set<String>)
        case quiet
    }

    static let retentionBudgetBytes = 64 * 1024 * 1024

    private let reassembler = TspReassembler()
    private let writePty: (Data) -> Void
    private let role: Role
    private let nowMsProvider: () -> Double

    private(set) var programState: ProgramState = .none
    private(set) var inlineSurface: TspSurface?
    /// Last inline surface closed with `keep: true`, available to reopen via `o` with `adopt: true`.
    private var keptInlineSurface: TspSurface?
    private(set) var screenSurface: TspSurface?
    private(set) var isVisible: Bool = true
    private(set) var isDark: Bool = true
    private(set) var currentCols: Int = 80
    private(set) var currentCellW: Double = 8
    private(set) var currentCellH: Double = 16

    /// Local view-only fold overrides keyed by sibling `key` or node `id` (§7.3).
    private(set) var localFoldOverrides: [String: Bool] = [:]
    /// The program's `collapsed` prop last seen per fold key; a change clears that key's override.
    private var lastSeenCollapsedProps: [String: Bool?] = [:]
    /// Child previews (`code`/`ansi` `preview.lines`) the user expanded locally, keyed by id + line count.
    private(set) var localPreviewExpanded: Set<String> = []
    private(set) var localFoldVersion: UInt64 = 0
    /// Monotonic counter incremented whenever a binary blob (`b` verb) is stored (§6.2).
    private(set) var blobVersion: UInt64 = 0
    private struct StoredBlob {
        let data: Data
        let mime: String
        var seq: UInt64
    }
    private static let maxSingleBlobBytes = 16 * 1024 * 1024
    private var blobs: [String: StoredBlob] = [:]
    private var totalBlobBytes: Int = 0
    private var blobSeq: UInt64 = 0
    private var incarnationClock: [String: UInt64] = [:]
    private var applyingCanonicalIncarnation: UInt64?
    private var appliedUpdateSequence: UInt64 = 0
    private var pendingAppliedUpdates: [TspAppliedUpdate] = []
    var onAppliedUpdate: ((TspAppliedUpdate) -> Void)?
    /// Optional authoritative fan-out callback returning `true` iff at least one visible client
    /// was handed the update. When set, frames with no visible delivery are acked on apply.
    var onAppliedUpdateWithDelivery: ((TspAppliedUpdate) -> Bool)?
    var onRendered: ((String, UInt64, UInt64, Bool) -> Void)?
    var onMirrorInteraction: ((String, UInt64, Data) -> Void)?
    var onLoadOlderHistory: ((String, UInt64, String?) -> Void)?
    var onWindowUpdated: ((String, UInt64, Int) -> Void)?
    var onSearchUnloaded: ((String, UInt64, UInt64, String) -> Void)?
    var requestRetainedCapacity: ((Int, TspReclaimProtection) -> Bool)?
    var availableRetainedBytes: (() -> Int)?
    /// Called whenever surface presence, visibility, title, or document content changes.
    var onUpdate: (() -> Void)?
    /// Called when a listening surface sets an initial title (or clears on teardown).
    var onTitleChange: ((String?) -> Void)?
    /// Called when the user interacts with a TSP surface (edit, action, select, activate, undo).
    var onUserInteraction: (() -> Void)?

    init(
        role: Role = .authoritative,
        nowMsProvider: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime * 1000 },
        writePty: @escaping (Data) -> Void
    ) {
        self.role = role
        self.nowMsProvider = nowMsProvider
        self.writePty = writePty
    }


    /// Topmost live, non-suspended surface: the one that takes input (keys, focus, view events).
    var inputSurface: TspSurface? {
        if let screen = screenSurface, !screen.document.suspended {
            return screen
        }
        if let inline = inlineSurface, !inline.document.suspended {
            return inline
        }
        return nil
    }

    /// The surface the pane draws: the input surface, except that a screen surface opened in place of
    /// the inline one leaves the inline surface drawn until its own document first holds a node.
    var activeSurface: TspSurface? {
        guard let input = inputSurface else { return nil }
        if input.inPlaceOfInline, !input.hasTakenInlinePlace,
           let inline = inlineSurface, !inline.document.suspended {
            return inline
        }
        return input
    }

    var hasLiveSurface: Bool {
        screenSurface != nil || inlineSurface != nil
    }

    var programAppName: String? {
        if case let .live(app, _, _) = programState { return app }
        return nil
    }

    var isLiveOmpInput: Bool {
        guard canSendDirectReply, inputSurface != nil else { return false }
        if case .live(app: "omp", _, _) = programState { return true }
        return false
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

    var chatSurface: TspSurface? {
        if let inline = inlineSurface, inline.chat { return inline }
        if let screen = screenSurface, screen.chat { return screen }
        return nil
    }

    func requestLoadOlderHistory(throughNodeID: String? = nil) {
        guard role == .mirror,
              let surface = chatSurface,
              surface.olderHistoryCount > 0,
              !surface.isLoadingOlderHistory else { return }
        surface.isLoadingOlderHistory = true
        onLoadOlderHistory?(surface.id, surface.incarnation, throughNodeID)
    }

    func applyWindowState(surfaceID: String, incarnation: UInt64, olderCount: Int) {
        guard role == .mirror,
              let surface = openSurface(id: surfaceID),
              surface.incarnation == incarnation else { return }
        surface.olderHistoryCount = max(0, olderCount)
        surface.isLoadingOlderHistory = false
        onWindowUpdated?(surfaceID, incarnation, surface.olderHistoryCount)
    }

    func requestSearchUnloaded(surfaceID: String, incarnation: UInt64, requestID: UInt64, query: String) {
        guard role == .mirror else { return }
        onSearchUnloaded?(surfaceID, incarnation, requestID, query)
    }

    func handleApcPayload(_ afterTspSemi: Data) {
        guard let split = TspWire.split(afterTspSemi) else { return }
        let out = reassembler.feed(split)
        if let err = out.errorMessage {
            emitError(sf: nil, seq: nil, op: nil, msg: err)
        }
        guard let msg = out.completeMessage else { return }
        pendingAppliedUpdates.removeAll(keepingCapacity: true)
        dispatchMessage(msg)
        guard role == .authoritative else { return }
        for var update in pendingAppliedUpdates {
            appliedUpdateSequence &+= 1
            update.updateSequence = appliedUpdateSequence
            if let surfaceID = update.surfaceID,
               let surface = openSurface(id: surfaceID) {
                surface.highestAppliedUpdateSequence = update.updateSequence
            }
            let deliveredToVisible: Bool
            if let deliver = onAppliedUpdateWithDelivery {
                deliveredToVisible = deliver(update)
            } else {
                onAppliedUpdate?(update)
                deliveredToVisible = isVisible
            }
            if let surfaceID = update.surfaceID,
               let surface = openSurface(id: surfaceID),
               let producerSequence = update.producerSequence {
                if deliveredToVisible {
                    surface.producerSequenceByUpdate[update.updateSequence] = producerSequence
                } else {
                    surface.highestAppliedSeq = max(
                        surface.highestAppliedSeq ?? producerSequence,
                        producerSequence
                    )
                    flushAck(for: surface)
                }
            }
        }
    }

    func handleAppliedPayload(_ update: TspAppliedUpdate) {
        guard role == .mirror else {
            handleApcPayload(update.payload)
            return
        }
        if update.reset {
            teardownAll(publishCanonicalClose: false)
        } else if !update.removedBlobIDs.isEmpty {
            for id in update.removedBlobIDs {
                if let blob = blobs.removeValue(forKey: id) { totalBlobBytes -= blob.data.count }
            }
            blobVersion &+= 1
            onUpdate?()
        }
        applyingCanonicalIncarnation = update.incarnation
        defer { applyingCanonicalIncarnation = nil }
        if !update.payload.isEmpty { handleApcPayload(update.payload) }
        guard let surfaceID = update.surfaceID,
              let surface = openSurface(id: surfaceID),
              surface.incarnation == update.incarnation else { return }
        surface.highestAppliedUpdateSequence = max(
            surface.highestAppliedUpdateSequence, update.updateSequence
        )
    }

    /// `OSC 133;A` shell prompt return (§4.4): discard inline & screen, reset reassembler, clear program_state.
    func handlePromptStart() {
        teardownAll(publishCanonicalClose: true)
    }

    /// `ESC c` RIS full reset (§4.4).
    func handleFullReset() {
        teardownAll(publishCanonicalClose: true)
    }

    /// Child process exited (§4.4).
    func handleProcessExit() {
        teardownAll(publishCanonicalClose: true)
    }

    private func teardownAll(publishCanonicalClose: Bool) {
        let closingSurfaces = [inlineSurface, screenSurface].compactMap { $0 }
        let hadSurface = !closingSurfaces.isEmpty
        let hadState = hadSurface || !blobs.isEmpty || programState != .none
        reassembler.reset()
        screenSurface = nil
        inlineSurface = nil
        keptInlineSurface = nil
        programState = .none
        localFoldOverrides.removeAll()
        lastSeenCollapsedProps.removeAll()
        localPreviewExpanded.removeAll()
        blobs.removeAll()
        totalBlobBytes = 0
        if hadState { blobVersion &+= 1 }
        pendingAppliedUpdates.removeAll(keepingCapacity: false)
        if publishCanonicalClose, role == .authoritative, hadState {
            for surface in closingSurfaces {
                if let payload = rawPayload(verb: "x", json: ["id": .string(surface.id)]) {
                    publishApplied(payload, surface: surface, producerSequence: nil)
                }
            }
            publishApplied(Data(), surface: nil, producerSequence: nil, reset: true)
        }
        if hadState {
            onTitleChange?(nil)
            onUpdate?()
        }
    }

    func canonicalRestoreUpdates(includeBlobs: Bool = true) -> [TspAppliedUpdate] {
        var result: [TspAppliedUpdate] = []
        func append(_ payload: Data, surface: TspSurface? = nil, producerSequence: Int? = nil) {
            appliedUpdateSequence &+= 1
            let sequence = appliedUpdateSequence
            surface?.highestAppliedUpdateSequence = sequence
            if let producerSequence {
                surface?.producerSequenceByUpdate[sequence] = producerSequence
            }
            result.append(TspAppliedUpdate(
                payload: payload, surfaceID: surface?.id, incarnation: surface?.incarnation,
                producerSequence: producerSequence, updateSequence: sequence, transient: false
            ))
        }
        if case let .live(app, version, features) = programState {
            var hello: [String: TspValue] = [
                "q": .string("hello"), "v": .array([.number(1)]),
                "features": .array(features.sorted().map(TspValue.string)),
            ]
            if let app { hello["app"] = .string(app) }
            if let version { hello["ver"] = .string(version) }
            if let payload = rawPayload(verb: "q", json: hello) { append(payload) }
        }
        if includeBlobs {
            for (id, blob) in blobs.sorted(by: { $0.value.seq < $1.value.seq }) {
                append(blobPayload(id: id, blob: blob))
            }
        }
        for surface in [inlineSurface, screenSurface].compactMap({ $0 }) {
            var open: [String: TspValue] = [
                "id": .string(surface.id), "mode": .string(surface.mode.rawValue),
                "listen": .bool(surface.listen), "closable": .bool(surface.closable),
                "chat": .bool(surface.chat), "font": .string(surface.font),
            ]
            if let title = surface.title { open["title"] = .string(title) }
            if let role = surface.role { open["role"] = .string(role) }
            if surface.inPlaceOfInline { open["inline"] = .bool(true) }
            if let payload = rawPayload(verb: "o", json: open) { append(payload, surface: surface) }
            var frameSequence = 0
            for ops in surface.document.canonicalRestoreOps(nowMs: nowMsProvider()) {
                frameSequence += 1
                if let payload = rawPayload(verb: "f", json: [
                    "sf": .string(surface.id), "s": .number(Double(frameSequence)),
                    "ops": .array(ops),
                ]) {
                    append(payload, surface: surface)
                }
            }
        }
        return result
    }

    func canonicalRestoreUpdateIterator() -> AnyIterator<TspAppliedUpdate> {
        let blobSnapshot = blobs.sorted(by: { $0.value.seq < $1.value.seq })
        let firstBlobSequence = appliedUpdateSequence &+ 1
        appliedUpdateSequence &+= UInt64(blobSnapshot.count)
        var tail = canonicalRestoreUpdates(includeBlobs: false).makeIterator()
        var blobIndex = 0
        return AnyIterator { [weak self] in
            guard let self else { return nil }
            if blobIndex < blobSnapshot.count {
                let (id, blob) = blobSnapshot[blobIndex]
                defer { blobIndex += 1 }
                return TspAppliedUpdate(
                    payload: blobPayload(id: id, blob: blob),
                    surfaceID: nil, incarnation: nil, producerSequence: nil,
                    updateSequence: firstBlobSequence &+ UInt64(blobIndex),
                    transient: false
                )
            }
            return tail.next()
        }
    }


    private func nextSyntheticUpdateSequence() -> UInt64 {
        appliedUpdateSequence &+= 1
        return appliedUpdateSequence
    }

    /// Whether `id` is referenced by any node currently loaded on a lazy client (any non-chat
    /// surface, the chat surface's `dock`/`layer`/root, or a loaded `main` child).
    func clientNeedsBlob(_ id: String, loadedChatChildIDs: Set<String>) -> Bool {
        let normalized = id.lowercased()
        let paged = chatSurface
        for surface in [inlineSurface, screenSurface].compactMap({ $0 }) {
            if surface !== paged {
                if surface.document.referencedBlobIDs.contains(normalized) { return true }
                continue
            }
            if surface.document.referencesBlob(normalized, loadedMainChildIDs: loadedChatChildIDs) {
                return true
            }
        }
        return false
    }

    /// Emit `b` updates for any referenced blobs not yet sent to a lazy client.
    func lazyBlobUpdates(for blobIDs: Set<String>, sentBlobIDs: inout Set<String>) -> [TspAppliedUpdate] {
        var result: [TspAppliedUpdate] = []
        let missing = blobIDs.subtracting(sentBlobIDs).sorted()
        for id in missing {
            guard let blob = blobs[id] else { continue }
            sentBlobIDs.insert(id)
            result.append(TspAppliedUpdate(
                payload: blobPayload(id: id, blob: blob),
                surfaceID: nil, incarnation: nil, producerSequence: nil,
                updateSequence: nextSyntheticUpdateSequence(),
                transient: false, kind: .blob(id: id)
            ))
        }
        return result
    }

    /// Build the atomic header for a lazy client bootstrap or resync: reset, hello, needed blobs,
    /// full non-chat surfaces, and the chat surface's `main` (without children), `dock`, `layer`,
    /// `suspend`, and non-main-child `focus`.
    func lazyRestoreHeader(
        sentBlobIDs: inout Set<String>
    ) -> (updates: [TspAppliedUpdate], chatSurfaceID: String?, chatIncarnation: UInt64?) {
        var result: [TspAppliedUpdate] = []
        // A reset tears down both surfaces and the client's blob store.
        sentBlobIDs.removeAll()
        result.append(TspAppliedUpdate(
            payload: Data(), surfaceID: nil, incarnation: nil, producerSequence: nil,
            updateSequence: nextSyntheticUpdateSequence(),
            transient: false, reset: true, lazyHeader: true
        ))
        func append(_ payload: Data, surface: TspSurface? = nil) {
            result.append(TspAppliedUpdate(
                payload: payload, surfaceID: surface?.id, incarnation: surface?.incarnation,
                producerSequence: nil, updateSequence: nextSyntheticUpdateSequence(),
                transient: false
            ))
        }
        if case let .live(app, version, features) = programState {
            var hello: [String: TspValue] = [
                "q": .string("hello"), "v": .array([.number(1)]),
                "features": .array(features.sorted().map(TspValue.string)),
            ]
            if let app { hello["app"] = .string(app) }
            if let version { hello["ver"] = .string(version) }
            if let payload = rawPayload(verb: "q", json: hello) { append(payload) }
        }
        let nowMs = nowMsProvider()
        let paged = chatSurface
        var chatSurfaceID: String?
        var chatIncarnation: UInt64?
        for surface in [inlineSurface, screenSurface].compactMap({ $0 }) {
            let opsGroups: [[TspValue]]
            let neededBlobs: Set<String>
            if surface === paged {
                chatSurfaceID = surface.id
                chatIncarnation = surface.incarnation
                let header = surface.document.canonicalRestoreHeaderOps(nowMs: nowMs)
                opsGroups = header.groups
                neededBlobs = header.referencedBlobIDs
            } else {
                opsGroups = surface.document.canonicalRestoreOps(nowMs: nowMs)
                neededBlobs = surface.document.referencedBlobIDs
            }
            result.append(contentsOf: lazyBlobUpdates(for: neededBlobs, sentBlobIDs: &sentBlobIDs))
            var open: [String: TspValue] = [
                "id": .string(surface.id), "mode": .string(surface.mode.rawValue),
                "listen": .bool(surface.listen), "closable": .bool(surface.closable),
                "chat": .bool(surface.chat), "font": .string(surface.font),
            ]
            if let title = surface.title { open["title"] = .string(title) }
            if let role = surface.role { open["role"] = .string(role) }
            if surface.inPlaceOfInline { open["inline"] = .bool(true) }
            if let payload = rawPayload(verb: "o", json: open) { append(payload, surface: surface) }
            var frameSequence = 0
            for ops in opsGroups {
                frameSequence += 1
                if let payload = rawPayload(verb: "f", json: [
                    "sf": .string(surface.id), "s": .number(Double(frameSequence)),
                    "ops": .array(ops),
                ]) {
                    append(payload, surface: surface)
                }
            }
        }
        return (result, chatSurfaceID, chatIncarnation)
    }

    /// Build the atomic unit for one direct child of `main`, inserted before `beforeID`
    /// (or appended when `nil`), preceded by any missing blobs it references.
    func lazyRestoreMainChild(
        surfaceID: String,
        incarnation: UInt64,
        childID: String,
        beforeID: String?,
        sentBlobIDs: inout Set<String>
    ) -> (updates: [TspAppliedUpdate], encodedBytes: Int)? {
        guard let surface = openSurface(id: surfaceID),
              surface.incarnation == incarnation,
              let built = surface.document.canonicalRestoreMainChildOps(
                  childID: childID, beforeID: beforeID, nowMs: nowMsProvider()
              ) else { return nil }
        var updates = lazyBlobUpdates(for: built.referencedBlobIDs, sentBlobIDs: &sentBlobIDs)
        var totalBytes = updates.reduce(0) { $0 + $1.payload.count }
        var frameSequence = 0
        for ops in built.groups {
            frameSequence += 1
            if let payload = rawPayload(verb: "f", json: [
                "sf": .string(surface.id), "s": .number(Double(frameSequence)),
                "ops": .array(ops),
            ]) {
                totalBytes += payload.count
                updates.append(TspAppliedUpdate(
                    payload: payload, surfaceID: surface.id, incarnation: surface.incarnation,
                    producerSequence: nil, updateSequence: nextSyntheticUpdateSequence(),
                    transient: false
                ))
            }
        }
        return (updates, max(totalBytes, built.encodedBytes))
    }

    private func rawPayload(verb: String, json: [String: TspValue]) -> Data? {
        guard let body = try? TspValue.object(json).toJSONData() else { return nil }
        return TspWire.payload(TspMessage(verb: verb, params: [], body: body))
    }

    private func blobPayload(id: String, blob: StoredBlob) -> Data {
        TspWire.payload(TspMessage(
            verb: "b",
            params: [("id", id), ("mime", blob.mime)],
            body: Data(blob.data.base64EncodedString().utf8)
        ))
    }

    private func queueApplied(
        _ payload: Data,
        surface: TspSurface? = nil,
        producerSequence: Int? = nil,
        transient: Bool = false,
        kind: TspAppliedKind = .other
    ) {
        guard role == .authoritative else { return }
        pendingAppliedUpdates.append(TspAppliedUpdate(
            payload: payload, surfaceID: surface?.id, incarnation: surface?.incarnation,
            producerSequence: producerSequence, updateSequence: 0, transient: transient,
            kind: kind
        ))
    }

    private func referencedBlobIDs(in value: TspValue) -> Set<String> {
        var result = Set<String>()
        func visit(_ value: TspValue) {
            switch value {
            case .string(let string):
                let id = string.lowercased()
                if id.count == 64, id.allSatisfy(\.isHexDigit) { result.insert(id) }
            case .array(let values): values.forEach(visit)
            case .object(let values): values.values.forEach(visit)
            case .null, .bool, .number: break
            }
        }
        visit(value)
        return result
    }

    var retainedMemoryBytes: Int {
        let documentBytes = (inlineSurface?.document.totalEstimatedBytes ?? 0)
            + (screenSurface?.document.totalEstimatedBytes ?? 0)
        return documentBytes + totalBlobBytes
    }

    func reclaimableRetainedBytes(protection: TspReclaimProtection) -> Int {
        let documents = [inlineSurface, screenSurface].compactMap { $0 }
        var bytes = 0
        for surface in documents {
            guard let main = surface.document.mainNode else { continue }
            let acknowledged = surface.lastAckedSeq ?? (!isVisible ? surface.highestAppliedSeq : nil) ?? 0
            for childID in main.children {
                guard let child = surface.document.node(childID), child.settled,
                      child.lastMutationSequence <= acknowledged,
                      !protection.protects(surfaceID: surface.id, nodeID: childID)
                else { continue }
                bytes += child.estimatedBytes
            }
        }
        let referenced = documents.reduce(into: Set<String>()) {
            $0.formUnion($1.document.referencedBlobIDs)
        }
        bytes += blobs.reduce(0) { partial, item in
            partial + (!referenced.contains(item.key) && !protection.blobIDs.contains(item.key)
                ? item.value.data.count : 0)
        }
        return bytes
    }

    @discardableResult
    func reclaimRetainedState(
        toward target: Int,
        protection: TspReclaimProtection
    ) -> Int {
        let before = retainedMemoryBytes
        guard before > target else { return 0 }
        var needed = before - target
        let documents = [inlineSurface, screenSurface].compactMap { $0 }
            .sorted { $0.document.totalEstimatedBytes > $1.document.totalEstimatedBytes }
        for surface in documents where needed > 0 {
            let acknowledged = surface.lastAckedSeq ?? (!isVisible ? surface.highestAppliedSeq : nil) ?? 0
            let reclaimed = surface.document.reclaimSettledMainChildren(
                bytes: needed, acknowledgedThrough: acknowledged, excluding: protection
            )
            needed -= reclaimed.freedBytes
            guard !reclaimed.ids.isEmpty else { continue }
            let operations = reclaimed.ids.map {
                TspValue.array([.string("del"), .string($0)])
            }
            if let payload = rawPayload(verb: "f", json: [
                "sf": .string(surface.id), "s": .number(Double(acknowledged)),
                "ops": .array(operations),
            ]) {
                publishApplied(payload, surface: surface, producerSequence: nil)
            }
        }
        if needed > 0 {
            let referenced = documents.reduce(into: Set<String>()) {
                $0.formUnion($1.document.referencedBlobIDs)
            }
            var removedBlobIDs: [String] = []
            for (id, blob) in blobs.sorted(by: { $0.value.seq < $1.value.seq })
                where needed > 0 && !referenced.contains(id) && !protection.blobIDs.contains(id) {
                blobs.removeValue(forKey: id)
                totalBlobBytes -= blob.data.count
                needed -= blob.data.count
                blobVersion &+= 1
                removedBlobIDs.append(id)
            }
            if !removedBlobIDs.isEmpty {
                publishApplied(
                    Data(), surface: nil, producerSequence: nil,
                    removedBlobIDs: removedBlobIDs
                )
            }
        }
        if retainedMemoryBytes < before { onUpdate?() }
        return max(0, before - retainedMemoryBytes)
    }

    private func publishApplied(
        _ payload: Data,
        surface: TspSurface?,
        producerSequence: Int?,
        reset: Bool = false,
        removedBlobIDs: [String] = []
    ) {
        appliedUpdateSequence &+= 1
        let update = TspAppliedUpdate(
            payload: payload, surfaceID: surface?.id, incarnation: surface?.incarnation,
            producerSequence: producerSequence, updateSequence: appliedUpdateSequence,
            transient: false, reset: reset, removedBlobIDs: removedBlobIDs
        )
        if let surface {
            surface.highestAppliedUpdateSequence = update.updateSequence
        }
        if let deliver = onAppliedUpdateWithDelivery {
            _ = deliver(update)
        } else {
            onAppliedUpdate?(update)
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
        guard role == .authoritative,
              normalized.count == 64,
              normalized.allSatisfy({ ($0 >= "0" && $0 <= "9") || ($0 >= "a" && $0 <= "f") }),
              let dir = ProcessInfo.processInfo.environment["TERN_BLOB_DIR"],
              !dir.isEmpty else {
            return nil
        }
        let path = (dir as NSString).appendingPathComponent(normalized)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let size = attributes[.size] as? NSNumber,
              size.intValue <= Self.maxSingleBlobBytes,
              let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: [.mappedIfSafe]),
              data.count <= Self.maxSingleBlobBytes,
              Self.sha256Hex(data) == normalized,
              storeBlob(id: normalized, data: data, mime: "application/octet-stream") else {
            return nil
        }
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

        emitResizeForShownSurfaces()
    }

    func setVisible(_ visible: Bool) {
        guard isVisible != visible else { return }
        isVisible = visible
        for surface in [inlineSurface, screenSurface].compactMap({ $0 }) {
            guard surface.listen, canSendDirectReply else { continue }
            emitEvent(sf: surface.id, ev: "visible", fields: ["visible": .bool(visible)])
            if !visible {
                surface.highestAppliedSeq = surface.producerSequenceByUpdate.values.max()
                    ?? surface.highestAppliedSeq
                surface.producerSequenceByUpdate.removeAll(keepingCapacity: true)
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
    func didDrawFrame(
        cols: Int? = nil,
        cellW: Double? = nil,
        cellH: Double? = nil,
        consumedTransients: Bool = false,
        presentedSurfaceID: String? = nil,
        presentedIncarnation: UInt64? = nil,
        presentedSequence: UInt64? = nil
    ) {
        if let cols { currentCols = max(1, cols) }
        if let cellW { currentCellW = max(1, cellW.rounded()) }
        if let cellH { currentCellH = max(1, cellH.rounded()) }

        emitResizeForShownSurfaces()
        guard let surface = activeSurface else { return }
        if role == .mirror {
            let sequence: UInt64
            if let presentedSequence {
                if let presentedSurfaceID, surface.id != presentedSurfaceID { return }
                if let presentedIncarnation, surface.incarnation != presentedIncarnation { return }
                sequence = min(presentedSequence, surface.highestAppliedUpdateSequence)
            } else {
                sequence = surface.highestAppliedUpdateSequence
            }
            guard sequence > surface.lastRenderedUpdateSequence else { return }
            surface.lastRenderedUpdateSequence = sequence
            onRendered?(surface.id, surface.incarnation, sequence, consumedTransients)
        } else {
            surface.highestAppliedSeq = surface.producerSequenceByUpdate
                .filter { $0.key <= surface.highestAppliedUpdateSequence }
                .values.max() ?? surface.highestAppliedSeq
            flushAck(for: surface)
        }
    }

    func applyRenderedWatermark(
        surfaceID: String,
        incarnation: UInt64,
        updateSequence: UInt64,
        consumedTransients: Bool
    ) {
        guard role == .authoritative,
              let surface = openSurface(id: surfaceID),
              surface.incarnation == incarnation,
              updateSequence > surface.lastRenderedUpdateSequence else { return }
        surface.lastRenderedUpdateSequence = min(updateSequence, surface.highestAppliedUpdateSequence)
        let acknowledged = surface.producerSequenceByUpdate
            .filter { $0.key <= surface.lastRenderedUpdateSequence }
            .values.max()
        if let acknowledged {
            surface.highestAppliedSeq = max(surface.highestAppliedSeq ?? acknowledged, acknowledged)
            surface.producerSequenceByUpdate = surface.producerSequenceByUpdate.filter {
                $0.key > surface.lastRenderedUpdateSequence
            }
        }
        if consumedTransients {
            surface.document.pendingReveal = nil
            surface.document.pendingScroll = nil
        }
        flushAck(for: surface)
    }

    /// View events go to the input surface, and to the drawn one while an in-place surface awaits its first node.
    private func emitResizeForShownSurfaces() {
        guard let input = inputSurface else { return }
        emitResizeIfNeeded(for: input)
        if let drawn = activeSurface, drawn !== input {
            emitResizeIfNeeded(for: drawn)
        }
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

    static func isModalOverlayNode(_ node: TspNode) -> Bool {
        guard !node.isHidden, node.kind != "toast" else { return false }
        if node.props["anchor"]?["caret"] != nil { return false }
        if node.props["modal"]?.boolValue == false { return false }
        return node.props["modal"]?.boolValue == true
            || node.kind == "picker"
            || node.kind == "overlay"
            || (node.role?.hasPrefix("omp.overlay.") ?? false)
    }

    var hasModalLayerOverlay: Bool {
        guard let layer = activeSurface?.document.layerNode else { return false }
        for childId in layer.children {
            guard let child = activeSurface?.document.node(childId) else { continue }
            if Self.isModalOverlayNode(child) { return true }
        }
        return false
    }

    /// Visible caret-anchored `picker` in `layer` (`omp.mention-picker` for `@`), if any.
    private func caretAnchoredPicker(in doc: TspDocument) -> TspNode? {
        guard let layer = doc.layerNode else { return nil }
        for childId in layer.children {
            guard let child = doc.node(childId), !child.isHidden,
                  child.kind == "picker",
                  child.props["anchor"]?["caret"] != nil else { continue }
            return child
        }
        return nil
    }

    /// Moves the caret-anchored popup selection. `omp` flips arrow keys for `flow: "up"` pickers
    /// (drawn bottom-up in its TUI); cterm draws them top-down, so flip back to keep Down = next row.
    func sendOverlayArrow(up: Bool) {
        var isUp = up
        if let doc = activeSurface?.document,
           caretAnchoredPicker(in: doc)?.props["flow"]?.stringValue == "up" {
            isUp.toggle()
        }
        sendRawPty(Data([0x1B, 0x5B, isUp ? 0x41 : 0x42]))
    }

    /// Completes the highlighted entry of an open caret-anchored popup inline, never submitting.
    ///
    /// - `picker` (`omp.mention-picker` for `@`): emits `activate` for the `selected` item, which
    ///   `omp` handles as an inline completion. Forwarding raw Enter/Tab instead lets `omp` submit
    ///   (stale picker revision, description-only matches) or cycle scopes on an unchosen Tab.
    /// - `overlay` (`omp.autocomplete`: `/` commands, `skill:` prefix/dir, concrete skills) with a
    ///   selectable item: sends Tab (`0x09`) so `omp` completes it (expanding `/skill:` to dive
    ///   deeper, replacing `/mo` with `/model `, or splicing `💡 <skill> `).
    @discardableResult
    func acceptSelectedAutocomplete() -> Bool {
        guard let surface = activeSurface else { return false }
        let doc = surface.document
        guard let layer = doc.layerNode else { return false }

        if let picker = caretAnchoredPicker(in: doc),
           let selected = picker.props["selected"], selected.stringValue != nil,
           surface.listen, canSendDirectReply {
            sendActivate(surfaceId: surface.id, nodeId: picker.id, item: selected)
            return true
        }

        func findList(under node: TspNode) -> TspNode? {
            if node.kind == "list" { return node }
            for cid in node.children {
                guard let child = doc.node(cid), !child.isHidden else { continue }
                if let found = findList(under: child) { return found }
            }
            return nil
        }

        func hasSelectableItem(in listNode: TspNode) -> Bool {
            if let selectedId = listNode.props["selected"]?.stringValue {
                if let direct = doc.node(selectedId), !direct.isHidden {
                    return true
                }
                for cid in listNode.children {
                    guard let child = doc.node(cid), !child.isHidden else { continue }
                    if child.props["value"]?.stringValue == selectedId {
                        return true
                    }
                }
            }
            for cid in listNode.children {
                if let child = doc.node(cid), !child.isHidden {
                    return true
                }
            }
            if let items = listNode.props["items"]?.arrayValue, !items.isEmpty {
                return true
            }
            return false
        }

        for childId in layer.children {
            guard let overlay = doc.node(childId),
                  !overlay.isHidden,
                  overlay.kind == "overlay",
                  overlay.props["anchor"]?["caret"] != nil,
                  let listNode = findList(under: overlay),
                  hasSelectableItem(in: listNode) else {
                continue
            }
            sendRawPty(Data([0x09]))
            return true
        }
        return false
    }

    func shouldInterceptPageKey() -> Bool {
        guard let surface = activeSurface,
              surface.drawsInline,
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

    /// Fold state is scoped to the node's parent: sibling `key`s repeat across turns.
    private func foldStorageKey(parentId: String?, nodeId: String, key: String?) -> String {
        "\(parentId ?? "")/\(key ?? nodeId)"
    }

    func toggleFold(surfaceId: String, nodeId: String, key: String?, currentlyCollapsed: Bool) {
        let parentId = openSurface(id: surfaceId)?.document.node(nodeId)?.parentId
        let storageKey = foldStorageKey(parentId: parentId, nodeId: nodeId, key: key)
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

    /// Opens a fold host-locally (find reveals): no `toggle` reaches the program, and the fold stays
    /// open until the user folds it again.
    func revealFold(node: TspNode) {
        let storageKey = foldStorageKey(parentId: node.parentId, nodeId: node.id, key: node.siblingKey)
        guard localFoldOverrides[storageKey] != false else { return }
        localFoldOverrides[storageKey] = false
        localFoldVersion &+= 1
    }

    func effectiveCollapsed(node: TspNode, defaultValue: Bool) -> Bool {
        let storageKey = foldStorageKey(parentId: node.parentId, nodeId: node.id, key: node.siblingKey)
        let prop = node.props["collapsed"]?.boolValue
        // The program re-sending a different `collapsed` (e.g. Ctrl+O) wins over the user's toggle.
        if let seen = lastSeenCollapsedProps[storageKey], seen != prop {
            localFoldOverrides.removeValue(forKey: storageKey)
        }
        lastSeenCollapsedProps[storageKey] = prop
        if let override = localFoldOverrides[storageKey] {
            return override
        }
        return prop ?? defaultValue
    }

    func isPreviewExpanded(nodeId: String, lines: Int) -> Bool {
        localPreviewExpanded.contains("\(nodeId)#\(lines)")
    }

    /// Expands or re-clamps a standalone child preview; local only, no event.
    func togglePreviewExpanded(nodeId: String, lines: Int) {
        let key = "\(nodeId)#\(lines)"
        if localPreviewExpanded.remove(key) == nil {
            localPreviewExpanded.insert(key)
        }
        localFoldVersion &+= 1
        onUpdate?()
    }

    /// Invalidates cached main/dock subtrees after view-local interactive state changes (`doc`, `tree`).
    func bumpLocalUiVersion() {
        localFoldVersion &+= 1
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
        mods: [String] = [],
        checked: Bool? = nil,
        splitRawAction: Bool = true
    ) {
        guard let surface = openSurface(id: surfaceId), surface.listen, canSendDirectReply else { return }
        onUserInteraction?()
        let act: String
        let val: String?
        if splitRawAction, let eq = rawAction.firstIndex(of: "=") {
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
        if let checked { fields["checked"] = .bool(checked) }
        emitEvent(sf: surfaceId, ev: "action", fields: fields)
    }

    func sendToggleOpen(surfaceId: String, nodeId: String, open: Bool, item: String? = nil) {
        guard let surface = openSurface(id: surfaceId), surface.listen, canSendDirectReply else { return }
        onUserInteraction?()
        var fields: [String: TspValue] = [
            "id": .string(nodeId),
            "open": .bool(open),
        ]
        if let item { fields["item"] = .string(item) }
        emitEvent(sf: surfaceId, ev: "toggle", fields: fields)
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

    func sendHold(surfaceId: String, nodeId: String, key: String, on: Bool) {
        guard let surface = openSurface(id: surfaceId), surface.listen, canSendDirectReply else { return }
        onUserInteraction?()
        emitEvent(sf: surfaceId, ev: "hold", fields: [
            "id": .string(nodeId),
            "key": .string(key),
            "on": .bool(on),
        ])
    }

    func sendRange(surfaceId: String, nodeId: String, from: Int, to: Int) {
        guard let surface = openSurface(id: surfaceId), surface.listen, canSendDirectReply else { return }
        emitEvent(sf: surfaceId, ev: "range", fields: [
            "id": .string(nodeId),
            "from": .number(Double(from)),
            "to": .number(Double(to)),
        ])
    }

    func sendChange(surfaceId: String, nodeId: String, value: TspValue, item: String? = nil) {
        guard let surface = openSurface(id: surfaceId), surface.listen, canSendDirectReply else { return }
        onUserInteraction?()
        var fields: [String: TspValue] = [
            "id": .string(nodeId),
            "value": value,
        ]
        if let item { fields["item"] = .string(item) }
        emitEvent(sf: surfaceId, ev: "change", fields: fields)
    }

    func sendDocChange(surfaceId: String, nodeId: String, text: String) {
        guard let surface = openSurface(id: surfaceId), surface.listen, canSendDirectReply else { return }
        onUserInteraction?()
        emitEvent(sf: surfaceId, ev: "change", fields: [
            "id": .string(nodeId),
            "text": .string(text),
        ])
    }

    func sendComment(surfaceId: String, nodeId: String, quote: String, at: Int, note: String) {
        guard let surface = openSurface(id: surfaceId), surface.listen, canSendDirectReply else { return }
        onUserInteraction?()
        emitEvent(sf: surfaceId, ev: "comment", fields: [
            "id": .string(nodeId),
            "quote": .string(quote),
            "at": .number(Double(at)),
            "note": .string(note),
        ])
    }

    func sendCommentNote(surfaceId: String, nodeId: String, commentId: String, note: String) {
        guard let surface = openSurface(id: surfaceId), surface.listen, canSendDirectReply else { return }
        onUserInteraction?()
        emitEvent(sf: surfaceId, ev: "comment", fields: [
            "id": .string(nodeId),
            "comment": .string(commentId),
            "note": .string(note),
        ])
    }

    func sendUncomment(surfaceId: String, nodeId: String, commentId: String) {
        guard let surface = openSurface(id: surfaceId), surface.listen, canSendDirectReply else { return }
        onUserInteraction?()
        emitEvent(sf: surfaceId, ev: "uncomment", fields: [
            "id": .string(nodeId),
            "comment": .string(commentId),
        ])
    }

    func sendEditing(surfaceId: String, nodeId: String, on: Bool) {
        guard let surface = openSurface(id: surfaceId), surface.listen, canSendDirectReply else { return }
        onUserInteraction?()
        emitEvent(sf: surfaceId, ev: "editing", fields: [
            "id": .string(nodeId),
            "on": .bool(on),
        ])
    }
    func forwardClientInteraction(
        surfaceID: String,
        incarnation: UInt64,
        payload: Data,
        deliver: ((Data) -> Void)? = nil
    ) {
        guard role == .authoritative,
              payload.count <= MuxLimits.dataChunkBytes,
              let surface = openSurface(id: surfaceID),
              surface.incarnation == incarnation,
              surface.listen,
              payload.count >= 8,
              payload.starts(with: [0x1B, 0x5F, 0x74, 0x73, 0x70, 0x3B]),
              payload.suffix(2).elementsEqual([0x1B, 0x5C]) else { return }
        let inner = Data(payload.dropFirst(6).dropLast(2))
        guard let message = TspWire.split(inner), message.verb == "e",
              let body = try? TspValue.parseJSON(message.body),
              body["sf"]?.stringValue == surfaceID else { return }
        (deliver ?? writePty)(payload)
    }

    func sendRawPty(_ data: Data) {
        guard !data.isEmpty, canSendDirectReply else { return }
        onUserInteraction?()
        writePty(data)
    }

    func interrupt() {
        onUserInteraction?()
        writePty(Data([0x03]))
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

            if role == .authoritative {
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
            if let payload = rawPayload(verb: "q", json: parsed.objectValue ?? [:]) {
                queueApplied(payload)
            }
        } else if q == "blobs" {
            let ids = parsed["ids"]?.arrayValue?.compactMap(\.stringValue) ?? []
            var have: [TspValue] = []
            have.reserveCapacity(ids.count)
            for id in ids {
                let normalized = id.lowercased()
                let missing = blobs[normalized] == nil
                if blobData(for: id) != nil {
                    have.append(.string(id))
                    if missing, let blob = blobs[normalized] {
                        queueApplied(blobPayload(id: normalized, blob: blob))
                    }
                }
            }
            if role == .authoritative, canSendDirectReply,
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
        guard storeBlob(id: id, data: decoded, mime: mime) else {
            emitError(sf: nil, seq: nil, op: nil, msg: "retained-state pool exhausted")
            return
        }
        if let blob = blobs[id] { queueApplied(blobPayload(id: id, blob: blob), kind: .blob(id: id)) }
        onUpdate?()
    }

    @discardableResult
    private func storeBlob(id: String, data: Data, mime: String) -> Bool {
        let existingBytes = blobs[id]?.data.count ?? 0
        let growth = max(0, data.count - existingBytes)
        if growth > 0,
           requestRetainedCapacity?(growth, TspReclaimProtection(blobIDs: [id])) == false {
            return false
        }
        blobSeq &+= 1
        if let existing = blobs[id] { totalBlobBytes -= existing.data.count }
        blobs[id] = StoredBlob(data: data, mime: mime, seq: blobSeq)
        totalBlobBytes += data.count
        blobVersion &+= 1
        return true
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

        let rawMode = parsed["mode"]?.stringValue ?? "inline"
        let mode: TspSurfaceMode = rawMode == "screen" ? .screen : .inline
        let title = parsed["title"]?.stringValue
        let role = parsed["role"]?.stringValue
        let closable = parsed["closable"]?.boolValue ?? false
        let chat = (parsed["chat"]?.boolValue ?? false) || (mode == .inline && role == "omp.session")
        let font = parsed["font"]?.stringValue ?? "mono"

        if parsed["adopt"]?.boolValue == true {
            let adopted: TspSurface?
            if let existing = inlineSurface, existing.id == id {
                adopted = existing
            } else if let kept = keptInlineSurface, kept.id == id {
                adopted = kept
                keptInlineSurface = nil
            } else {
                adopted = nil
            }
            guard let surface = adopted else {
                if listen && canSendDirectReply {
                    emitEvent(sf: nil, ev: "gone", fields: ["ids": .array([.string(id)])])
                }
                return
            }
            let wasEmpty = !hasLiveSurface
            surface.title = title ?? surface.title
            surface.role = role ?? surface.role
            surface.listen = listen
            surface.closable = closable
            surface.chat = chat || surface.chat
            surface.font = font
            screenSurface = nil
            inlineSurface = surface
            if wasEmpty, listen, let t = surface.title, !t.isEmpty {
                onTitleChange?(t)
            }
            onUpdate?()
            if let payload = rawPayload(verb: "o", json: parsed.objectValue ?? [:]) {
                queueApplied(payload, surface: surface, kind: .open(chat: surface.chat))
            }
            return
        }

        let inPlaceOfInline = mode == .screen && parsed["inline"]?.boolValue == true && inlineSurface != nil

        let incarnation = applyingCanonicalIncarnation ?? ((incarnationClock[id] ?? 0) &+ 1)
        incarnationClock[id] = max(incarnationClock[id] ?? 0, incarnation)
        let surface = TspSurface(
            id: id,
            mode: mode,
            title: title,
            role: role,
            listen: listen,
            closable: closable,
            chat: chat,
            font: font,
            inPlaceOfInline: inPlaceOfInline,
            incarnation: incarnation,
            nowMs: nowMsProvider()
        )

        let wasEmpty = !hasLiveSurface
        switch mode {
        case .inline:
            // New inline surface replaces any existing inline AND discards covering screen (§4.2).
            screenSurface = nil
            inlineSurface = surface
            keptInlineSurface = nil
            localFoldOverrides.removeAll()
            lastSeenCollapsedProps.removeAll()
            localPreviewExpanded.removeAll()
        case .screen:
            screenSurface = surface
        }

        if wasEmpty, listen, let title, !title.isEmpty {
            onTitleChange?(title)
        }
        onUpdate?()
        if let payload = rawPayload(verb: "o", json: parsed.objectValue ?? [:]) {
            queueApplied(payload, surface: surface, kind: .open(chat: surface === chatSurface))
        }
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
        guard let seq else {
            emitError(sf: sf, seq: nil, op: nil, msg: "frame sequence must be an integer")
            return
        }
        guard let ops = parsed["ops"]?.arrayValue else {
            emitError(sf: sf, seq: seq, op: nil, msg: "frame ops must be an array")
            return
        }

        let frameBlobs = referencedBlobIDs(in: .array(ops))
        for id in frameBlobs where blobs[id] == nil {
            if blobData(for: id) != nil, let blob = blobs[id] {
                queueApplied(blobPayload(id: id, blob: blob), kind: .blob(id: id))
            }
        }
        let result = surface.document.applyFrame(
            ops: ops,
            nowMs: nowMsProvider(),
            producerSequence: seq,
            requestRetainedCapacity: requestRetainedCapacity,
            availableRetainedBytes: availableRetainedBytes
        )
        if surface.inPlaceOfInline, surface.document.holdsNode {
            surface.hasTakenInlinePlace = true
        }
        if surface.listen {
            for err in result.errors {
                emitError(sf: sf, seq: seq, op: err.opIndex, msg: err.message)
            }
        }
        let accepted = result.canonicalOperations
        let transient = accepted.contains {
            guard let name = $0.arrayValue?.first?.stringValue else { return false }
            return name == "reveal" || name == "scroll"
        }
        if role == .authoritative {
            let framePayload: Data?
            if result.errors.isEmpty
                && accepted.count == ops.count
                && body.count + 2 <= TspWire.maxMessageReassembledBytes {
                framePayload = TspWire.payload(TspMessage(verb: "f", params: [], body: body))
            } else {
                framePayload = rawPayload(verb: "f", json: [
                    "sf": .string(sf),
                    "s": .number(Double(seq)),
                    "ops": .array(accepted),
                ])
            }
            if let payload = framePayload {
                queueApplied(
                    payload,
                    surface: surface,
                    producerSequence: seq,
                    transient: transient,
                    kind: .frame(
                        referencedBlobIDs: frameBlobs,
                        moves: result.moves,
                        navigationTargets: result.navigationTargets,
                        addedMainChildren: result.addedMainChildren
                    )
                )
            }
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
        let closing = openSurface(id: id)
        if let screen = screenSurface, screen.id == id {
            screenSurface = nil
            onUpdate?()
        } else if let inline = inlineSurface, inline.id == id {
            let keep = parsed["keep"]?.boolValue == true
            inline.document.closeKeepMain()
            inlineSurface = nil
            keptInlineSurface = keep ? inline : nil
            // With no inline surface beneath it, an in-place screen surface covers the pane as any screen does.
            screenSurface?.inPlaceOfInline = false
            if !hasLiveSurface { onTitleChange?(nil) }
            onUpdate?()
        } else if let kept = keptInlineSurface, kept.id == id, parsed["keep"]?.boolValue == false {
            keptInlineSurface = nil
        }
        if let closing, let payload = rawPayload(verb: "x", json: parsed.objectValue ?? [:]) {
            queueApplied(payload, surface: closing)
        }
    }

    private func emitError(sf: String?, seq: Int?, op: Int?, msg: String) {
        guard role == .authoritative else { return }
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
        if role == .authoritative {
            writePty(encoded)
            return
        }
        let interactions: Set<String> = ["toggle", "focus", "select", "activate", "action", "edit", "undo", "hold", "range", "change", "comment", "uncomment", "editing"]
        guard role == .mirror, interactions.contains(ev), let sf,
              let surface = openSurface(id: sf) else { return }
        onMirrorInteraction?(sf, surface.incarnation, encoded)
    }
}
