import Foundation

nonisolated enum HostResolverError: LocalizedError {
    case unknownPeer(String)
    case ambiguousPeer(query: String, matches: [MuxPeerHost])

    var errorDescription: String? {
        switch self {
        case .unknownPeer(let query):
            return "No paired cterm-net host matching '\(query)'. Run 'cterm hosts' to see available hosts."
        case .ambiguousPeer(let query, let matches):
            let list = matches.map { "\($0.name) (\($0.id.prefix(12)))" }.joined(separator: ", ")
            return "Ambiguous paired host '\(query)'; matches: \(list)"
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

nonisolated enum HostResolver {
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

        let stateDir = MuxPeerTransport.stateDirectory(environment: environment)
        if rawHost.hasPrefix("peer:") {
            let query = String(rawHost.dropFirst("peer:".count))
            let registry = try MuxHostStore.load(stateDirectory: stateDir)
            if let matched = try matchPeer(query: query, in: registry.pairedHosts) {
                return .peer(matched)
            }
            if isFullNodeID(query) {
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

        if rawHost.hasPrefix("ssh:") {
            let sshHost = String(rawHost.dropFirst("ssh:".count))
            return .ssh(try MuxHostValidation.validateSshHost(sshHost))
        }

        // Bare host name: prefer paired cterm-net hosts first (works with no SSH),
        // then recent/configured/raw SSH hostnames.
        let registry = try MuxHostStore.load(stateDirectory: stateDir)
        if let matched = try matchPeer(query: rawHost, in: registry.pairedHosts) {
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
        let registry = try MuxHostStore.load(stateDirectory: stateDir)
        for peer in registry.pairedHosts {
            results.append(DiscoveredHost(
                name: peer.name,
                transport: "peer",
                address: peer.addrs.first ?? peer.sshHost,
                nodeID: peer.id,
                source: "paired"
            ))
        }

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

        let exactName = peers.filter { $0.name == query }
        if exactName.count == 1 { return exactName[0] }
        if exactName.count > 1 { throw HostResolverError.ambiguousPeer(query: query, matches: exactName) }

        let lower = query.lowercased()
        let ciName = peers.filter { $0.name.lowercased() == lower }
        if ciName.count == 1 { return ciName[0] }
        if ciName.count > 1 { throw HostResolverError.ambiguousPeer(query: query, matches: ciName) }

        if let exactID = peers.first(where: { $0.id.lowercased() == lower }) {
            return exactID
        }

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
