import SwiftUI
import UIKit

struct JoinSwarmView: View {
    let initialError: String?
    let onJoined: (SwarmStatus) -> Void

    @Environment(\.scenePhase) private var scenePhase
    @State private var joinCode = ""
    @State private var deviceLabel = UIDevice.current.name
    @State private var nodeFingerprint: String = ""
    @State private var isJoining = false
    @State private var errorMessage: String?
    @State private var joinAttemptID = UUID()
    @State private var joinTask: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            Form {
                Section("Join Code") {
                    TextField("cterm://pair?v=2…", text: $joinCode, axis: .vertical)
                        .font(.system(.footnote, design: .monospaced))
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .lineLimit(2...5)
                        .disabled(isJoining)

                    Button {
                        if let pasted = UIPasteboard.general.string {
                            joinCode = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                    } label: {
                        Label("Paste from Clipboard", systemImage: "doc.on.clipboard")
                    }
                    .disabled(isJoining)
                }

                Section("This Device") {
                    TextField("Device Name", text: $deviceLabel)
                        .disabled(isJoining)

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

                if isJoining {
                    Section {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 10) {
                                ProgressView()
                                Text("Waiting for approval on your Mac…")
                                    .font(.subheadline.weight(.medium))
                            }
                            if !nodeFingerprint.isEmpty {
                                Text("Confirm this ID on your Mac: \(nodeFingerprint)")
                                    .font(.system(.footnote, design: .monospaced))
                                    .foregroundStyle(TspIosPalette.accent)
                            }
                            Button("Cancel", role: .destructive) {
                                cancelJoin()
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }

                if let errorMessage, !errorMessage.isEmpty {
                    Section {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(TspIosPalette.error)
                    }
                }

                if !isJoining {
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
                if errorMessage == nil { errorMessage = initialError }
                loadNodeFingerprint()
            }
            .onDisappear {
                cancelJoin()
            }
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .background {
                    cancelJoin()
                }
            }
        }
    }

    private func loadNodeFingerprint() {
        do {
            let fullID = try CtermNetBridge.nodeID()
            nodeFingerprint = CtermNetBridge.fingerprintPrefix(nodeID: fullID)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func startJoin() {
        let code = joinCode.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = deviceLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? UIDevice.current.name
            : deviceLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else { return }

        errorMessage = nil
        isJoining = true
        joinTask?.cancel()
        let attemptID = UUID()
        joinAttemptID = attemptID
        joinTask = Task {
            do {
                let status = try await CtermNetBridge.joinSwarm(code: code, label: label)
                guard joinAttemptID == attemptID else { return }
                isJoining = false
                joinTask = nil
                onJoined(status)
            } catch CtermNetError.cancelled {
                guard joinAttemptID == attemptID else { return }
                isJoining = false
                joinTask = nil
            } catch is CancellationError {
                guard joinAttemptID == attemptID else { return }
                isJoining = false
                joinTask = nil
            } catch {
                guard joinAttemptID == attemptID else { return }
                isJoining = false
                joinTask = nil
                errorMessage = error.localizedDescription
            }
        }
    }

    private func cancelJoin() {
        let wasJoining = isJoining
        joinAttemptID = UUID()
        joinTask?.cancel()
        joinTask = nil
        isJoining = false
        if wasJoining {
            // Reconcile local state in case pair::join already persisted swarm.log before cancel took effect.
            Task {
                if let state = try? await CtermNetBridge.swarmState(refresh: false),
                   case .joined(let status) = state {
                    onJoined(status)
                }
            }
        }
    }
}
