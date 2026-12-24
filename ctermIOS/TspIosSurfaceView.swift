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
    @State private var scrollController = TspIosScrollPinController()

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
            let isBusy = hasBusyIndicator(in: doc)
            let layout = Self.layoutRegions(in: doc)
            let transientTarget = Self.resolveTransientScroll(in: doc, layout: layout)

            ZStack(alignment: .bottom) {
                TspIosPalette.canvasBg.ignoresSafeArea()

                VStack(spacing: 0) {
                    ScrollViewReader { proxy in
                        ZStack(alignment: .bottomTrailing) {
                            ScrollView(.vertical) {
                                // Use eager `VStack` with `Equatable` row wrappers instead of `LazyVStack`:
                                // `LazyVStack` + repeated `proxy.scrollTo` while streaming/working frequently
                                // diverges estimated heights and unmounts visible rows (blank black viewport).
                                VStack(alignment: .leading, spacing: 0) {
                                    ForEach(Array(layout.scrollIDs.enumerated()), id: \.element) { idx, childID in
                                        let gap = Self.bottomSpacing(
                                            at: idx,
                                            in: layout.scrollIDs,
                                            doc: doc,
                                            session: pane.tspSession
                                        )
                                        let childSubtreeVersion = doc.node(childID)?.subtreeVersion ?? 0
                                        EquatableView(content: TspIosMainItemRow(
                                            nodeID: childID,
                                            subtreeVersion: childSubtreeVersion,
                                            foldVersion: foldVersion,
                                            blobVersion: blobVersion,
                                            bottomGap: gap,
                                            document: doc,
                                            surfaceID: surface.id,
                                            session: pane.tspSession,
                                            widgetState: widgetState
                                        ))
                                        .id(childID)
                                    }
                                    Color.clear
                                        .frame(height: 1)
                                        .id("__tsp_bottom_anchor__")
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 10)
                                .background(
                                    TspIosScrollIntrospector(
                                        controller: scrollController,
                                        pinnedToBottom: $pinnedToBottom,
                                        mainVersion: mainVersion,
                                        foldVersion: foldVersion,
                                        blobVersion: blobVersion
                                    )
                                )
                            }
                            .scrollDismissesKeyboard(.immediately)
                            .simultaneousGesture(
                                DragGesture(minimumDistance: 6).onChanged { value in
                                    if value.translation.height > 6 && abs(value.translation.height) > abs(value.translation.width) {
                                        Self.dismissKeyboard()
                                    }
                                }
                            )
                            .background(
                                PresentationAckHook(
                                    isActivePane: isActivePane,
                                    surfaceID: presentedSurfaceID,
                                    incarnation: presentedIncarnation,
                                    sequence: presentedSequence
                                ) {
                                    guard isActivePane else { return }
                                    let consumed = Self.executePresentationAndAck(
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
                                                withAnimation(.easeOut(duration: 0.15)) {
                                                    proxy.scrollTo(id, anchor: .center)
                                                }
                                            case .top(let id):
                                                pinnedToBottom = false
                                                proxy.scrollTo(id, anchor: .top)
                                            case .bottom:
                                                pinnedToBottom = true
                                                scrollController.scrollToBottomIfNeeded(
                                                    mainVersion: mainVersion,
                                                    foldVersion: foldVersion,
                                                    blobVersion: blobVersion,
                                                    force: transientTarget == .bottom
                                                )
                                            case .node(let id):
                                                proxy.scrollTo(id, anchor: .center)
                                            }
                                        }
                                    )
                                    _ = consumed
                                }
                            )

                            if !pinnedToBottom {
                                Button {
                                    pinnedToBottom = true
                                    scrollController.scrollToBottom(animated: true)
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
                        .padding(.horizontal, 12)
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
                        .padding(.horizontal, 12)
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
                            pane.tspSession.sendRawPty(Data([0x1B]))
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
                    .padding(16)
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
            .sheet(
                isPresented: Binding(
                    get: { widgetState.expandedMarkText != nil },
                    set: { if !$0 { widgetState.expandedMarkText = nil } }
                )
            ) {
                NavigationStack {
                    ScrollView {
                        Text(widgetState.expandedMarkText ?? "")
                            .font(TspIosPalette.monoFont(size: 12.5))
                            .foregroundStyle(TspIosPalette.fg)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(14)
                    }
                    .background(TspIosPalette.canvasBg)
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
            // A newer frame or surface superseded this callback; do not execute stale scrolls,
            // clear newer transient requests, or acknowledge a superseded sequence.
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

    static func layoutRegions(in doc: TspDocument) -> RootLayout {
        var layout = RootLayout()
        let hasRegions = doc.mainNode != nil || doc.dockNode != nil || doc.layerNode != nil
        if hasRegions {
            if let main = doc.mainNode, !main.isHidden {
                layout.scrollIDs = main.children.filter { id in
                    guard let n = doc.node(id) else { return false }
                    return TspIosNodeView.hasVisibleContent(n, in: doc, inDock: false)
                }
            }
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

        // Fallback for non-standard documents without main/dock/layer region nodes.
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
            } else if TspIosNodeView.hasVisibleContent(child, in: doc, inDock: false) {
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
            return 6
        }
        if role == "omp.assistant" {
            let hasUsage = node.children.contains { cid in
                doc.node(cid).map { $0.role == "omp.turn.usage" && !$0.isHidden } ?? false
            }
            if hasUsage { return 4 }
            if nextRole == "omp.user" { return 14 }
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

    private func hasBusyIndicator(in doc: TspDocument) -> Bool {
        doc.nodes.values.contains { !$0.isHidden && ($0.kind == "spinner" || $0.kind == "shimmer") }
    }

    private static func dismissKeyboard() {
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder),
            to: nil,
            from: nil,
            for: nil
        )
    }
}

/// Equatable wrapper around each top-level `main` node so unchanged historical turns skip SwiftUI
/// re-evaluation while the active turn or dock streams rapidly.
private struct TspIosMainItemRow: View, Equatable {
    let nodeID: String
    let subtreeVersion: UInt64
    let foldVersion: UInt64
    let blobVersion: UInt64
    let bottomGap: CGFloat
    let document: TspDocument
    let surfaceID: String
    let session: TspSession
    let widgetState: TspIosWidgetState

    static func == (lhs: TspIosMainItemRow, rhs: TspIosMainItemRow) -> Bool {
        lhs.nodeID == rhs.nodeID
            && lhs.subtreeVersion == rhs.subtreeVersion
            && lhs.foldVersion == rhs.foldVersion
            && lhs.blobVersion == rhs.blobVersion
            && lhs.bottomGap == rhs.bottomGap
            && lhs.surfaceID == rhs.surfaceID
    }

    var body: some View {
        TspIosNodeView(
            nodeID: nodeID,
            subtreeVersion: subtreeVersion,
            document: document,
            surfaceID: surfaceID,
            session: session,
            isBusy: false,
            widgetState: widgetState
        )
        .padding(.bottom, bottomGap)
    }
}

/// Tracks the enclosing `UIScrollView` to keep bottom-pinning clamped, responsive to content/bounds
/// changes (keyboard, streaming growth, async diagrams), and completely free of `LazyVStack` blanking.
@MainActor
final class TspIosScrollPinController {
    weak var scrollView: UIScrollView?
    var onPinnedChanged: ((Bool) -> Void)?
    var isPinned = true

    private var lastAppliedVersions: (UInt64, UInt64, UInt64)?
    private var isProgrammaticScroll = false
    private var offsetObs: NSKeyValueObservation?
    private var sizeObs: NSKeyValueObservation?
    private var boundsObs: NSKeyValueObservation?

    func attach(to scrollView: UIScrollView) {
        guard self.scrollView !== scrollView else { return }
        detach()
        self.scrollView = scrollView

        offsetObs = scrollView.observe(\.contentOffset, options: [.new]) { [weak self] sv, _ in
            Task { @MainActor [weak self, weak sv] in
                guard let self, let sv, !self.isProgrammaticScroll else { return }
                self.handleScrollOffsetChanged(sv)
            }
        }
        sizeObs = scrollView.observe(\.contentSize, options: [.new]) { [weak self] sv, _ in
            Task { @MainActor [weak self, weak sv] in
                guard let self, let sv else { return }
                if self.isPinned && !sv.isTracking && !sv.isDecelerating {
                    self.applyBottomOffset(sv, animated: false)
                }
            }
        }
        boundsObs = scrollView.observe(\.bounds, options: [.new]) { [weak self] sv, _ in
            Task { @MainActor [weak self, weak sv] in
                guard let self, let sv else { return }
                if self.isPinned && !sv.isTracking && !sv.isDecelerating {
                    self.applyBottomOffset(sv, animated: false)
                }
            }
        }
    }

    func detach() {
        offsetObs?.invalidate()
        sizeObs?.invalidate()
        boundsObs?.invalidate()
        offsetObs = nil
        sizeObs = nil
        boundsObs = nil
        scrollView = nil
    }

    func scrollToBottomIfNeeded(
        mainVersion: UInt64,
        foldVersion: UInt64,
        blobVersion: UInt64,
        force: Bool
    ) {
        let versions = (mainVersion, foldVersion, blobVersion)
        if !force, let last = lastAppliedVersions, last == versions {
            return
        }
        lastAppliedVersions = versions
        guard let sv = scrollView, !sv.isTracking else { return }
        applyBottomOffset(sv, animated: false)
    }

    func scrollToBottom(animated: Bool) {
        isPinned = true
        guard let sv = scrollView else { return }
        applyBottomOffset(sv, animated: animated)
    }

    private func handleScrollOffsetChanged(_ sv: UIScrollView) {
        let insets = sv.adjustedContentInset
        let maxY = TspIosSurfaceView.clampedBottomOffsetY(
            contentHeight: sv.contentSize.height,
            boundsHeight: sv.bounds.height,
            topInset: insets.top,
            bottomInset: insets.bottom
        )
        let distanceFromBottom = maxY - sv.contentOffset.y
        if sv.isTracking || sv.isDragging {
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

    private func applyBottomOffset(_ sv: UIScrollView, animated: Bool) {
        let insets = sv.adjustedContentInset
        let targetY = TspIosSurfaceView.clampedBottomOffsetY(
            contentHeight: sv.contentSize.height,
            boundsHeight: sv.bounds.height,
            topInset: insets.top,
            bottomInset: insets.bottom
        )
        guard abs(sv.contentOffset.y - targetY) > 1 else { return }
        isProgrammaticScroll = true
        sv.setContentOffset(CGPoint(x: sv.contentOffset.x, y: targetY), animated: animated)
        isProgrammaticScroll = false
    }
}

private struct TspIosScrollIntrospector: UIViewRepresentable {
    let controller: TspIosScrollPinController
    @Binding var pinnedToBottom: Bool
    let mainVersion: UInt64
    let foldVersion: UInt64
    let blobVersion: UInt64

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.isHidden = true
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ uiView: ProbeView, context: Context) {
        controller.isPinned = pinnedToBottom
        controller.onPinnedChanged = { pinned in
            if pinnedToBottom != pinned {
                pinnedToBottom = pinned
            }
        }
        uiView.onAttach = { [weak controller] sv in
            controller?.attach(to: sv)
            if controller?.isPinned == true {
                controller?.scrollToBottomIfNeeded(
                    mainVersion: mainVersion,
                    foldVersion: foldVersion,
                    blobVersion: blobVersion,
                    force: false
                )
            }
        }
        uiView.attachIfNeeded()
    }

    static func dismantleUIView(_ uiView: ProbeView, coordinator: ()) {
        uiView.onAttach = nil
    }

    final class ProbeView: UIView {
        var onAttach: ((UIScrollView) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            attachIfNeeded()
        }

        override func didMoveToSuperview() {
            super.didMoveToSuperview()
            attachIfNeeded()
        }

        func attachIfNeeded() {
            var cursor = superview
            while let view = cursor {
                if let sv = view as? UIScrollView {
                    onAttach?(sv)
                    return
                }
                cursor = view.superview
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
