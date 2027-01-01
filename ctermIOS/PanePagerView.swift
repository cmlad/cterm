import SwiftUI
import UIKit

struct PanePagerView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var session: IosWorkspaceSession
    private let ownsSessionLifecycle: Bool
    @State private var swipeOffset: CGFloat = 0

    /// Reuses an existing host-scoped continuously-synced session (zero reload on tab switch).
    init(session: IosWorkspaceSession) {
        self._session = State(initialValue: session)
        self.ownsSessionLifecycle = false
    }

    init(host: MuxPeerHost, initialTabID: MuxTabID, initialPaneID: MuxPaneID?) {
        self._session = State(initialValue: IosWorkspaceSession(
            host: host,
            initialTabID: initialTabID,
            initialPaneID: initialPaneID
        ))
        self.ownsSessionLifecycle = true
    }

    private var paneIDs: [MuxPaneID] {
        session.currentTabPaneIDs
    }

    private var activeIndex: Int {
        guard let activeID = session.activePaneID,
              let idx = paneIDs.firstIndex(of: activeID) else { return 0 }
        return idx
    }

    private var navTitle: String {
        session.activeTabDisplayTitle
    }

    private var canMutatePanes: Bool {
        session.isReady && !session.isMutatingStructure && !session.isDisplaced
    }

    static func paneBubbleLabel(for title: String) -> String {
        let cleaned = String(title.unicodeScalars.filter { scalar in
            TspPalette.nerdSymbolNames[scalar.value] == nil
        }).trimmingCharacters(in: .whitespacesAndNewlines)
        let source = cleaned.isEmpty ? title.trimmingCharacters(in: .whitespacesAndNewlines) : cleaned
        let prefix = String(source.prefix(5)).trimmingCharacters(in: .whitespaces)
        return prefix.isEmpty ? "Term" : prefix
    }

    var body: some View {
        ZStack {
            TspIosPalette.canvasBg.ignoresSafeArea()

            VStack(spacing: 0) {
                compactHeaderBar

                ZStack {
                    if let pane = session.activePane {
                        paneContent(for: pane)
                            .id(pane.id)
                            .offset(x: swipeOffset)
                    } else if session.errorMessage == nil && !session.isDisplaced {
                        ProgressView("Attaching to \(session.host.name)…")
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                .background(
                    PaneSwipeGestureInstaller(
                        isEnabled: paneIDs.count > 1,
                        canSwipePrev: activeIndex > 0,
                        canSwipeNext: activeIndex < paneIDs.count - 1,
                        onDragChanged: { offset in
                            swipeOffset = offset
                        },
                        onSwipeCommit: { delta in
                            withAnimation(.easeOut(duration: 0.16)) {
                                swipeOffset = 0
                            }
                            if delta != 0 {
                                session.selectAdjacentPane(delta: delta)
                            }
                        }
                    )
                )
            }

            if let banner = session.inputRejectedBanner {
                VStack {
                    Text(banner)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(TspIosPalette.fg)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(TspIosPalette.error.opacity(0.9))
                        .clipShape(Capsule())
                        .padding(.top, 40)
                    Spacer()
                }
                .transition(.opacity)
            } else if (session.isReconnecting || session.isNetworkOffline) && session.activePane != nil && session.errorMessage == nil && !session.isDisplaced {
                VStack {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(TspIosPalette.fg)
                        Text(session.isNetworkOffline ? "Waiting for network…" : "Reconnecting…")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(TspIosPalette.fg)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(TspIosPalette.overlayBg.opacity(0.95))
                    .clipShape(Capsule())
                    .overlay(Capsule().stroke(TspIosPalette.border, lineWidth: 1))
                    .padding(.top, 42)
                    Spacer()
                }
                .allowsHitTesting(false)
                .transition(.opacity)
            }

            if session.isDisplaced {
                displacedOverlay
            } else if let err = session.errorMessage {
                errorOverlay(err)
            }
        }
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .navigationBar)
        .onAppear {
            if ownsSessionLifecycle {
                session.connect()
            }
        }
        .onDisappear {
            if ownsSessionLifecycle {
                session.detachAndClose()
            } else {
                session.clearActiveFocus()
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            if ownsSessionLifecycle {
                session.handleScenePhase(newPhase)
            }
        }
        .onChange(of: session.tabDismissedByServer) { _, dismissed in
            if dismissed {
                dismiss()
            }
        }
    }

    private var compactHeaderBar: some View {
        let canSwitchTabs = session.isReady && !session.isDisplaced
        let canPrev = canSwitchTabs && session.canSelectPreviousTab
        let canNext = canSwitchTabs && session.canSelectNextTab

        return HStack(spacing: 2) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(TspIosPalette.fg)
                    .frame(width: 36, height: 34)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Back")

            Button {
                session.selectAdjacentTab(delta: -1)
            } label: {
                Image(systemName: "arrow.left")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(canPrev ? TspIosPalette.fg : TspIosPalette.dim.opacity(0.4))
                    .frame(width: 34, height: 34)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canPrev)
            .accessibilityLabel("Previous Tab")

            headerCenterContent
                .frame(maxWidth: .infinity)

            Button {
                session.selectAdjacentTab(delta: 1)
            } label: {
                Image(systemName: "arrow.right")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(canNext ? TspIosPalette.fg : TspIosPalette.dim.opacity(0.4))
                    .frame(width: 34, height: 34)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canNext)
            .accessibilityLabel("Next Tab")

            Menu {
                Button {
                    session.splitActivePane()
                } label: {
                    Label("Split Pane", systemImage: "rectangle.split.2x1")
                }
                .disabled(!canMutatePanes || session.activePaneID == nil)

                Button(role: .destructive) {
                    session.closeActivePane()
                } label: {
                    Label("Close Pane", systemImage: "xmark.rectangle")
                }
                .disabled(!canMutatePanes || session.activePaneID == nil)

                Divider()

                Button {
                    session.selectAdjacentTab(delta: -1)
                } label: {
                    Label("Previous Tab", systemImage: "chevron.left.square")
                }
                .disabled(!session.isReady || session.isDisplaced || !session.canSelectPreviousTab)

                Button {
                    session.selectAdjacentTab(delta: 1)
                } label: {
                    Label("Next Tab", systemImage: "chevron.right.square")
                }
                .disabled(!session.isReady || session.isDisplaced || !session.canSelectNextTab)

                Button {
                    session.createTab()
                } label: {
                    Label("New Tab", systemImage: "plus.rectangle.on.rectangle")
                }
                .disabled(!canMutatePanes)
            } label: {
                Group {
                    if session.isMutatingStructure {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(TspIosPalette.fg)
                    }
                }
                .frame(width: 44, height: 34)
                .contentShape(Rectangle())
            }
            .contentShape(Rectangle())
            .disabled(!session.isReady || session.isDisplaced)
            .accessibilityLabel("Options")
        }
        .padding(.horizontal, 2)
        .padding(.vertical, 1)
        .background(TspIosPalette.cardBg)
        .overlay(alignment: .bottom) {
            Divider().background(TspIosPalette.border)
        }
    }

    @ViewBuilder
    private var headerCenterContent: some View {
        if paneIDs.count > 1 {
            ViewThatFits(in: .horizontal) {
                paneBubblesRow
                ScrollView(.horizontal, showsIndicators: false) {
                    paneBubblesRow
                }
            }
        } else {
            TspIosPalette.richText(
                navTitle,
                font: TspIosPalette.systemFont(size: 13, weight: .semibold),
                color: TspIosPalette.fg
            )
            .lineLimit(1)
            .truncationMode(.tail)
        }
    }

    private var paneBubblesRow: some View {
        HStack(spacing: 5) {
            ForEach(paneIDs, id: \.self) { paneID in
                let isActive = paneID == session.activePaneID
                let title = session.panes[paneID]?.displayTitle ?? "Terminal"
                let label = Self.paneBubbleLabel(for: title)
                Button {
                    session.selectPane(paneID)
                } label: {
                    Text(label)
                        .font(.system(size: 11, weight: isActive ? .semibold : .medium, design: .monospaced))
                        .foregroundStyle(isActive ? TspIosPalette.fg : TspIosPalette.muted)
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(isActive ? TspIosPalette.selectedBg : TspIosPalette.pillBg)
                        .clipShape(Capsule())
                        .overlay(
                            Capsule().stroke(
                                isActive ? TspIosPalette.borderAccent : TspIosPalette.border,
                                lineWidth: 1
                            )
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel(title)
                .accessibilityAddTraits(isActive ? .isSelected : [])
            }
        }
    }

    @ViewBuilder
    private func paneContent(for pane: IosPaneModel) -> some View {
        VStack(spacing: 0) {
            if let status = pane.exitedStatus {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle.fill")
                        .foregroundStyle(TspIosPalette.warning)
                    Text("Process exited (status \(status)) — read-only")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(TspIosPalette.fg)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(TspIosPalette.cardBg)
                .overlay(alignment: .bottom) {
                    Divider().background(TspIosPalette.border)
                }
            }

            if pane.hasActiveTspSurface {
                TspIosLiveSurfaceHost(
                    pane: pane,
                    isActivePane: pane.id == session.activePaneID
                ) { size in
                    session.requestResize(paneID: pane.id, size: size)
                }
            } else {
                GhosttyTerminalView(
                    pane: pane,
                    revision: pane.terminalRevision
                ) { size in
                    session.requestResize(paneID: pane.id, size: size)
                }
            }
        }
    }


    private struct TspIosLiveSurfaceHost: View {
        let pane: IosPaneModel
        let isActivePane: Bool
        let onResize: (MuxPaneSize) -> Void

        var body: some View {
            TspIosSurfaceView(
                pane: pane,
                tspRevision: pane.tspRevision,
                isActivePane: isActivePane,
                onResize: onResize
            )
        }
    }

    private var displacedOverlay: some View {
        VStack(spacing: 14) {
            Image(systemName: "rectangle.on.rectangle.slash")
                .font(.largeTitle)
                .foregroundStyle(TspIosPalette.warning)
            Text("Session active on another device")
                .font(.headline)
                .foregroundStyle(TspIosPalette.fg)
            Text("Another viewer is currently attached to \(session.host.name).")
                .font(.subheadline)
                .foregroundStyle(TspIosPalette.muted)
                .multilineTextAlignment(.center)
            Button("Reattach") {
                session.reattach()
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(24)
        .background(TspIosPalette.overlayBg)
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(TspIosPalette.border, lineWidth: 1))
        .padding(24)
    }

    private func errorOverlay(_ message: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.largeTitle)
                .foregroundStyle(TspIosPalette.error)
            Text("Connection Error")
                .font(.headline)
                .foregroundStyle(TspIosPalette.fg)
            Text(message)
                .font(.footnote)
                .foregroundStyle(TspIosPalette.muted)
                .multilineTextAlignment(.center)
            HStack(spacing: 12) {
                Button("Back") {
                    dismiss()
                }
                .buttonStyle(.bordered)
                Button("Retry") {
                    session.reconnect()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(24)
        .background(TspIosPalette.overlayBg)
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(TspIosPalette.border, lineWidth: 1))
        .padding(24)
    }
}

/// Installs a UIKit horizontal `UIPanGestureRecognizer` on the enclosing view controller's view
/// so left/right pane swipes work reliably over both `GhosttyTerminalUIView` and `TspIosSurfaceView`'s
/// vertical `ScrollView`, while yielding to horizontally scrollable subviews (code blocks, tables).
private struct PaneSwipeGestureInstaller: UIViewRepresentable {
    let isEnabled: Bool
    let canSwipePrev: Bool
    let canSwipeNext: Bool
    let onDragChanged: (CGFloat) -> Void
    let onSwipeCommit: (Int) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> InstallerView {
        let view = InstallerView()
        view.isHidden = true
        view.isUserInteractionEnabled = false
        view.coordinator = context.coordinator
        return view
    }

    func updateUIView(_ uiView: InstallerView, context: Context) {
        let c = context.coordinator
        c.isEnabled = isEnabled
        c.canSwipePrev = canSwipePrev
        c.canSwipeNext = canSwipeNext
        c.onDragChanged = onDragChanged
        c.onSwipeCommit = onSwipeCommit
        uiView.coordinator = c
        uiView.attachIfNeeded()
    }

    static func dismantleUIView(_ uiView: InstallerView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class InstallerView: UIView {
        weak var coordinator: Coordinator?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil {
                attachIfNeeded()
            } else {
                coordinator?.detach()
            }
        }

        func attachIfNeeded() {
            guard window != nil, let coordinator else { return }
            guard let hostView = nearestViewControllerView() else { return }
            coordinator.attach(to: hostView)
        }

        private func nearestViewControllerView() -> UIView? {
            var current: UIView? = superview
            while let view = current {
                if view.next is UIViewController {
                    return view
                }
                current = view.superview
            }
            return nil
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var isEnabled = false
        var canSwipePrev = false
        var canSwipeNext = false
        var onDragChanged: ((CGFloat) -> Void)?
        var onSwipeCommit: ((Int) -> Void)?

        private weak var attachedView: UIView?
        private var panRecognizer: UIPanGestureRecognizer?

        func attach(to hostView: UIView) {
            if attachedView === hostView, panRecognizer != nil { return }
            detach()
            let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
            pan.delegate = self
            pan.cancelsTouchesInView = false
            hostView.addGestureRecognizer(pan)
            attachedView = hostView
            panRecognizer = pan
        }

        func detach() {
            if let pan = panRecognizer, let host = attachedView {
                host.removeGestureRecognizer(pan)
            }
            panRecognizer = nil
            attachedView = nil
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard isEnabled,
                  let pan = gestureRecognizer as? UIPanGestureRecognizer,
                  let host = attachedView else {
                return false
            }
            // Do not hijack drags in the top header bar (e.g. scrolling many pane bubbles).
            let location = pan.location(in: host)
            if location.y < host.safeAreaInsets.top + 48 {
                return false
            }
            let velocity = pan.velocity(in: host)
            guard abs(velocity.x) > abs(velocity.y) * 1.2, abs(velocity.x) > 10 else {
                return false
            }
            // Yield to any horizontal UIScrollView under the touch that can scroll in this direction.
            if let hit = host.hitTest(location, with: nil),
               hasScrollableHorizontalAncestor(from: hit, velocityX: velocity.x) {
                return false
            }
            return true
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            // Allow simultaneous recognition so vertical ScrollViews don't block horizontal pane swipes.
            true
        }

        private func hasScrollableHorizontalAncestor(from view: UIView, velocityX: CGFloat) -> Bool {
            var current: UIView? = view
            while let v = current {
                if let sv = v as? UIScrollView,
                   sv.isScrollEnabled,
                   sv.contentSize.width > sv.bounds.width + 1 {
                    let minX = -sv.adjustedContentInset.left
                    let maxX = sv.contentSize.width - sv.bounds.width + sv.adjustedContentInset.right
                    if velocityX > 0 && sv.contentOffset.x > minX + 1 {
                        return true
                    }
                    if velocityX < 0 && sv.contentOffset.x < maxX - 1 {
                        return true
                    }
                }
                if v === attachedView { break }
                current = v.superview
            }
            return false
        }

        @objc private func handlePan(_ pan: UIPanGestureRecognizer) {
            guard let host = attachedView else { return }
            let dx = pan.translation(in: host).x
            let vx = pan.velocity(in: host).x

            switch pan.state {
            case .began, .changed:
                let clamped: CGFloat
                if (dx > 0 && !canSwipePrev) || (dx < 0 && !canSwipeNext) {
                    clamped = dx * 0.2
                } else {
                    clamped = max(-140, min(140, dx * 0.55))
                }
                onDragChanged?(clamped)
            case .ended:
                var delta = 0
                if (dx < -45 || (dx < -18 && vx < -250)) && canSwipeNext {
                    delta = 1
                } else if (dx > 45 || (dx > 18 && vx > 250)) && canSwipePrev {
                    delta = -1
                }
                onSwipeCommit?(delta)
            case .cancelled, .failed:
                onSwipeCommit?(0)
            default:
                break
            }
        }
    }
}
