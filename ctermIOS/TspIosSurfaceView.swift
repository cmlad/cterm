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
    @State private var executedTransientSequence: UInt64 = 0

    var body: some View {
        let _ = tspRevision
        if let surface = pane.tspSession.activeSurface {
            let doc = surface.document
            let presentedSurfaceID = surface.id
            let presentedIncarnation = surface.incarnation
            let presentedSequence = surface.highestAppliedUpdateSequence
            let pendingRevealTarget = doc.pendingReveal?.id
            let pendingScrollCommand = doc.pendingScroll
            let isBusy = hasBusyIndicator(in: doc)
            let layout = Self.layoutRegions(in: doc)

            ZStack(alignment: .bottom) {
                TspIosPalette.canvasBg.ignoresSafeArea()

                VStack(spacing: 0) {
                    ScrollViewReader { proxy in
                        ZStack(alignment: .bottomTrailing) {
                            ScrollView(.vertical) {
                                LazyVStack(alignment: .leading, spacing: 10) {
                                    ForEach(layout.scrollIDs, id: \.self) { childID in
                                        TspIosNodeView(
                                            nodeID: childID,
                                            document: doc,
                                            surfaceID: surface.id,
                                            session: pane.tspSession,
                                            isBusy: isBusy
                                        )
                                        .id(childID)
                                    }
                                    Color.clear
                                        .frame(height: 1)
                                        .id("__tsp_bottom_anchor__")
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 10)
                            }
                            .simultaneousGesture(
                                DragGesture().onChanged { value in
                                    if value.translation.height > 12 {
                                        pinnedToBottom = false
                                    }
                                }
                            )
                            .onChange(of: presentedSequence) { _, newSeq in
                                var executedTransient = false
                                if let revealID = pendingRevealTarget {
                                    withAnimation(.easeOut(duration: 0.15)) {
                                        proxy.scrollTo(revealID, anchor: .center)
                                    }
                                    executedTransient = true
                                } else if let scroll = pendingScrollCommand {
                                    switch scroll.amount {
                                    case "top":
                                        pinnedToBottom = false
                                        if let firstID = layout.scrollIDs.first {
                                            proxy.scrollTo(firstID, anchor: .top)
                                            executedTransient = true
                                        }
                                    case "bottom":
                                        pinnedToBottom = true
                                        proxy.scrollTo("__tsp_bottom_anchor__", anchor: .bottom)
                                        executedTransient = true
                                    default:
                                        if !scroll.id.isEmpty {
                                            proxy.scrollTo(scroll.id, anchor: .center)
                                            executedTransient = true
                                        }
                                    }
                                } else if pinnedToBottom {
                                    proxy.scrollTo("__tsp_bottom_anchor__", anchor: .bottom)
                                }
                                if executedTransient {
                                    executedTransientSequence = newSeq
                                }
                            }
                            .onAppear {
                                proxy.scrollTo("__tsp_bottom_anchor__", anchor: .bottom)
                            }

                            if !pinnedToBottom {
                                Button {
                                    pinnedToBottom = true
                                    withAnimation(.easeOut(duration: 0.18)) {
                                        proxy.scrollTo("__tsp_bottom_anchor__", anchor: .bottom)
                                    }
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
                                .padding(12)
                            }
                        }
                    }

                    if !layout.dockIDs.isEmpty {
                        Divider().background(TspIosPalette.border)
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(layout.dockIDs, id: \.self) { childID in
                                TspIosNodeView(
                                    nodeID: childID,
                                    document: doc,
                                    surfaceID: surface.id,
                                    session: pane.tspSession,
                                    isBusy: isBusy
                                )
                            }
                        }
                        .background(TspIosPalette.canvasBg)
                    }
                }

                if !layout.overlayIDs.isEmpty {
                    Color.black.opacity(0.45)
                        .ignoresSafeArea()
                        .onTapGesture {
                            pane.tspSession.sendRawPty(Data([0x1B]))
                        }
                    VStack(spacing: 10) {
                        ForEach(layout.overlayIDs, id: \.self) { childID in
                            TspIosNodeView(
                                nodeID: childID,
                                document: doc,
                                surfaceID: surface.id,
                                session: pane.tspSession,
                                isBusy: isBusy
                            )
                        }
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                }

                if !layout.toastIDs.isEmpty {
                    VStack(spacing: 6) {
                        ForEach(layout.toastIDs, id: \.self) { childID in
                            TspIosNodeView(
                                nodeID: childID,
                                document: doc,
                                surfaceID: surface.id,
                                session: pane.tspSession,
                                isBusy: isBusy
                            )
                        }
                    }
                    .padding(.bottom, 72)
                }
            }
            .background(
                PresentationAckHook(
                    isActivePane: isActivePane,
                    surfaceID: presentedSurfaceID,
                    incarnation: presentedIncarnation,
                    sequence: presentedSequence,
                    consumedTransients: executedTransientSequence == presentedSequence
                ) { consumed in
                    guard isActivePane else { return }
                    pane.tspSession.didDrawFrame(
                        cols: lastReportedCols,
                        cellW: lastCellW,
                        cellH: lastCellH,
                        consumedTransients: consumed,
                        presentedSurfaceID: presentedSurfaceID,
                        presentedIncarnation: presentedIncarnation,
                        presentedSequence: presentedSequence
                    )
                }
            )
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
        var overlayIDs: [String] = []
        var toastIDs: [String] = []
    }

    static func layoutRegions(in doc: TspDocument) -> RootLayout {
        var layout = RootLayout()
        let hasRegions = doc.mainNode != nil || doc.dockNode != nil || doc.layerNode != nil
        if hasRegions {
            if let main = doc.mainNode, !main.isHidden {
                layout.scrollIDs = main.children.filter { doc.node($0)?.isHidden != true }
            }
            if let dock = doc.dockNode, !dock.isHidden {
                layout.dockIDs = dock.children.filter { doc.node($0)?.isHidden != true }
            }
            if let layer = doc.layerNode, !layer.isHidden {
                for childID in layer.children {
                    guard let child = doc.node(childID), !child.isHidden else { continue }
                    if child.kind == "toast" || child.props["layer"]?.stringValue == "toast" {
                        layout.toastIDs.append(childID)
                    } else {
                        layout.overlayIDs.append(childID)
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
            } else {
                layout.scrollIDs.append(childID)
            }
        }
        return layout
    }

    private func hasBusyIndicator(in doc: TspDocument) -> Bool {
        doc.nodes.values.contains { !$0.isHidden && ($0.kind == "spinner" || $0.kind == "shimmer") }
    }
}

/// Fires `onPresented` in a `CATransaction` completion block after SwiftUI commits layout for the active pane.
private struct PresentationAckHook: UIViewRepresentable {
    let isActivePane: Bool
    let surfaceID: String
    let incarnation: UInt64
    let sequence: UInt64
    let consumedTransients: Bool
    let onPresented: (Bool) -> Void

    final class Coordinator {
        var lastToken: (String, UInt64, UInt64, Bool)?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.isHidden = true
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        guard isActivePane else { return }
        let token = (surfaceID, incarnation, sequence, consumedTransients)
        if let last = context.coordinator.lastToken, last == token {
            return
        }
        context.coordinator.lastToken = token
        let consumedSnapshot = consumedTransients
        CATransaction.begin()
        CATransaction.setCompletionBlock {
            Task { @MainActor in
                onPresented(consumedSnapshot)
            }
        }
        CATransaction.commit()
    }
}
