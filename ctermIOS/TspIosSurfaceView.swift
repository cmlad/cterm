import SwiftUI
import UIKit

struct TspIosSurfaceView: View {
    let pane: IosPaneModel
    let tspRevision: UInt64
    let isActivePane: Bool
    let onResize: (MuxPaneSize) -> Void

    @Environment(\.displayScale) private var displayScale
    @State private var pinnedToBottom = true
    @State private var lastReportedCols = 80
    @State private var lastCellW: Double = 8
    @State private var lastCellH: Double = 17
    @State private var widgetState = TspIosWidgetState()
    @State private var transcriptController = TspIosTranscriptController()

    var body: some View {
        let _ = tspRevision
        if let surface = pane.tspSession.activeSurface {
            let doc = surface.document
            let presentedSurfaceID = surface.id
            let presentedIncarnation = surface.incarnation
            let presentedSequence = surface.highestAppliedUpdateSequence
            let foldVersion = pane.tspSession.localFoldVersion
            let blobVersion = pane.tspSession.blobVersion
            let mainVersion = doc.mainNode?.subtreeVersion ?? tspRevision
            let mainSnapshot = pane.mainRegionCache.resolve(
                surfaceID: presentedSurfaceID,
                mainVersion: mainVersion,
                foldVersion: foldVersion,
                doc: doc,
                session: pane.tspSession
            )
            let dockLayout = Self.dockAndLayerRegions(in: doc)
            let layout = RootLayout(
                scrollIDs: mainSnapshot.scrollIDs,
                dockIDs: dockLayout.dockIDs,
                inlineOverlayIDs: dockLayout.inlineOverlayIDs,
                overlayIDs: dockLayout.overlayIDs,
                toastIDs: dockLayout.toastIDs
            )
            let isBusy = Self.hasBusyIndicatorFast(in: doc)
            let transientTarget = Self.resolveTransientScroll(in: doc, layout: layout)

            ZStack(alignment: .bottom) {
                TspIosPalette.canvasBg.ignoresSafeArea()

                VStack(spacing: 0) {
                    ZStack(alignment: .bottomTrailing) {
                        TspIosTranscriptTableView(
                            pane: pane,
                            rows: mainSnapshot.rows,
                            surfaceID: presentedSurfaceID,
                            mainVersion: mainVersion,
                            foldVersion: foldVersion,
                            blobVersion: blobVersion,
                            document: doc,
                            session: pane.tspSession,
                            widgetState: widgetState,
                            controller: transcriptController,
                            onNeedOlderHistory: { [weak pane] in pane?.tspSession.requestLoadOlderHistory() },
                            pinnedToBottom: $pinnedToBottom
                        )
                        .background(
                            PresentationAckHook(
                                isActivePane: isActivePane,
                                surfaceID: presentedSurfaceID,
                                incarnation: presentedIncarnation,
                                sequence: presentedSequence
                            ) {
                                guard isActivePane else { return }
                                _ = Self.executePresentationAndAck(
                                    session: pane.tspSession,
                                    surfaceID: presentedSurfaceID,
                                    incarnation: presentedIncarnation,
                                    sequence: presentedSequence,
                                    transientTarget: transientTarget,
                                    pinnedToBottom: pinnedToBottom,
                                    cols: lastReportedCols,
                                    cellW: lastCellW,
                                    cellH: lastCellH,
                                    performScroll: { action in
                                        switch action {
                                        case .reveal(let id):
                                            transcriptController.scrollToNode(id: id, position: .middle, animated: true)
                                        case .top(let id):
                                            pinnedToBottom = false
                                            transcriptController.scrollToNode(id: id, position: .top, animated: false)
                                        case .bottom:
                                            pinnedToBottom = true
                                            transcriptController.scrollToBottomIfNeeded(
                                                mainVersion: mainVersion,
                                                foldVersion: foldVersion,
                                                blobVersion: blobVersion,
                                                force: transientTarget == .bottom
                                            )
                                        case .node(let id):
                                            transcriptController.scrollToNode(id: id, position: .middle, animated: false)
                                        }
                                    }
                                )
                            }
                        )

                        if !pinnedToBottom {
                            Button {
                                pinnedToBottom = true
                                transcriptController.scrollToBottom(animated: true)
                            } label: {
                                Label("Latest", systemImage: "arrow.down")
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(TspIosPalette.overlayBg)
                                    .foregroundStyle(TspIosPalette.fg)
                                    .clipShape(Capsule())
                                    .overlay(Capsule().stroke(TspIosPalette.border, lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                            .padding(12)
                        }
                    }

                    if !layout.inlineOverlayIDs.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(layout.inlineOverlayIDs, id: \.self) { childID in
                                TspIosNodeView(
                                    nodeID: childID,
                                    subtreeVersion: doc.node(childID)?.subtreeVersion ?? tspRevision,
                                    document: doc,
                                    surfaceID: surface.id,
                                    session: pane.tspSession,
                                    isBusy: isBusy,
                                    widgetState: widgetState
                                )
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.bottom, 6)
                    }

                    if !layout.dockIDs.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(layout.dockIDs, id: \.self) { childID in
                                TspIosNodeView(
                                    nodeID: childID,
                                    subtreeVersion: doc.node(childID)?.subtreeVersion ?? tspRevision,
                                    document: doc,
                                    surfaceID: surface.id,
                                    session: pane.tspSession,
                                    isBusy: isBusy,
                                    widgetState: widgetState
                                )
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.top, 4)
                        .padding(.bottom, 8)
                        .background(TspIosPalette.canvasBg)
                        .disabled(pane.isExited)
                        .opacity(pane.isExited ? 0.5 : 1.0)
                    }
                }

                if !layout.overlayIDs.isEmpty {
                    Color.black.opacity(0.55)
                        .ignoresSafeArea()
                        .onTapGesture {
                            if let topID = layout.overlayIDs.last, let topNode = doc.node(topID) {
                                TspIosInteractions.dismissModalOverlay(
                                    top: topNode,
                                    document: doc,
                                    surfaceID: surface.id,
                                    session: pane.tspSession
                                )
                            } else {
                                pane.tspSession.sendRawPty(Data([0x1B]))
                            }
                        }
                    VStack(spacing: 10) {
                        ForEach(layout.overlayIDs, id: \.self) { childID in
                            TspIosNodeView(
                                nodeID: childID,
                                subtreeVersion: doc.node(childID)?.subtreeVersion ?? tspRevision,
                                document: doc,
                                surfaceID: surface.id,
                                session: pane.tspSession,
                                isBusy: isBusy,
                                widgetState: widgetState
                            )
                        }
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                }

                if !layout.toastIDs.isEmpty || widgetState.copiedFeedbackText != nil {
                    VStack(spacing: 6) {
                        if let copied = widgetState.copiedFeedbackText {
                            Text(copied)
                                .font(TspIosPalette.bodyFont(size: 12.5, weight: .medium))
                                .foregroundStyle(TspIosPalette.success)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(TspIosPalette.overlayBg)
                                .clipShape(Capsule())
                                .overlay(Capsule().stroke(TspIosPalette.success.opacity(0.5), lineWidth: 1))
                        }
                        ForEach(layout.toastIDs, id: \.self) { childID in
                            TspIosNodeView(
                                nodeID: childID,
                                subtreeVersion: doc.node(childID)?.subtreeVersion ?? tspRevision,
                                document: doc,
                                surfaceID: surface.id,
                                session: pane.tspSession,
                                isBusy: isBusy,
                                widgetState: widgetState
                            )
                        }
                    }
                    .padding(.bottom, 72)
                }
            }
            .environment(pane)
            .sheet(
                isPresented: Binding(
                    get: { widgetState.expandedMarkText != nil },
                    set: { if !$0 { widgetState.expandedMarkText = nil } }
                )
            ) {
                NavigationStack {
                    TspIosSelectableTextSheetView(text: widgetState.expandedMarkText ?? "")
                        .ignoresSafeArea(edges: .bottom)
                        .navigationTitle("Expanded Text")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .topBarLeading) {
                                Button("Copy") {
                                    if let text = widgetState.expandedMarkText {
                                        UIPasteboard.general.string = text
                                    }
                                }
                            }
                            ToolbarItem(placement: .topBarTrailing) {
                                Button("Done") {
                                    widgetState.expandedMarkText = nil
                                }
                            }
                        }
                }
            }
            .sheet(
                isPresented: Binding(
                    get: { widgetState.selectableTextSheet != nil },
                    set: { if !$0 { widgetState.selectableTextSheet = nil } }
                )
            ) {
                NavigationStack {
                    TspIosSelectableTextSheetView(text: widgetState.selectableTextSheet ?? "")
                        .ignoresSafeArea(edges: .bottom)
                        .navigationTitle("Select Text")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .topBarLeading) {
                                Button("Copy All") {
                                    if let text = widgetState.selectableTextSheet {
                                        UIPasteboard.general.string = text
                                    }
                                }
                            }
                            ToolbarItem(placement: .topBarTrailing) {
                                Button("Done") {
                                    widgetState.selectableTextSheet = nil
                                }
                            }
                        }
                }
            }
            .sheet(
                item: Binding(
                    get: { widgetState.pasteEditorRequest },
                    set: { widgetState.pasteEditorRequest = $0 }
                )
            ) { req in
                TspIosPasteEditorSheetView(
                    request: req,
                    onSave: { updated in
                        if updated != req.text {
                            pane.tspSession.sendChange(
                                surfaceId: req.surfaceID,
                                nodeId: req.nodeID,
                                value: .string(updated)
                            )
                        }
                        widgetState.pasteEditorRequest = nil
                    },
                    onCancel: {
                        widgetState.pasteEditorRequest = nil
                    }
                )
            }
            .onGeometryChange(for: CGSize.self) { proxy in
                proxy.size
            } action: { newSize in
                reportGeometry(newSize)
            }
        }
    }

    private func reportGeometry(_ size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        let font = UIFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        let cw = max(6.0, ceil(("M" as NSString).size(withAttributes: [.font: font]).width))
        let ch = max(12.0, ceil(font.lineHeight + 2))
        let cols = max(20, Int(floor(size.width / cw)))
        let rows = max(8, Int(floor(size.height / ch)))
        lastReportedCols = cols
        lastCellW = cw
        lastCellH = ch
        let scale = max(1.0, displayScale)
        onResize(MuxPaneSize(
            rows: UInt16(min(Int(UInt16.max), rows)),
            columns: UInt16(min(Int(UInt16.max), cols)),
            cellWidthPixels: UInt16(max(1, Int((cw * scale).rounded()))),
            cellHeightPixels: UInt16(max(1, Int((ch * scale).rounded()))),
            cellWidthPoints: cw,
            cellHeightPoints: ch
        ))
    }

    struct RootLayout: Equatable {
        var scrollIDs: [String] = []
        var dockIDs: [String] = []
        var inlineOverlayIDs: [String] = []
        var overlayIDs: [String] = []
        var toastIDs: [String] = []
    }

    enum TransientScrollTarget: Equatable {
        case reveal(String)
        case top(String)
        case bottom
        case node(String)
    }

    static func resolveTransientScroll(
        in doc: TspDocument,
        layout: RootLayout
    ) -> TransientScrollTarget? {
        if let reveal = doc.pendingReveal, layout.scrollIDs.contains(reveal.id) {
            return .reveal(reveal.id)
        }
        if let scroll = doc.pendingScroll {
            switch scroll.amount {
            case "top":
                if let firstID = layout.scrollIDs.first {
                    return .top(firstID)
                }
            case "bottom":
                return .bottom
            default:
                if !scroll.id.isEmpty, layout.scrollIDs.contains(scroll.id) {
                    return .node(scroll.id)
                }
            }
        }
        return nil
    }

    @discardableResult
    static func executePresentationAndAck(
        session: TspSession,
        surfaceID: String,
        incarnation: UInt64,
        sequence: UInt64,
        transientTarget: TransientScrollTarget?,
        pinnedToBottom: Bool,
        cols: Int,
        cellW: Double,
        cellH: Double,
        performScroll: (TransientScrollTarget) -> Void
    ) -> Bool {
        guard let surface = session.activeSurface,
              surface.id == surfaceID,
              surface.incarnation == incarnation,
              surface.highestAppliedUpdateSequence == sequence else {
            return false
        }
        let consumed: Bool
        if let target = transientTarget {
            performScroll(target)
            consumed = true
            switch target {
            case .reveal(let id):
                if surface.document.pendingReveal?.id == id {
                    surface.document.pendingReveal = nil
                }
            case .top:
                if surface.document.pendingScroll?.amount == "top" {
                    surface.document.pendingScroll = nil
                }
            case .bottom:
                if surface.document.pendingScroll?.amount == "bottom" {
                    surface.document.pendingScroll = nil
                }
            case .node(let id):
                if surface.document.pendingScroll?.id == id {
                    surface.document.pendingScroll = nil
                }
            }
        } else {
            if pinnedToBottom {
                performScroll(.bottom)
            }
            consumed = false
        }
        session.didDrawFrame(
            cols: cols,
            cellW: cellW,
            cellH: cellH,
            consumedTransients: consumed,
            presentedSurfaceID: surfaceID,
            presentedIncarnation: incarnation,
            presentedSequence: sequence
        )
        return consumed
    }

    static func dockAndLayerRegions(in doc: TspDocument) -> RootLayout {
        var layout = RootLayout()
        let hasRegions = doc.mainNode != nil || doc.dockNode != nil || doc.layerNode != nil
        if hasRegions {
            if let dock = doc.dockNode, !dock.isHidden {
                layout.dockIDs = dock.children.filter { id in
                    guard let n = doc.node(id) else { return false }
                    return TspIosNodeView.hasVisibleContent(n, in: doc, inDock: true)
                }
            }
            if let layer = doc.layerNode, !layer.isHidden {
                for childID in layer.children {
                    guard let child = doc.node(childID), !child.isHidden else { continue }
                    if child.kind == "toast" || child.props["layer"]?.stringValue == "toast" {
                        layout.toastIDs.append(childID)
                    } else if TspSession.isModalOverlayNode(child) {
                        layout.overlayIDs.append(childID)
                    } else {
                        layout.inlineOverlayIDs.append(childID)
                    }
                }
            }
            return layout
        }
        for childID in doc.root.children {
            guard let child = doc.node(childID), !child.isHidden else { continue }
            let layer = child.props["layer"]?.stringValue
            let role = child.role
            if child.kind == "toast" || layer == "toast" {
                layout.toastIDs.append(childID)
            } else if child.kind == "overlay" || child.kind == "picker" || layer == "modal" || layer == "overlay" {
                layout.overlayIDs.append(childID)
            } else if role == "dock" || child.kind == "editor" || child.kind == "input" {
                layout.dockIDs.append(childID)
            }
        }
        return layout
    }

    static func layoutRegions(in doc: TspDocument) -> RootLayout {
        var layout = dockAndLayerRegions(in: doc)
        let hasRegions = doc.mainNode != nil || doc.dockNode != nil || doc.layerNode != nil
        if hasRegions {
            if let main = doc.mainNode, !main.isHidden {
                layout.scrollIDs = main.children.filter { id in
                    guard let n = doc.node(id) else { return false }
                    return TspIosNodeView.hasVisibleContent(n, in: doc, inDock: false)
                }
            }
            return layout
        }

        for childID in doc.root.children {
            guard let child = doc.node(childID), !child.isHidden else { continue }
            let layer = child.props["layer"]?.stringValue
            let role = child.role
            if child.kind == "toast" || layer == "toast"
                || child.kind == "overlay" || child.kind == "picker" || layer == "modal" || layer == "overlay"
                || role == "dock" || child.kind == "editor" || child.kind == "input" {
                continue
            }
            if TspIosNodeView.hasVisibleContent(child, in: doc, inDock: false) {
                layout.scrollIDs.append(childID)
            }
        }
        return layout
    }

    /// Mirrors macOS `TspSurfaceView.reconcileMain` custom spacing so turns, compact tool rows,
    /// and intro blocks have identical vertical rhythm without oversized gaps.
    static func bottomSpacing(
        at index: Int,
        in ids: [String],
        doc: TspDocument,
        session: TspSession
    ) -> CGFloat {
        guard index < ids.count - 1, let node = doc.node(ids[index]) else { return 0 }
        let nextNode = doc.node(ids[index + 1])
        let role = node.role ?? ""
        let nextRole = nextNode?.role ?? ""

        func isCompactToolRow(_ n: TspNode) -> Bool {
            guard n.kind == "tool", n.props["confirm"] == nil else { return false }
            let status = n.props["status"]?.stringValue
            guard status != "error", status != "failed" else { return false }
            let defaultCollapsed = n.props["collapsed"]?.boolValue ?? true
            return n.children.isEmpty || session.effectiveCollapsed(node: n, defaultValue: defaultCollapsed)
        }

        if isCompactToolRow(node), let nextNode, isCompactToolRow(nextNode) {
            return 1
        }
        if role == "omp.welcome" || role == "omp.welcome.block" {
            if nextRole.hasPrefix("omp.notice.") { return 10 }
            if nextRole == "omp.user" || nextRole == "omp.assistant" { return 18 }
        }
        if role.hasPrefix("omp.notice."), nextRole == "omp.user" || nextRole == "omp.assistant" {
            return 18
        }
        if role == "omp.user" {
            return 13
        }
        if role == "omp.assistant" {
            let hasUsage = node.children.contains { cid in
                doc.node(cid).map { $0.role == "omp.turn.usage" && !$0.isHidden } ?? false
            }
            if hasUsage || nextRole == "omp.user" { return 14 }
            return 6
        }
        return 6
    }

    /// Computes clamped bottom contentOffset.y for a UIScrollView so programmatic bottom pinning
    /// can never overshoot past the end of content into a blank black viewport.
    static func clampedBottomOffsetY(
        contentHeight: CGFloat,
        boundsHeight: CGFloat,
        topInset: CGFloat,
        bottomInset: CGFloat
    ) -> CGFloat {
        max(-topInset, contentHeight - boundsHeight + bottomInset)
    }

    /// O(dock + active tail) busy check — avoids scanning 10,000+ historical nodes on every keystroke.
    static func hasBusyIndicatorFast(in doc: TspDocument) -> Bool {
        func subtreeHasBusy(_ nodeID: String, depth: Int) -> Bool {
            guard depth < 12, let node = doc.node(nodeID), !node.isHidden else { return false }
            if node.kind == "spinner" || node.kind == "shimmer" {
                return true
            }
            for childID in node.children {
                if subtreeHasBusy(childID, depth: depth + 1) {
                    return true
                }
            }
            return false
        }
        if let dock = doc.dockNode, !dock.isHidden {
            if subtreeHasBusy(dock.id, depth: 0) { return true }
        }
        if let main = doc.mainNode, !main.isHidden {
            for childID in main.children.suffix(4).reversed() {
                if subtreeHasBusy(childID, depth: 0) { return true }
            }
            return false
        }
        // Fallback for non-region docs (small test surfaces).
        for childID in doc.root.children.suffix(8).reversed() {
            if subtreeHasBusy(childID, depth: 0) { return true }
        }
        return false
    }
}

// MARK: - Incremental `main` Region Cache (O(1) on Dock-Only Updates)

struct TspIosTranscriptRowItem: Equatable {
    let id: String
    let subtreeVersion: UInt64
    let bottomGap: CGFloat
}

@MainActor
final class TspIosMainRegionCache {
    struct Snapshot {
        let scrollIDs: [String]
        let rows: [TspIosTranscriptRowItem]
    }

    private var lastSurfaceID: String = ""
    private weak var lastDocument: TspDocument?
    private var lastMainVersion: UInt64 = .max
    private var lastFoldVersion: UInt64 = .max
    private var visibilityCache: [String: (subtreeVersion: UInt64, visible: Bool)] = [:]
    private var cachedSnapshot = Snapshot(scrollIDs: [], rows: [])
    private(set) var recomputeCount: Int = 0

    func resolve(
        surfaceID: String,
        mainVersion: UInt64,
        foldVersion: UInt64,
        doc: TspDocument,
        session: TspSession
    ) -> Snapshot {
        let surfaceChanged = surfaceID != lastSurfaceID || doc !== lastDocument
        if !surfaceChanged && mainVersion == lastMainVersion && foldVersion == lastFoldVersion {
            return cachedSnapshot
        }
        if surfaceChanged {
            visibilityCache.removeAll(keepingCapacity: true)
        }
        lastSurfaceID = surfaceID
        lastDocument = doc
        lastMainVersion = mainVersion
        lastFoldVersion = foldVersion
        recomputeCount += 1

        let rawChildren: [String]
        if doc.mainNode != nil || doc.dockNode != nil || doc.layerNode != nil {
            rawChildren = (doc.mainNode?.isHidden == false) ? (doc.mainNode?.children ?? []) : []
        } else {
            rawChildren = doc.root.children.filter { cid in
                guard let child = doc.node(cid), !child.isHidden else { return false }
                let layer = child.props["layer"]?.stringValue
                let role = child.role
                return !(child.kind == "toast" || layer == "toast"
                    || child.kind == "overlay" || child.kind == "picker" || layer == "modal" || layer == "overlay"
                    || role == "dock" || child.kind == "editor" || child.kind == "input")
            }
        }

        var visibleIDs: [String] = []
        visibleIDs.reserveCapacity(rawChildren.count)
        for cid in rawChildren {
            guard let node = doc.node(cid) else { continue }
            let visible: Bool
            if let hit = visibilityCache[cid], hit.subtreeVersion == node.subtreeVersion {
                visible = hit.visible
            } else {
                visible = TspIosNodeView.hasVisibleContent(node, in: doc, inDock: false)
                visibilityCache[cid] = (node.subtreeVersion, visible)
            }
            if visible {
                visibleIDs.append(cid)
            }
        }

        if visibilityCache.count > rawChildren.count * 2 + 64 {
            let live = Set(rawChildren)
            visibilityCache = visibilityCache.filter { live.contains($0.key) }
        }

        var rows: [TspIosTranscriptRowItem] = []
        rows.reserveCapacity(visibleIDs.count)
        for idx in visibleIDs.indices {
            let cid = visibleIDs[idx]
            let ver = doc.node(cid)?.subtreeVersion ?? 0
            let gap = TspIosSurfaceView.bottomSpacing(at: idx, in: visibleIDs, doc: doc, session: session)
            rows.append(TspIosTranscriptRowItem(id: cid, subtreeVersion: ver, bottomGap: gap))
        }

        let snap = Snapshot(scrollIDs: visibleIDs, rows: rows)
        cachedSnapshot = snap
        return snap
    }
}

// MARK: - Native UIKit Virtualized Transcript (`UITableView` + `UIHostingConfiguration`)

@MainActor
final class TspIosTranscriptController {
    weak var coordinator: TspIosTranscriptTableView.Coordinator?

    func scrollToBottomIfNeeded(
        mainVersion: UInt64,
        foldVersion: UInt64,
        blobVersion: UInt64,
        force: Bool
    ) {
        coordinator?.scrollToBottomIfNeeded(
            mainVersion: mainVersion,
            foldVersion: foldVersion,
            blobVersion: blobVersion,
            force: force
        )
    }

    func scrollToBottom(animated: Bool) {
        coordinator?.scrollToBottom(animated: animated)
    }

    func scrollToNode(id: String, position: UITableView.ScrollPosition, animated: Bool) {
        coordinator?.scrollToNode(id: id, position: position, animated: animated)
    }
}

struct TspIosTranscriptTableView: UIViewRepresentable {
    let pane: IosPaneModel
    let rows: [TspIosTranscriptRowItem]
    let surfaceID: String
    let mainVersion: UInt64
    let foldVersion: UInt64
    let blobVersion: UInt64
    let document: TspDocument
    let session: TspSession
    let widgetState: TspIosWidgetState
    let controller: TspIosTranscriptController
    let onNeedOlderHistory: () -> Void
    @Binding var pinnedToBottom: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(
            pane: pane,
            surfaceID: surfaceID,
            document: document,
            session: session,
            widgetState: widgetState,
            onNeedOlderHistory: onNeedOlderHistory
        )
    }

    func makeUIView(context: Context) -> TspIosTranscriptUITableView {
        let tableView = TspIosTranscriptUITableView(frame: .zero, style: .plain)
        tableView.backgroundColor = .clear
        tableView.separatorStyle = .none
        tableView.allowsSelection = false
        tableView.keyboardDismissMode = .interactive
        tableView.showsVerticalScrollIndicator = true
        tableView.showsHorizontalScrollIndicator = false
        tableView.contentInset = UIEdgeInsets(top: 10, left: 0, bottom: 10, right: 0)
        tableView.contentInsetAdjustmentBehavior = .never
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 64
        tableView.sectionHeaderHeight = 0
        tableView.sectionFooterHeight = 0
        tableView.estimatedSectionHeaderHeight = 0
        tableView.estimatedSectionFooterHeight = 0
        tableView.tableHeaderView = UIView(frame: CGRect(x: 0, y: 0, width: 0, height: CGFloat.leastNonzeroMagnitude))
        tableView.tableFooterView = UIView(frame: CGRect(x: 0, y: 0, width: 0, height: CGFloat.leastNonzeroMagnitude))
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: Coordinator.cellID)
        tableView.dataSource = context.coordinator
        tableView.delegate = context.coordinator

        let coord = context.coordinator
        coord.tableView = tableView
        controller.coordinator = coord
        coord.onPinnedChanged = { newPinned in
            if pinnedToBottom != newPinned {
                pinnedToBottom = newPinned
            }
        }
        tableView.onBoundsChanged = { [weak coord] oldSize, newSize in
            coord?.handleTableBoundsChanged(from: oldSize, to: newSize)
        }
        coord.applyUpdate(
            rows: rows,
            surfaceID: surfaceID,
            mainVersion: mainVersion,
            foldVersion: foldVersion,
            blobVersion: blobVersion,
            document: document,
            session: session,
            widgetState: widgetState,
            isPinned: pinnedToBottom
        )
        return tableView
    }

    func updateUIView(_ uiView: TspIosTranscriptUITableView, context: Context) {
        let coord = context.coordinator
        controller.coordinator = coord
        coord.onPinnedChanged = { newPinned in
            if pinnedToBottom != newPinned {
                pinnedToBottom = newPinned
            }
        }
        coord.applyUpdate(
            rows: rows,
            surfaceID: surfaceID,
            mainVersion: mainVersion,
            foldVersion: foldVersion,
            blobVersion: blobVersion,
            document: document,
            session: session,
            widgetState: widgetState,
            isPinned: pinnedToBottom
        )
    }

    static func dismantleUIView(_ uiView: TspIosTranscriptUITableView, coordinator: Coordinator) {
        uiView.onBoundsChanged = nil
        uiView.dataSource = nil
        uiView.delegate = nil
        coordinator.tableView = nil
    }

    @MainActor
    final class Coordinator: NSObject, UITableViewDataSource, UITableViewDelegate {
        static let cellID = "tspRow"

        weak var tableView: TspIosTranscriptUITableView?
        var onPinnedChanged: ((Bool) -> Void)?

        private var rows: [TspIosTranscriptRowItem] = []
        private var surfaceID: String
        private var document: TspDocument
        private var session: TspSession
        private var widgetState: TspIosWidgetState

        private var appliedMainVersion: UInt64 = .max
        private var appliedFoldVersion: UInt64 = .max
        private var appliedBlobVersion: UInt64 = .max
        private var lastScrolledVersions: (UInt64, UInt64, UInt64)?

        private weak var pane: IosPaneModel?
        private var isPinned = true
        private var isProgrammaticScroll = false
        private var isReloadingRows = false
        private var isOlderHistoryRequestScheduled = false
        private let onNeedOlderHistory: () -> Void

        private var heightCache: [String: CGFloat] {
            get { pane?.transcriptHeightCache ?? [:] }
            set { pane?.transcriptHeightCache = newValue }
        }

        init(
            pane: IosPaneModel,
            surfaceID: String,
            document: TspDocument,
            session: TspSession,
            widgetState: TspIosWidgetState,
            onNeedOlderHistory: @escaping () -> Void
        ) {
            self.pane = pane
            self.surfaceID = surfaceID
            self.document = document
            self.session = session
            self.widgetState = widgetState
            self.onNeedOlderHistory = onNeedOlderHistory
        }

        func applyUpdate(
            rows newRows: [TspIosTranscriptRowItem],
            surfaceID newSurfaceID: String,
            mainVersion: UInt64,
            foldVersion: UInt64,
            blobVersion: UInt64,
            document newDocument: TspDocument,
            session newSession: TspSession,
            widgetState newWidgetState: TspIosWidgetState,
            isPinned newPinned: Bool
        ) {
            self.isPinned = newPinned
            guard let tableView else { return }
            defer { maybeRequestOlderHistory(in: tableView) }

            let surfaceChanged = newSurfaceID != surfaceID || newDocument !== document
            // O(1) fast path: dock-only and window-count updates need no row work.
            if !surfaceChanged
                && mainVersion == appliedMainVersion
                && foldVersion == appliedFoldVersion
                && blobVersion == appliedBlobVersion {
                return
            }

            let oldRows = self.rows
            let foldOrBlobChanged = foldVersion != appliedFoldVersion || blobVersion != appliedBlobVersion

            self.surfaceID = newSurfaceID
            self.document = newDocument
            self.session = newSession
            self.widgetState = newWidgetState
            self.appliedMainVersion = mainVersion
            self.appliedFoldVersion = foldVersion
            self.appliedBlobVersion = blobVersion

            if surfaceChanged {
                heightCache.removeAll(keepingCapacity: true)
                lastScrolledVersions = nil
            }

            if surfaceChanged || oldRows.isEmpty || newRows.isEmpty {
                reloadRows(newRows, in: tableView)
                if isPinned && !tableView.isTracking {
                    pinToBottomNow(tableView, animated: false)
                }
                return
            }

            // Case 1: Identical ID list — streaming/updating one or a few existing rows in place.
            if oldRows.count == newRows.count && zip(oldRows, newRows).allSatisfy({ $0.id == $1.id }) {
                self.rows = newRows
                for idx in newRows.indices where foldOrBlobChanged || oldRows[idx] != newRows[idx] {
                    heightCache.removeValue(forKey: newRows[idx].id)
                }
                var needsHeightUpdate = false
                for indexPath in tableView.indexPathsForVisibleRows ?? [] {
                    let idx = indexPath.row
                    guard idx < newRows.count else { continue }
                    if foldOrBlobChanged || oldRows[idx] != newRows[idx] {
                        if let cell = tableView.cellForRow(at: indexPath) {
                            cell.contentConfiguration = makeConfiguration(for: newRows[idx])
                            needsHeightUpdate = true
                        }
                    }
                }
                if needsHeightUpdate {
                    UIView.performWithoutAnimation {
                        tableView.beginUpdates()
                        tableView.endUpdates()
                    }
                    if isPinned && !tableView.isTracking && !tableView.isDecelerating {
                        pinToBottomNow(tableView, animated: false)
                    }
                }
                return
            }

            // Case 2: Append-only — new turn or tool row added at the bottom of the transcript.
            if newRows.count > oldRows.count
                && zip(oldRows, newRows.prefix(oldRows.count)).allSatisfy({ $0.id == $1.id }) {
                self.rows = newRows
                let insertedPaths = (oldRows.count..<newRows.count).map { IndexPath(row: $0, section: 0) }
                UIView.performWithoutAnimation {
                    // Refresh any visible pre-existing row whose version or bottomGap changed (e.g. previous last row).
                    for indexPath in tableView.indexPathsForVisibleRows ?? [] {
                        let idx = indexPath.row
                        guard idx < oldRows.count else { continue }
                        if foldOrBlobChanged || oldRows[idx] != newRows[idx] {
                            tableView.cellForRow(at: indexPath)?.contentConfiguration = makeConfiguration(for: newRows[idx])
                        }
                    }
                    tableView.insertRows(at: insertedPaths, with: .none)
                }
                if isPinned && !tableView.isTracking && !tableView.isDecelerating {
                    pinToBottomNow(tableView, animated: false)
                }
                return
            }

            // Case 3: History prepend, optionally coalesced with a live append.
            if newRows.count > oldRows.count,
               let prependedCount = newRows.firstIndex(where: { $0.id == oldRows[0].id }),
               prependedCount > 0,
               newRows[prependedCount...].starts(with: oldRows, by: { $0.id == $1.id }) {
                let anchorPath = tableView.indexPathsForVisibleRows?.first
                let anchorOffset = anchorPath.map { tableView.rectForRow(at: $0).minY - tableView.contentOffset.y }
                reloadRows(newRows, in: tableView)
                if isPinned {
                    pinToBottomNow(tableView, animated: false)
                } else if let anchorPath, let anchorOffset, anchorPath.row + prependedCount < rows.count {
                    let newPath = IndexPath(row: anchorPath.row + prependedCount, section: 0)
                    isProgrammaticScroll = true
                    tableView.scrollToRow(at: newPath, at: .top, animated: false)
                    tableView.layoutIfNeeded()
                    let newRect = tableView.rectForRow(at: newPath)
                    tableView.contentOffset = CGPoint(
                        x: 0, y: max(-tableView.adjustedContentInset.top, newRect.minY - anchorOffset)
                    )
                    isProgrammaticScroll = false
                }
                return
            }

            // Case 4: Other structural change (compaction, rewind, filter).
            reloadRows(newRows, in: tableView)
            if isPinned && !tableView.isTracking && !tableView.isDecelerating {
                pinToBottomNow(tableView, animated: false)
            }
        }

        private func reloadRows(_ newRows: [TspIosTranscriptRowItem], in tableView: UITableView) {
            isReloadingRows = true
            rows = newRows
            UIView.performWithoutAnimation {
                tableView.reloadData()
                tableView.layoutIfNeeded()
            }
            isReloadingRows = false
        }

        func handleTableBoundsChanged(from oldSize: CGSize, to newSize: CGSize) {
            guard let tableView else { return }
            if abs(oldSize.width - newSize.width) > 1 {
                heightCache.removeAll(keepingCapacity: true)
            }
            if abs(oldSize.height - newSize.height) > 1,
               isPinned,
               !tableView.isTracking,
               !tableView.isDecelerating {
                pinToBottomNow(tableView, animated: false)
            }
            maybeRequestOlderHistory(in: tableView)
        }

        func scrollToBottomIfNeeded(
            mainVersion: UInt64,
            foldVersion: UInt64,
            blobVersion: UInt64,
            force: Bool
        ) {
            let versions = (mainVersion, foldVersion, blobVersion)
            if !force, let last = lastScrolledVersions, last == versions {
                return
            }
            lastScrolledVersions = versions
            guard let tableView, !tableView.isTracking else { return }
            pinToBottomNow(tableView, animated: false)
        }

        func scrollToBottom(animated: Bool) {
            isPinned = true
            guard let tableView else { return }
            pinToBottomNow(tableView, animated: animated)
        }

        func scrollToNode(id: String, position: UITableView.ScrollPosition, animated: Bool) {
            guard let tableView,
                  let idx = rows.firstIndex(where: { $0.id == id }) else { return }
            if position == .top {
                isPinned = false
            }
            isProgrammaticScroll = true
            tableView.scrollToRow(at: IndexPath(row: idx, section: 0), at: position, animated: animated)
            isProgrammaticScroll = false
        }

        private func pinToBottomNow(_ tableView: UITableView, animated: Bool) {
            guard !rows.isEmpty, tableView.bounds.height > 1 else { return }
            let insets = tableView.adjustedContentInset
            let targetY = TspIosSurfaceView.clampedBottomOffsetY(
                contentHeight: tableView.contentSize.height,
                boundsHeight: tableView.bounds.height,
                topInset: insets.top,
                bottomInset: insets.bottom
            )
            // If estimated heights haven't resolved the last row yet (e.g. initial open of long convo),
            // jump straight to the last row first, then clamp to exact bottom offset.
            let lastPath = IndexPath(row: rows.count - 1, section: 0)
            let lastVisible = tableView.indexPathsForVisibleRows?.contains(lastPath) == true
            isProgrammaticScroll = true
            if !lastVisible && !animated {
                UIView.performWithoutAnimation {
                    tableView.scrollToRow(at: lastPath, at: .bottom, animated: false)
                    tableView.layoutIfNeeded()
                    let clampedY = TspIosSurfaceView.clampedBottomOffsetY(
                        contentHeight: tableView.contentSize.height,
                        boundsHeight: tableView.bounds.height,
                        topInset: tableView.adjustedContentInset.top,
                        bottomInset: tableView.adjustedContentInset.bottom
                    )
                    if abs(tableView.contentOffset.y - clampedY) > 1 {
                        tableView.setContentOffset(CGPoint(x: 0, y: clampedY), animated: false)
                    }
                }
            } else if abs(tableView.contentOffset.y - targetY) > 1 {
                tableView.setContentOffset(CGPoint(x: 0, y: targetY), animated: animated)
            }
            isProgrammaticScroll = false
        }

        private func makeConfiguration(for row: TspIosTranscriptRowItem) -> UIHostingConfiguration<some View, EmptyView> {
            let doc = document
            let surfID = surfaceID
            let sess = session
            let state = widgetState
            return UIHostingConfiguration {
                TspIosNodeView(
                    nodeID: row.id,
                    subtreeVersion: row.subtreeVersion,
                    document: doc,
                    surfaceID: surfID,
                    session: sess,
                    isBusy: false,
                    widgetState: state
                )
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, row.bottomGap)
            }
            .margins(.horizontal, 10)
            .margins(.vertical, 0)
        }

        // MARK: - UITableViewDataSource

        func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
            rows.count
        }

        func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
            let cell = tableView.dequeueReusableCell(withIdentifier: Self.cellID, for: indexPath)
            cell.backgroundColor = .clear
            cell.contentView.backgroundColor = .clear
            cell.selectionStyle = .none
            if indexPath.row < rows.count {
                cell.contentConfiguration = makeConfiguration(for: rows[indexPath.row])
            }
            return cell
        }

        // MARK: - UITableViewDelegate

        func tableView(_ tableView: UITableView, estimatedHeightForRowAt indexPath: IndexPath) -> CGFloat {
            guard indexPath.row < rows.count else { return 64 }
            return heightCache[rows[indexPath.row].id] ?? 64
        }

        func tableView(_ tableView: UITableView, willDisplay cell: UITableViewCell, forRowAt indexPath: IndexPath) {
            guard indexPath.row < rows.count else { return }
            let h = cell.bounds.height
            if h > 1 {
                heightCache[rows[indexPath.row].id] = h
            }
        }

        func tableView(_ tableView: UITableView, didEndDisplaying cell: UITableViewCell, forRowAt indexPath: IndexPath) {
            // During a reload, outgoing cells still report their old index paths.
            guard !isReloadingRows, indexPath.row < rows.count else { return }
            let h = cell.bounds.height
            if h > 1 {
                heightCache[rows[indexPath.row].id] = h
            }
        }

        private func maybeRequestOlderHistory(in scrollView: UIScrollView) {
            guard !isReloadingRows,
                  !isOlderHistoryRequestScheduled,
                  let surface = session.activeSurface, surface.id == surfaceID, surface.document === document,
                  surface.chat, surface.olderHistoryCount > 0, !surface.isLoadingOlderHistory,
                  scrollView.bounds.height > 0,
                  scrollView.contentOffset.y + scrollView.adjustedContentInset.top
                    <= max(scrollView.bounds.height, 200) else { return }
            isOlderHistoryRequestScheduled = true
            DispatchQueue.main.async { [weak self, weak surface] in
                guard let self else { return }
                self.isOlderHistoryRequestScheduled = false
                guard self.tableView != nil, let surface, self.session.activeSurface === surface else { return }
                self.onNeedOlderHistory()
            }
        }

        // MARK: - UIScrollViewDelegate

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            guard !isProgrammaticScroll, !isReloadingRows else { return }
            maybeRequestOlderHistory(in: scrollView)
            let insets = scrollView.adjustedContentInset
            let maxY = TspIosSurfaceView.clampedBottomOffsetY(
                contentHeight: scrollView.contentSize.height,
                boundsHeight: scrollView.bounds.height,
                topInset: insets.top,
                bottomInset: insets.bottom
            )
            let distanceFromBottom = maxY - scrollView.contentOffset.y
            if scrollView.isTracking || scrollView.isDragging {
                if distanceFromBottom > 36 && isPinned {
                    isPinned = false
                    onPinnedChanged?(false)
                } else if distanceFromBottom <= 20 && !isPinned {
                    isPinned = true
                    onPinnedChanged?(true)
                }
            } else if distanceFromBottom <= 20 && !isPinned {
                isPinned = true
                onPinnedChanged?(true)
            }
        }
    }
}

final class TspIosTranscriptUITableView: UITableView {
    var onBoundsChanged: ((CGSize, CGSize) -> Void)?
    private var lastBoundsSize: CGSize = .zero

    override func layoutSubviews() {
        super.layoutSubviews()
        let current = bounds.size
        if current != lastBoundsSize {
            let previous = lastBoundsSize
            lastBoundsSize = current
            if current.height > 1 {
                onBoundsChanged?(previous, current)
            }
        }
    }
}

/// Fires `onPresented` after SwiftUI commits layout for the active pane.
private struct PresentationAckHook: UIViewRepresentable {
    let isActivePane: Bool
    let surfaceID: String
    let incarnation: UInt64
    let sequence: UInt64
    let onPresented: () -> Void

    final class Coordinator {
        var lastToken: (String, UInt64, UInt64)?
        var isMounted = true
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        context.coordinator.isMounted = true
        let view = UIView(frame: .zero)
        view.isHidden = true
        view.isUserInteractionEnabled = false
        return view
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
        coordinator.isMounted = false
        coordinator.lastToken = nil
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        guard isActivePane else {
            context.coordinator.lastToken = nil
            return
        }
        let token = (surfaceID, incarnation, sequence)
        if let last = context.coordinator.lastToken, last == token {
            return
        }
        context.coordinator.lastToken = token
        let coordinator = context.coordinator
        let callback = onPresented
        DispatchQueue.main.async {
            guard coordinator.isMounted,
                  let current = coordinator.lastToken,
                  current == token else { return }
            callback()
        }
    }
}
