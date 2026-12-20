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

nonisolated enum MuxPeerTransport {
    /// Remote-access state directory passed to `cterm-net --state-dir` and `hosts.json`.
    /// Debug builds keep their own, like their mux socket; `CTERM_NET_STATE_DIR` replaces it.
    static var stateDirectory: String {
        stateDirectory(environment: ProcessInfo.processInfo.environment)
    }

    static func stateDirectory(
        environment: [String: String],
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> String {
        if let path = environment["CTERM_NET_STATE_DIR"], !path.isEmpty { return path }
        #if CTERM_DEV
        return (homeDirectory as NSString)
            .appendingPathComponent("Library/Application Support/cterm-dev/remote")
        #else
        return (homeDirectory as NSString)
            .appendingPathComponent("Library/Application Support/cterm/remote")
        #endif
    }

    /// Resolves the canonical path to the current executable (resolving symlinks).
    static func resolvedSelfExecutablePath() -> String {
        if let url = Bundle.main.executableURL {
            return url.resolvingSymlinksInPath().path
        }
        return URL(fileURLWithPath: CommandLine.arguments.first ?? "").resolvingSymlinksInPath().path
    }

    /// The bundled `cterm-net`; `CTERM_NET_PATH` replaces it (tests run a stand-in).
    static func executablePath(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        if let path = environment["CTERM_NET_PATH"], !path.isEmpty { return path }
        let selfDir = (resolvedSelfExecutablePath() as NSString).deletingLastPathComponent
        return ((selfDir as NSString).deletingLastPathComponent as NSString)
            .appendingPathComponent("MacOS/cterm-net")
    }

    /// Spawns `cterm-net dial` for `host`; the socket carries the mux protocol once it connects.
    static func connect(
        _ host: MuxPeerHost,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> MuxProxyConnection {
        var argv = [
            executablePath(environment: environment),
            "--state-dir",
            stateDirectory(environment: environment),
            "dial",
        ]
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
