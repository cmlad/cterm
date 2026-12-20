import Observation
import SwiftUI

@MainActor
@Observable
final class AppCoordinator {
    typealias Loader = @Sendable () async throws -> SwarmState

    var swarmState: SwarmState?
    var isLoading = true
    var errorMessage: String?

    @ObservationIgnored private let loader: Loader

    init(loader: @escaping Loader = { try await CtermNetBridge.swarmState(refresh: false) }) {
        self.loader = loader
    }

    func loadInitialState() async {
        isLoading = true
        errorMessage = nil
        do {
            swarmState = try await loader()
        } catch {
            errorMessage = error.localizedDescription
            swarmState = nil
        }
        isLoading = false
    }

    func didJoinSwarm(_ status: SwarmStatus) {
        errorMessage = nil
        swarmState = .joined(status)
    }

    func updateSwarmStatus(_ status: SwarmStatus) {
        swarmState = .joined(status)
    }
}

@main
struct CtermIOSApp: App {
    @State private var coordinator = AppCoordinator()

    var body: some Scene {
        WindowGroup {
            Group {
                if coordinator.isLoading {
                    ProgressView("Loading swarm…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(TspIosPalette.canvasBg)
                } else {
                    switch coordinator.swarmState {
                    case .joined(let status):
                        NavigationStack {
                            HostsListView(
                                initialStatus: status,
                                onStatusUpdated: { coordinator.updateSwarmStatus($0) }
                            )
                        }
                    case .unjoined:
                        JoinSwarmView(
                            initialError: coordinator.errorMessage,
                            onJoined: { coordinator.didJoinSwarm($0) }
                        )
                    case .none:
                        ContentUnavailableView {
                            Label("Swarm Status Unavailable", systemImage: "exclamationmark.triangle")
                        } description: {
                            Text(coordinator.errorMessage ?? "Could not read local swarm state.")
                        } actions: {
                            Button("Retry") {
                                Task { await coordinator.loadInitialState() }
                            }
                            .buttonStyle(.borderedProminent)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(TspIosPalette.canvasBg)
                    }
                }
            }
            .preferredColorScheme(.dark)
            .task {
                await coordinator.loadInitialState()
            }
        }
    }
}
