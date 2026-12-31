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

nonisolated struct RemoteAccessError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

nonisolated struct RemotePeerInfo: Codable, Equatable, Sendable {
    let os: String
    let arch: String
    let net_version: String
    let mux_version: String?
    let can_upgrade: Bool
}

nonisolated enum MuxPeerAdmin {
    static func isAdminUnsupportedError(_ error: Error) -> Bool {
        let msg = error.localizedDescription.lowercased()
        return msg.contains("peer doesn't support any known protocol")
            || msg.contains("handshake failed: error 120")
            || msg.contains("no_application_protocol")
            || msg.contains("application protocol")
            || msg.contains("alpn")
    }

    static func shortNetVersion(_ version: String) -> String {
        let trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.split(whereSeparator: \.isWhitespace).last.map(String.init) ?? trimmed
    }

    /// Parses `"cterm-net <major>.<build>"` into `(major, build)`.
    /// Legacy hash versions like `"cterm-net 0.1.0 89ba97c9eda8"` return `nil`, so
    /// `isNetBuildOutdated` treats them as older than any monotonic `"cterm-net 1.x"` build.
    static func parseNetBuildTag(_ tag: String?) -> (major: Int, build: Int)? {
        guard let tag else { return nil }
        let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "cterm-net "
        guard trimmed.hasPrefix(prefix) else { return nil }
        let rest = trimmed.dropFirst(prefix.count)
        let parts = rest.split(separator: ".", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 2,
              !parts[0].isEmpty, !parts[1].isEmpty,
              parts[0].allSatisfy({ $0.isASCII && $0.isNumber }),
              parts[1].allSatisfy({ $0.isASCII && $0.isNumber }),
              let major = Int(parts[0]),
              let build = Int(parts[1]) else {
            return nil
        }
        return (major, build)
    }

    /// Returns `true` when `remoteBuild` is older than `localBuild` (or missing/legacy hash).
    /// A daemon running a *newer* build than an un-relaunched cTerm process is not outdated.
    static func isNetBuildOutdated(_ remoteBuild: String?, comparedTo localBuild: String) -> Bool {
        guard let local = parseNetBuildTag(localBuild) else {
            // Never downgrade a valid monotonic 1.x daemon to a legacy hash build.
            if parseNetBuildTag(remoteBuild) != nil { return false }
            return remoteBuild?.trimmingCharacters(in: .whitespacesAndNewlines)
                != localBuild.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let remote = parseNetBuildTag(remoteBuild) else {
            return true
        }
        return remote < local
    }

    static func fetchPeerInfoWithRetry(
        retryDelays: [Duration],
        fetchInfo: @Sendable () async throws -> RemotePeerInfo,
        sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async throws -> RemotePeerInfo {
        var attempt = 0
        while true {
            try Task.checkCancellation()
            do {
                return try await fetchInfo()
            } catch {
                if error is CancellationError || isAdminUnsupportedError(error) || attempt >= retryDelays.count {
                    throw error
                }
                let delay = retryDelays[attempt]
                attempt += 1
                try await sleep(delay)
            }
        }
    }

    /// Polls `peer-info` after `peer-restart net` until the remote `cterm-net.service` has
    /// restarted and (when upgrading) reports `expectedNetVersion`.
    @discardableResult
    static func awaitPeerNetRestartVerification(
        peerName: String,
        expectedNetVersion: String?,
        initialDelay: Duration = .milliseconds(500),
        pollInterval: Duration = .milliseconds(500),
        maxAttempts: Int = 20,
        timeout: Duration = .seconds(25),
        now: @Sendable () -> ContinuousClock.Instant = { .now },
        fetchInfo: @Sendable () async throws -> RemotePeerInfo,
        sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async throws -> RemotePeerInfo {
        let deadline = now() + timeout
        try await sleep(initialDelay)
        var lastSeenVersion: String?
        var lastError: Error?
        let attempts = max(1, maxAttempts)
        for attempt in 0..<attempts {
            try Task.checkCancellation()
            do {
                let info = try await fetchInfo()
                try Task.checkCancellation()
                if let expected = expectedNetVersion {
                    if !isNetBuildOutdated(info.net_version, comparedTo: expected) {
                        return info
                    }
                    lastSeenVersion = info.net_version
                    lastError = nil
                } else {
                    return info
                }
            } catch {
                if error is CancellationError { throw error }
                lastSeenVersion = nil
                lastError = error
            }
            if attempt + 1 < attempts {
                if now() >= deadline { break }
                try await sleep(pollInterval)
                if now() >= deadline { break }
            }
        }
        if let expected = expectedNetVersion, let seen = lastSeenVersion {
            throw RemoteAccessError(
                "cterm-net on \(peerName) restarted, but still reports \(shortNetVersion(seen)) instead of \(shortNetVersion(expected))."
            )
        }
        let detail = lastError?.localizedDescription ?? "timed out"
        throw RemoteAccessError("cterm-net on \(peerName) did not come back online after restart: \(detail)")
    }
}
