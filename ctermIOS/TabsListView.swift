import Observation
import SwiftUI

@MainActor
@Observable
final class TabsLoadController {
    typealias Loader = @Sendable () async throws -> [HostTabSummary]
    typealias Creator = @Sendable () async throws -> HostTabSummary

    private(set) var tabs: [HostTabSummary] = []
    private(set) var hasLoadedOnce = false
    private(set) var isLoading = true
    private(set) var isCreatingTab = false
    private(set) var errorMessage: String?

    @ObservationIgnored private let loader: Loader
    @ObservationIgnored private let creator: Creator
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var activeTask: Task<Void, Never>?
    @ObservationIgnored private var interruptedInitialLoad = false

    init(
        host: MuxPeerHost,
        loader: Loader? = nil,
        creator: Creator? = nil
    ) {
        self.loader = loader ?? { try await MuxControlBrowser.listWorkspace(host: host) }
        self.creator = creator ?? { try await MuxControlBrowser.createTab(host: host) }
    }

    func load() async {
        cancel()
        generation &+= 1
        let gen = generation
        isLoading = true
        errorMessage = nil
        interruptedInitialLoad = false
        let loader = self.loader
        let task = Task { @MainActor [weak self] in
            do {
                let fetched = try await loader()
                guard let self, gen == self.generation, !Task.isCancelled else { return }
                self.tabs = fetched
                self.hasLoadedOnce = true
                self.isLoading = false
                self.activeTask = nil
            } catch is CancellationError {
                guard let self, gen == self.generation else { return }
                self.isLoading = false
                self.activeTask = nil
            } catch CtermNetError.cancelled {
                guard let self, gen == self.generation else { return }
                self.isLoading = false
                self.activeTask = nil
            } catch {
                guard let self, gen == self.generation else { return }
                self.isLoading = false
                self.activeTask = nil
                self.errorMessage = error.localizedDescription
            }
        }
        activeTask = task
        await task.value
    }

    func triggerLoad() {
        Task { await load() }
    }

    func cancel() {
        if !hasLoadedOnce && activeTask != nil {
            interruptedInitialLoad = true
        }
        generation &+= 1
        activeTask?.cancel()
        activeTask = nil
        isLoading = false
    }

    func resumeIfNeeded() {
        if interruptedInitialLoad && !hasLoadedOnce {
            interruptedInitialLoad = false
            triggerLoad()
        }
    }

    func createTab() async -> HostTabSummary? {
        guard !isCreatingTab else { return nil }
        cancel()
        isCreatingTab = true
        errorMessage = nil
        do {
            let created = try await creator()
            if !tabs.contains(where: { $0.id == created.id }) {
                tabs.append(created)
            }
            hasLoadedOnce = true
            isCreatingTab = false
            return created
        } catch is CancellationError {
            isCreatingTab = false
            return nil
        } catch CtermNetError.cancelled {
            isCreatingTab = false
            return nil
        } catch {
            isCreatingTab = false
            errorMessage = error.localizedDescription
            return nil
        }
    }
}

struct TabsListView: View {
    let host: MuxPeerHost

    @Environment(\.scenePhase) private var scenePhase
    @State private var workspaceSession: IosWorkspaceSession
    @State private var isShowingPane = false
    @State private var pendingOpenCreatedTab = false

    init(host: MuxPeerHost, session: IosWorkspaceSession? = nil) {
        self.host = host
        self._workspaceSession = State(initialValue: session ?? IosWorkspaceSession(host: host))
    }

    private var tabs: [MuxTabManifest] {
        workspaceSession.allTabs
    }

    var body: some View {
        Group {
            if workspaceSession.isDisplaced {
                ScrollView {
                    ContentUnavailableView {
                        Label("Disconnected", systemImage: "person.2.slash")
                    } description: {
                        Text("Another session took over \(host.name).")
                    } actions: {
                        Button("Reconnect") {
                            workspaceSession.reattach()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .containerRelativeFrame([.horizontal, .vertical])
                }
            } else if workspaceSession.isReady && tabs.isEmpty && workspaceSession.errorMessage == nil {
                ScrollView {
                    ContentUnavailableView {
                        Label("No Open Tabs", systemImage: "macwindow")
                    } description: {
                        Text("\(host.name) has no active terminal tabs.")
                    } actions: {
                        Button {
                            createNewTab()
                        } label: {
                            Label("New Tab", systemImage: "plus")
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(workspaceSession.isMutatingStructure)
                    }
                    .containerRelativeFrame([.horizontal, .vertical])
                }
            } else {
                List {
                    if let errorMessage = workspaceSession.errorMessage, !errorMessage.isEmpty {
                        Section {
                            VStack(alignment: .leading, spacing: 8) {
                                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                                    .font(.footnote)
                                    .foregroundStyle(TspIosPalette.error)
                                Button("Retry") {
                                    workspaceSession.reconnect()
                                }
                                .font(.footnote.weight(.semibold))
                            }
                        }
                    }

                    if (workspaceSession.isReconnecting || workspaceSession.isNetworkOffline) && !tabs.isEmpty && workspaceSession.errorMessage == nil {
                        Section {
                            HStack(spacing: 10) {
                                ProgressView()
                                    .controlSize(.small)
                                Text(workspaceSession.isNetworkOffline
                                     ? "Waiting for network…"
                                     : "Reconnecting to \(host.name)…")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    if !workspaceSession.isReady && tabs.isEmpty && workspaceSession.errorMessage == nil {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text(workspaceSession.isNetworkOffline
                                 ? "Waiting for network…"
                                 : "Connecting to \(host.name)…")
                                .foregroundStyle(.secondary)
                        }
                    } else if !tabs.isEmpty {
                        Section("Tabs") {
                            ForEach(tabs, id: \.id) { tab in
                                let paneCount = tab.root.paneIDs.count
                                Button {
                                    workspaceSession.selectTab(tab)
                                    isShowingPane = true
                                } label: {
                                    HStack {
                                        VStack(alignment: .leading, spacing: 2) {
                                            TspIosPalette.richText(
                                                workspaceSession.tabDisplayTitle(for: tab),
                                                font: TspIosPalette.systemFont(size: 17, weight: .medium),
                                                color: .primary
                                            )
                                            .lineLimit(1)
                                            Text(paneCount == 1 ? "1 pane" : "\(paneCount) panes")
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        Image(systemName: "chevron.right")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(.tertiary)
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
        }
        .refreshable {
            await workspaceSession.refresh()
        }
        .navigationTitle(host.name)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    createNewTab()
                } label: {
                    if workspaceSession.isCreatingTab {
                        ProgressView()
                    } else {
                        Image(systemName: "plus")
                    }
                }
                .disabled(!workspaceSession.isReady || workspaceSession.isMutatingStructure || workspaceSession.isDisplaced)
                .accessibilityLabel("New Tab")
            }
        }
        .navigationDestination(isPresented: $isShowingPane) {
            PanePagerView(session: workspaceSession)
        }
        .onAppear {
            workspaceSession.connect()
        }
        .onDisappear {
            // Only tear down the host-scoped connection when leaving the host back to HostsListView,
            // never when pushing into PanePagerView (keeps all tabs/panes continuously synced!).
            if !isShowingPane {
                workspaceSession.detachAndClose()
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            workspaceSession.handleScenePhase(newPhase)
        }
        .onChange(of: workspaceSession.isCreatingTab) { wasCreating, isCreating in
            if wasCreating && !isCreating && pendingOpenCreatedTab {
                pendingOpenCreatedTab = false
                if workspaceSession.hasExplicitTabSelection && workspaceSession.currentTab != nil {
                    isShowingPane = true
                }
            }
        }
    }

    private func createNewTab() {
        pendingOpenCreatedTab = true
        workspaceSession.createTab()
    }
}
