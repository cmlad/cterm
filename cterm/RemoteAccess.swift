import AppKit
import Foundation
import Network
import ServiceManagement

nonisolated struct RemoteAccessError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Remote access from this Mac: its identity and relay, letting paired devices in (hosting),
/// pairing, the hosts this Mac has paired with, and setting up the relay box and Linux hosts over
/// SSH. Everything durable lives in `cterm-net`'s state directory; this class drives `cterm-net`.
@MainActor
final class RemoteAccess {
    static let shared = RemoteAccess()

    /// The relay's port, TCP (HTTPS) and UDP (QUIC address discovery) alike.
    static let relayPort = 40000
    private static let relayAdminHostKey = "RemoteRelaySshHost"
    private static let hostingKey = "RemoteHostingEnabled"
    private static let agentPlistName = "com.cmlad.cterm.net.plist"

    /// The local mux socket when it is not the default (`--mux-socket`): debug `serve` children
    /// hand connections to that mux instead of the default one.
    var muxSocketPath: String?
    /// Debug builds run `cterm-net serve` as a child: the LaunchAgent label belongs to release.
    private var devServe: Process?
    private var offerProcess: Process?

    var localName: String { Host.current().localizedName ?? ProcessInfo.processInfo.hostName }

    // MARK: - cterm-net

    /// Runs this Mac's `cterm-net` and returns its trimmed stdout; a failure carries its message.
    nonisolated static func runNet(_ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: MuxPeerTransport.executablePath())
        process.arguments = ["--state-dir", MuxPeerTransport.stateDirectory] + arguments
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice
        try process.run()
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
        guard process.terminationStatus == 0 else {
            throw RemoteAccessError(netMessage(errData.get(), status: process.terminationStatus))
        }
        return String(decoding: outData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private nonisolated static func netMessage(_ stderr: Data, status: Int32) -> String {
        let text = String(decoding: stderr, as: UTF8.self)
            .replacingOccurrences(of: "cterm-net: ", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "cterm-net exited with status \(status)." : text
    }

    private func net(_ arguments: [String]) async throws -> String {
        try await Task.detached { try Self.runNet(arguments) }.value
    }

    func nodeID() async throws -> String { try await net(["id"]) }

    /// The relay this Mac uses (`https://<ip>:40000`), if one is set up.
    var relayURL: String? {
        let path = (MuxPeerTransport.stateDirectory as NSString).appendingPathComponent("relay")
        let url = (try? String(contentsOfFile: path, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        return url?.isEmpty == false ? url : nil
    }

    /// SSH alias of the relay box; pairing uses it to let new devices onto the relay.
    var relayAdminHost: String? {
        get { UserDefaults.standard.string(forKey: Self.relayAdminHostKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.relayAdminHostKey) }
    }

    // MARK: - Hosting (devices connecting to this Mac)

    var hostingEnabled: Bool { UserDefaults.standard.bool(forKey: Self.hostingKey) }

    func setHostingEnabled(_ enabled: Bool) async throws {
        if enabled {
            let id = try await nodeID()
            try startServe()
            UserDefaults.standard.set(true, forKey: Self.hostingKey)
            if relayAdminHost != nil { try await allowOnRelay(id: id, label: localName) }
        } else {
            UserDefaults.standard.set(false, forKey: Self.hostingKey)
            try await stopServe()
        }
    }

    /// At launch: debug builds restart their `serve` child (release relies on the LaunchAgent).
    func resumeHosting() {
        #if CTERM_DEV
        if hostingEnabled { try? startServe() }
        #endif
    }

    func shutdown() {
        devServe?.terminate()
        devServe = nil
        offerProcess?.terminate()
        offerProcess = nil
    }

    private func startServe() throws {
        #if CTERM_DEV
        guard devServe?.isRunning != true else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: MuxPeerTransport.executablePath())
        process.arguments = ["--state-dir", MuxPeerTransport.stateDirectory, "serve"]
        // `cterm-mux proxy`, run by serve for each device, finds its socket the way the app does.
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
        devServe?.terminate()
        devServe = nil
        #else
        let service = SMAppService.agent(plistName: Self.agentPlistName)
        if service.status == .enabled { try await service.unregister() }
        #endif
    }

    /// A warning when the macOS firewall holds back incoming connections to `cterm-net` (blocked,
    /// or not yet allowed: macOS then asks once per cterm-net build). Devices then reach this Mac
    /// only through the relay, and pairing (which is direct) fails.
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
        // `--listapps` prints "<n> : <path>" then "(Allow incoming connections)" or "(Block …)".
        let lines = run(["--listapps"]).components(separatedBy: "\n")
        if let index = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces).hasSuffix(" : \(path)") }),
           index + 1 < lines.count, lines[index + 1].contains("Allow") {
            return nil
        }
        return "The macOS firewall has not allowed cterm-net to accept connections: choose Allow when macOS asks, or add \(path) under System Settings › Network › Firewall › Options. Until then devices reach this Mac only through the relay, and pairing fails."
    }

    // MARK: - Pairing a device with this Mac

    nonisolated struct PairedDevice: Sendable {
        let id: String
        let label: String
        /// Steps that failed: adding the device to the relay (it then connects on this network
        /// only) or authorizing it on a Linux server.
        let problems: [String]
    }

    /// Opens a pairing offer: `onCode` receives the code to show, and the result is the device
    /// that used it, or nil when the offer expired or was cancelled. The code also lists this
    /// Mac's Linux servers; once paired, the device is let onto the relay and authorized on each
    /// of them, so one code gives it everything this Mac reaches.
    ///
    /// Reading the offer and those SSH steps run off the main actor: the paired device usually
    /// attaches right away, displacing this Mac's window, and the modal alert that raises must
    /// not hold them up.
    func pairDevice(onCode: @escaping @MainActor (String) -> Void) async throws -> PairedDevice? {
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
        let servers = linuxServers
        let relayAdmin = relayAdminHost
        return try await Task.detached {
            var paired: (id: String, label: String)?
            for try await line in out.fileHandleForReading.bytes.lines {
                if line.hasPrefix("cterm://") {
                    let code = Self.codeSharing(servers, line)
                    Task { @MainActor in onCode(code) }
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
            try Self.requireNodeID(paired.id)
            var problems: [String] = []
            do {
                try await Self.allowOnRelay(admin: relayAdmin, id: paired.id, label: paired.label)
            } catch {
                problems.append("adding it to the relay failed (\(error.localizedDescription))")
            }
            for server in servers {
                do {
                    try await Self.ssh(server.sshHost!, "\(Self.remoteNet) authorize \(paired.id) \(Self.shellQuote(paired.label))")
                } catch {
                    problems.append("authorizing it on \(server.name) failed (\(error.localizedDescription))")
                }
            }
            return PairedDevice(id: paired.id, label: paired.label, problems: problems)
        }.value
    }

    /// `cterm-net` on a host reached over SSH.
    private nonisolated static let remoteNet = "\"$HOME/.local/bin/cterm-net\""

    /// `code` plus a `host=<id>:<name>` entry per Linux server (`cterm-net pair` ignores them).
    private nonisolated static func codeSharing(_ servers: [MuxPeerHost], _ code: String) -> String {
        servers.reduce(code) { code, server in
            let value = "\(server.id):\(server.name)".addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? server.id
            return code + "&host=" + value
        }
    }

    /// The Linux servers a pairing code shares (see `codeSharingServers`).
    private nonisolated static func sharedServers(in code: String) -> [MuxPeerHost] {
        (URLComponents(string: code)?.queryItems ?? []).compactMap { item in
            guard item.name == "host", let value = item.value, value.count > 65,
                  value[value.index(value.startIndex, offsetBy: 64)] == ":" else { return nil }
            let id = String(value.prefix(64))
            guard (try? requireNodeID(id)) != nil else { return nil }
            return MuxPeerHost(id: id, name: String(value.dropFirst(65)), addrs: [])
        }
    }

    func cancelPairing() {
        offerProcess?.terminate()
        offerProcess = nil
    }

    func devices() async throws -> [(id: String, label: String)] {
        try await net(["devices"]).split(separator: "\n").map { line in
            let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
            return (parts[0], parts.count > 1 ? parts[1] : "")
        }
    }

    /// Removes a device from this Mac and from the Linux servers it shares. The relay keeps it:
    /// it may be paired with other hosts.
    func revoke(_ id: String) async throws {
        try Self.requireNodeID(id)
        _ = try await net(["revoke", id])
        for server in linuxServers {
            try await Self.ssh(server.sshHost!, "if \(Self.remoteNet) devices | grep -q '^\(id) '; then \(Self.remoteNet) revoke \(id); fi")
        }
    }

    // MARK: - Hosts this Mac connects to

    var pairedHosts: [MuxPeerHost] {
        (try? MuxHostStore.load(stateDirectory: MuxPeerTransport.stateDirectory).pairedHosts) ?? []
    }

    /// The Linux servers this Mac set up, shared with every device it pairs.
    var linuxServers: [MuxPeerHost] { pairedHosts.filter { $0.sshHost != nil } }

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

    func forgetPairedHost(_ id: String) {
        do {
            var registry = try MuxHostStore.load(stateDirectory: MuxPeerTransport.stateDirectory)
            registry.pairedHosts.removeAll { $0.id == id }
            try MuxHostStore.save(registry, stateDirectory: MuxPeerTransport.stateDirectory)
        } catch {
            NSLog("cterm: could not save hosts.json after forgetting host %@: %@", id, error.localizedDescription)
        }
    }

    /// Pairs this Mac with the host that showed `code` (same network), and remembers the host and
    /// the Linux servers the code shares.
    func pairWithHost(code rawCode: String) async throws -> MuxPeerHost {
        let code = rawCode.trimmingCharacters(in: .whitespacesAndNewlines)
        let output = try await net(["pair", code, "--label", localName])
        struct Paired: Decodable { let id: String; let name: String; let addrs: [String] }
        guard let paired = try? JSONDecoder().decode(Paired.self, from: Data(output.utf8)) else {
            throw RemoteAccessError("Unexpected reply from cterm-net pair: \(output)")
        }
        let host = MuxPeerHost(id: paired.id, name: paired.name.isEmpty ? "Paired host" : paired.name, addrs: paired.addrs)
        let shared = Self.sharedServers(in: code).filter { $0.id != host.id }
        try savePairedHosts([host] + shared)
        return host
    }

    // MARK: - Over SSH: the relay box and Linux hosts

    /// Lets `id` use the relay (run on the relay box over SSH).
    func allowOnRelay(id: String, label: String) async throws {
        try await Self.allowOnRelay(admin: relayAdminHost, id: id, label: label)
    }

    private nonisolated static func allowOnRelay(admin: String?, id: String, label: String) async throws {
        guard let admin else { return }
        try requireNodeID(id)
        _ = try await ssh(admin, "\(remoteNet) relay allow \(id) \(shellQuote(label))")
    }

    /// Installs the relay on `sshHost` (Linux, systemd) and points this Mac at it. Returns a
    /// warning when the relay is up but its port is not reachable from here.
    func setUpRelay(sshHost rawHost: String, ip rawIP: String, onStatus: @escaping (String) -> Void) async throws -> String? {
        let host = try MuxHostValidation.validateSshHost(rawHost)
        let typedIP = rawIP.trimmingCharacters(in: .whitespacesAndNewlines)
        onStatus("Finding \(host)'s address…")
        let ip = typedIP.isEmpty ? try await Self.resolveIPv4(sshHost: host) : typedIP
        guard Self.isIPLiteral(ip) else { throw RemoteAccessError("\(ip) is not an IP address.") }
        try await installNet(on: host, onStatus: onStatus)
        onStatus("Creating the relay's certificate…")
        let ca = try await Self.ssh(host, "\"$HOME/.local/bin/cterm-net\" relay ca --ip \(ip)")
        onStatus("Starting the relay on \(host)…")
        let unit = MuxSshRemoteScripts.linuxUserUnit(description: "cterm relay", command: "cterm-net relay serve --ip \(ip)")
        _ = try await Self.ssh(host, "/bin/sh -s", stdin: MuxSshRemoteScripts.linuxUserUnitInstallCommand(name: "cterm-relay", unit: unit))
        let url = "https://\(ip.contains(":") ? "[\(ip)]" : ip):\(Self.relayPort)"
        _ = try await net(["use-relay", url, ca])
        relayAdminHost = host
        onStatus("Letting this Mac onto the relay…")
        try await allowOnRelay(id: try await nodeID(), label: localName)
        onStatus("Checking that the relay is reachable…")
        guard await Self.tcpReachable(ip, port: Self.relayPort) else {
            return "The relay runs, but TCP \(Self.relayPort) on \(ip) is not reachable from here. Open TCP and UDP \(Self.relayPort) on \(host) (for example `sudo ufw allow \(Self.relayPort)`) and in any cloud firewall."
        }
        return nil
    }

    /// Lets paired devices reach the Linux host `sshHost` through the relay: installs `cterm-net`
    /// and its service there, authorizes this Mac (SSH vouches for it) and adds the host to this
    /// Mac's paired hosts.
    func enableLinuxHost(sshHost rawHost: String, onStatus: @escaping (String) -> Void) async throws -> MuxPeerHost {
        let host = try MuxHostValidation.validateSshHost(rawHost)
        guard let relay = relayURL else { throw RemoteAccessError("Set up the relay first.") }
        let caPath = (MuxPeerTransport.stateDirectory as NSString).appendingPathComponent("relay-ca.der")
        guard let caData = FileManager.default.contents(atPath: caPath) else {
            throw RemoteAccessError("This Mac's relay root (relay-ca.der) is missing; set up the relay again.")
        }
        let ca = Self.base64URL(caData)
        try await installNet(on: host, onStatus: onStatus, requireMux: true)
        onStatus("Configuring \(host)…")
        let net = "\"$HOME/.local/bin/cterm-net\""
        let me = try await nodeID()
        let hostID = try await Self.ssh(host, "\(net) use-relay \(Self.shellQuote(relay)) \(ca) && \(net) authorize \(me) \(Self.shellQuote(localName)) && \(net) id")
        try Self.requireNodeID(hostID)
        onStatus("Starting cterm-net on \(host)…")
        let unit = MuxSshRemoteScripts.linuxUserUnit(description: "cterm remote access", command: "cterm-net serve")
        _ = try await Self.ssh(host, "/bin/sh -s", stdin: MuxSshRemoteScripts.linuxUserUnitInstallCommand(name: "cterm-net", unit: unit))
        try await allowOnRelay(id: hostID, label: host)
        let peer = MuxPeerHost(id: hostID, name: host, addrs: [], sshHost: host)
        try savePairedHosts([peer])
        return peer
    }

    /// Uploads the bundled Linux `cterm-net` to `~/.local/bin` unless the host already runs this
    /// build. With `requireMux`, the host must already have `cterm-mux` (installed by connecting
    /// to it once over SSH).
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

    /// The IPv4 address `ssh host` connects to (`HostName` from `ssh -G`, resolved).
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
    /// True exactly once.
    func claim() -> Bool { lock.lock(); defer { lock.unlock() }; let first = !claimed; claimed = true; return first }
}
