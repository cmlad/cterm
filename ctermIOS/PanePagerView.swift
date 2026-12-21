import SwiftUI

struct PanePagerView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var session: IosWorkspaceSession

    init(host: MuxPeerHost, initialTabID: MuxTabID, initialPaneID: MuxPaneID?) {
        self._session = State(initialValue: IosWorkspaceSession(
            host: host,
            initialTabID: initialTabID,
            initialPaneID: initialPaneID
        ))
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
        session.activePane?.displayTitle ?? session.host.name
    }

    var body: some View {
        ZStack {
            TspIosPalette.canvasBg.ignoresSafeArea()

            VStack(spacing: 0) {
                if paneIDs.count > 1 {
                    paneIndicatorBar
                        .highPriorityGesture(paneSwipeGesture)
                }

                ZStack {
                    if let pane = session.activePane {
                        paneContent(for: pane)
                            .id(pane.id)
                            .gesture(paneSwipeGesture)
                    } else if session.errorMessage == nil && !session.isDisplaced {
                        ProgressView("Attaching to \(session.host.name)…")
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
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
                        .padding(.top, 8)
                    Spacer()
                }
                .transition(.opacity)
            }

            if session.isDisplaced {
                displacedOverlay
            } else if let err = session.errorMessage {
                errorOverlay(err)
            }
        }
        .navigationTitle(navTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                TspIosPalette.richText(
                    navTitle,
                    font: TspIosPalette.systemFont(size: 17, weight: .semibold),
                    color: .primary
                )
                .lineLimit(1)
                .truncationMode(.tail)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    session.createTab()
                } label: {
                    if session.isCreatingTab {
                        ProgressView()
                    } else {
                        Image(systemName: "plus")
                    }
                }
                .disabled(!session.isReady || session.isCreatingTab || session.isDisplaced)
                .accessibilityLabel("New Tab")
            }
        }
        .onAppear {
            session.connect()
        }
        .onDisappear {
            session.detachAndClose()
        }
        .onChange(of: scenePhase) { _, newPhase in
            session.handleScenePhase(newPhase)
        }
        .onChange(of: session.tabDismissedByServer) { _, dismissed in
            if dismissed {
                dismiss()
            }
        }
    }

    @ViewBuilder
    private func paneContent(for pane: IosPaneModel) -> some View {
        let _ = pane.tspRevision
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

            if pane.tspSession.activeSurface != nil {
                TspIosSurfaceView(
                    pane: pane,
                    tspRevision: pane.tspRevision,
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

    private var paneIndicatorBar: some View {
        HStack(spacing: 12) {
            Button {
                session.selectAdjacentPane(delta: -1)
            } label: {
                Image(systemName: "chevron.left")
                    .font(.caption.weight(.semibold))
                    .padding(6)
            }
            .disabled(activeIndex <= 0)

            Spacer()

            Text("Pane \(activeIndex + 1) of \(paneIDs.count)")
                .font(.caption.monospacedDigit().weight(.medium))
                .foregroundStyle(TspIosPalette.muted)

            Spacer()

            Button {
                session.selectAdjacentPane(delta: 1)
            } label: {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .padding(6)
            }
            .disabled(activeIndex >= paneIDs.count - 1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(TspIosPalette.cardBg)
        .overlay(alignment: .bottom) {
            Divider().background(TspIosPalette.border)
        }
    }

    private var paneSwipeGesture: some Gesture {
        DragGesture(minimumDistance: 36, coordinateSpace: .local)
            .onEnded { value in
                guard paneIDs.count > 1 else { return }
                let dx = value.translation.width
                let dy = value.translation.height
                guard abs(dx) > 55, abs(dx) > abs(dy) * 1.8 else { return }
                if dx < 0 {
                    session.selectAdjacentPane(delta: 1)
                } else {
                    session.selectAdjacentPane(delta: -1)
                }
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
                    session.connect()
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
