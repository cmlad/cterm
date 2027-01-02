import Foundation
import GhosttyVt
import Observation

@MainActor
@Observable
final class IosPaneModel: Identifiable {
    let id: MuxPaneID
    private(set) var size: MuxPaneSize
    private(set) var title: String?
    private(set) var ompSessionTitle: String?
    private(set) var executableBasename: String?
    private(set) var exitedStatus: Int32?
    var isExited: Bool { exitedStatus != nil }
    private(set) var terminalRevision: UInt64 = 0
    private(set) var tspRevision: UInt64 = 0
    private(set) var hasActiveTspSurface = false
    private(set) var isBootstrapped = false

    @ObservationIgnored let mainRegionCache = TspIosMainRegionCache()
    @ObservationIgnored var transcriptHeightCache: [String: CGFloat] = [:]
    @ObservationIgnored var transcriptHeightCacheWidth: CGFloat = 0

    @ObservationIgnored private var bootstrapGeneration: UInt64 = 0
    @ObservationIgnored private var isBootstrapping = false
    @ObservationIgnored private var isApplyingAtomicBootstrap = false
    @ObservationIgnored private var isApplyingLazyHeader = false
    @ObservationIgnored private var pendingBootstrapReset = false
    @ObservationIgnored private var pendingBootstrapGrid: MuxPaneSize?
    @ObservationIgnored private var pendingBootstrapCheckpoints: [Data] = []
    @ObservationIgnored private var pendingBootstrapTspUpdates: [(MuxTspApplied, Data)] = []
    @ObservationIgnored private var pendingLazyHeaderUpdates: [(MuxTspApplied, Data)] = []
    @ObservationIgnored private var deferredLazyTspResetTask: Task<Void, Never>?
    @ObservationIgnored private var pendingBootstrapExitStatus: Int32?
    @ObservationIgnored private(set) var isConnectionReady = false
    @ObservationIgnored nonisolated(unsafe) private(set) var terminal: GhosttyTerminal?
    @ObservationIgnored nonisolated(unsafe) private(set) var renderState: GhosttyRenderState?
    @ObservationIgnored let tspSession: TspSession
    private struct ComposerReference {
        weak var coordinator: TspIosComposerCoordinator?
    }
    @ObservationIgnored private var composers: [ObjectIdentifier: ComposerReference] = [:]
    @ObservationIgnored private var unsentComposerDrafts: [String: (text: String, cursor: Int)] = [:]
    static let deferredLazyTspResetGraceSeconds: TimeInterval = 1.5

    @ObservationIgnored var onBootstrapReady: ((UInt64) -> Void)?
    @ObservationIgnored var onSendInput: ((Data) -> Bool)?
    @ObservationIgnored var onInputRejected: (() -> Void)?
    @ObservationIgnored var onTspInteraction: ((String, UInt64, Data) -> Void)?
    @ObservationIgnored var onLoadOlderHistory: ((String, UInt64, String?) -> Void)?
    @ObservationIgnored var onTspRendered: ((String, UInt64, UInt64, Bool) -> Void)?
    @ObservationIgnored var onFatalError: ((String) -> Void)?

    init(id: MuxPaneID, initialSize: MuxPaneSize = .initial) {
        self.id = id
        self.size = initialSize

        var term: GhosttyTerminal?
        let termResult = ghostty_terminal_new(nil, &term, max(1, initialSize.columns), max(1, initialSize.rows))
        if termResult == GHOSTTY_SUCCESS {
            self.terminal = term
        }

        var rs: GhosttyRenderState?
        let rsResult = ghostty_render_state_new(nil, &rs)
        if rsResult == GHOSTTY_SUCCESS {
            self.renderState = rs
        }

        var sendInputBridge: ((Data) -> Void)?
        self.tspSession = TspSession(role: .mirror) { data in
            sendInputBridge?(data)
        }

        sendInputBridge = { [weak self] data in
            _ = self?.sendTerminalInput(data)
        }

        self.tspSession.onUpdate = { [weak self] in
            guard let self, !self.isApplyingAtomicBootstrap, !self.isApplyingLazyHeader else { return }
            self.syncActiveTspSurfaceFlag()
            self.tspRevision &+= 1
        }
        self.tspSession.onTitleChange = { [weak self] newTitle in
            if let newTitle, !newTitle.isEmpty {
                self?.title = newTitle
            }
        }
        self.tspSession.onMirrorInteraction = { [weak self] surfaceID, incarnation, payload in
            self?.onTspInteraction?(surfaceID, incarnation, payload)
        }
        self.tspSession.onLoadOlderHistory = { [weak self] surfaceID, incarnation, throughNodeID in
            self?.onLoadOlderHistory?(surfaceID, incarnation, throughNodeID)
        }
        self.tspSession.onRendered = { [weak self] surfaceID, incarnation, updateSequence, consumedTransients in
            self?.onTspRendered?(surfaceID, incarnation, updateSequence, consumedTransients)
        }
    }

    deinit {
        deferredLazyTspResetTask?.cancel()
        if let rs = renderState {
            ghostty_render_state_free(rs)
        }
        if let term = terminal {
            ghostty_terminal_free(term)
        }
    }

    var displayTitle: String {
        if let sessionTitle = ompSessionTitle, !sessionTitle.isEmpty {
            return sessionTitle
        }
        let cleanedTitle = Self.cleanedSessionTitle(title)
        if let cleanedTitle, !cleanedTitle.isEmpty, cleanedTitle.lowercased() != "omp" {
            return cleanedTitle
        }
        if let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return title
        }
        if let exe = executableBasename, !exe.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return exe
        }
        return "Terminal"
    }

    /// Strips decorative Nerd Font / Private Use Area glyphs and trims whitespace from a session title
    /// or composer placeholder.
    static func cleanedSessionTitle(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let stripped = TspPalette.strippingPrivateUseGlyphs(raw)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return stripped.isEmpty ? nil : stripped
    }

    /// Returns `true` for generic input cues that shouldn't be promoted to a tab title.
    static func isGenericComposerPlaceholder(_ cleaned: String) -> Bool {
        let lower = cleaned.lowercased()
        return lower.isEmpty
            || lower == "omp"
            || lower.hasPrefix("message omp")
            || lower.hasPrefix("ask ")
            || lower == "ask…"
            || lower == "ask..."
            || lower == "search…"
            || lower == "search..."
            || lower.hasPrefix("type a message")
            || lower.hasPrefix("send a message")
    }

    /// Extracts the omp session title from the active TSP surface (non-generic `surface.title` or
    /// the dock composer `editor`'s `placeholder`, which omp populates with the session title).
    static func extractOmpSessionTitle(from surface: TspSurface?) -> String? {
        guard let surface else { return nil }
        if let surfaceTitle = cleanedSessionTitle(surface.title),
           surfaceTitle.lowercased() != "omp",
           !isGenericComposerPlaceholder(surfaceTitle) {
            return surfaceTitle
        }
        guard let dock = surface.document.dockNode else { return nil }
        var queue: [TspNode] = [dock]
        var idx = 0
        while idx < queue.count {
            let current = queue[idx]
            idx += 1
            if current.kind == "editor" || current.kind == "input" {
                if let cleaned = cleanedSessionTitle(current.props["placeholder"]?.textValue),
                   !isGenericComposerPlaceholder(cleaned) {
                    return cleaned
                }
            }
            for cid in current.children {
                if let child = surface.document.node(cid), !child.isHidden {
                    queue.append(child)
                }
            }
        }
        return nil
    }

    // MARK: - Bootstrap

    func beginBootstrap(generation: UInt64) {
        bootstrapGeneration = generation
        isBootstrapping = true
        isApplyingLazyHeader = false
        isBootstrapped = false
        deferredLazyTspResetTask?.cancel()
        deferredLazyTspResetTask = nil
        pendingBootstrapReset = false
        pendingBootstrapGrid = nil
        pendingBootstrapCheckpoints.removeAll(keepingCapacity: false)
        pendingBootstrapTspUpdates.removeAll(keepingCapacity: false)
        pendingLazyHeaderUpdates.removeAll(keepingCapacity: false)
        pendingBootstrapExitStatus = nil
    }

    func applyBootstrapReset(generation: UInt64) {
        guard generation == bootstrapGeneration else { return }
        guard terminal != nil else {
            onFatalError?("Terminal emulator unavailable during bootstrap reset.")
            return
        }
        pendingBootstrapReset = true
    }

    func applyBootstrapGrid(generation: UInt64, size: MuxPaneSize) {
        guard generation == bootstrapGeneration else { return }
        guard terminal != nil else {
            onFatalError?("Terminal emulator unavailable during bootstrap grid.")
            return
        }
        pendingBootstrapGrid = size
    }

    func applyCheckpoint(generation: UInt64, data: Data) {
        guard generation == bootstrapGeneration else { return }
        guard terminal != nil else {
            onFatalError?("Terminal emulator unavailable during checkpoint replay.")
            return
        }
        if !data.isEmpty {
            pendingBootstrapCheckpoints.append(data)
        }
    }

    func finishBootstrapTransport(generation: UInt64, expectLazyTsp: Bool = false) {
        guard generation == bootstrapGeneration else {
            onBootstrapReady?(generation)
            return
        }
        guard let terminal else {
            onFatalError?("Terminal emulator unavailable during bootstrap completion.")
            return
        }

        let hadReset = pendingBootstrapReset
        let gridSize = pendingBootstrapGrid
        let checkpoints = pendingBootstrapCheckpoints
        let tspUpdates = pendingBootstrapTspUpdates
        let exitStatus = pendingBootstrapExitStatus

        isBootstrapping = false
        isApplyingLazyHeader = false
        pendingBootstrapReset = false
        pendingBootstrapGrid = nil
        pendingBootstrapCheckpoints.removeAll(keepingCapacity: false)
        pendingBootstrapTspUpdates.removeAll(keepingCapacity: false)
        pendingLazyHeaderUpdates.removeAll(keepingCapacity: false)
        pendingBootstrapExitStatus = nil

        if hadReset {
            ghostty_terminal_reset(terminal)
        }
        if let gridSize {
            self.size = gridSize
            let rc = ghostty_terminal_resize(
                terminal,
                max(1, gridSize.columns),
                max(1, gridSize.rows),
                UInt32(max(1, gridSize.cellWidthPixels)),
                UInt32(max(1, gridSize.cellHeightPixels))
            )
            if rc != GHOSTTY_SUCCESS {
                onFatalError?("Terminal resize failed during bootstrap (\(rc.rawValue)).")
                return
            }
        }
        for chunk in checkpoints where !chunk.isEmpty {
            chunk.withUnsafeBytes { raw in
                guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                ghostty_terminal_vt_write(terminal, base, raw.count)
            }
        }

        // When the server supports lazy TSP (`tspWindow`), it sends the TSP restore header
        // asynchronously after `paneBootstrapReady` rather than inline inside the bootstrap.
        // Keep the existing TSP surface mounted until that header lands so reconnecting never
        // flickers back to the underlying terminal or destroys the composer. If the server has
        // no TSP state (e.g. omp exited to shell while disconnected), clear the stale surface
        // once the grace window elapses with no TSP update.
        let deferTspResetForLazyHeader = expectLazyTsp && tspUpdates.isEmpty && exitStatus == nil && hasActiveTspSurface
        deferredLazyTspResetTask?.cancel()
        deferredLazyTspResetTask = nil
        if !deferTspResetForLazyHeader {
            isApplyingAtomicBootstrap = true
            tspSession.handleFullReset()
            for (update, payload) in tspUpdates {
                applyTspUpdate(update, payload: payload)
            }
            if let exitStatus {
                exitedStatus = exitStatus
                unsentComposerDrafts.removeAll()
                tspSession.handleProcessExit()
            } else {
                exitedStatus = nil
            }
            isApplyingAtomicBootstrap = false
            syncActiveTspSurfaceFlag()
            tspRevision &+= 1
        } else {
            exitedStatus = nil
            let gen = generation
            deferredLazyTspResetTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(Self.deferredLazyTspResetGraceSeconds))
                guard let self, !Task.isCancelled, self.bootstrapGeneration == gen else { return }
                self.deferredLazyTspResetTask = nil
                self.isApplyingAtomicBootstrap = true
                self.tspSession.handleFullReset()
                self.isApplyingAtomicBootstrap = false
                self.unsentComposerDrafts.removeAll()
                self.syncActiveTspSurfaceFlag()
                self.tspRevision &+= 1
            }
        }

        isBootstrapped = true
        terminalRevision &+= 1
        onBootstrapReady?(generation)
    }

    private func syncActiveTspSurfaceFlag() {
        let surface = tspSession.activeSurface
        let active = surface != nil
        if hasActiveTspSurface != active {
            hasActiveTspSurface = active
        }
        let nextSessionTitle = Self.extractOmpSessionTitle(from: surface)
        if ompSessionTitle != nextSessionTitle {
            ompSessionTitle = nextSessionTitle
        }
    }

    // MARK: - Live Updates

    func applyLiveDisplay(_ data: Data) {
        guard let terminal, !data.isEmpty else { return }
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            ghostty_terminal_vt_write(terminal, base, raw.count)
        }
        terminalRevision &+= 1
    }

    func applyAuthoritativeResize(_ size: MuxPaneSize) {
        self.size = size
        guard let terminal else { return }
        _ = ghostty_terminal_resize(
            terminal,
            max(1, size.columns),
            max(1, size.rows),
            UInt32(max(1, size.cellWidthPixels)),
            UInt32(max(1, size.cellHeightPixels))
        )
        terminalRevision &+= 1
    }

    func applyAuthoritativeClear(_ kind: MuxClearKind) {
        guard let terminal else { return }
        _ = ghostty_terminal_clear_screen(terminal, kind == .history)
        terminalRevision &+= 1
    }

    func applyProcessMetadata(_ metadata: MuxProcessMetadata) {
        if let exe = metadata.executableBasename, !exe.isEmpty {
            self.executableBasename = exe
        }
    }

    func applyExit(status: Int32) {
        if isBootstrapping {
            pendingBootstrapExitStatus = status
            return
        }
        deferredLazyTspResetTask?.cancel()
        deferredLazyTspResetTask = nil
        isApplyingLazyHeader = false
        pendingLazyHeaderUpdates.removeAll(keepingCapacity: false)
        unsentComposerDrafts.removeAll()
        exitedStatus = status
        tspSession.handleProcessExit()
        syncActiveTspSurfaceFlag()
        tspRevision &+= 1
    }

    func handleTspApplied(_ update: MuxTspApplied, payload: Data) {
        deferredLazyTspResetTask?.cancel()
        deferredLazyTspResetTask = nil
        if isBootstrapping {
            pendingBootstrapTspUpdates.append((update, payload))
            return
        }
        // Buffer the entire lazy restore header + initial window and apply it atomically on
        // `tspWindow` so `tspSession.activeSurface` is never nil mid-transfer.
        if update.lazyHeader == true {
            isApplyingLazyHeader = true
            pendingLazyHeaderUpdates = [(update, payload)]
            return
        }
        if isApplyingLazyHeader {
            if update.reset == true {
                // Non-lazy reset supersedes any in-progress lazy header so buffering can never wedge.
                isApplyingLazyHeader = false
                pendingLazyHeaderUpdates.removeAll(keepingCapacity: false)
            } else {
                pendingLazyHeaderUpdates.append((update, payload))
                return
            }
        }
        if update.reset == true && update.lazyHeader != true {
            unsentComposerDrafts.removeAll()
        }
        let revBefore = tspRevision
        applyTspUpdate(update, payload: payload)
        syncActiveTspSurfaceFlag()
        if tspRevision == revBefore {
            tspRevision &+= 1
        }
    }

    func handleTspWindow(_ window: MuxTspWindow) {
        deferredLazyTspResetTask?.cancel()
        deferredLazyTspResetTask = nil
        if isApplyingLazyHeader {
            let buffered = pendingLazyHeaderUpdates
            pendingLazyHeaderUpdates.removeAll(keepingCapacity: false)
            isApplyingLazyHeader = false
            isApplyingAtomicBootstrap = true
            for (update, payload) in buffered {
                applyTspUpdate(update, payload: payload, notifyComposers: false)
            }
            tspSession.applyWindowState(
                surfaceID: window.surfaceID, incarnation: window.incarnation, olderCount: window.olderCount
            )
            isApplyingAtomicBootstrap = false
            if !composers.isEmpty, let surface = tspSession.activeSurface {
                for reference in composers.values {
                    if let composer = reference.coordinator {
                        syncComposer(composer, with: surface, forceNodeResync: true)
                        if isConnectionReady {
                            composer.handleConnectionReady()
                        }
                    }
                }
            }
        } else {
            tspSession.applyWindowState(
                surfaceID: window.surfaceID, incarnation: window.incarnation, olderCount: window.olderCount
            )
        }
        syncActiveTspSurfaceFlag()
        tspRevision &+= 1
    }

    private func applyTspUpdate(_ update: MuxTspApplied, payload: Data, notifyComposers: Bool = true) {
        let applied = TspAppliedUpdate(
            payload: payload,
            surfaceID: update.surfaceID,
            incarnation: update.incarnation,
            producerSequence: update.producerSequence,
            updateSequence: update.updateSequence,
            transient: update.transient,
            reset: update.reset == true,
            removedBlobIDs: update.removedBlobIDs ?? []
        )
        tspSession.handleAppliedPayload(applied)
        // Consume editor echoes at ingress. SwiftUI can defer or coalesce dock updates
        // while the transcript is streaming; neither should delay releasing queued edits.
        guard notifyComposers, !composers.isEmpty, let surface = tspSession.activeSurface,
              update.surfaceID == surface.id else { return }
        for reference in composers.values {
            if let composer = reference.coordinator {
                syncComposer(composer, with: surface)
            }
        }
    }

    // MARK: - Viewport & Input

    func scrollViewport(deltaRows: Int32) {
        guard let terminal, deltaRows != 0 else { return }
        let behavior = GhosttyTerminalScrollViewport(
            tag: GHOSTTY_SCROLL_VIEWPORT_DELTA,
            value: GhosttyTerminalScrollViewportValue(delta: Int(deltaRows))
        )
        ghostty_terminal_scroll_viewport(terminal, behavior)
        terminalRevision &+= 1
    }

    enum PasteEncodeOutcome: Equatable {
        case encoded(Data)
        case requiresConfirmation
        case failed
    }

    func registerComposer(_ composer: TspIosComposerCoordinator) {
        composer.pane = self
        composers[ObjectIdentifier(composer)] = ComposerReference(coordinator: composer)
        let savedDraft = unsentComposerDraft(
            surfaceID: composer.surfaceID,
            incarnation: composer.surfaceIncarnation,
            nodeID: composer.nodeID
        )
        if let surface = tspSession.activeSurface {
            syncComposer(composer, with: surface)
        }
        composer.restoreSavedDraftIfNeeded(savedDraft)
    }

    func unregisterComposer(_ composer: TspIosComposerCoordinator) {
        composers.removeValue(forKey: ObjectIdentifier(composer))
    }

    func setConnectionReady(_ ready: Bool) {
        isConnectionReady = ready
        guard ready else { return }
        for reference in composers.values {
            reference.coordinator?.handleConnectionReady()
        }
    }

    private func composerDraftKey(surfaceID: String, incarnation: UInt64?, nodeID: String) -> String {
        "\(surfaceID):\(incarnation ?? 0):\(nodeID)"
    }

    func saveUnsentComposerDraft(surfaceID: String, incarnation: UInt64?, nodeID: String, text: String, cursor: Int) {
        let key = composerDraftKey(surfaceID: surfaceID, incarnation: incarnation, nodeID: nodeID)
        if text.isEmpty {
            unsentComposerDrafts.removeValue(forKey: key)
        } else {
            unsentComposerDrafts[key] = (text, cursor)
        }
    }

    func clearUnsentComposerDraft(surfaceID: String, incarnation: UInt64?, nodeID: String) {
        unsentComposerDrafts.removeValue(forKey: composerDraftKey(surfaceID: surfaceID, incarnation: incarnation, nodeID: nodeID))
    }

    func unsentComposerDraft(surfaceID: String, incarnation: UInt64?, nodeID: String) -> (text: String, cursor: Int)? {
        unsentComposerDrafts[composerDraftKey(surfaceID: surfaceID, incarnation: incarnation, nodeID: nodeID)]
    }

    private func syncComposer(_ composer: TspIosComposerCoordinator, with surface: TspSurface, forceNodeResync: Bool = false) {
        guard surface.id == composer.surfaceID,
              let node = surface.document.node(composer.nodeID) else { return }
        composer.updateSurfaceIncarnation(surface.incarnation, forceNodeResync: forceNodeResync)
        composer.applyProgramNode(node)
    }

    var isBracketedPasteEnabled: Bool {
        guard let terminal else { return false }
        var cfg = GhosttyTerminalModeConfig(mode: ghostty_mode_new(2004, false), value: false)
        guard ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_MODE, &cfg) == GHOSTTY_SUCCESS else {
            return false
        }
        return cfg.value
    }

    func encodePaste(_ text: String, allowUnsafe: Bool = false) -> PasteEncodeOutcome {
        guard !text.isEmpty else { return .failed }
        let bracketed = isBracketedPasteEnabled
        var inputBytes = Array(text.utf8).map { CChar(bitPattern: $0) }
        if !bracketed && !allowUnsafe {
            let safe = inputBytes.withUnsafeBufferPointer { buf -> Bool in
                guard let base = buf.baseAddress else { return true }
                return ghostty_paste_is_safe(base, buf.count)
            }
            if !safe || text.contains("\n") || text.contains("\r") {
                return .requiresConfirmation
            }
        }

        var needed: Int = 0
        let probe = inputBytes.withUnsafeMutableBufferPointer { inBuf in
            ghostty_paste_encode(inBuf.baseAddress, inBuf.count, bracketed, nil, 0, &needed)
        }
        guard (probe == GHOSTTY_SUCCESS || probe == GHOSTTY_OUT_OF_SPACE), needed > 0 else {
            return .failed
        }
        var outBuf = [CChar](repeating: 0, count: needed)
        var written: Int = 0
        let encoded = inputBytes.withUnsafeMutableBufferPointer { inBuf in
            outBuf.withUnsafeMutableBufferPointer { dst in
                ghostty_paste_encode(inBuf.baseAddress, inBuf.count, bracketed, dst.baseAddress, dst.count, &written)
            }
        }
        guard encoded == GHOSTTY_SUCCESS, written > 0 else {
            return .failed
        }
        return .encoded(Data(outBuf.prefix(written).map { UInt8(bitPattern: $0) }))
    }

    @discardableResult
    func sendTerminalInput(_ data: Data) -> Bool {
        guard !isExited else { return false }
        guard !data.isEmpty else { return true }
        let accepted = onSendInput?(data) ?? false
        if !accepted {
            onInputRejected?()
        }
        return accepted
    }

    /// Reads the current viewport rows as plain text (used by unit tests and accessibility).
    func readViewportText() -> String {
        guard let terminal, let renderState else { return "" }
        guard ghostty_render_state_update(renderState, terminal) == GHOSTTY_SUCCESS else { return "" }
        defer { _ = ghostty_render_state_clean(renderState) }

        var rowIter: GhosttyRenderStateRowIterator?
        guard ghostty_render_state_row_iterator_new(nil, &rowIter) == GHOSTTY_SUCCESS,
              let rowIter else { return "" }
        defer { ghostty_render_state_row_iterator_free(rowIter) }

        var rowIterPtr: GhosttyRenderStateRowIterator? = rowIter
        guard ghostty_render_state_get(renderState, GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR, &rowIterPtr) == GHOSTTY_SUCCESS else {
            return ""
        }

        var cells: GhosttyRenderStateRowCells?
        guard ghostty_render_state_row_cells_new(nil, &cells) == GHOSTTY_SUCCESS,
              let cells else { return "" }
        defer { ghostty_render_state_row_cells_free(cells) }

        var lines: [String] = []
        var codepoints = [UInt32](repeating: 0, count: 16)
        while ghostty_render_state_row_iterator_next(rowIter) {
            var cellsPtr: GhosttyRenderStateRowCells? = cells
            guard ghostty_render_state_row_get(rowIter, GHOSTTY_RENDER_STATE_ROW_DATA_CELLS, &cellsPtr) == GHOSTTY_SUCCESS else {
                continue
            }
            var line = ""
            while ghostty_render_state_row_cells_next(cells) {
                var len: UInt32 = 0
                if ghostty_render_state_row_cells_get(cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_LEN, &len) == GHOSTTY_SUCCESS,
                   len > 0 {
                    if Int(len) > codepoints.count {
                        codepoints = [UInt32](repeating: 0, count: Int(len))
                    }
                    let got = codepoints.withUnsafeMutableBufferPointer { buf in
                        ghostty_render_state_row_cells_get(cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_BUF, buf.baseAddress)
                    }
                    if got == GHOSTTY_SUCCESS {
                        for i in 0..<Int(len) {
                            if let scalar = UnicodeScalar(codepoints[i]) {
                                line.unicodeScalars.append(scalar)
                            }
                        }
                    }
                } else {
                    line.append(" ")
                }
            }
            while line.last == " " { line.removeLast() }
            lines.append(line)
        }
        while lines.last?.isEmpty == true { lines.removeLast() }
        return lines.joined(separator: "\n")
    }
}
