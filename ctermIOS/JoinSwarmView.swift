import Observation
import SwiftUI
import UIKit

@MainActor
@Observable
final class JoinSwarmController {
    typealias JoinAction = @Sendable (_ code: String, _ label: String) async throws -> SwarmStatus

    private(set) var isJoining = false
    private(set) var isCancelling = false
    var errorMessage: String?

    @ObservationIgnored private let joinAction: JoinAction
    @ObservationIgnored private var joinTask: Task<Void, Never>?

    init(joinAction: @escaping JoinAction = { code, label in
        try await CtermNetBridge.joinSwarm(code: code, label: label)
    }) {
        self.joinAction = joinAction
    }

    func startJoin(code: String, label: String, onJoined: @escaping (SwarmStatus) -> Void) {
        guard !isJoining else { return }
        errorMessage = nil
        isJoining = true
        isCancelling = false
        let action = joinAction
        joinTask = Task { [weak self] in
            defer {
                self?.isJoining = false
                self?.isCancelling = false
                self?.joinTask = nil
            }
            do {
                let status = try await action(code, label)
                onJoined(status)
            } catch CtermNetError.cancelled {
                // Cancelled before commit; CtermNetBridge.joinSwarm already reconciled local state
                // after the Rust operation settled.
            } catch is CancellationError {
                // Same as above.
            } catch {
                self?.errorMessage = error.localizedDescription
            }
        }
    }

    func cancelJoin() {
        guard isJoining, !isCancelling else { return }
        isCancelling = true
        joinTask?.cancel()
    }

    func waitForSettlement() async {
        await joinTask?.value
    }
}

struct JoinSwarmView: View {
    let initialError: String?
    let onJoined: (SwarmStatus) -> Void

    @Environment(\.scenePhase) private var scenePhase
    @State private var joinCode = ""
    @State private var deviceLabel = UIDevice.current.name
    @State private var nodeFingerprint: String = ""
    @State private var controller = JoinSwarmController()

    var body: some View {
        NavigationStack {
            Form {
                Section("Join Code") {
                    TextField("cterm://pair?v=2…", text: $joinCode, axis: .vertical)
                        .font(.system(.footnote, design: .monospaced))
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .lineLimit(2...5)
                        .disabled(controller.isJoining)

                    Button {
                        if let pasted = UIPasteboard.general.string {
                            joinCode = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                    } label: {
                        Label("Paste from Clipboard", systemImage: "doc.on.clipboard")
                    }
                    .disabled(controller.isJoining)
                }

                Section("This Device") {
                    TextField("Device Name", text: $deviceLabel)
                        .disabled(controller.isJoining)

                    if !nodeFingerprint.isEmpty {
                        HStack {
                            Text("Device ID")
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(nodeFingerprint)
                                .font(.system(.body, design: .monospaced).weight(.semibold))
                                .textSelection(.enabled)
                        }
                    }
                }

                if controller.isJoining {
                    Section {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 10) {
                                ProgressView()
                                Text(controller.isCancelling
                                     ? "Cancelling…"
                                     : "Waiting for approval on your Mac…")
                                    .font(.subheadline.weight(.medium))
                            }
                            if !nodeFingerprint.isEmpty {
                                Text("Confirm this ID on your Mac: \(nodeFingerprint)")
                                    .font(.system(.footnote, design: .monospaced))
                                    .foregroundStyle(TspIosPalette.accent)
                            }
                            Button("Cancel", role: .destructive) {
                                controller.cancelJoin()
                            }
                            .disabled(controller.isCancelling)
                        }
                        .padding(.vertical, 4)
                    }
                }

                if let errorMessage = controller.errorMessage, !errorMessage.isEmpty {
                    Section {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(TspIosPalette.error)
                    }
                }

                if !controller.isJoining {
                    Section {
                        Button {
                            startJoin()
                        } label: {
                            Text("Join Swarm")
                                .frame(maxWidth: .infinity)
                                .fontWeight(.semibold)
                        }
                        .disabled(joinCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
            .navigationTitle("Join Swarm")
            .onAppear {
                if controller.errorMessage == nil { controller.errorMessage = initialError }
                loadNodeFingerprint()
            }
            .onDisappear {
                controller.cancelJoin()
            }
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .background {
                    controller.cancelJoin()
                }
            }
        }
    }

    private func loadNodeFingerprint() {
        do {
            let fullID = try CtermNetBridge.nodeID()
            nodeFingerprint = CtermNetBridge.fingerprintPrefix(nodeID: fullID)
        } catch {
            controller.errorMessage = error.localizedDescription
        }
    }

    private func startJoin() {
        let code = joinCode.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = deviceLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? UIDevice.current.name
            : deviceLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else { return }
        controller.startJoin(code: code, label: label, onJoined: onJoined)
    }
}
