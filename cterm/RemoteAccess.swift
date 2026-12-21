import AppKit
import Foundation
import Network
import ServiceManagement

nonisolated struct RemoteAccessError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

nonisolated struct ConfirmedHostIDChange: Hashable, Sendable {
    let sshHost: String
    let previousID: String
    let replacementID: String
}

nonisolated struct MigrationChangedHostIDError: LocalizedError {
    let sshHost: String
    let oldID: String
    let newID: String
    let previousIDActive: Bool?

    init(sshHost: String, oldID: String, newID: String, previousIDActive: Bool? = nil) {
        self.sshHost = sshHost
        self.oldID = oldID
        self.newID = newID
        self.previousIDActive = previousIDActive
    }

    var errorDescription: String? {
        let activeNote: String
        if previousIDActive == true {
            activeNote = " The previous identity is still active in the swarm and can be revoked via Kick."
        } else {
            activeNote = ""
        }
        return "Host \(sshHost) changed its cterm-net identity from \(RemoteAccess.fingerprint(oldID)) to \(RemoteAccess.fingerprint(newID)).\(activeNote)"
    }
}

nonisolated struct SwarmMember: Codable, Equatable, Sendable {
    let id: String
    let label: String
    let role: String
    let serves: Bool
    let addrs: [String]
}

nonisolated struct SwarmServer: Codable, Equatable, Sendable {
    let id: String
    let name: String
    let addrs: [String]
}

nonisolated struct SwarmStatus: Codable, Equatable, Sendable {
    let enabled: Bool
    let stale: Bool?
    let swarm_id: String?
    let epoch: UInt64?
    let self_id: String?
    let self_role: String?
    let self_serves: Bool?
    let members: [SwarmMember]?
    let servers: [SwarmServer]?

    var peerHosts: [MuxPeerHost] {
        (servers ?? []).map { MuxPeerHost(id: $0.id, name: $0.name, addrs: $0.addrs, sshHost: nil) }
    }
}

nonisolated struct PendingJoin: Codable, Equatable, Sendable {
    let secret: String
    let id: String
    let label: String
    let serves: Bool
}

enum MigrationMode: Equatable {
    case migrationInProgress
    case swarmActive
    case provisioningMac
    case secondaryMac
    case fresh
}

nonisolated struct MigrationLinuxTarget: Codable, Equatable, Sendable {
    let sshHost: String
    let id: String
    let stateDir: String?
}

nonisolated struct MigrationState: Codable, Equatable, Sendable {
    let relayAdminHost: String
    let linuxTargets: [MigrationLinuxTarget]
    let genesisLog: String
}

/// Remote access from this Mac: its identity and relay, swarm membership, letting swarm peers in
/// (hosting), immediate join offers with confirmation, and setting up/migrating the relay and
/// Linux hosts over SSH. All cryptographic verification lives in `cterm-net`.
@MainActor
final class RemoteAccess {
    static let shared = RemoteAccess()

    /// The relay's port, TCP (HTTPS) and UDP (QUIC address discovery) alike.
    static let relayPort = 40000
    /// The relay's pinned TLS 1.3 swarm control-plane port (`relayPort + 1`).
    static let relayControlPort = 40001
    static let swarmDidChangeNotification = Notification.Name("RemoteAccessSwarmDidChange")

    private static let relayAdminHostKey = "RemoteRelaySshHost"
    private static let hostingKey = "RemoteHostingEnabled"
    private static let agentPlistName = "com.cmlad.cterm.net.plist"

    /// The local mux socket when it is not the default (`--mux-socket`): debug `serve` children
    /// hand connections to that mux instead of the default one.
    var muxSocketPath: String?
    /// Debug builds run `cterm-net serve` as a child: the LaunchAgent label belongs to release.
    private var devServe: Process?
    private var offerProcess: Process?
    private var watcherProcess: Process?
    private var watcherTask: Task<Void, Never>?

    private(set) var latestSwarmStatus: SwarmStatus?
    private(set) var lastSwarmError: String?
    /// Explicit in-memory pending `set-serves` change from this session only (never synthesized from
    /// an old UserDefaults preference at launch).
    private var pendingServesChange: Bool?
    private var reconcilingServes = false
    /// Window-independent tracking of approved joiners whose final ACK has not yet been confirmed,
    /// keyed by EndpointId so a later approval never overwrites an earlier unsettled one.
    private(set) var outstandingApprovedJoins: [String: PendingJoin] = [:]

    var localName: String { Host.current().localizedName ?? ProcessInfo.processInfo.hostName }

    /// Formats the first 16 hex characters of an EndpointId as `xxxx-xxxx-xxxx-xxxx` for
    /// side-by-side fingerprint comparison on inviting and joining screens.
    nonisolated static func fingerprint(_ id: String) -> String {
        let prefix = String(id.lowercased().prefix(16))
        var groups: [String] = []
        var idx = prefix.startIndex
        while idx < prefix.endIndex {
            let next = prefix.index(idx, offsetBy: 4, limitedBy: prefix.endIndex) ?? prefix.endIndex
            groups.append(String(prefix[idx..<next]))
            idx = next
        }
        return groups.joined(separator: "-")
    }

    private func statePath(_ name: String) -> String {
        (MuxPeerTransport.stateDirectory as NSString).appendingPathComponent(name)
    }

    private var migrationStatePath: String { statePath("migration-state.json") }
    private var pendingLinuxPath: String { statePath("pending-linux.json") }

    var stagedMigrationState: MigrationState? { loadMigrationState() }

    private func loadMigrationState() -> MigrationState? {
        guard let data = FileManager.default.contents(atPath: migrationStatePath) else { return nil }
        return try? JSONDecoder().decode(MigrationState.self, from: data)
    }

    private func loadPendingLinuxAdditions() -> [String: String] {
        guard let data = FileManager.default.contents(atPath: pendingLinuxPath),
              let decoded = try? JSONDecoder().decode([String: String].self, from: data) else {
            return [:]
        }
        return decoded
    }

    private func savePendingLinuxAdditions(_ map: [String: String]) {
        let fm = FileManager.default
        if map.isEmpty {
            try? fm.removeItem(atPath: pendingLinuxPath)
            return
        }
        if let data = try? JSONEncoder().encode(map) {
            try? data.write(to: URL(fileURLWithPath: pendingLinuxPath), options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: pendingLinuxPath)
        }
    }

    var isSwarmEnabled: Bool {
        FileManager.default.fileExists(atPath: statePath("swarm.enabled"))
    }

    /// Mode precedence: a valid atomic `migration-state.json` takes priority over `swarm.enabled`
    /// so an interrupted cutover always offers Resume Migration with its full target list + genesis.
    var migrationMode: MigrationMode {
        if loadMigrationState() != nil {
            return .migrationInProgress
        }
        if isSwarmEnabled {
            return .swarmActive
        }
        if relayAdminHost != nil || !linuxServers.isEmpty {
            return .provisioningMac
        }
        if relayURL != nil || !legacyPairedHosts.isEmpty {
            return .secondaryMac
        }
        return .fresh
    }

    // MARK: - cterm-net

    /// Runs this Mac's `cterm-net` and returns its trimmed stdout; a failure carries its message.
    nonisolated static func runNet(_ arguments: [String], stdin: Data? = nil) throws -> String {
        let result = try runNetRaw(arguments, stdin: stdin)
        guard result.status == 0 else {
            throw RemoteAccessError(netMessage(result.stderr, status: result.status))
        }
        return String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    nonisolated static func runNetRaw(_ arguments: [String], stdin: Data? = nil) throws -> (status: Int32, stdout: Data, stderr: Data) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: MuxPeerTransport.executablePath())
        process.arguments = ["--state-dir", MuxPeerTransport.stateDirectory] + arguments
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        let inPipe: Pipe?
        if stdin != nil {
            let p = Pipe()
            process.standardInput = p
            inPipe = p
        } else {
            process.standardInput = FileHandle.nullDevice
            inPipe = nil
        }
        try process.run()
        if let stdin, let inPipe {
            try? inPipe.fileHandleForWriting.write(contentsOf: stdin)
            try? inPipe.fileHandleForWriting.close()
        }
        let errData = LockedBytes()
        let errDrained = DispatchGroup()
        errDrained.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            errData.set(err.fileHandleForReading.readDataToEndOfFile())
            errDrained.leave()
        }
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        errDrained.wait()
        return (process.terminationStatus, outData, errData.get())
    }

    private nonisolated static func netMessage(_ stderr: Data, status: Int32) -> String {
        let text = String(decoding: stderr, as: UTF8.self)
            .replacingOccurrences(of: "cterm-net: ", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "cterm-net exited with status \(status)." : text
    }

    private func net(_ arguments: [String], stdin: Data? = nil) async throws -> String {
        try await Task.detached { try Self.runNet(arguments, stdin: stdin) }.value
    }

    func nodeID() async throws -> String { try await net(["id"]) }

    /// The relay this Mac uses (`https://<ip>:40000`), if one is set up.
    var relayURL: String? {
        let url = (try? String(contentsOfFile: statePath("relay"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return url?.isEmpty == false ? url : nil
    }

    /// SSH alias of the relay box (provisioning Mac only).
    var relayAdminHost: String? {
        get { UserDefaults.standard.string(forKey: Self.relayAdminHostKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.relayAdminHostKey) }
    }

    // MARK: - Swarm Status & Live Watcher

    func applySwarmStatus(_ incoming: SwarmStatus) {
        guard incoming.enabled else { return }
        if let current = latestSwarmStatus,
           current.swarm_id == incoming.swarm_id,
           let curEpoch = current.epoch,
           let newEpoch = incoming.epoch,
           newEpoch < curEpoch {
            return
        }
        latestSwarmStatus = incoming
        lastSwarmError = nil
        NotificationCenter.default.post(name: Self.swarmDidChangeNotification, object: self)

        // Reconcile ONLY an explicit pending toggle from this session that failed to commit while offline.
        if incoming.stale != true,
           incoming.self_role == "admin",
           let desired = pendingServesChange,
           !reconcilingServes {
            if incoming.self_serves == desired {
                pendingServesChange = nil
            } else {
                reconcilingServes = true
                Task { @MainActor [weak self] in
                    defer { self?.reconcilingServes = false }
                    guard let self, self.isSwarmEnabled, self.pendingServesChange == desired else { return }
                    if let out = try? await self.net(["swarm", "set-serves", desired ? "true" : "false"]),
                       let updated = try? JSONDecoder().decode(SwarmStatus.self, from: Data(out.utf8)) {
                        self.pendingServesChange = nil
                        self.applySwarmStatus(updated)
                    }
                }
            }
        }
    }

    /// Runs a strict, non-cached relay status check (`--refresh --strict`).
    func fetchStrictSwarmStatus(timeoutMs: Int = 5000) async throws -> SwarmStatus {
        let out = try await net(["swarm", "status", "--refresh", "--strict", "--timeout", "\(timeoutMs)"])
        guard let status = try? JSONDecoder().decode(SwarmStatus.self, from: Data(out.utf8)) else {
            throw RemoteAccessError("Unexpected reply from cterm-net swarm status: \(out)")
        }
        applySwarmStatus(status)
        return status
    }

    private func handleSwarmRevoked(_ message: String) {
        latestSwarmStatus = nil
        lastSwarmError = message
        NotificationCenter.default.post(name: Self.swarmDidChangeNotification, object: self)
    }

    func refreshSwarmStatus(refresh: Bool = true, timeoutMs: Int = 3000) async {
        guard isSwarmEnabled else { return }
        let args = refresh
            ? ["swarm", "status", "--refresh", "--timeout", "\(timeoutMs)"]
            : ["swarm", "status"]
        do {
            let res = try await Task.detached { try Self.runNetRaw(args) }.value
            if res.status == 0 {
                let status = try JSONDecoder().decode(SwarmStatus.self, from: res.stdout)
                applySwarmStatus(status)
            } else if res.status == 2 {
                handleSwarmRevoked(Self.netMessage(res.stderr, status: 2))
            } else {
                lastSwarmError = Self.netMessage(res.stderr, status: res.status)
                NotificationCenter.default.post(name: Self.swarmDidChangeNotification, object: self)
            }
        } catch {
            lastSwarmError = error.localizedDescription
            NotificationCenter.default.post(name: Self.swarmDidChangeNotification, object: self)
        }
    }

    func startSwarmWatcher() {
        guard isSwarmEnabled else { return }
        if watcherProcess?.isRunning == true { return }
        stopSwarmWatcher()

        Task { await refreshSwarmStatus(refresh: false) }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: MuxPeerTransport.executablePath())
        process.arguments = ["--state-dir", MuxPeerTransport.stateDirectory, "swarm", "watch"]
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            lastSwarmError = error.localizedDescription
            return
        }
        watcherProcess = process
        watcherTask = Task.detached { [weak self] in
            do {
                for try await line in out.fileHandleForReading.bytes.lines {
                    guard let data = line.data(using: .utf8),
                          let status = try? JSONDecoder().decode(SwarmStatus.self, from: data) else {
                        continue
                    }
                    await MainActor.run {
                        self?.applySwarmStatus(status)
                    }
                }
            } catch {}
            let errData = err.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            if process.terminationStatus == 2 {
                let msg = Self.netMessage(errData, status: 2)
                await MainActor.run {
                    self?.handleSwarmRevoked(msg)
                }
            }
        }
    }

    func stopSwarmWatcher() {
        watcherTask?.cancel()
        watcherTask = nil
        watcherProcess?.terminate()
        watcherProcess = nil
    }

    // MARK: - Hosting (devices connecting to this Mac)

    var hostingEnabled: Bool { UserDefaults.standard.bool(forKey: Self.hostingKey) }

    func setHostingEnabled(_ enabled: Bool) async throws {
        if isSwarmEnabled {
            if enabled {
                do {
                    try await restartServe()
                } catch {
                    try? await stopServe()
                    UserDefaults.standard.set(false, forKey: Self.hostingKey)
                    throw error
                }
                UserDefaults.standard.set(true, forKey: Self.hostingKey)
                do {
                    let out = try await net(["swarm", "set-serves", "true"])
                    if let status = try? JSONDecoder().decode(SwarmStatus.self, from: Data(out.utf8)) {
                        applySwarmStatus(status)
                    }
                } catch {
                    UserDefaults.standard.set(false, forKey: Self.hostingKey)
                    try? await stopServe()
                    throw error
                }
            } else {
                cancelPairing()
                do {
                    try await stopServe()
                } catch {
                    UserDefaults.standard.set(true, forKey: Self.hostingKey)
                    throw RemoteAccessError("Could not stop cterm-net serve (\(error.localizedDescription)). This Mac may still be reachable.")
                }
                UserDefaults.standard.set(false, forKey: Self.hostingKey)
                pendingServesChange = false
                let out = try await net(["swarm", "set-serves", "false"])
                pendingServesChange = nil
                if let status = try? JSONDecoder().decode(SwarmStatus.self, from: Data(out.utf8)) {
                    applySwarmStatus(status)
                }
            }
            return
        }

        // Legacy mode (pre-migration).
        if enabled {
            let id = try await nodeID()
            try startServe()
            UserDefaults.standard.set(true, forKey: Self.hostingKey)
            if relayAdminHost != nil { try await allowOnRelay(id: id, label: localName) }
        } else {
            do {
                try await stopServe()
            } catch {
                UserDefaults.standard.set(true, forKey: Self.hostingKey)
                throw RemoteAccessError("Could not stop cterm-net serve (\(error.localizedDescription)). This Mac may still be reachable.")
            }
            UserDefaults.standard.set(false, forKey: Self.hostingKey)
        }
    }

    /// At launch: debug builds restart their `serve` child (release relies on the LaunchAgent).
    func resumeHosting() {
        #if CTERM_DEV
        if hostingEnabled { try? startServe() }
        #endif
    }

    func shutdown() {
        stopSwarmWatcher()
        cancelPairing()
        devServe?.terminate()
        devServe = nil
    }

    /// Restarts `cterm-net serve` and waits up to 3s for a fresh `serve-addrs` file.
    func restartServe() async throws {
        let addrsPath = statePath("serve-addrs")
        #if CTERM_DEV
        if let running = devServe, running.isRunning {
            running.terminate()
            await Task.detached { running.waitUntilExit() }.value
        }
        devServe = nil
        try? FileManager.default.removeItem(atPath: addrsPath)
        try startServe()
        #else
        let service = SMAppService.agent(plistName: Self.agentPlistName)
        if service.status == .enabled {
            try await service.unregister()
        }
        try? FileManager.default.removeItem(atPath: addrsPath)
        try service.register()
        guard service.status == .enabled else {
            if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
            throw RemoteAccessError("Allow cTerm under System Settings › General › Login Items › Allow in the Background, then turn this on again.")
        }
        #endif

        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline {
            if let data = FileManager.default.contents(atPath: addrsPath),
               !String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        throw RemoteAccessError("cterm-net serve did not publish listen addresses within 3 seconds.")
    }

    private func startServe() throws {
        #if CTERM_DEV
        guard devServe?.isRunning != true else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: MuxPeerTransport.executablePath())
        process.arguments = ["--state-dir", MuxPeerTransport.stateDirectory, "serve"]
        var environment = ProcessInfo.processInfo.environment
        environment["CTERM_MUX_SOCKET"] = muxSocketPath
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        devServe = process
        #else
        let service = SMAppService.agent(plistName: Self.agentPlistName)
        if service.status != .enabled { try service.register() }
        guard service.status == .enabled else {
            if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
            throw RemoteAccessError("Allow cTerm under System Settings › General › Login Items › Allow in the Background, then turn this on again.")
        }
        #endif
    }

    private func stopServe() async throws {
        #if CTERM_DEV
        if let running = devServe, running.isRunning {
            running.terminate()
            await Task.detached { running.waitUntilExit() }.value
        }
        devServe = nil
        #else
        let service = SMAppService.agent(plistName: Self.agentPlistName)
        if service.status == .enabled { try await service.unregister() }
        #endif
    }

    nonisolated static func firewallWarning() -> String? {
        let tool = "/usr/libexec/ApplicationFirewall/socketfilterfw"
        func run(_ args: [String]) -> String {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tool)
            process.arguments = args
            let out = Pipe()
            process.standardOutput = out
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return "" }
            let data = out.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return String(decoding: data, as: UTF8.self)
        }
        guard run(["--getglobalstate"]).contains("enabled") else { return nil }
        let path = MuxPeerTransport.executablePath()
        let lines = run(["--listapps"]).components(separatedBy: "\n")
        if let index = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces).hasSuffix(" : \(path)") }),
           index + 1 < lines.count, lines[index + 1].contains("Allow") {
            return nil
        }
        return "The macOS firewall has not allowed cterm-net to accept connections: choose Allow when macOS asks, or add \(path) under System Settings › Network › Firewall › Options. Until then devices reach this Mac only through the relay, and joining fails."
    }

    // MARK: - Swarm Join Offers (v=2)

    /// Opens a single-use `v=2` join offer: `onCode` receives the URL immediately, `onPending`
    /// fires when a joining device connects and awaits explicit user approval.
    func startJoinOffer(
        onCode: @escaping @MainActor (String) -> Void,
        onPending: @escaping @MainActor (PendingJoin) -> Void
    ) async throws -> (id: String, label: String)? {
        cancelPairing()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: MuxPeerTransport.executablePath())
        process.arguments = ["--state-dir", MuxPeerTransport.stateDirectory, "offer", "--wait", "--label", localName]
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice
        try process.run()
        offerProcess = process
        defer { if offerProcess === process { offerProcess = nil } }

        let result: (id: String, label: String)? = try await Task.detached {
            var paired: (id: String, label: String)?
            for try await line in out.fileHandleForReading.bytes.lines {
                if line.hasPrefix("cterm://") {
                    Task { @MainActor in onCode(line) }
                } else if line.hasPrefix("{"),
                          let data = line.data(using: .utf8),
                          let pending = try? JSONDecoder().decode(PendingJoin.self, from: data) {
                    Task { @MainActor in onPending(pending) }
                } else if line.hasPrefix("paired ") {
                    let parts = line.split(separator: " ", maxSplits: 2).map(String.init)
                    if parts.count >= 2 { paired = (parts[1], parts.count > 2 ? parts[2] : "") }
                }
            }
            let errData = err.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard let paired else {
                if process.terminationStatus == 1 { throw RemoteAccessError(Self.netMessage(errData, status: 1)) }
                return nil
            }
            return paired
        }.value

        if result != nil {
            await refreshSwarmStatus(refresh: true)
        }
        return result
    }

    func recordApprovedJoin(_ pending: PendingJoin) {
        outstandingApprovedJoins[pending.id] = pending
    }

    func clearOutstandingApprovedJoin(id: String) {
        outstandingApprovedJoins.removeValue(forKey: id)
    }

    /// Reconciles all unsettled approved joins against a strict fresh relay status.
    /// Returns a human-readable warning/summary if any unsettled approval was admitted or remains unknown.
    func reconcileOutstandingApprovedJoins() async -> String? {
        guard !outstandingApprovedJoins.isEmpty else { return nil }
        let pending = Array(outstandingApprovedJoins.values)
        do {
            let fresh = try await fetchStrictSwarmStatus(timeoutMs: 5000)
            let activeIDs = Set((fresh.members ?? []).map(\.id))
            var admittedMsgs: [String] = []
            for p in pending {
                outstandingApprovedJoins.removeValue(forKey: p.id)
                if activeIDs.contains(p.id) {
                    admittedMsgs.append("\(p.label) (\(Self.fingerprint(p.id)))")
                }
            }
            if !admittedMsgs.isEmpty {
                return "\(admittedMsgs.joined(separator: ", ")) was admitted to the swarm (final confirmation was lost). Kick it below if unintended."
            }
            return nil
        } catch {
            let list = pending.map { "\($0.label) (\(Self.fingerprint($0.id)))" }.joined(separator: ", ")
            return "Admission outcome for \(list) is unknown (relay unreachable). Check Swarm Members once the relay is reachable and Kick if unintended."
        }
    }

    func decideJoinOffer(secret: String, id: String, approve: Bool) async throws {
        try Self.requireNodeID(id)
        let flag = approve ? "--approve" : "--reject"
        _ = try await net(["offer-decide", "--secret", secret, "--id", id, flag])
    }

    /// Cancels any active join offer waiter AND explicitly deletes server-side `pairing.json`.
    func cancelPairing() {
        offerProcess?.terminate()
        offerProcess = nil
        _ = try? Self.runNet(["offer-cancel"])
    }

    /// Joins an existing swarm using a `v=2` join URL with explicit hosting consent (`serves`)
    /// and strict inviter ID binding (`expectedInviterID`).
    func joinSwarm(code rawCode: String, expectedInviterID: String? = nil, serves: Bool) async throws -> SwarmStatus {
        let code = rawCode.trimmingCharacters(in: .whitespacesAndNewlines)
        // Clear any prior hosting preference & stop local serve BEFORE activating swarm when opted out.
        // Never suppress a failed stopServe() during a client-only join.
        if !serves {
            try await stopServe()
            UserDefaults.standard.set(false, forKey: Self.hostingKey)
            pendingServesChange = nil
        }
        var args = ["pair", code, "--label", localName]
        if serves { args.append("--serves") }
        if let expectedInviterID {
            try Self.requireNodeID(expectedInviterID)
            args.append(contentsOf: ["--expect-id", expectedInviterID])
        }
        let output = try await net(args)
        guard let status = try? JSONDecoder().decode(SwarmStatus.self, from: Data(output.utf8)) else {
            throw RemoteAccessError("Unexpected reply from cterm-net pair: \(output)")
        }
        UserDefaults.standard.set(serves, forKey: Self.hostingKey)
        pendingServesChange = nil
        if serves {
            try await restartServe()
        } else {
            try await stopServe()
        }
        applySwarmStatus(status)
        startSwarmWatcher()
        return status
    }

    /// Permanently kicks a node from the swarm (works whether target is online or offline).
    func kickMember(id: String) async throws -> SwarmStatus {
        try Self.requireNodeID(id)
        let output = try await net(["swarm", "kick", id])
        guard let status = try? JSONDecoder().decode(SwarmStatus.self, from: Data(output.utf8)) else {
            throw RemoteAccessError("Unexpected reply from cterm-net swarm kick: \(output)")
        }
        applySwarmStatus(status)
        return status
    }

    func devices() async throws -> [(id: String, label: String)] {
        try await net(["devices"]).split(separator: "\n").map { line in
            let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
            return (parts[0], parts.count > 1 ? parts[1] : "")
        }
    }

    // MARK: - Hosts this Mac connects to

    /// Legacy `hosts.json` paired hosts (never used for swarm-enabled Macs).
    var legacyPairedHosts: [MuxPeerHost] {
        (try? MuxHostStore.load(stateDirectory: MuxPeerTransport.stateDirectory).pairedHosts) ?? []
    }

    /// Serving peers this Mac can connect to. In swarm mode, strictly the verified swarm roster.
    var pairedHosts: [MuxPeerHost] {
        if isSwarmEnabled {
            return latestSwarmStatus?.peerHosts ?? []
        }
        return legacyPairedHosts
    }

    /// The Linux servers this Mac set up over SSH (used for migration defaults).
    var linuxServers: [MuxPeerHost] { legacyPairedHosts.filter { $0.sshHost != nil } }

    private func savePairedHosts(_ incoming: [MuxPeerHost]) throws {
        var registry = try MuxHostStore.load(stateDirectory: MuxPeerTransport.stateDirectory)
        var seen = Set<String>()
        var merged: [MuxPeerHost] = []
        for host in incoming + registry.pairedHosts where seen.insert(host.id).inserted {
            merged.append(host)
        }
        registry.pairedHosts = merged
        try MuxHostStore.save(registry, stateDirectory: MuxPeerTransport.stateDirectory)
    }

    // MARK: - Over SSH: Relay Setup, Adding Linux Hosts, and Resumable Migration

    private nonisolated static let remoteNet = "\"$HOME/.local/bin/cterm-net\""

    func allowOnRelay(id: String, label: String) async throws {
        try await Self.allowOnRelay(admin: relayAdminHost, id: id, label: label)
    }

    private nonisolated static func allowOnRelay(admin: String?, id: String, label: String) async throws {
        guard let admin else { return }
        try requireNodeID(id)
        _ = try await ssh(admin, "\(remoteNet) relay allow \(id) \(shellQuote(label))")
    }

    /// Fresh relay setup: installs `cterm-net`, creates CA, starts `cterm-relay`, probes TCP 40000
    /// and 40001, creates genesis locally, installs genesis on relay over SSH, and activates swarm.
    /// Rejected immediately if this Mac is already enrolled in a swarm (relay replacement is out of scope).
    func setUpRelay(sshHost rawHost: String, ip rawIP: String, onStatus: @escaping (String) -> Void) async throws -> String? {
        if isSwarmEnabled || migrationMode == .migrationInProgress {
            throw RemoteAccessError("This Mac is already enrolled in a swarm. Replacing the relay is not supported.")
        }
        if migrationMode == .provisioningMac {
            throw RemoteAccessError("This Mac already manages a legacy relay. Use Migrate to Swarm instead of Set Up.")
        }
        let host = try MuxHostValidation.validateSshHost(rawHost)
        let typedIP = rawIP.trimmingCharacters(in: .whitespacesAndNewlines)
        onStatus("Finding \(host)'s address…")
        let ip = typedIP.isEmpty ? try await Self.resolveIPv4(sshHost: host) : typedIP
        guard Self.isIPLiteral(ip) else { throw RemoteAccessError("\(ip) is not an IP address.") }
        try await installNet(on: host, onStatus: onStatus)
        onStatus("Creating the relay's certificate…")
        let ca = try await Self.ssh(host, "\(Self.remoteNet) relay ca --ip \(ip)")
        onStatus("Starting the relay on \(host)…")
        let unit = MuxSshRemoteScripts.linuxUserUnit(description: "cterm relay", command: "cterm-net relay serve --ip \(ip)")
        _ = try await Self.ssh(host, "/bin/sh -s", stdin: MuxSshRemoteScripts.linuxUserUnitInstallCommand(name: "cterm-relay", unit: unit))
        let url = "https://\(ip.contains(":") ? "[\(ip)]" : ip):\(Self.relayPort)"
        _ = try await net(["use-relay", url, ca])
        relayAdminHost = host

        onStatus("Checking relay ports \(Self.relayPort) and \(Self.relayControlPort)…")
        let relayReachable = await Self.tcpReachable(ip, port: Self.relayPort)
        let controlReachable = await Self.tcpReachable(ip, port: Self.relayControlPort)

        onStatus("Initializing swarm genesis on \(host)…")
        var initArgs = ["swarm", "init", "--label", localName]
        if hostingEnabled { initArgs.append("--serves") }
        let genesis = try await net(initArgs) + "\n"
        _ = try await Self.ssh(
            host,
            "\(Self.remoteNet) relay init-swarm && systemctl --user restart cterm-relay && systemctl --user is-active cterm-relay",
            stdin: genesis
        )
        let installOut = try await net(["swarm", "install-log"], stdin: Data(genesis.utf8))
        if let status = try? JSONDecoder().decode(SwarmStatus.self, from: Data(installOut.utf8)) {
            applySwarmStatus(status)
        }
        if hostingEnabled {
            try await restartServe()
        }
        startSwarmWatcher()

        var blocked: [String] = []
        if !relayReachable { blocked.append("TCP/UDP \(Self.relayPort)") }
        if !controlReachable { blocked.append("TCP \(Self.relayControlPort)") }
        if !blocked.isEmpty {
            return "The relay and swarm are initialized, but \(blocked.joined(separator: " and ")) on \(ip) could not be reached from here. Open TCP/UDP \(Self.relayPort) and TCP \(Self.relayControlPort) on \(host) and in any cloud firewall."
        }
        return nil
    }

    /// Adds a Linux server to the swarm (binding retries to the attempted ID, pinning and verifying
    /// the effective systemd unit + running daemon `--state-dir`).
    func enableLinuxHost(
        sshHost rawHost: String,
        confirmedChange: ConfirmedHostIDChange? = nil,
        onStatus: @escaping (String) -> Void
    ) async throws -> MuxPeerHost {
        if migrationMode == .migrationInProgress {
            throw RemoteAccessError("Finish or resume the in-progress swarm migration before adding new Linux servers.")
        }
        let host = try MuxHostValidation.validateSshHost(rawHost)
        guard let relay = relayURL else { throw RemoteAccessError("Set up the relay first.") }
        guard let caData = FileManager.default.contents(atPath: statePath("relay-ca.der")) else {
            throw RemoteAccessError("This Mac's relay root (relay-ca.der) is missing; set up the relay again.")
        }
        let ca = Self.base64URL(caData)
        try await installNet(on: host, onStatus: onStatus, requireMux: true)
        onStatus("Configuring \(host)…")

        if isSwarmEnabled {
            let remoteStateDir = try await Self.resolveRemoteStateDir(on: host)
            let netWithDir = "\(Self.remoteNet) --state-dir \(Self.shellQuote(remoteStateDir))"
            let hostID = try await Self.ssh(host, "\(netWithDir) use-relay \(Self.shellQuote(relay)) \(ca) && \(netWithDir) id")
            try Self.requireNodeID(hostID)
            let fp = Self.fingerprint(hostID)

            await refreshSwarmStatus(refresh: true)
            var pendingMap = loadPendingLinuxAdditions()
            let savedID = legacyPairedHosts.first(where: { $0.sshHost == host })?.id
            let previousID = pendingMap[host] ?? savedID
            if let previousID, previousID != hostID {
                let expected = ConfirmedHostIDChange(sshHost: host, previousID: previousID, replacementID: hostID)
                if confirmedChange != expected {
                    let prevActive = latestSwarmStatus?.members?.contains(where: { $0.id == previousID }) == true
                    throw MigrationChangedHostIDError(
                        sshHost: host,
                        oldID: previousID,
                        newID: hostID,
                        previousIDActive: prevActive
                    )
                }
            }

            // Persist attempted ID before submitting admission so retries stay bound to it.
            pendingMap[host] = hostID
            savePendingLinuxAdditions(pendingMap)

            let wasAlreadyMember = latestSwarmStatus?.members?.contains(where: { $0.id == hostID }) == true
            onStatus("Admitting \(host) (\(fp)) to the swarm…")
            do {
                let addOut = try await net(["swarm", "add-linux", "--id", hostID, "--label", host])
                if let status = try? JSONDecoder().decode(SwarmStatus.self, from: Data(addOut.utf8)) {
                    applySwarmStatus(status)
                }
            } catch {
                // Reconcile uncertain add-linux outcome against a strict fresh relay check.
                if let fresh = try? await fetchStrictSwarmStatus(timeoutMs: 5000) {
                    if fresh.members?.contains(where: { $0.id == hostID }) == true {
                        throw RemoteAccessError("\(host) (\(fp)) was admitted to the swarm despite a lost reply (\(error.localizedDescription)). Retry setup safely or revoke it via Kick in Swarm Members.")
                    }
                    pendingMap.removeValue(forKey: host)
                    savePendingLinuxAdditions(pendingMap)
                    throw error
                }
                throw RemoteAccessError("Admission outcome for \(host) (\(fp)) is uncertain (\(error.localizedDescription)) and the relay could not be reached to confirm. Check Swarm Members once the relay is reachable and Kick it if unintended.")
            }
            guard let logBytes = FileManager.default.contents(atPath: statePath("swarm.log")) else {
                throw RemoteAccessError("\(host) (\(fp)) was admitted to the swarm, but local swarm.log could not be read. Check Swarm Members to Kick it if unintended.")
            }
            let logText = String(decoding: logBytes, as: UTF8.self)
            do {
                onStatus("Installing swarm state and verifying cterm-net service on \(host)…")
                _ = try await Self.ssh(host, "\(netWithDir) swarm install-log --expect-self \(hostID)", stdin: logText)
                try await Self.installAndVerifyLinuxNetService(on: host, stateDir: remoteStateDir)
            } catch {
                if wasAlreadyMember {
                    throw RemoteAccessError("Failed configuring \(host) (\(fp)): \(error.localizedDescription). Retry safely; existing membership was not revoked.")
                }
                throw RemoteAccessError("\(host) (\(fp)) was already admitted to the swarm, but remote setup failed (\(error.localizedDescription)). You can retry safely or revoke it via Kick in Swarm Members.")
            }
            pendingMap.removeValue(forKey: host)
            savePendingLinuxAdditions(pendingMap)
            return MuxPeerHost(id: hostID, name: host, addrs: [], sshHost: host)
        }

        // Legacy pre-migration path.
        let me = try await nodeID()
        let hostID = try await Self.ssh(host, "\(Self.remoteNet) use-relay \(Self.shellQuote(relay)) \(ca) && \(Self.remoteNet) authorize \(me) \(Self.shellQuote(localName)) && \(Self.remoteNet) id")
        try Self.requireNodeID(hostID)
        onStatus("Starting cterm-net on \(host)…")
        let unit = MuxSshRemoteScripts.linuxUserUnit(description: "cterm remote access", command: "cterm-net serve")
        _ = try await Self.ssh(host, "/bin/sh -s", stdin: MuxSshRemoteScripts.linuxUserUnitInstallCommand(name: "cterm-net", unit: unit))
        try await allowOnRelay(id: hostID, label: host)
        let peer = MuxPeerHost(id: hostID, name: host, addrs: [], sshHost: host)
        try savePairedHosts([peer])
        return peer
    }

    /// Resumable 3-stage migration cutover persisted in one atomic `migration-state.json` record
    /// (relay SSH host + Linux targets + exact genesis log) written before switching any node.
    func migrateToSwarm(
        relayHost rawRelayHost: String? = nil,
        linuxSshHosts rawLinuxHosts: [String]? = nil,
        confirmedChanges: Set<ConfirmedHostIDChange> = [],
        onStatus: @escaping (String) -> Void
    ) async throws -> SwarmStatus {
        let fm = FileManager.default

        // Stage 1: Load existing atomic cutover record or build & atomically persist a new one.
        let state: MigrationState
        if let existing = loadMigrationState() {
            onStatus("Verifying staged migration genesis…")
            _ = try await net(["swarm", "verify"], stdin: Data(existing.genesisLog.utf8))
            try await installNet(on: existing.relayAdminHost, onStatus: onStatus)
            onStatus("Restarting relay on \(existing.relayAdminHost) to expose control port \(Self.relayControlPort)…")
            _ = try await Self.ssh(existing.relayAdminHost, "systemctl --user restart cterm-relay && systemctl --user is-active cterm-relay")
            guard let relayStr = relayURL, let parsedRelay = URL(string: relayStr), let relayIP = parsedRelay.host else {
                throw RemoteAccessError("Relay URL is missing or invalid; configure the relay first.")
            }
            onStatus("Checking TCP \(Self.relayControlPort) on \(relayIP)…")
            guard await Self.tcpReachable(relayIP, port: Self.relayControlPort) else {
                throw RemoteAccessError("TCP \(Self.relayControlPort) on \(relayIP) is not reachable. Open TCP \(Self.relayControlPort) alongside TCP/UDP \(Self.relayPort) on \(existing.relayAdminHost) (for example `sudo ufw allow \(Self.relayControlPort)/tcp`) and in your cloud firewall, then click Resume again.")
            }
            // Recheck every staged target's current ID on resume before activating anything.
            for target in existing.linuxTargets {
                let remoteDir: String
                if let pinned = target.stateDir, !pinned.isEmpty {
                    remoteDir = pinned
                } else {
                    remoteDir = try await Self.resolveRemoteStateDir(on: target.sshHost)
                }
                let netWithDir = "\(Self.remoteNet) --state-dir \(Self.shellQuote(remoteDir))"
                onStatus("Re-verifying node ID on \(target.sshHost)…")
                let currentID = try await Self.ssh(target.sshHost, "\(netWithDir) id")
                try Self.requireNodeID(currentID)
                if currentID != target.id {
                    throw MigrationChangedHostIDError(sshHost: target.sshHost, oldID: target.id, newID: currentID)
                }
            }
            state = existing
        } else {
            let candidate = rawRelayHost?.trimmingCharacters(in: .whitespacesAndNewlines)
            let chosen = (candidate?.isEmpty == false ? candidate : nil) ?? relayAdminHost
            guard let chosen else {
                throw RemoteAccessError("Enter the relay's SSH host to migrate.")
            }
            let relayHost = try MuxHostValidation.validateSshHost(chosen)

            try await installNet(on: relayHost, onStatus: onStatus)
            onStatus("Restarting relay on \(relayHost) to expose control port \(Self.relayControlPort)…")
            _ = try await Self.ssh(relayHost, "systemctl --user restart cterm-relay && systemctl --user is-active cterm-relay")

            guard let relayStr = relayURL, let parsedRelay = URL(string: relayStr), let relayIP = parsedRelay.host else {
                throw RemoteAccessError("Relay URL is missing or invalid; configure the relay first.")
            }
            onStatus("Checking TCP \(Self.relayControlPort) on \(relayIP)…")
            guard await Self.tcpReachable(relayIP, port: Self.relayControlPort) else {
                throw RemoteAccessError("TCP \(Self.relayControlPort) on \(relayIP) is not reachable. Open TCP \(Self.relayControlPort) alongside TCP/UDP \(Self.relayPort) on \(relayHost) (for example `sudo ufw allow \(Self.relayControlPort)/tcp`) and in your cloud firewall, then click Migrate again.")
            }

            let hostsFilePath = statePath("hosts.json")
            let savedRegistry: MuxHostRegistry
            if fm.fileExists(atPath: hostsFilePath) {
                do {
                    savedRegistry = try MuxHostStore.load(stateDirectory: MuxPeerTransport.stateDirectory)
                } catch {
                    throw RemoteAccessError("Could not read existing hosts.json (\(error.localizedDescription)). Fix or back up hosts.json before migrating so no Linux server is silently omitted.")
                }
            } else {
                savedRegistry = MuxHostRegistry(pairedHosts: [], recentSshHosts: [])
            }
            let savedBySshHost: [String: String] = Dictionary(
                savedRegistry.pairedHosts.compactMap { host in host.sshHost.map { ($0, host.id) } },
                uniquingKeysWith: { first, _ in first }
            )

            let hostList: [String]
            if let rawLinuxHosts {
                hostList = try rawLinuxHosts
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .map { try MuxHostValidation.validateSshHost($0) }
            } else {
                hostList = savedRegistry.pairedHosts.compactMap(\.sshHost)
            }
            var targets: [MigrationLinuxTarget] = []
            for h in hostList {
                try await installNet(on: h, onStatus: onStatus, requireMux: true)
                let remoteStateDir = try await Self.resolveRemoteStateDir(on: h)
                let netWithDir = "\(Self.remoteNet) --state-dir \(Self.shellQuote(remoteStateDir))"
                onStatus("Reading node ID from \(h)…")
                let hid = try await Self.ssh(h, "\(netWithDir) id")
                try Self.requireNodeID(hid)
                if let expectedID = savedBySshHost[h], expectedID != hid {
                    let exactApproval = ConfirmedHostIDChange(sshHost: h, previousID: expectedID, replacementID: hid)
                    if !confirmedChanges.contains(exactApproval) {
                        throw MigrationChangedHostIDError(sshHost: h, oldID: expectedID, newID: hid)
                    }
                }
                targets.append(MigrationLinuxTarget(sshHost: h, id: hid, stateDir: remoteStateDir))
            }

            onStatus("Creating swarm genesis plan…")
            var initArgs = ["swarm", "init", "--label", localName]
            if hostingEnabled { initArgs.append("--serves") }
            for t in targets {
                initArgs.append(contentsOf: ["--member", "\(t.id):\(t.sshHost):member:true"])
            }
            let genesisText = try await net(initArgs) + "\n"
            let built = MigrationState(relayAdminHost: relayHost, linuxTargets: targets, genesisLog: genesisText)
            let stateData = try JSONEncoder().encode(built)
            try stateData.write(to: URL(fileURLWithPath: migrationStatePath), options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: migrationStatePath)
            relayAdminHost = relayHost
            state = built
        }

        // Stage 2: Disable legacy admission on all serving nodes (Linux hosts + this Mac) with
        // `--expect-self`, pinned `--state-dir`, and effective systemd unit + MainPID verification.
        for target in state.linuxTargets {
            let remoteDir: String
            if let pinned = target.stateDir, !pinned.isEmpty {
                remoteDir = pinned
            } else {
                remoteDir = try await Self.resolveRemoteStateDir(on: target.sshHost)
            }
            let netWithDir = "\(Self.remoteNet) --state-dir \(Self.shellQuote(remoteDir))"
            onStatus("Switching \(target.sshHost) to swarm mode…")
            _ = try await Self.ssh(
                target.sshHost,
                "\(netWithDir) swarm install-log --expect-self \(target.id)",
                stdin: state.genesisLog
            )
            try await Self.installAndVerifyLinuxNetService(on: target.sshHost, stateDir: remoteDir)
        }
        onStatus("Switching this Mac to swarm mode…")
        _ = try await net(["swarm", "install-log"], stdin: Data(state.genesisLog.utf8))
        if hostingEnabled {
            try await restartServe()
        }

        // Stage 3: Commit genesis on relay and verify LIVE non-cached activation before deleting state.
        onStatus("Activating swarm on relay \(state.relayAdminHost)…")
        _ = try await Self.ssh(
            state.relayAdminHost,
            "\(Self.remoteNet) relay init-swarm && systemctl --user restart cterm-relay && systemctl --user is-active cterm-relay",
            stdin: state.genesisLog
        )
        onStatus("Verifying live swarm connectivity on this Mac…")
        let verifiedOut = try await net(["swarm", "status", "--refresh", "--strict", "--timeout", "5000"])
        guard let status = try? JSONDecoder().decode(SwarmStatus.self, from: Data(verifiedOut.utf8)) else {
            throw RemoteAccessError("Unexpected reply verifying swarm status: \(verifiedOut)")
        }
        for target in state.linuxTargets {
            let remoteDir: String
            if let pinned = target.stateDir, !pinned.isEmpty {
                remoteDir = pinned
            } else {
                remoteDir = try await Self.resolveRemoteStateDir(on: target.sshHost)
            }
            let netWithDir = "\(Self.remoteNet) --state-dir \(Self.shellQuote(remoteDir))"
            onStatus("Verifying live swarm status on \(target.sshHost)…")
            let remoteOut = try await Self.ssh(target.sshHost, "\(netWithDir) swarm status --refresh --strict --timeout 5000")
            guard let remoteStatus = try? JSONDecoder().decode(SwarmStatus.self, from: Data(remoteOut.utf8)),
                  remoteStatus.enabled,
                  remoteStatus.self_id == target.id,
                  remoteStatus.swarm_id == status.swarm_id else {
                throw RemoteAccessError("Live swarm verification failed on \(target.sshHost): unexpected identity or swarm_id.")
            }
        }

        // Only delete resumable migration state after live non-cached verification succeeds on every node.
        try? fm.removeItem(atPath: migrationStatePath)
        applySwarmStatus(status)
        startSwarmWatcher()
        return status
    }

    private func installNet(on host: String, onStatus: @escaping (String) -> Void, requireMux: Bool = false) async throws {
        onStatus("Checking \(host)…")
        let probe = try await Self.ssh(host, #"uname -s; uname -m; command -v gunzip >/dev/null 2>&1 && echo gz || echo raw; "$HOME/.local/bin/cterm-mux" version 2>/dev/null || echo none; "$HOME/.local/bin/cterm-net" version 2>/dev/null || echo none"#)
        let lines = probe.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        guard lines.count >= 5 else { throw RemoteAccessError("Unexpected reply from \(host): \(probe)") }
        guard lines[0] == "Linux" else { throw RemoteAccessError("\(host) runs \(lines[0]); this needs a Linux host.") }
        if requireMux, lines[3] == "none" {
            throw RemoteAccessError("cterm-mux is not installed on \(host). Connect to it once with File › Connect to Server, then try again.")
        }
        let arch: String
        switch lines[1] {
        case "x86_64", "amd64": arch = "x86_64"
        case "aarch64", "arm64": arch = "arm64"
        default: throw RemoteAccessError("\(host) is \(lines[1]); cterm-net is built for x86_64 and arm64.")
        }
        let localVersion = try await net(["version"])
        guard lines[4] != localVersion else { return }
        guard let binary = Bundle.main.resourceURL?.appendingPathComponent("cterm-net-linux-\(arch)"),
              FileManager.default.isReadableFile(atPath: binary.path) else {
            throw RemoteAccessError("This cTerm build has no cterm-net for Linux \(arch). Run Scripts/build-net.sh and rebuild.")
        }
        onStatus("Installing cterm-net on \(host)…")
        let hasGunzip = lines[2] == "gz"
        try await Task.detached {
            try MuxSshBootstrap.uploadBinary(host: host, localURL: binary, name: "cterm-net", remoteHasGunzip: hasGunzip)
        }.value
    }

    // MARK: - Helpers

    @discardableResult
    nonisolated static func ssh(_ host: String, _ command: String, stdin: String? = nil) async throws -> String {
        try await Task.detached {
            let result = try MuxSshBootstrap.runSshCommand(host: host, command: command, stdinData: stdin.map { Data($0.utf8) })
            guard result.status == 0 else {
                let detail = result.stderr.replacingOccurrences(of: "cterm-net: ", with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                throw RemoteAccessError("\(host): " + (detail.isEmpty ? "exit status \(result.status)" : detail))
            }
            return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }.value
    }

    nonisolated static func resolveRemoteStateDir(on host: String) async throws -> String {
        let dir = try await ssh(host, #"sh -c 'printf %s "${XDG_CONFIG_HOME:-$HOME/.config}/cterm/remote"'"#)
        guard dir.hasPrefix("/") else {
            throw RemoteAccessError("Could not resolve absolute remote state directory on \(host): got \(dir)")
        }
        return dir
    }

    /// Writes `cterm-net.service` into systemd's effective user configuration directory (failing on
    /// any reload/enable/restart error) and verifies ActiveState, FragmentPath, and MainPID args.
    nonisolated static func installAndVerifyLinuxNetService(on host: String, stateDir: String) async throws {
        let userConfigDir = try await ssh(
            host,
            #"sh -c 'systemd-path user-configuration 2>/dev/null || printf %s "${XDG_CONFIG_HOME:-$HOME/.config}"'"#
        )
        guard userConfigDir.hasPrefix("/") else {
            throw RemoteAccessError("Could not resolve systemd user-configuration directory on \(host): got \(userConfigDir)")
        }
        let unitDir = "\(userConfigDir)/systemd/user"
        let unitPath = "\(unitDir)/cterm-net.service"
        let unitContent = MuxSshRemoteScripts.linuxUserUnit(
            description: "cterm remote access",
            command: "cterm-net --state-dir \(shellQuote(stateDir)) serve"
        )
        let installScript = """
        set -e
        mkdir -p \(shellQuote(unitDir))
        cat > \(shellQuote(unitPath)) <<'CTERM_UNIT_EOF'
        \(unitContent)
        CTERM_UNIT_EOF
        systemctl --user daemon-reload
        systemctl --user enable cterm-net
        systemctl --user restart cterm-net
        """
        _ = try await ssh(host, "/bin/sh -s", stdin: installScript)

        let showOut = try await ssh(
            host,
            "systemctl --user show cterm-net -p ActiveState -p FragmentPath -p MainPID --value"
        )
        let parts = showOut.split(separator: "\n", omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard parts.count >= 3 else {
            throw RemoteAccessError("Unexpected systemd status for cterm-net on \(host): \(showOut)")
        }
        let activeState = parts[0]
        let fragmentPath = parts[1]
        let mainPID = parts[2]
        guard activeState == "active" else {
            throw RemoteAccessError("cterm-net service on \(host) is \(activeState), expected active.")
        }
        guard fragmentPath == unitPath else {
            throw RemoteAccessError("cterm-net on \(host) loaded unexpected unit \(fragmentPath) instead of \(unitPath).")
        }
        guard let pid = Int(mainPID), pid > 0 else {
            throw RemoteAccessError("cterm-net on \(host) has invalid MainPID \(mainPID).")
        }
        let cmdline = try await ssh(
            host,
            "sh -c 'if [ -r /proc/\(pid)/cmdline ]; then tr \"\\0\" \" \" < /proc/\(pid)/cmdline; else ps -o args= -p \(pid); fi'"
        )
        guard cmdline.contains("--state-dir \(stateDir)") else {
            throw RemoteAccessError("Running cterm-net daemon (PID \(pid)) on \(host) is not using pinned --state-dir \(stateDir) (got: \(cmdline)).")
        }
    }

    nonisolated static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }

    private nonisolated static func requireNodeID(_ id: String) throws {
        guard id.count == 64, id.allSatisfy(\.isHexDigit) else {
            throw RemoteAccessError("Not a node id: \(id)")
        }
    }

    nonisolated static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    nonisolated static func isIPLiteral(_ value: String) -> Bool {
        var v4 = in_addr()
        var v6 = in6_addr()
        return inet_pton(AF_INET, value, &v4) == 1 || inet_pton(AF_INET6, value, &v6) == 1
    }

    private nonisolated static func resolveIPv4(sshHost: String) async throws -> String {
        try await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            process.arguments = ["-G", "--", sshHost]
            let out = Pipe()
            process.standardOutput = out
            process.standardError = FileHandle.nullDevice
            try process.run()
            let config = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            guard let name = config.split(separator: "\n").first(where: { $0.hasPrefix("hostname ") })?
                .dropFirst("hostname ".count) else {
                throw RemoteAccessError("ssh -G \(sshHost) printed no HostName.")
            }
            let hostName = String(name)
            if isIPLiteral(hostName) { return hostName }
            var hints = addrinfo()
            hints.ai_family = AF_INET
            hints.ai_socktype = SOCK_STREAM
            var result: UnsafeMutablePointer<addrinfo>?
            guard getaddrinfo(hostName, nil, &hints, &result) == 0, let first = result else {
                throw RemoteAccessError("Could not resolve \(hostName); enter the relay's IP address.")
            }
            defer { freeaddrinfo(result) }
            var address = first.pointee.ai_addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            inet_ntop(AF_INET, &address, &buffer, socklen_t(buffer.count))
            return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }.value
    }

    private nonisolated static func tcpReachable(_ ip: String, port: Int) async -> Bool {
        await withCheckedContinuation { continuation in
            let connection = NWConnection(
                host: NWEndpoint.Host(ip),
                port: NWEndpoint.Port(integerLiteral: UInt16(port)),
                using: .tcp
            )
            let done = LockedBytes()
            let finish: @Sendable (Bool) -> Void = { reachable in
                guard done.claim() else { return }
                connection.cancel()
                continuation.resume(returning: reachable)
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: finish(true)
                case .failed, .waiting: finish(false)
                default: break
                }
            }
            connection.start(queue: .global(qos: .userInitiated))
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) { finish(false) }
        }
    }
}

/// Lock-protected bytes plus a one-shot flag, for handing results across threads.
nonisolated private final class LockedBytes: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private var claimed = false

    func set(_ value: Data) { lock.lock(); data = value; lock.unlock() }
    func get() -> Data { lock.lock(); defer { lock.unlock() }; return data }
    func claim() -> Bool { lock.lock(); defer { lock.unlock() }; let first = !claimed; claimed = true; return first }
}
