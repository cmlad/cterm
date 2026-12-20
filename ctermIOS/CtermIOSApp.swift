import Observation
import SwiftUI

@MainActor
@Observable
final class AppCoordinator {
    var swarmState: SwarmState?
    var isLoading = true
    var errorMessage: String?

    func loadInitialState() async {
        isLoading = true
        errorMessage = nil
        do {
            swarmState = try await CtermNetBridge.swarmState(refresh: false)
        } catch {
            errorMessage = error.localizedDescription
            swarmState = .unjoined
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
                    case .unjoined, .none:
                        JoinSwarmView(
                            initialError: coordinator.errorMessage,
                            onJoined: { coordinator.didJoinSwarm($0) }
                        )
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
