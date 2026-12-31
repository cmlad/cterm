import Darwin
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
            "\(host) needs \(MuxProtocolVersion.daemonBuildTag) (installed: \(remoteVersion.isEmpty ? "none" : remoteVersion)), but this cTerm.app does not bundle the \(os) (\(arch)) binary. \(os == "Linux" ? "Run Scripts/build-linux-mux.sh, then rebuild cTerm." : "Rebuild cTerm.")"
        case .uploadFailed(let message): "Failed to install cterm-mux on remote host: \(message)"
        }
    }
}

/// A spawned stdio proxy (`ssh … cterm-mux proxy`, `cterm-mux proxy`, or `cterm-net dial`) carrying the mux protocol.
nonisolated struct MuxProxyConnection: Sendable {
    let socketFD: Int32
    let stderrFD: Int32
    let pid: pid_t
    var remoteOS: String? = nil
    var remoteNetVersion: String? = nil
}

nonisolated enum MuxHostValidation {
    static func validateSshHost(_ raw: String) throws -> String {
        let host = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else {
            throw MuxSshError.invalidHost("Enter an SSH hostname (e.g. myserver or user@host).")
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

nonisolated extension MuxLaunchdSpawnState {
    /// Returns a human-readable failure reason when `launchctl print` shows that a KeepAlive
    /// LaunchAgent (such as `com.cmlad.cterm.net`) cannot spawn — including stale ad-hoc LWCR
    /// constraints (`needs LWCR update` with no running PID) — or `nil` when healthy/starting.
    static func serveFailureReason(status: Int32, output: String) -> String? {
        guard status == 0 else { return "launchctl print exited \(status)" }
        switch parse(output) {
        case .failed(let reason):
            return reason
        case .ran, .pending:
            if field("pid", in: output) == nil && output.contains("needs LWCR update") {
                return "needs LWCR update"
            }
            return nil
        }
    }
}
