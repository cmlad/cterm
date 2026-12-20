import SwiftUI

struct HostsListView: View {
    let onStatusUpdated: (SwarmStatus) -> Void

    @Environment(\.scenePhase) private var scenePhase
    @State private var status: SwarmStatus
    @State private var isRefreshing = false
    @State private var errorBanner: String?
    @State private var refreshGeneration: UInt64 = 0
    @State private var refreshTask: Task<Void, Never>?

    init(initialStatus: SwarmStatus, onStatusUpdated: @escaping (SwarmStatus) -> Void) {
        self._status = State(initialValue: initialStatus)
        self.onStatusUpdated = onStatusUpdated
    }

    var body: some View {
        List {
            if let errorBanner, !errorBanner.isEmpty {
                Section {
                    Label(errorBanner, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(TspIosPalette.error)
                }
            } else if status.stale {
                Section {
                    Label("Showing cached hosts — relay could not be reached.", systemImage: "wifi.slash")
                        .font(.footnote)
                        .foregroundStyle(TspIosPalette.warning)
                }
            }

            if status.servers.isEmpty {
                ContentUnavailableView(
                    "No Serving Hosts",
                    systemImage: "server.rack",
                    description: Text("Pull to refresh once a Mac or Linux host in your swarm is serving.")
                )
            } else {
                Section("Hosts") {
                    ForEach(status.servers) { server in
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
                if isRefreshing {
                    ProgressView()
                } else {
                    Button {
                        triggerRefresh()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                }
            }
        }
        .refreshable {
            await performRefresh()
        }
        .onAppear {
            triggerRefresh()
        }
        .onDisappear {
            cancelRefresh()
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .background {
                cancelRefresh()
            }
        }
    }

    private func triggerRefresh() {
        cancelRefresh()
        refreshTask = Task {
            await performRefresh()
        }
    }

    private func performRefresh() async {
        refreshGeneration &+= 1
        let gen = refreshGeneration
        isRefreshing = true
        do {
            let next = try await CtermNetBridge.swarmState(refresh: true)
            guard gen == refreshGeneration, !Task.isCancelled else { return }
            isRefreshing = false
            switch next {
            case .joined(let updated):
                status = updated
                errorBanner = nil
                onStatusUpdated(updated)
            case .unjoined:
                errorBanner = "This device is no longer part of a swarm."
            }
        } catch CtermNetError.cancelled {
            if gen == refreshGeneration { isRefreshing = false }
        } catch is CancellationError {
            if gen == refreshGeneration { isRefreshing = false }
        } catch {
            guard gen == refreshGeneration else { return }
            isRefreshing = false
            errorBanner = error.localizedDescription
        }
    }

    private func cancelRefresh() {
        refreshTask?.cancel()
        refreshTask = nil
        isRefreshing = false
    }
}
