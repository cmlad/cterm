import Foundation

nonisolated enum HostResolverError: LocalizedError {
    case unknownPeer(String)
    case ambiguousPeer(query: String, matches: [MuxPeerHost])
    case swarmUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .unknownPeer(let query):
            return "No paired cterm-net host matching '\(query)'. Run 'cterm hosts' to see available hosts."
        case .ambiguousPeer(let query, let matches):
            let list = matches.map { "\($0.name) (\($0.id.prefix(12)))" }.joined(separator: ", ")
            return "Ambiguous paired host '\(query)'; matches: \(list)"
        case .swarmUnavailable(let reason):
            return "Swarm roster unavailable: \(reason)"
        }
    }
}

nonisolated enum ResolvedHost: Equatable, Sendable {
    case local(MuxEndpoint)
    case peer(MuxPeerHost)
    case ssh(String)
}

nonisolated struct DiscoveredHost: Codable, Equatable, Sendable {
    let name: String
    let transport: String
    let address: String?
    let nodeID: String?
    let source: String
}

nonisolated enum PeerRosterResult: Sendable {
    case peers([MuxPeerHost], source: String)
    case swarmUnavailable(String)
}

nonisolated enum HostResolver {
    private static func isSwarmEnabled(stateDirectory: String) -> Bool {
        let fm = FileManager.default
        let marker = (stateDirectory as NSString).appendingPathComponent("swarm.enabled")
        let log = (stateDirectory as NSString).appendingPathComponent("swarm.log")
        return fm.fileExists(atPath: marker) || fm.fileExists(atPath: log)
    }

    private struct SwarmStatusProjection: Decodable {
        struct Server: Decodable {
            let id: String
            let name: String
            let addrs: [String]
        }
        let enabled: Bool
        let servers: [Server]?
    }

    /// Loads verified swarm peers via `cterm-net swarm status` when `swarm.enabled` exists (never
    /// falling back to `hosts.json`), or legacy `hosts.json` paired hosts pre-cutover.
    static func loadPeerHosts(
        stateDirectory: String,
        environment: [String: String],
        refresh: Bool
    ) -> PeerRosterResult {
        guard isSwarmEnabled(stateDirectory: stateDirectory) else {
            let registry = (try? MuxHostStore.load(stateDirectory: stateDirectory))
                ?? MuxHostRegistry(pairedHosts: [], recentSshHosts: [])
            return .peers(registry.pairedHosts, source: "paired")
        }

        let netPath = MuxPeerTransport.executablePath(environment: environment)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: netPath)
        var args = ["--state-dir", stateDirectory, "swarm", "status"]
        if refresh {
            args.append(contentsOf: ["--refresh", "--timeout", "2000"])
        }
        process.arguments = args
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return .swarmUnavailable("could not run cterm-net: \(error.localizedDescription)")
        }
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let msg = String(decoding: errData, as: UTF8.self)
                .replacingOccurrences(of: "cterm-net: ", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return .swarmUnavailable(msg.isEmpty ? "cterm-net exited with status \(process.terminationStatus)" : msg)
        }
        guard let decoded = try? JSONDecoder().decode(SwarmStatusProjection.self, from: outData),
              decoded.enabled else {
            return .swarmUnavailable("invalid swarm status response")
        }
        let peers = (decoded.servers ?? []).map {
            MuxPeerHost(id: $0.id, name: $0.name, addrs: $0.addrs, sshHost: nil)
        }
        return .peers(peers, source: "swarm")
    }

    static func resolve(
        hostArg: String?,
        socketArg: String?,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> ResolvedHost {
        if let socketArg, !socketArg.isEmpty {
            try MuxEndpoint.validateSocketPath(socketArg)
            return .local(MuxEndpoint(socketPath: socketArg, isDefault: false))
        }
        guard let rawHost = hostArg?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawHost.isEmpty,
              rawHost != "local" else {
            let endpoint = try MuxEndpoint.resolve(
                arguments: [CommandLine.arguments.first ?? "cterm"],
                environment: environment
            )
            return .local(endpoint)
        }

        if rawHost.hasPrefix("ssh:") {
            let sshHost = String(rawHost.dropFirst("ssh:".count))
            return .ssh(try MuxHostValidation.validateSshHost(sshHost))
        }

        let stateDir = MuxPeerTransport.stateDirectory(environment: environment)
        let swarmEnabled = isSwarmEnabled(stateDirectory: stateDir)

        if rawHost.hasPrefix("peer:") {
            let query = String(rawHost.dropFirst("peer:".count))
            switch loadPeerHosts(stateDirectory: stateDir, environment: environment, refresh: true) {
            case .swarmUnavailable(let reason):
                throw HostResolverError.swarmUnavailable(reason)
            case .peers(let peers, _):
                if let matched = try matchPeer(query: query, in: peers) {
                    return .peer(matched)
                }
                if !swarmEnabled && isFullNodeID(query) {
                    let lowered = query.lowercased()
                    return .peer(MuxPeerHost(
                        id: lowered,
                        name: String(lowered.prefix(12)),
                        addrs: [],
                        sshHost: nil
                    ))
                }
                throw HostResolverError.unknownPeer(query)
            }
        }

        // Bare host name:
        // 1. Check local verified cache first (0ms network).
        if case .peers(let cachedPeers, _) = loadPeerHosts(stateDirectory: stateDir, environment: environment, refresh: false),
           let matched = try matchPeer(query: rawHost, in: cachedPeers) {
            return .peer(matched)
        }

        // 2. Known recent SSH host or ~/.ssh/config alias resolves immediately (0ms relay wait).
        let registry = (try? MuxHostStore.load(stateDirectory: stateDir))
            ?? MuxHostRegistry(pairedHosts: [], recentSshHosts: [])
        if registry.recentSshHosts.contains(rawHost) || SshConfigParser.hostAliases().contains(rawHost) {
            return .ssh(try MuxHostValidation.validateSshHost(rawHost))
        }

        // 3. Unknown bare host: try bounded swarm refresh before falling through to raw SSH.
        if swarmEnabled,
           case .peers(let refreshedPeers, _) = loadPeerHosts(stateDirectory: stateDir, environment: environment, refresh: true),
           let matched = try matchPeer(query: rawHost, in: refreshedPeers) {
            return .peer(matched)
        }

        return .ssh(try MuxHostValidation.validateSshHost(rawHost))
    }

    static func discoverHosts(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> [DiscoveredHost] {
        var results: [DiscoveredHost] = []
        let localEndpoint = try? MuxEndpoint.resolve(
            arguments: [CommandLine.arguments.first ?? "cterm"],
            environment: environment
        )
        results.append(DiscoveredHost(
            name: "local",
            transport: "local",
            address: localEndpoint?.path,
            nodeID: nil,
            source: "local"
        ))

        let stateDir = MuxPeerTransport.stateDirectory(environment: environment)
        switch loadPeerHosts(stateDirectory: stateDir, environment: environment, refresh: true) {
        case .peers(let peers, let source):
            for peer in peers {
                results.append(DiscoveredHost(
                    name: peer.name,
                    transport: "peer",
                    address: peer.addrs.first ?? peer.sshHost,
                    nodeID: peer.id,
                    source: source
                ))
            }
        case .swarmUnavailable(let reason):
            FileHandle.standardError.write(Data("warning: swarm roster unavailable: \(reason)\n".utf8))
        }

        let registry = (try? MuxHostStore.load(stateDirectory: stateDir))
            ?? MuxHostRegistry(pairedHosts: [], recentSshHosts: [])
        var seenSsh = Set<String>()
        for recent in registry.recentSshHosts where seenSsh.insert(recent).inserted {
            results.append(DiscoveredHost(
                name: recent,
                transport: "ssh",
                address: recent,
                nodeID: nil,
                source: "recent"
            ))
        }

        for alias in SshConfigParser.hostAliases() where seenSsh.insert(alias).inserted {
            results.append(DiscoveredHost(
                name: alias,
                transport: "ssh",
                address: alias,
                nodeID: nil,
                source: "ssh_config"
            ))
        }
        return results
    }

    private static func matchPeer(query raw: String, in peers: [MuxPeerHost]) throws -> MuxPeerHost? {
        let query = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return nil }

        let lower = query.lowercased()
        // Exact 64-hex EndpointId always takes precedence so a peer label cannot shadow a full ID.
        if isFullNodeID(lower), let exactID = peers.first(where: { $0.id.lowercased() == lower }) {
            return exactID
        }

        let exactName = peers.filter { $0.name == query }
        if exactName.count == 1 { return exactName[0] }
        if exactName.count > 1 { throw HostResolverError.ambiguousPeer(query: query, matches: exactName) }

        let ciName = peers.filter { $0.name.lowercased() == lower }
        if ciName.count == 1 { return ciName[0] }
        if ciName.count > 1 { throw HostResolverError.ambiguousPeer(query: query, matches: ciName) }

        if lower.count >= 4, isHex(lower) {
            let prefixMatches = peers.filter { $0.id.lowercased().hasPrefix(lower) }
            if prefixMatches.count == 1 { return prefixMatches[0] }
            if prefixMatches.count > 1 {
                throw HostResolverError.ambiguousPeer(query: query, matches: prefixMatches)
            }
        }
        return nil
    }

    private static func isHex(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy { byte in
            (byte >= 48 && byte <= 57) || (byte >= 97 && byte <= 102) || (byte >= 65 && byte <= 70)
        }
    }

    private static func isFullNodeID(_ value: String) -> Bool {
        value.count == 64 && isHex(value)
    }
}
