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
    @State private var controller: TabsLoadController
    @State private var selectedTab: HostTabSummary?

    init(host: MuxPeerHost, controller: TabsLoadController? = nil) {
        self.host = host
        self._controller = State(initialValue: controller ?? TabsLoadController(host: host))
    }

    var body: some View {
        Group {
            if !controller.isLoading && !controller.hasLoadedOnce && controller.errorMessage == nil {
                ScrollView {
                    ContentUnavailableView {
                        Label("Not Connected", systemImage: "arrow.clockwise")
                    } description: {
                        Text("Connection to \(host.name) was paused before tabs loaded.")
                    } actions: {
                        Button("Load Tabs") {
                            controller.triggerLoad()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .containerRelativeFrame([.horizontal, .vertical])
                }
            } else if !controller.isLoading && controller.tabs.isEmpty && controller.errorMessage == nil {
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
                        .disabled(controller.isCreatingTab)
                    }
                    .containerRelativeFrame([.horizontal, .vertical])
                }
            } else {
                List {
                    if let errorMessage = controller.errorMessage, !errorMessage.isEmpty {
                        Section {
                            VStack(alignment: .leading, spacing: 8) {
                                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                                    .font(.footnote)
                                    .foregroundStyle(TspIosPalette.error)
                                Button("Retry") {
                                    controller.triggerLoad()
                                }
                                .font(.footnote.weight(.semibold))
                            }
                        }
                    }

                    if controller.isLoading && controller.tabs.isEmpty {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("Connecting to \(host.name)…")
                                .foregroundStyle(.secondary)
                        }
                    } else if !controller.tabs.isEmpty {
                        Section("Tabs") {
                            ForEach(controller.tabs) { tab in
                                Button {
                                    controller.cancel()
                                    selectedTab = tab
                                } label: {
                                    HStack {
                                        VStack(alignment: .leading, spacing: 2) {
                                            TspIosPalette.richText(
                                                tab.title,
                                                font: TspIosPalette.systemFont(size: 17, weight: .medium),
                                                color: .primary
                                            )
                                            .lineLimit(1)
                                            Text(tab.paneIDs.count == 1 ? "1 pane" : "\(tab.paneIDs.count) panes")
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
        .navigationTitle(host.name)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    createNewTab()
                } label: {
                    if controller.isCreatingTab {
                        ProgressView()
                    } else {
                        Image(systemName: "plus")
                    }
                }
                .disabled(controller.isCreatingTab)
                .accessibilityLabel("New Tab")
            }
        }
        .navigationDestination(item: $selectedTab) { tab in
            PanePagerView(
                host: host,
                initialTabID: tab.id,
                initialPaneID: tab.focusedPaneID
            )
        }
        .refreshable {
            await controller.load()
        }
        .onAppear {
            if selectedTab == nil {
                controller.triggerLoad()
            }
        }
        .onDisappear {
            controller.cancel()
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .background {
                controller.cancel()
            } else if newPhase == .active && selectedTab == nil {
                controller.resumeIfNeeded()
            }
        }
    }

    private func createNewTab() {
        Task {
            if let created = await controller.createTab() {
                selectedTab = created
            }
        }
    }
}
