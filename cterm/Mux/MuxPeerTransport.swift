#if canImport(Darwin)
import Darwin
#elseif canImport(Musl)
import CMuxProcess
import Musl
#elseif canImport(Glibc)
import CMuxProcess
import Glibc
#endif
import Foundation

nonisolated enum MuxSshError: LocalizedError {
    case invalidHost(String)
    case sshFailed(String)
    case unsupportedRemotePlatform(os: String, arch: String)
    case missingBundledBinary(host: String, os: String, arch: String, remoteVersion: String)
    case uploadFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidHost(let message): message
        case .sshFailed(let message): message
        case .unsupportedRemotePlatform(let os, let arch):
            "Remote platform \(os)/\(arch) is not supported."
        case .missingBundledBinary(let host, let os, let arch, let remoteVersion):
            """
            \(host) needs \(MuxProtocolVersion.daemonBuildTag) (installed: \
            \(remoteVersion.isEmpty ? "none" : remoteVersion)), but this cTerm.app does not bundle \
            the \(os) \(arch) binary. \(os == "Linux" ? "Run Scripts/build-linux-mux.sh, then rebuild cTerm." : "Rebuild cTerm.")
            """
        case .uploadFailed(let message):
            "Failed to install cterm-mux on remote host: \(message)"
        }
    }
}

/// A spawned stdio proxy (`ssh … cterm-mux proxy`, `cterm-mux proxy`, or `cterm-net dial`) carrying the mux protocol.
nonisolated struct MuxProxyConnection: Sendable {
    let socketFD: Int32
    let stderrFD: Int32
    let pid: pid_t
}

nonisolated enum MuxHostValidation {
    static func validateSshHost(_ raw: String) throws -> String {
        let host = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else {
            throw MuxSshError.invalidHost("Enter an SSH hostname or alias from ~/.ssh/config.")
        }
        guard !host.hasPrefix("-") else {
            throw MuxSshError.invalidHost("SSH hostname cannot start with '-'.")
        }
        guard host.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
            throw MuxSshError.invalidHost("SSH hostname cannot contain spaces.")
        }
        return host
    }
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
        #if os(Linux)
        let configRoot: String
        if let xdg = environment["XDG_CONFIG_HOME"], !xdg.isEmpty {
            configRoot = xdg
        } else {
            configRoot = (homeDirectory as NSString).appendingPathComponent(".config")
        }
        return (configRoot as NSString).appendingPathComponent("cterm/remote")
        #elseif CTERM_DEV
        return (homeDirectory as NSString)
            .appendingPathComponent("Library/Application Support/cterm-dev/remote")
        #else
        return (homeDirectory as NSString)
            .appendingPathComponent("Library/Application Support/cterm/remote")
        #endif
    }

    /// Resolves the canonical path to the current executable (resolving symlinks).
    static func resolvedSelfExecutablePath() -> String {
        #if canImport(Darwin)
        var size: UInt32 = 0
        _ = _NSGetExecutablePath(nil, &size)
        if size > 0 {
            var buf = [CChar](repeating: 0, count: Int(size))
            if _NSGetExecutablePath(&buf, &size) == 0 {
                if let resolved = realpath(buf, nil) {
                    defer { free(resolved) }
                    return String(cString: resolved)
                }
                let len = buf.firstIndex(of: 0) ?? buf.count
                return String(decoding: buf.prefix(len).map { UInt8(bitPattern: $0) }, as: UTF8.self)
            }
        }
        #elseif os(Linux)
        var buf = [CChar](repeating: 0, count: 4096)
        let n = readlink("/proc/self/exe", &buf, buf.count - 1)
        if n > 0 {
            return String(decoding: buf.prefix(Int(n)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
        #endif
        let arg0 = CommandLine.arguments.first ?? ""
        if !arg0.isEmpty, let resolved = realpath(arg0, nil) {
            defer { free(resolved) }
            return String(cString: resolved)
        }
        return Bundle.main.executableURL?.resolvingSymlinksInPath().path ?? arg0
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
