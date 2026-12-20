import Darwin
import Foundation

nonisolated enum MuxPeerError: LocalizedError {
    case spawnFailed(Int32)
    case dialFailed(host: String, detail: String)

    var errorDescription: String? {
        switch self {
        case .spawnFailed(let code):
            "Could not start cterm-net: \(String(cString: strerror(code)))."
        case .dialFailed(let host, let detail):
            detail.isEmpty
                ? "\(host) closed the connection before the multiplexer handshake."
                : "Could not reach \(host): \(detail)"
        }
    }
}

/// A host paired for remote access, reached through `cterm-net dial` instead of SSH.
nonisolated struct MuxPeerHost: Equatable, Sendable, Codable {
    /// The host's node id: its public key, hex.
    let id: String
    /// The host's name from pairing, shown where an SSH host name would be.
    let name: String
    /// Direct addresses from pairing (`ip:port`), tried alongside the relay.
    let addrs: [String]
    /// The SSH host this Mac set the host up through (Linux servers): this Mac shares the host with
    /// every device it pairs, authorizing them there over SSH.
    var sshHost: String?
}

nonisolated struct MuxHostRegistry: Codable, Equatable, Sendable {
    var pairedHosts: [MuxPeerHost] = []
    var recentSshHosts: [String] = []
}

nonisolated enum MuxHostStore {
    private static let pairedHostsDefaultsKey = "PairedRemoteHosts"
    private static let recentHostsDefaultsKey = "RecentRemoteHosts"

    static func fileURL(stateDirectory: String) -> URL {
        URL(fileURLWithPath: stateDirectory, isDirectory: true).appendingPathComponent("hosts.json")
    }

    static func load(stateDirectory: String) throws -> MuxHostRegistry {
        let url = fileURL(stateDirectory: stateDirectory)
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return MuxHostRegistry()
        }
        return try JSONDecoder().decode(MuxHostRegistry.self, from: data)
    }

    static func save(_ registry: MuxHostRegistry, stateDirectory: String) throws {
        try FileManager.default.createDirectory(
            atPath: stateDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        var data = try encoder.encode(registry)
        data.append(0x0A)
        let url = fileURL(stateDirectory: stateDirectory)
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    static func migrateFromUserDefaultsIfNeeded(
        defaults: UserDefaults = .standard,
        stateDirectory: String
    ) throws {
        let path = fileURL(stateDirectory: stateDirectory).path
        guard !FileManager.default.fileExists(atPath: path) else { return }
        let pairedData = defaults.data(forKey: pairedHostsDefaultsKey)
        let recent = defaults.stringArray(forKey: recentHostsDefaultsKey)
        guard pairedData != nil || recent != nil else { return }
        var registry = MuxHostRegistry()
        if let pairedData,
           let decoded = try? JSONDecoder().decode([MuxPeerHost].self, from: pairedData) {
            registry.pairedHosts = decoded
        }
        if let recent {
            registry.recentSshHosts = recent
        }
        try save(registry, stateDirectory: stateDirectory)
    }
}
