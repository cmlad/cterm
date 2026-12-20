import Observation
import SwiftUI

@MainActor
@Observable
final class TabsLoadController {
    typealias Loader = @Sendable () async throws -> [HostTabSummary]

    private(set) var tabs: [HostTabSummary] = []
    private(set) var isLoading = true
    private(set) var errorMessage: String?

    @ObservationIgnored private let loader: Loader
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var activeTask: Task<Void, Never>?

    init(
        host: MuxPeerHost,
        loader: Loader? = nil
    ) {
        self.loader = loader ?? { try await MuxControlBrowser.listWorkspace(host: host) }
    }

    func load() async {
        cancel()
        generation &+= 1
        let gen = generation
        isLoading = true
        errorMessage = nil
        let loader = self.loader
        let task = Task { @MainActor [weak self] in
            do {
                let fetched = try await loader()
                guard let self, gen == self.generation, !Task.isCancelled else { return }
                self.tabs = fetched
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
        generation &+= 1
        activeTask?.cancel()
        activeTask = nil
        isLoading = false
    }
}

struct TabsListView: View {
    let host: MuxPeerHost

    @Environment(\.scenePhase) private var scenePhase
    @State private var controller: TabsLoadController
    @State private var selectedTab: HostTabSummary?

    init(host: MuxPeerHost) {
        self.host = host
        self._controller = State(initialValue: TabsLoadController(host: host))
    }

    var body: some View {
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
            } else if controller.tabs.isEmpty && controller.errorMessage == nil {
                ContentUnavailableView(
                    "No Open Tabs",
                    systemImage: "macwindow",
                    description: Text("\(host.name) has no active terminal tabs.")
                )
            } else {
                Section("Tabs") {
                    ForEach(controller.tabs) { tab in
                        Button {
                            controller.cancel()
                            selectedTab = tab
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(tab.title)
                                        .font(.body.weight(.medium))
                                        .foregroundStyle(.primary)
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
        .navigationTitle(host.name)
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
            }
        }
    }
}
