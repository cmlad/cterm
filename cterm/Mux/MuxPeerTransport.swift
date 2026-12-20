import Darwin
import Foundation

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

nonisolated enum MuxPeerTransport {
    /// This Mac's remote-access state, passed to `cterm-net --state-dir`. Debug builds keep their
    /// own, like their mux socket; `CTERM_NET_STATE_DIR` replaces it (isolated test instances).
    static var stateDirectory: String {
        if let path = ProcessInfo.processInfo.environment["CTERM_NET_STATE_DIR"], !path.isEmpty { return path }
        #if CTERM_DEV
        let folder = "cterm-dev"
        #else
        let folder = "cterm"
        #endif
        return (NSHomeDirectory() as NSString)
            .appendingPathComponent("Library/Application Support/\(folder)/remote")
    }

    /// The bundled `cterm-net`; `CTERM_NET_PATH` replaces it (tests run a stand-in).
    static func executablePath(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        if let path = environment["CTERM_NET_PATH"], !path.isEmpty { return path }
        return Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/cterm-net").path
    }

    /// Spawns `cterm-net dial` for `host`; the socket carries the mux protocol once it connects.
    static func connect(_ host: MuxPeerHost) throws -> MuxProxyConnection {
        var argv = [executablePath(), "--state-dir", stateDirectory, "dial"]
        for addr in host.addrs { argv += ["--addr", addr] }
        argv.append(host.id)
        let cArgs: [UnsafePointer<CChar>?] = argv.map { UnsafePointer(strdup($0)) } + [nil]
        defer { for arg in cArgs { free(UnsafeMutablePointer(mutating: arg)) } }
        var socketFD: Int32 = -1
        var stderrFD: Int32 = -1
        var pid: pid_t = -1
        let rc = cterm_spawn_stdio_proxy(cArgs, &socketFD, &stderrFD, &pid)
        guard rc == 0 else { throw MuxPeerError.spawnFailed(rc) }
        return MuxProxyConnection(socketFD: socketFD, stderrFD: stderrFD, pid: pid)
    }
}
