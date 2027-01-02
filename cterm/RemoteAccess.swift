import AppKit
import Darwin
import Foundation
import Network
import ServiceManagement

nonisolated struct SwarmMember: Codable, Equatable, Sendable {
    let id: String
    let label: String
    let role: String
    let serves: Bool
    let addrs: [String]
    let color: Int?
}

nonisolated struct SwarmServer: Codable, Equatable, Sendable {
    let id: String
    let name: String
    let addrs: [String]
    let color: Int?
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
    let relay_version: String?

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

/// Remote access from this Mac: swarm membership, letting swarm peers in (hosting),
/// immediate join offers with fingerprint confirmation, and setting up the relay and
/// Linux servers over SSH. All cryptographic verification lives in `cterm-net`.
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
    private static let agentLabel = "com.cmlad.cterm.net"

    /// The local mux socket when it is not the default (`--mux-socket`): debug `serve` children
    /// hand connections to that mux instead of the default one.
    var muxSocketPath: String?
    /// Debug builds run `cterm-net serve` as a child: the LaunchAgent label belongs to release.
    private var devServe: Process?
    private var detachedServeReapers: [pid_t: DispatchSourceProcess] = [:]
    private var offerProcess: Process?
    private var activeRestartTask: Task<Void, Error>?
    private var watcherProcess: Process?
    private var watcherTask: Task<Void, Never>?

    private(set) var latestSwarmStatus: SwarmStatus?
    private(set) var latestRelayVersion: String?
    private(set) var lastSwarmError: String?
    private(set) var bundledNetVersion: String?
    private var loadingBundledNetVersion = false
    /// Explicit in-memory pending `set-serves` change from this session only.
    private var pendingServesChange: Bool?
    private var reconcilingServes = false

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

    var isSwarmEnabled: Bool {
        FileManager.default.fileExists(atPath: statePath("swarm.log"))
    }

    // MARK: - cterm-net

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

    var relayURL: String? {
        let url = (try? String(contentsOfFile: statePath("relay"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return url?.isEmpty == false ? url : nil
    }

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
        if let relayVersion = incoming.relay_version {
            latestRelayVersion = relayVersion
        }
        latestSwarmStatus = incoming
        lastSwarmError = nil
        NotificationCenter.default.post(name: Self.swarmDidChangeNotification, object: self)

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
        latestRelayVersion = nil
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

    private var bundledNetVersionGeneration: UInt64 = 0

    private func applyBundledNetVersion(_ version: String, generation: UInt64) {
        guard generation >= bundledNetVersionGeneration else { return }
        bundledNetVersionGeneration = generation
        let changed = bundledNetVersion != version
        bundledNetVersion = version
        if changed {
            NotificationCenter.default.post(name: Self.swarmDidChangeNotification, object: self)
        }
    }

    func loadBundledNetVersion() {
        guard bundledNetVersion == nil, !loadingBundledNetVersion else { return }
        loadingBundledNetVersion = true
        bundledNetVersionGeneration &+= 1
        let gen = bundledNetVersionGeneration
        Task { @MainActor [weak self] in
            defer { self?.loadingBundledNetVersion = false }
            guard let self else { return }
            if let version = try? await self.net(["version"]), !version.isEmpty {
                self.applyBundledNetVersion(version, generation: gen)
            }
        }
    }

    @discardableResult
    func ensureBundledNetVersion(forceRefresh: Bool = false) async -> String? {
        if !forceRefresh, let existing = bundledNetVersion, !existing.isEmpty { return existing }
        bundledNetVersionGeneration &+= 1
        let gen = bundledNetVersionGeneration
        if let version = try? await net(["version"]), !version.isEmpty {
            applyBundledNetVersion(version, generation: gen)
            return version
        }
        return bundledNetVersion
    }

    var canRestartNetServer: Bool {
        isSwarmEnabled && hostingEnabled
    }

    var isNetServerOutdated: Bool {
        guard canRestartNetServer, activeRestartTask == nil else { return false }
        guard let bundled = bundledNetVersion, !bundled.isEmpty else {
            loadBundledNetVersion()
            return false
        }
        let running = (try? String(contentsOfFile: statePath("serve-ready"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return MuxPeerAdmin.isNetBuildOutdated(running, comparedTo: bundled)
    }

    var isRelayOutdated: Bool {
        guard let relayVersion = latestRelayVersion,
              let bundled = bundledNetVersion, !bundled.isEmpty else {
            return false
        }
        return MuxPeerAdmin.isNetBuildOutdated(relayVersion, comparedTo: bundled)
    }

    func startSwarmWatcher() {
        loadBundledNetVersion()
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
            Self.readLinesUnbuffered(from: out.fileHandleForReading) { line in
                guard let data = line.data(using: .utf8),
                      let status = try? JSONDecoder().decode(SwarmStatus.self, from: data) else {
                    return
                }
                Task { @MainActor [weak self] in
                    self?.applySwarmStatus(status)
                }
            }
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

    // MARK: - Hosting

    var hostingEnabled: Bool { UserDefaults.standard.bool(forKey: Self.hostingKey) }

    func setHostingEnabled(_ enabled: Bool) async throws {
        guard isSwarmEnabled else {
            throw RemoteAccessError("Set up a mesh relay or join an existing mesh first.")
        }
        if enabled {
            do {
                try await restartServe()
            } catch {
                try? await stopServe()
                UserDefaults.standard.set(false, forKey: Self.hostingKey)
                throw error
            }
            UserDefaults.standard.set(true, forKey: Self.hostingKey)
            pendingServesChange = true
            do {
                let out = try await net(["swarm", "set-serves", "true"])
                pendingServesChange = nil
                if let status = try? JSONDecoder().decode(SwarmStatus.self, from: Data(out.utf8)) {
                    applySwarmStatus(status)
                }
            } catch {
                pendingServesChange = nil
                UserDefaults.standard.set(false, forKey: Self.hostingKey)
                try? await stopServe()
                throw error
            }
        } else {
            // An unconfirmed admission must not prevent disabling hosting.
            try? await cancelPairing()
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
    }

    func removeRelayAndLeaveMesh(forgetOnly: Bool) async throws {
        if forgetOnly {
            try? await cancelPairing()
        } else {
            try await cancelPairing()
        }
        try await stopServe()
        UserDefaults.standard.set(false, forKey: Self.hostingKey)
        pendingServesChange = nil
        stopSwarmWatcher()
        do {
            _ = try await net(["swarm", "leave"] + (forgetOnly ? ["--forget-only"] : []))
        } catch {
            startSwarmWatcher()
            throw RemoteAccessError("Hosting stopped. Could not leave the mesh: \(error.localizedDescription)")
        }
        relayAdminHost = nil
        latestSwarmStatus = nil
        latestRelayVersion = nil
        lastSwarmError = nil
        NotificationCenter.default.post(name: Self.swarmDidChangeNotification, object: self)
    }

    func resumeHosting() {
        loadBundledNetVersion()
        guard isSwarmEnabled && hostingEnabled else { return }
        #if CTERM_DEV
        try? startServe()
        #else
        Task { @MainActor [weak self] in
            await self?.repairServeIfNotRunning()
        }
        #endif
    }

    private func isServeProcessAlive() -> Bool {
        guard let pid = readServePid(),
              kill(pid, 0) == 0,
              Self.isCtermNetProcess(pid: pid) else {
            return false
        }
        let ready = (try? String(contentsOfFile: statePath("serve-ready"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return ready?.isEmpty == false
    }

    #if !CTERM_DEV
    /// Repairs `com.cmlad.cterm.net` on app launch when launchd cannot spawn it (for example after
    /// `ship.sh` replaces the ad-hoc-signed `cterm-net` binary, leaving a stale LWCR CDHash and
    /// `EX_CONFIG` / `spawn failed` retry loop), without disturbing a healthy running daemon.
    private func repairServeIfNotRunning() async {
        guard isSwarmEnabled && hostingEnabled else { return }
        if isServeProcessAlive() { return }
        let service = SMAppService.agent(plistName: Self.agentPlistName)
        guard service.status == .enabled || service.status == .notRegistered || service.status == .notFound else {
            return
        }
        let target = "gui/\(getuid())/\(Self.agentLabel)"
        let probe = await Task.detached(priority: .utility) {
            Self.runLaunchctl(["print", target])
        }.value

        guard let probe else { return }
        guard MuxLaunchdSpawnState.serveFailureReason(status: probe.status, output: probe.output) != nil else { return }
        do {
            try await restartServe()
        } catch {
            NSLog("cterm: failed to repair %@ on launch: %@", Self.agentLabel, error.localizedDescription)
        }
    }
    #endif

    func shutdown() {
        stopSwarmWatcher()
        offerProcess?.terminate()
        offerProcess = nil
        if FileManager.default.fileExists(atPath: statePath("pairing.json")) {
            _ = try? Self.runNet(["offer-cancel"])
        }
        devServe?.terminate()
        devServe = nil
    }

    private nonisolated static func runLaunchctl(_ arguments: [String]) -> (status: Int32, output: String)? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    private nonisolated static func isCtermNetProcess(pid: pid_t) -> Bool {
        guard pid > 1 else { return false }
        var buf = [CChar](repeating: 0, count: 4096)
        let len = proc_pidpath(pid, &buf, UInt32(buf.count))
        guard len > 0 else { return false }
        let path = String(cString: buf)
        return URL(fileURLWithPath: path).lastPathComponent == "cterm-net"
    }

    private nonisolated static func terminateStaleServePid(_ pid: pid_t) {
        guard isCtermNetProcess(pid: pid) else { return }
        _ = kill(pid, SIGTERM)
        let termDeadline = Date().addingTimeInterval(1.5)
        while Date() < termDeadline {
            if kill(pid, 0) != 0 && errno == ESRCH { return }
            Thread.sleep(forTimeInterval: 0.05)
        }
        guard isCtermNetProcess(pid: pid) else { return }
        _ = kill(pid, SIGKILL)
        let killDeadline = Date().addingTimeInterval(0.5)
        while Date() < killDeadline {
            if kill(pid, 0) != 0 && errno == ESRCH { return }
            Thread.sleep(forTimeInterval: 0.02)
        }
    }

    private func readServePid() -> pid_t? {
        guard let raw = try? String(contentsOfFile: statePath("serve.pid"), encoding: .utf8),
              let parsed = Int32(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              parsed > 1 else {
            return nil
        }
        return parsed
    }

    func restartServe() async throws {
        if let active = activeRestartTask {
            return try await active.value
        }
        let task = Task { @MainActor in
            try await self.performRestartServe()
        }
        activeRestartTask = task
        defer { activeRestartTask = nil }
        try await task.value
    }

    private func isServeReady(
        readyPath: String,
        oldPid: pid_t?,
        expectedVersion: String?,
        lastVersionSeen: inout String?
    ) -> Bool {
        guard let ready = (try? String(contentsOfFile: readyPath, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !ready.isEmpty else {
            return false
        }
        lastVersionSeen = ready
        let newPid = readServePid()
        let pidChanged = oldPid == nil || newPid != oldPid
        let versionMatches = expectedVersion.map { !MuxPeerAdmin.isNetBuildOutdated(ready, comparedTo: $0) } ?? true
        return pidChanged && versionMatches
    }

    private func spawnDetachedServe() throws {
        let argv = [
            MuxPeerTransport.executablePath(),
            "--state-dir",
            MuxPeerTransport.stateDirectory,
            "serve",
        ]
        let cArgs: [UnsafePointer<CChar>?] = argv.map { UnsafePointer(strdup($0)) } + [nil]
        defer { for arg in cArgs { free(UnsafeMutablePointer(mutating: arg)) } }
        var child: pid_t = -1
        let rc = cterm_spawn_detached_argv(cArgs, &child)
        guard rc == 0 else {
            throw RemoteAccessError("Could not start cterm-net serve (\(String(cString: strerror(rc)))).")
        }
        reapDetachedServe(child)
    }

    private func reapDetachedServe(_ pid: pid_t) {
        guard pid > 0 else { return }
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        detachedServeReapers[pid] = source
        source.setEventHandler { [weak self, weak source] in
            var status: Int32 = 0
            while waitpid(pid, &status, 0) < 0, errno == EINTR {}
            source?.cancel()
            self?.detachedServeReapers.removeValue(forKey: pid)
        }
        source.resume()
    }

    private func performRestartServe() async throws {
        let readyPath = statePath("serve-ready")
        let pidPath = statePath("serve.pid")
        let expectedVersion = await ensureBundledNetVersion(forceRefresh: true)
        var oldPid = readServePid()

        #if CTERM_DEV
        if let running = devServe, running.isRunning {
            oldPid = running.processIdentifier
            running.terminate()
            await Task.detached { running.waitUntilExit() }.value
        }
        devServe = nil
        try? FileManager.default.removeItem(atPath: readyPath)
        try? FileManager.default.removeItem(atPath: pidPath)
        try startServe()
        #else
        let target = "gui/\(getuid())/\(Self.agentLabel)"
        if oldPid == nil,
           let probe = await Task.detached(priority: .userInitiated, operation: {
               Self.runLaunchctl(["print", target])
           }).value,
           probe.status == 0,
           let pidStr = MuxLaunchdSpawnState.field("pid", in: probe.output),
           let parsed = Int32(pidStr), parsed > 1 {
            oldPid = parsed
        }

        let service = SMAppService.agent(plistName: Self.agentPlistName)
        if service.status == .enabled {
            try? await service.unregister()
        }
        if let stalePid = oldPid {
            let waitDeadline = Date().addingTimeInterval(0.4)
            var exited = false
            while Date() < waitDeadline {
                if kill(stalePid, 0) != 0 && errno == ESRCH {
                    exited = true
                    break
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
            if !exited {
                await Task.detached(priority: .userInitiated) {
                    Self.terminateStaleServePid(stalePid)
                }.value
            }
        }
        try? FileManager.default.removeItem(atPath: readyPath)
        try? FileManager.default.removeItem(atPath: pidPath)

        var launchdFallbackReason: String?
        do {
            try service.register()
            if service.status == .requiresApproval {
                SMAppService.openSystemSettingsLoginItems()
                launchdFallbackReason = "Login Items approval required"
            } else if service.status != .enabled {
                launchdFallbackReason = "LaunchAgent status \(service.status.rawValue)"
            }
        } catch {
            launchdFallbackReason = error.localizedDescription
        }

        var lastVersionSeen: String?
        if launchdFallbackReason == nil {
            let kickstart = await Task.detached(priority: .userInitiated) {
                Self.runLaunchctl(["kickstart", "-k", target])
            }.value
            if let kickstart, kickstart.status != 0 {
                let detail = kickstart.output.trimmingCharacters(in: .whitespacesAndNewlines)
                NSLog("cterm: launchctl kickstart -k %@ exited %d: %@", target, kickstart.status, detail)
            }

            let launchdDeadline = Date().addingTimeInterval(1.5)
            while Date() < launchdDeadline {
                if isServeReady(
                    readyPath: readyPath,
                    oldPid: oldPid,
                    expectedVersion: expectedVersion,
                    lastVersionSeen: &lastVersionSeen
                ) {
                    NotificationCenter.default.post(name: Self.swarmDidChangeNotification, object: self)
                    return
                }
                if let probe = await Task.detached(priority: .userInitiated, operation: {
                    Self.runLaunchctl(["print", target])
                }).value,
                   let reason = MuxLaunchdSpawnState.serveFailureReason(status: probe.status, output: probe.output) {
                    launchdFallbackReason = reason
                    break
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
            if launchdFallbackReason == nil {
                let finalProbe = await Task.detached(priority: .userInitiated) {
                    Self.runLaunchctl(["print", target])
                }.value
                let hasPid = finalProbe.map { $0.status == 0 && MuxLaunchdSpawnState.field("pid", in: $0.output) != nil } ?? false
                if !hasPid {
                    launchdFallbackReason = finalProbe.flatMap {
                        MuxLaunchdSpawnState.serveFailureReason(status: $0.status, output: $0.output)
                    } ?? "launchd did not start \(Self.agentLabel)"
                }
            }
        }

        if let reason = launchdFallbackReason {
            NSLog("cterm: launchd could not start %@ (%@); falling back to detached cterm-net serve", Self.agentLabel, reason)
            if service.status == .enabled {
                try? await service.unregister()
            }
            try spawnDetachedServe()
        }
        #endif

        #if CTERM_DEV
        var lastVersionSeen: String?
        #endif
        let deadline = Date().addingTimeInterval(10.0)
        while Date() < deadline {
            if isServeReady(
                readyPath: readyPath,
                oldPid: oldPid,
                expectedVersion: expectedVersion,
                lastVersionSeen: &lastVersionSeen
            ) {
                NotificationCenter.default.post(name: Self.swarmDidChangeNotification, object: self)
                return
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        if let expected = expectedVersion, let actual = lastVersionSeen,
           MuxPeerAdmin.isNetBuildOutdated(actual, comparedTo: expected) {
            throw RemoteAccessError("cterm-net serve restarted with \(actual) instead of \(expected).")
        }
        throw RemoteAccessError("cterm-net serve did not become ready within 10 seconds.")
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
        let oldPid = readServePid()
        let service = SMAppService.agent(plistName: Self.agentPlistName)
        if service.status == .enabled { try await service.unregister() }
        if let stalePid = oldPid {
            await Task.detached(priority: .userInitiated) {
                Self.terminateStaleServePid(stalePid)
            }.value
        }
        #endif
        try? FileManager.default.removeItem(atPath: statePath("serve-ready"))
        try? FileManager.default.removeItem(atPath: statePath("serve.pid"))
    }

    // MARK: - Swarm Join Offers (v=2)

    private var offerToken: UInt64 = 0
    private var pendingUnscopedCancel: Task<Void, Never>?

    func terminatePendingOfferProcess() {
        offerToken &+= 1
        offerProcess?.terminate()
        offerProcess = nil
    }

    private func runUnscopedCancel() async throws {
        let prev = pendingUnscopedCancel
        var capturedError: Error?
        let task = Task { @MainActor in
            if let prev {
                await prev.value
            }
            do {
                _ = try await self.net(["offer-cancel"])
            } catch {
                capturedError = error
            }
        }
        pendingUnscopedCancel = task
        await task.value
        if pendingUnscopedCancel == task {
            pendingUnscopedCancel = nil
        }
        if let capturedError {
            throw capturedError
        }
    }

    func startJoinOffer(
        onCode: @escaping @MainActor (String) -> Void,
        onPending: @escaping @MainActor (PendingJoin) -> Void
    ) async throws -> (id: String, label: String)? {
        offerToken &+= 1
        let myToken = offerToken
        offerProcess?.terminate()
        offerProcess = nil
        // Serialize preparatory cleanup in FIFO order without bumping offerToken for our own
        // startup; an explicit cancelPairing(secret: nil) or newer startJoinOffer bumps
        // offerToken so this startup aborts before spawning a process.
        try await runUnscopedCancel()
        guard offerToken == myToken else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: MuxPeerTransport.executablePath())
        process.arguments = ["--state-dir", MuxPeerTransport.stateDirectory, "offer", "--label", localName]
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
            Self.readLinesUnbuffered(from: out.fileHandleForReading) { line in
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

    /// Only settle abandoned offers. The helper keeps the submission across restarts and
    /// relay outages, and rules out late commits before reporting a negative outcome.
    func reconcileJoin() async -> String? {
        guard offerProcess == nil, FileManager.default.fileExists(atPath: statePath("pairing-outcome.json")) else {
            return nil
        }
        struct Outcome: Decodable {
            let id: String
            let label: String
            let admitted: Bool
        }
        do {
            let output = try await net(["offer-reconcile"])
            guard !output.isEmpty else { return nil }
            let result = try JSONDecoder().decode(Outcome.self, from: Data(output.utf8))
            await refreshSwarmStatus(refresh: false)
            let device = "\(result.label) (\(Self.fingerprint(result.id)))"
            return result.admitted
                ? "\(device) was admitted before confirmation was lost. Remove it below if unintended."
                : "\(device) is not a member. The interrupted approval can no longer admit it."
        } catch {
            return "Join approval is unconfirmed. Refresh to retry before inviting another device. \(error.localizedDescription)"
        }
    }

    func decideJoinOffer(secret: String, id: String, approve: Bool) async throws {
        try Self.requireNodeID(id)
        let flag = approve ? "--approve" : "--reject"
        _ = try await net(["offer-decide", "--secret", secret, "--id", id, flag])
    }

    func cancelPairing(secret: String? = nil) async throws {
        if secret == nil {
            offerToken &+= 1
            offerProcess?.terminate()
            offerProcess = nil
            try await runUnscopedCancel()
            return
        }
        _ = try await net(["offer-cancel", "--secret", secret!])
    }

    func joinSwarm(code rawCode: String, expectedInviterID: String? = nil, serves: Bool) async throws -> SwarmStatus {
        let code = rawCode.trimmingCharacters(in: .whitespacesAndNewlines)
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

    func kickMember(id: String) async throws -> SwarmStatus {
        try Self.requireNodeID(id)
        let output = try await net(["swarm", "kick", id])
        guard let status = try? JSONDecoder().decode(SwarmStatus.self, from: Data(output.utf8)) else {
            throw RemoteAccessError("Unexpected reply from cterm-net swarm kick: \(output)")
        }
        applySwarmStatus(status)
        return status
    }

    func setMemberColor(id: String, color: Int?) async throws -> SwarmStatus {
        try Self.requireNodeID(id)
        let arg = color.map { String(TabBarPalette.normalizedTint($0)) } ?? "auto"
        let output = try await net(["swarm", "set-color", id, arg])
        guard let status = try? JSONDecoder().decode(SwarmStatus.self, from: Data(output.utf8)) else {
            throw RemoteAccessError("Unexpected reply from cterm-net swarm set-color: \(output)")
        }
        applySwarmStatus(status)
        return status
    }

    func setMemberLabel(id: String, label: String) async throws -> SwarmStatus {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw RemoteAccessError("Label must not be empty.")
        }
        if id.lowercased() != "self" {
            try Self.requireNodeID(id)
        }
        let output = try await net(["swarm", "set-label", "--", id, trimmed])
        guard let status = try? JSONDecoder().decode(SwarmStatus.self, from: Data(output.utf8)) else {
            throw RemoteAccessError("Unexpected reply from cterm-net swarm set-label: \(output)")
        }
        applySwarmStatus(status)
        return status
    }

    func memberColor(forPeerID id: String) -> Int? {
        latestSwarmStatus?.members?.first(where: { $0.id == id })?.color
    }

    // MARK: - Swarm Peers

    var pairedHosts: [MuxPeerHost] {
        let saved = savedPeerSshHosts()
        return (latestSwarmStatus?.peerHosts ?? []).map { host in
            var enriched = host
            if enriched.sshHost == nil {
                enriched.sshHost = saved[host.id]
            }
            return enriched
        }
    }

    func isLinuxMember(id: String) -> Bool {
        latestSwarmStatus?.members?.first(where: { $0.id == id })
            .map { $0.role != "admin" && $0.serves } ?? false
    }

    private func savedPeerSshHosts() -> [String: String] {
        guard let registry = try? MuxHostStore.load(stateDirectory: MuxPeerTransport.stateDirectory) else {
            return [:]
        }
        var map: [String: String] = [:]
        for host in registry.pairedHosts {
            if let ssh = host.sshHost, !ssh.isEmpty {
                map[host.id] = ssh
            }
        }
        return map
    }

    func savedSshHost(for peerID: String) -> String? {
        savedPeerSshHosts()[peerID]
    }

    func rememberPeerSshHost(_ sshHost: String, for peerID: String, name: String) {
        do {
            var registry = try MuxHostStore.load(stateDirectory: MuxPeerTransport.stateDirectory)
            if let idx = registry.pairedHosts.firstIndex(where: { $0.id == peerID }) {
                registry.pairedHosts[idx].sshHost = sshHost
            } else {
                registry.pairedHosts.append(MuxPeerHost(id: peerID, name: name, addrs: [], sshHost: sshHost))
            }
            try MuxHostStore.save(registry, stateDirectory: MuxPeerTransport.stateDirectory)
        } catch {
            NSLog("cterm: could not persist SSH host for peer %@: %@", peerID, error.localizedDescription)
        }
    }

    // MARK: - In-Band Mesh Upgrades (with SSH fallback for legacy cterm-net)

    func fetchPeerInfo(peerID: String) async throws -> RemotePeerInfo {
        try Self.requireNodeID(peerID)
        let out = try await net(["peer-info", peerID])
        guard let info = try? JSONDecoder().decode(RemotePeerInfo.self, from: Data(out.utf8)) else {
            throw RemoteAccessError("Unexpected reply from cterm-net peer-info: \(out)")
        }
        return info
    }

    /// Queries `peer-info`, retrying transient mesh/restart failures while failing fast when the
    /// remote `cterm-net` predates `cterm/admin/1`.
    func fetchPeerInfoWithRetry(peerID: String) async throws -> RemotePeerInfo {
        try await MuxPeerAdmin.fetchPeerInfoWithRetry(
            retryDelays: [.seconds(1), .seconds(2)],
            fetchInfo: { [self] in try await self.fetchPeerInfo(peerID: peerID) }
        )
    }

    private nonisolated struct PeerInfoBatchItem: Decodable, Sendable {
        let id: String
        let info: RemotePeerInfo?
        let error: String?
    }

    private nonisolated final class BatchProcessGate: @unchecked Sendable {
        private let lock = NSLock()
        private let process: Process
        private var cancelled = false
        private var started = false
        private var finished = false

        init(_ process: Process) {
            self.process = process
        }

        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }

        func start() throws -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if cancelled { return false }
            try process.run()
            started = true
            return true
        }

        func markFinished() {
            lock.lock()
            finished = true
            lock.unlock()
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let shouldTerminate = started && !finished
            lock.unlock()
            if shouldTerminate {
                process.terminate()
            }
        }
    }

    /// Probes multiple peers via a single `cterm-net peer-info-batch` invocation (which reuses the
    /// local `serve` dial proxy or binds one shared iroh endpoint, avoiding relay eviction when
    /// probing several hosts concurrently). Streams each result to `onResult` as soon as it arrives
    /// and retries transient non-ALPN failures once in a single follow-up batch.
    func fetchPeerInfoBatch(
        peerIDs: [String],
        onResult: @escaping @MainActor (String, Result<RemotePeerInfo, Error>) -> Void
    ) async {
        guard !peerIDs.isEmpty else { return }
        var validIDs: [String] = []
        validIDs.reserveCapacity(peerIDs.count)
        for id in peerIDs {
            do {
                try Self.requireNodeID(id)
                validIDs.append(id)
            } catch {
                guard !Task.isCancelled else { return }
                onResult(id, .failure(error))
            }
        }
        guard !validIDs.isEmpty, !Task.isCancelled else { return }

        if validIDs.count == 1 {
            let id = validIDs[0]
            do {
                let info = try await fetchPeerInfoWithRetry(peerID: id)
                guard !Task.isCancelled else { return }
                onResult(id, .success(info))
            } catch {
                guard !Task.isCancelled else { return }
                onResult(id, .failure(error))
            }
            return
        }

        let retryIDs = await runPeerInfoBatchOnce(
            peerIDs: validIDs,
            emitFailureImmediately: false,
            onResult: onResult
        )
        guard !retryIDs.isEmpty, !Task.isCancelled else { return }
        try? await Task.sleep(for: .seconds(1))
        guard !Task.isCancelled else { return }
        _ = await runPeerInfoBatchOnce(
            peerIDs: retryIDs,
            emitFailureImmediately: true,
            onResult: onResult
        )
    }

    private nonisolated struct BatchRunOutcome: Sendable {
        let retryIDs: [String]
        let unseenIDs: [String]
        let fallbackError: Error?
        let deliveryTasks: [Task<Void, Never>]
    }

    private nonisolated static func runPeerInfoBatchBlocking(
        process: Process,
        out: Pipe,
        err: Pipe,
        gate: BatchProcessGate,
        peerIDs: [String],
        emitFailureImmediately: Bool,
        onResult: @escaping @MainActor (String, Result<RemotePeerInfo, Error>) -> Void
    ) -> BatchRunOutcome {
        do {
            guard try gate.start() else {
                return BatchRunOutcome(retryIDs: [], unseenIDs: [], fallbackError: nil, deliveryTasks: [])
            }
        } catch {
            if gate.isCancelled {
                return BatchRunOutcome(retryIDs: [], unseenIDs: [], fallbackError: nil, deliveryTasks: [])
            }
            return BatchRunOutcome(
                retryIDs: emitFailureImmediately ? [] : peerIDs,
                unseenIDs: emitFailureImmediately ? peerIDs : [],
                fallbackError: emitFailureImmediately ? error : nil,
                deliveryTasks: []
            )
        }

        let errData = LockedBytes()
        let errDrained = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            errData.set(err.fileHandleForReading.readDataToEndOfFile())
            errDrained.signal()
        }

        var deliveryTasks: [Task<Void, Never>] = []
        var seen = Set<String>()
        var retry: [String] = []
        readLinesUnbuffered(from: out.fileHandleForReading) { line in
            guard !gate.isCancelled,
                  let data = line.data(using: .utf8),
                  let item = try? JSONDecoder().decode(PeerInfoBatchItem.self, from: data) else {
                return
            }
            seen.insert(item.id)
            if let info = item.info {
                deliveryTasks.append(Task { @MainActor in
                    guard !gate.isCancelled else { return }
                    onResult(item.id, .success(info))
                })
            } else {
                let error = RemoteAccessError(item.error ?? "peer-info failed")
                if emitFailureImmediately || isAdminUnsupportedError(error) {
                    deliveryTasks.append(Task { @MainActor in
                        guard !gate.isCancelled else { return }
                        onResult(item.id, .failure(error))
                    })
                } else {
                    retry.append(item.id)
                }
            }
        }
        process.waitUntilExit()
        gate.markFinished()
        errDrained.wait()

        if gate.isCancelled {
            return BatchRunOutcome(retryIDs: [], unseenIDs: [], fallbackError: nil, deliveryTasks: deliveryTasks)
        }
        let unseen = peerIDs.filter { !seen.contains($0) }
        let fallbackError: Error? = unseen.isEmpty
            ? nil
            : RemoteAccessError(netMessage(errData.get(), status: process.terminationStatus))
        if !emitFailureImmediately {
            retry.append(contentsOf: unseen)
        }
        return BatchRunOutcome(
            retryIDs: retry,
            unseenIDs: emitFailureImmediately ? unseen : [],
            fallbackError: emitFailureImmediately ? fallbackError : nil,
            deliveryTasks: deliveryTasks
        )
    }

    private func runPeerInfoBatchOnce(
        peerIDs: [String],
        emitFailureImmediately: Bool,
        onResult: @escaping @MainActor (String, Result<RemotePeerInfo, Error>) -> Void
    ) async -> [String] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: MuxPeerTransport.executablePath())
        process.arguments = ["--state-dir", MuxPeerTransport.stateDirectory, "peer-info-batch", "--"] + peerIDs
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice
        let gate = BatchProcessGate(process)

        let outcome = await withTaskCancellationHandler {
            await Task.detached {
                Self.runPeerInfoBatchBlocking(
                    process: process,
                    out: out,
                    err: err,
                    gate: gate,
                    peerIDs: peerIDs,
                    emitFailureImmediately: emitFailureImmediately,
                    onResult: onResult
                )
            }.value
        } onCancel: {
            gate.cancel()
        }

        for task in outcome.deliveryTasks {
            await task.value
        }
        if !gate.isCancelled, let error = outcome.fallbackError {
            for id in outcome.unseenIDs {
                onResult(id, .failure(error))
            }
        }
        return gate.isCancelled ? [] : outcome.retryIDs
    }

    nonisolated static func isAdminUnsupportedError(_ error: Error) -> Bool {
        MuxPeerAdmin.isAdminUnsupportedError(error)
    }

    private nonisolated static func resolveLocalLinuxNetBinary(arch: String, resourcesURL: URL?) throws -> URL {
        let normalized: String
        switch arch {
        case "x86_64", "amd64": normalized = "x86_64"
        case "aarch64", "arm64": normalized = "arm64"
        default: throw RemoteAccessError("cterm-net is only built for Linux x86_64 and arm64 (got \(arch)).")
        }
        if let binary = resourcesURL?.appendingPathComponent("cterm-net-linux-\(normalized)"),
           FileManager.default.isReadableFile(atPath: binary.path) {
            return binary
        }
        let cwdCandidate = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/net/cterm-net-linux-\(normalized)")
        if FileManager.default.isReadableFile(atPath: cwdCandidate.path) {
            return cwdCandidate
        }
        throw RemoteAccessError("This cTerm build has no cterm-net for Linux \(normalized). Run Scripts/build-net.sh and rebuild.")
    }

    /// Upgrades (if outdated) and restarts `cterm-mux` on a mesh peer.
    /// Uses in-band `cterm/admin/1` over mesh; falls back to SSH for Linux peers running an
    /// older `cterm-net` that predates `cterm/admin/1`.
    func upgradeAndRestartPeerMux(_ peer: MuxPeerHost) async throws {
        do {
            let info = try await fetchPeerInfo(peerID: peer.id)
            guard info.can_upgrade else {
                throw RemoteAccessError("Restarting the mux daemon is not available on \(peer.name); restart it in a local window on \(peer.name) itself.")
            }
            let needsInstall = MuxProtocolVersion.isBuildOutdated(info.mux_version)
            if needsInstall {
                let resourcesURL = Bundle.main.resourceURL
                let binary = try MuxSshBootstrap.resolveLocalLinuxMuxBinary(
                    host: peer.name,
                    arch: info.arch,
                    remoteVersion: info.mux_version ?? "",
                    resourcesURL: resourcesURL
                )
                _ = try await net(["peer-install", peer.id, "mux", binary.path])
            }
            _ = try await net(["peer-restart", peer.id, "mux"])
            if needsInstall {
                let verified = try await fetchPeerInfoWithRetry(peerID: peer.id)
                if MuxProtocolVersion.isBuildOutdated(verified.mux_version) {
                    throw RemoteAccessError(
                        "cterm-mux binary on \(peer.name) still reports \(verified.mux_version ?? "unknown") instead of \(MuxProtocolVersion.daemonBuildTag)."
                    )
                }
            }
        } catch let meshError {
            guard Self.isAdminUnsupportedError(meshError) else {
                throw meshError
            }
            if latestSwarmStatus == nil {
                await refreshSwarmStatus(refresh: false)
            }
            guard isLinuxMember(id: peer.id) else {
                throw meshError
            }
            let sshHost = peer.sshHost ?? savedSshHost(for: peer.id) ?? peer.name
            do {
                try await upgradeAndRestartSshMux(sshHost: sshHost)
            } catch let sshError {
                throw RemoteAccessError(
                    "Could not upgrade cterm-mux on \(peer.name) over mesh (its cterm-net predates in-band upgrades: \(meshError.localizedDescription)), and SSH fallback to \(sshHost) failed: \(sshError.localizedDescription)"
                )
            }
        }
    }

    private nonisolated static func shortNetVersion(_ version: String) -> String {
        MuxPeerAdmin.shortNetVersion(version)
    }

    /// Upgrades (if outdated) and restarts `cterm-net` on a mesh peer.
    /// Uses in-band `cterm/admin/1` over mesh; falls back to SSH for Linux peers running an
    /// older `cterm-net` that predates `cterm/admin/1`.
    @discardableResult
    func upgradeAndRestartPeerNet(_ peer: MuxPeerHost) async throws -> String {
        do {
            let info = try await fetchPeerInfo(peerID: peer.id)
            guard info.can_upgrade else {
                throw RemoteAccessError("Restarting the net daemon is not available on \(peer.name); restart it in a local window on \(peer.name) itself.")
            }
            bundledNetVersionGeneration &+= 1
            let gen = bundledNetVersionGeneration
            let localVersion = try await net(["version"])
            applyBundledNetVersion(localVersion, generation: gen)
            let shortVer = Self.shortNetVersion(localVersion)
            let upgraded = MuxPeerAdmin.isNetBuildOutdated(info.net_version, comparedTo: localVersion)
            if upgraded {
                let binary = try Self.resolveLocalLinuxNetBinary(arch: info.arch, resourcesURL: Bundle.main.resourceURL)
                _ = try await net(["peer-install", peer.id, "net", binary.path])
            }
            _ = try await net(["peer-restart", peer.id, "net"])
            _ = try await MuxPeerAdmin.awaitPeerNetRestartVerification(
                peerName: peer.name,
                expectedNetVersion: upgraded ? localVersion : nil,
                fetchInfo: { [self] in try await self.fetchPeerInfo(peerID: peer.id) }
            )
            return upgraded
                ? "Updated cterm-net on \(peer.name) to \(shortVer)."
                : "cterm-net on \(peer.name) is already up to date (\(shortVer)); restarted."
        } catch let meshError {
            guard Self.isAdminUnsupportedError(meshError) else {
                throw meshError
            }
            if latestSwarmStatus == nil {
                await refreshSwarmStatus(refresh: false)
            }
            guard isLinuxMember(id: peer.id) else {
                throw meshError
            }
            let sshHost = peer.sshHost ?? savedSshHost(for: peer.id) ?? peer.name
            do {
                let upgraded = try await upgradeAndRestartSshNet(sshHost: sshHost)
                let shortVer = (try? await net(["version"])).map(Self.shortNetVersion) ?? ""
                let verSuffix = shortVer.isEmpty ? "" : " (\(shortVer))"
                return upgraded
                    ? "Updated cterm-net on \(peer.name) via SSH\(verSuffix)."
                    : "cterm-net on \(peer.name) is already up to date\(verSuffix); restarted via SSH."
            } catch let sshError {
                throw RemoteAccessError(
                    "Could not upgrade cterm-net on \(peer.name) over mesh (its cterm-net predates in-band upgrades: \(meshError.localizedDescription)), and SSH fallback to \(sshHost) failed: \(sshError.localizedDescription)"
                )
            }
        }
    }

    private func upgradeAndRestartSshMux(sshHost rawHost: String) async throws {
        let host = try MuxHostValidation.validateSshHost(rawHost)
        let probe = try await Self.ssh(host, #"uname -s; uname -m; command -v gunzip >/dev/null 2>&1 && echo gz || echo raw; "$HOME/.local/bin/cterm-mux" version 2>/dev/null || echo none"#)
        let lines = probe.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        guard lines.count >= 4, lines[0] == "Linux" else {
            throw RemoteAccessError("\(host) is not a Linux host.")
        }
        let hasGunzip = lines[2] == "gz"
        let resourcesURL = Bundle.main.resourceURL
        try await Task.detached {
            try MuxSshBootstrap.ensureLinuxMuxInstalled(
                host: host,
                remoteArch: lines[1],
                remoteVersion: lines[3],
                remoteHasGunzip: hasGunzip,
                resourcesURL: resourcesURL,
                onStatus: { _ in }
            )
        }.value
        try await MuxSshBootstrap.stopRemoteDaemon(host: host)
    }

    /// Upgrades (if outdated) and restarts `cterm-net.service` on a Linux host over SSH.
    @discardableResult
    func upgradeAndRestartSshNet(sshHost rawHost: String) async throws -> Bool {
        let host = try MuxHostValidation.validateSshHost(rawHost)
        let upgraded = try await installNet(on: host, onStatus: { _ in }, installMux: false)
        let restartScript = """
        \(MuxSshRemoteScripts.linuxSystemdUserPreamble(unavailable: "echo 'systemd user services are not available on this host' >&2; exit 3"))
        systemctl --user restart cterm-net.service
        sleep 1
        if ! systemctl --user is-active --quiet cterm-net.service; then
            journalctl --user -u cterm-net.service -n 5 --no-pager >&2 2>/dev/null || true
            echo 'cterm-net.service did not stay running' >&2
            exit 4
        fi
        """
        _ = try await Self.ssh(host, "/bin/sh -s", stdin: restartScript)
        return upgraded
    }

    /// Upgrades (if outdated) and restarts `cterm-relay.service` on the relay host over SSH.
    @discardableResult
    func upgradeAndRestartRelay(
        sshHost rawHost: String,
        onStatus: @escaping @MainActor (String) -> Void
    ) async throws -> String {
        let host = try MuxHostValidation.validateSshHost(rawHost)
        let upgraded = try await installNet(on: host, onStatus: onStatus, installMux: false)
        onStatus("Restarting relay on \(host)…")
        let restartScript = """
        \(MuxSshRemoteScripts.linuxSystemdUserPreamble(unavailable: "echo 'systemd user services are not available on this host' >&2; exit 3"))
        systemctl --user restart cterm-relay.service
        sleep 1
        if ! systemctl --user is-active --quiet cterm-relay.service; then
            journalctl --user -u cterm-relay.service -n 5 --no-pager >&2 2>/dev/null || true
            echo 'cterm-relay.service did not stay running' >&2
            exit 4
        fi
        """
        _ = try await Self.ssh(host, "/bin/sh -s", stdin: restartScript)
        relayAdminHost = host
        let shortVer = (try? await net(["version"])).map(Self.shortNetVersion) ?? ""
        let verSuffix = shortVer.isEmpty ? "" : " (\(shortVer))"
        return upgraded
            ? "Updated relay on \(host)\(verSuffix)."
            : "Relay on \(host) is already up to date\(verSuffix); restarted."
    }

    // MARK: - Over SSH: Relay Setup & Adding Linux Servers

    private nonisolated static let remoteNet = "\"$HOME/.local/bin/cterm-net\""

    /// Fresh relay setup: installs `cterm-net`, creates CA, starts `cterm-relay`, probes TCP 40000
    /// and 40001, creates genesis locally, installs genesis on relay over SSH, and activates swarm.
    func setUpRelay(sshHost rawHost: String, ip rawIP: String, onStatus: @escaping @MainActor (String) -> Void) async throws -> String? {
        if isSwarmEnabled {
            throw RemoteAccessError("This Mac is already enrolled in a mesh. Remove the current relay first.")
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

        onStatus("Initializing mesh on \(host)…")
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
            return "The relay and mesh are initialized, but \(blocked.joined(separator: " and ")) on \(ip) could not be reached from here. Open TCP/UDP \(Self.relayPort) and TCP \(Self.relayControlPort) on \(host) and in any cloud firewall."
        }
        return nil
    }

    /// Adds a Linux server to the swarm, seeds its `swarm.log` with `--expect-self`, and installs
    /// + verifies its systemd user unit with a pinned absolute `--state-dir`.
    func enableLinuxHost(
        sshHost rawHost: String,
        onStatus: @escaping @MainActor (String) -> Void
    ) async throws -> MuxPeerHost {
        guard isSwarmEnabled else {
            throw RemoteAccessError("Set up the mesh relay or join a mesh first.")
        }
        let host = try MuxHostValidation.validateSshHost(rawHost)
        guard let relay = relayURL else { throw RemoteAccessError("Set up the relay first.") }
        guard let caData = FileManager.default.contents(atPath: statePath("relay-ca.der")) else {
            throw RemoteAccessError("This Mac's relay root (relay-ca.der) is missing; set up the relay again.")
        }
        let ca = Self.base64URL(caData)
        try await installNet(on: host, onStatus: onStatus, installMux: true)
        onStatus("Configuring \(host)…")

        let remoteStateDir = try await Self.resolveRemoteStateDir(on: host)
        let netWithDir = "\(Self.remoteNet) --state-dir \(Self.shellQuote(remoteStateDir))"
        let hostID = try await Self.ssh(host, "\(netWithDir) use-relay \(Self.shellQuote(relay)) \(ca) && \(netWithDir) id")
        try Self.requireNodeID(hostID)
        let fp = Self.fingerprint(hostID)

        await refreshSwarmStatus(refresh: true)
        let wasAlreadyMember = latestSwarmStatus?.members?.contains(where: { $0.id == hostID }) == true
        onStatus("Admitting \(host) (\(fp)) to the mesh…")
        do {
            let addOut = try await net(["swarm", "add-linux", "--id", hostID, "--label", host])
            if let status = try? JSONDecoder().decode(SwarmStatus.self, from: Data(addOut.utf8)) {
                applySwarmStatus(status)
            }
        } catch {
            if let fresh = try? await fetchStrictSwarmStatus(timeoutMs: 5000) {
                if fresh.members?.contains(where: { $0.id == hostID }) == true {
                    throw RemoteAccessError("\(host) (\(fp)) was admitted to the mesh despite a lost reply (\(error.localizedDescription)). Retry setup safely or revoke it via Remove in Members.")
                }
                throw error
            }
            throw RemoteAccessError("Admission outcome for \(host) (\(fp)) is uncertain (\(error.localizedDescription)) and the relay could not be reached to confirm. Check Members once the relay is reachable and Remove it if unintended.")
        }

        guard let logBytes = FileManager.default.contents(atPath: statePath("swarm.log")) else {
            throw RemoteAccessError("\(host) (\(fp)) was admitted to the mesh, but local swarm.log could not be read. Check Members to Remove it if unintended.")
        }
        let logText = String(decoding: logBytes, as: UTF8.self)
        do {
            onStatus("Installing mesh state and verifying cterm-net service on \(host)…")
            _ = try await Self.ssh(host, "\(netWithDir) swarm install-log --expect-self \(hostID)", stdin: logText)
            try await Self.installAndVerifyLinuxNetService(on: host, stateDir: remoteStateDir)
        } catch {
            if wasAlreadyMember {
                throw RemoteAccessError("Failed configuring \(host) (\(fp)): \(error.localizedDescription). Retry safely; existing membership was not revoked.")
            }
            throw RemoteAccessError("\(host) (\(fp)) was already admitted to the mesh, but remote setup failed (\(error.localizedDescription)). You can retry safely or revoke it via Remove in Members.")
        }
        rememberPeerSshHost(host, for: hostID, name: host)
        return MuxPeerHost(id: hostID, name: host, addrs: [], sshHost: host)
    }

    @discardableResult
    private func installNet(on host: String, onStatus: @escaping @MainActor (String) -> Void, installMux: Bool = false) async throws -> Bool {
        onStatus("Checking \(host)…")
        let probe = try await Self.ssh(host, #"uname -s; uname -m; command -v gunzip >/dev/null 2>&1 && echo gz || echo raw; "$HOME/.local/bin/cterm-mux" version 2>/dev/null || echo none; "$HOME/.local/bin/cterm-net" version 2>/dev/null || echo none"#)
        let lines = probe.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        guard lines.count >= 5 else { throw RemoteAccessError("Unexpected reply from \(host): \(probe)") }
        guard lines[0] == "Linux" else { throw RemoteAccessError("\(host) runs \(lines[0]); this needs a Linux host.") }
        let arch: String
        switch lines[1] {
        case "x86_64", "amd64": arch = "x86_64"
        case "aarch64", "arm64": arch = "arm64"
        default: throw RemoteAccessError("\(host) is \(lines[1]); cterm-net is built for x86_64 and arm64.")
        }
        let hasGunzip = lines[2] == "gz"
        if installMux {
            let remoteMuxVersion = lines[3]
            let resourcesURL = Bundle.main.resourceURL
            try await Task.detached {
                try MuxSshBootstrap.ensureLinuxMuxInstalled(
                    host: host,
                    remoteArch: arch,
                    remoteVersion: remoteMuxVersion,
                    remoteHasGunzip: hasGunzip,
                    resourcesURL: resourcesURL,
                    onStatus: { msg in
                        Task { @MainActor in onStatus(msg) }
                    }
                )
            }.value
        }
        bundledNetVersionGeneration &+= 1
        let gen = bundledNetVersionGeneration
        let localVersion = try await net(["version"])
        applyBundledNetVersion(localVersion, generation: gen)
        guard MuxPeerAdmin.isNetBuildOutdated(lines[4], comparedTo: localVersion) else { return false }
        let binary = try Self.resolveLocalLinuxNetBinary(arch: arch, resourcesURL: Bundle.main.resourceURL)
        onStatus("Installing cterm-net on \(host)…")
        try await Task.detached {
            try MuxSshBootstrap.uploadBinary(host: host, localURL: binary, name: "cterm-net", remoteHasGunzip: hasGunzip)
        }.value
        return true
    }

    // MARK: - Helpers

    /// Reads newline-delimited UTF-8 lines directly via POSIX `read(2)` so lines from live
    /// subprocess pipes arrive immediately (Foundation's `FileHandle.bytes.lines` buffers 16 KB
    /// before yielding).
    private nonisolated static func readLinesUnbuffered(from handle: FileHandle, _ onLine: (String) -> Void) {
        let fd = handle.fileDescriptor
        var pending = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.read(fd, &buf, buf.count)
            if n > 0 {
                pending.append(contentsOf: buf[0..<n])
                while let nl = pending.firstIndex(of: 0x0A) {
                    var lineData = pending[pending.startIndex..<nl]
                    if lineData.last == 0x0D { lineData = lineData.dropLast() }
                    let line = String(decoding: lineData, as: UTF8.self)
                    pending.removeSubrange(pending.startIndex...nl)
                    onLine(line)
                }
            } else if n == 0 {
                if !pending.isEmpty {
                    onLine(String(decoding: pending, as: UTF8.self))
                }
                return
            } else if errno == EINTR {
                continue
            } else {
                return
            }
        }
    }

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
            "systemctl --user show cterm-net -p ActiveState -p FragmentPath -p MainPID"
        )
        var props: [String: String] = [:]
        for rawLine in showOut.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<eq])
            let value = String(line[line.index(after: eq)...])
            props[key] = value
        }
        guard let activeState = props["ActiveState"],
              let fragmentPath = props["FragmentPath"],
              let mainPID = props["MainPID"] else {
            throw RemoteAccessError("Unexpected systemd status for cterm-net on \(host): \(showOut)")
        }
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

nonisolated private final class LockedBytes: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private var claimed = false

    func set(_ value: Data) { lock.lock(); data = value; lock.unlock() }
    func get() -> Data { lock.lock(); defer { lock.unlock() }; return data }
    func claim() -> Bool { lock.lock(); defer { lock.unlock() }; let first = !claimed; claimed = true; return first }
}
