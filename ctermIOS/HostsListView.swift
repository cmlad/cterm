import Observation
import SwiftUI

@MainActor
@Observable
final class HostsRefreshController {
    typealias Loader = @Sendable () async throws -> SwarmState

    private(set) var status: SwarmStatus
    private(set) var isRefreshing = false
    private(set) var errorBanner: String?

    @ObservationIgnored private let loader: Loader
    @ObservationIgnored private let onStatusUpdated: (SwarmStatus) -> Void
    @ObservationIgnored private let networkMonitor: IosNetworkMonitor
    @ObservationIgnored private var networkListenerID: UUID?
    @ObservationIgnored private var isActive = false
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var activeTask: Task<Void, Never>?

    init(
        initialStatus: SwarmStatus,
        onStatusUpdated: @escaping (SwarmStatus) -> Void,
        loader: @escaping Loader = { try await CtermNetBridge.swarmState(refresh: true) },
        networkMonitor: IosNetworkMonitor = .shared
    ) {
        self.status = initialStatus
        self.onStatusUpdated = onStatusUpdated
        self.loader = loader
        self.networkMonitor = networkMonitor
    }

    deinit {
        if let id = networkListenerID {
            let monitor = networkMonitor
            Task { @MainActor in
                monitor.removeListener(id)
            }
        }
    }

    func startObservingNetwork() {
        isActive = true
        guard networkListenerID == nil else { return }
        networkListenerID = networkMonitor.addListener { [weak self] isSatisfied, pathRestoredOrChanged in
            guard let self, self.isActive, isSatisfied, pathRestoredOrChanged else { return }
            if self.status.stale || self.errorBanner != nil || self.isRefreshing {
                self.triggerRefresh()
            }
        }
    }

    func stopObservingNetwork() {
        isActive = false
        if let id = networkListenerID {
            networkMonitor.removeListener(id)
            networkListenerID = nil
        }
    }

    func handleSceneActive() {
        guard isActive else { return }
        triggerRefresh()
    }

    func refresh() async {
        cancel()
        generation &+= 1
        let gen = generation
        isRefreshing = true
        let loader = self.loader
        let task = Task { @MainActor [weak self] in
            do {
                let next = try await loader()
                guard let self, gen == self.generation, !Task.isCancelled else { return }
                self.isRefreshing = false
                self.activeTask = nil
                switch next {
                case .joined(let updated):
                    self.status = updated
                    self.errorBanner = nil
                    self.onStatusUpdated(updated)
                case .unjoined:
                    self.errorBanner = "This device is no longer part of a mesh."
                }
            } catch CtermNetError.cancelled {
                guard let self, gen == self.generation else { return }
                self.isRefreshing = false
                self.activeTask = nil
            } catch is CancellationError {
                guard let self, gen == self.generation else { return }
                self.isRefreshing = false
                self.activeTask = nil
            } catch {
                guard let self, gen == self.generation else { return }
                self.isRefreshing = false
                self.activeTask = nil
                self.errorBanner = error.localizedDescription
            }
        }
        activeTask = task
        await task.value
    }

    func triggerRefresh() {
        Task { await refresh() }
    }

    func cancel() {
        generation &+= 1
        activeTask?.cancel()
        activeTask = nil
        isRefreshing = false
    }
}

struct HostsListView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var controller: HostsRefreshController

    init(initialStatus: SwarmStatus, onStatusUpdated: @escaping (SwarmStatus) -> Void) {
        self._controller = State(initialValue: HostsRefreshController(
            initialStatus: initialStatus,
            onStatusUpdated: onStatusUpdated
        ))
    }

    static func sortedServers(_ servers: [SwarmServer]) -> [SwarmServer] {
        servers.sorted { lhs, rhs in
            let cmp = lhs.name.localizedStandardCompare(rhs.name)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return lhs.id < rhs.id
        }
    }

    var body: some View {
        List {
            if let errorBanner = controller.errorBanner, !errorBanner.isEmpty {
                Section {
                    Label(errorBanner, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(TspIosPalette.error)
                }
            } else if controller.status.stale {
                Section {
                    Label("Showing cached hosts — relay could not be reached.", systemImage: "wifi.slash")
                        .font(.footnote)
                        .foregroundStyle(TspIosPalette.warning)
                }
            }

            if controller.status.servers.isEmpty {
                ContentUnavailableView(
                    "No Serving Hosts",
                    systemImage: "server.rack",
                    description: Text("Pull to refresh once a Mac or Linux host in your mesh is serving.")
                )
            } else {
                Section("Hosts") {
                    ForEach(Self.sortedServers(controller.status.servers)) { server in
                        NavigationLink {
                            TabsListView(host: server.peerHost)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "desktopcomputer")
                                    .foregroundStyle(TspIosPalette.accent)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(server.name)
                                        .font(.body.weight(.medium))
                                    Text(CtermNetBridge.fingerprintPrefix(nodeID: server.id))
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            }
        }
        .navigationTitle("Hosts")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if controller.isRefreshing {
                    ProgressView()
                } else {
                    Button {
                        controller.triggerRefresh()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                }
            }
        }
        .refreshable {
            await controller.refresh()
        }
        .onAppear {
            controller.startObservingNetwork()
            controller.triggerRefresh()
        }
        .onDisappear {
            controller.stopObservingNetwork()
            controller.cancel()
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .background {
                controller.cancel()
            } else if newPhase == .active {
                controller.handleSceneActive()
            }
        }
    }
}
