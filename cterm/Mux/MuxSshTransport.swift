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

/// A spawned stdio proxy (`ssh … cterm-mux proxy` or `cterm-net dial`) carrying the mux protocol.
nonisolated struct MuxProxyConnection: Sendable {
    let socketFD: Int32
    let stderrFD: Int32
    let pid: pid_t
}

nonisolated enum MuxSshBootstrap {
    static let remoteBinaryPath = "$HOME/.local/bin/cterm-mux"

    static func validateHost(_ raw: String) throws -> String {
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

    static func prepareAndConnect(
        host rawHost: String,
        onStatus: @escaping @Sendable (String) -> Void
    ) async throws -> MuxProxyConnection {
        let host = try validateHost(rawHost)
        let resourcesURL = Bundle.main.resourceURL
        let macHelperURL = Bundle.main.executableURL?
            .deletingLastPathComponent()
            .appendingPathComponent("cterm-mux")

        return try await Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            onStatus("Connecting to \(host)…")

            let probeCmd = #"/bin/sh -c 'uname -s; uname -m; command -v gunzip >/dev/null 2>&1 && echo gz || echo raw; "$HOME/.local/bin/cterm-mux" version 2>/dev/null || true'"#
            let probe = try runSshCommand(host: host, command: probeCmd, stdinData: nil)
            try Task.checkCancellation()
            guard probe.status == 0 else {
                let detail = probe.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                throw MuxSshError.sshFailed(
                    "ssh \(host) exited with status \(probe.status)" + (detail.isEmpty ? "." : ":\n\(detail)")
                )
            }

            let lines = probe.stdout
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            guard lines.count >= 3 else {
                let output = (probe.stdout + probe.stderr).trimmingCharacters(in: .whitespacesAndNewlines)
                throw MuxSshError.sshFailed(
                    "Unexpected SSH probe output from \(host)" + (output.isEmpty ? "." : ":\n\(output)")
                )
            }
            let remoteOS = lines[0]
            let remoteArch = lines[1]
            let remoteHasGunzip = lines[2] == "gz"
            let remoteVersion = lines.count >= 4 ? lines[3] : ""

            if remoteVersion != MuxProtocolVersion.daemonBuildTag {
                let localBinaryURL = try resolveLocalBinary(
                    host: host,
                    remoteOS: remoteOS,
                    remoteArch: remoteArch,
                    remoteVersion: remoteVersion,
                    resourcesURL: resourcesURL,
                    macHelperURL: macHelperURL
                )
                onStatus(
                    remoteVersion.isEmpty
                        ? "Installing cterm-mux on \(host) (\(remoteOS) \(remoteArch))…"
                        : "Updating cterm-mux on \(host): \(remoteVersion) → \(MuxProtocolVersion.daemonBuildTag)…"
                )
                try uploadBinary(host: host, localURL: localBinaryURL, name: "cterm-mux", remoteHasGunzip: remoteHasGunzip)
                try Task.checkCancellation()
            }

            if remoteOS == "Linux" {
                onStatus("Ensuring systemd user service on \(host)…")
                // Best-effort: sets up ~/.config/systemd/user/cterm-mux.service and
                // loginctl enable-linger on systemd hosts so sessions survive SSH logout.
                // Non-systemd hosts (e.g. containers) exit 0 and fall back to detached proxy spawn.
                _ = try? runSshCommand(
                    host: host,
                    command: "/bin/sh -s",
                    stdinData: Data(MuxSshRemoteScripts.linuxUserServiceInstallCommand().utf8)
                )
                try Task.checkCancellation()
            }

            onStatus("Starting multiplexer on \(host)…")
            var sockFD: Int32 = -1
            var errFD: Int32 = -1
            var pid: pid_t = -1
            let proxyCmd = MuxSshRemoteScripts.proxyCommand(remoteOS: remoteOS)
            let rc = cterm_spawn_ssh_proxy(host, proxyCmd, &sockFD, &errFD, &pid)
            guard rc == 0, sockFD >= 0, pid > 0 else {
                throw MuxSshError.sshFailed("Failed to launch ssh proxy: \(String(cString: strerror(rc)))")
            }
            return MuxProxyConnection(socketFD: sockFD, stderrFD: errFD, pid: pid)
        }.value
    }

    /// Installs `localURL` as `~/.local/bin/<name>` on `host` (atomically; gzipped on the wire
    /// when the host has gunzip). `name` must be a plain file name.
    static func uploadBinary(host: String, localURL: URL, name: String, remoteHasGunzip: Bool) throws {
        let rawBinaryData = try Data(contentsOf: localURL)
        let compressed = remoteHasGunzip ? gzipCompress(rawBinaryData) : nil
        let unpacker = compressed != nil ? "gunzip" : "cat"
        let installCmd = #"/bin/sh -c 'mkdir -p "$HOME/.local/bin" && tmp="$HOME/.local/bin/."#
            + name + #".$$" && "# + unpacker + #" > "$tmp" && chmod 700 "$tmp" && mv -f "$tmp" "$HOME/.local/bin/"#
            + name + #""'"#
        let install = try runSshCommand(host: host, command: installCmd, stdinData: compressed ?? rawBinaryData)
        guard install.status == 0 else {
            let detail = install.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw MuxSshError.uploadFailed(
                "\(host): " + (detail.isEmpty ? "exit status \(install.status)" : detail)
            )
        }
    }

    /// Stops the default cterm-mux daemon on `host`, ending every pane it owns.
    static func stopRemoteDaemon(host: String) async throws {
        try await Task.detached(priority: .userInitiated) {
            let result = try runSshCommand(host: host, command: MuxSshRemoteScripts.stopCommand, stdinData: nil)
            guard result.status == 0 else {
                let detail = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                throw MuxSshError.sshFailed(
                    "Stopping cterm-mux on \(host) exited with status \(result.status)"
                        + (detail.isEmpty ? "." : ":\n\(detail)")
                )
            }
        }.value
    }

    private static func resolveLocalBinary(
        host: String,
        remoteOS: String,
        remoteArch: String,
        remoteVersion: String,
        resourcesURL: URL?,
        macHelperURL: URL?
    ) throws -> URL {
        let fm = FileManager.default
        switch remoteOS {
        case "Linux":
            let binaryName: String
            switch remoteArch {
            case "x86_64", "amd64":
                binaryName = "cterm-mux-linux-x86_64"
            case "aarch64", "arm64":
                binaryName = "cterm-mux-linux-arm64"
            default:
                throw MuxSshError.unsupportedRemotePlatform(os: remoteOS, arch: remoteArch)
            }
            if let bundled = resourcesURL?.appendingPathComponent(binaryName),
               fm.isReadableFile(atPath: bundled.path) {
                return bundled
            }
            // Dev fallback: look for .build/linux-mux relative to current dir or repo root.
            let cwdCandidate = URL(fileURLWithPath: fm.currentDirectoryPath)
                .appendingPathComponent(".build/linux-mux/\(binaryName)")
            if fm.isReadableFile(atPath: cwdCandidate.path) {
                return cwdCandidate
            }
            throw MuxSshError.missingBundledBinary(host: host, os: remoteOS, arch: remoteArch, remoteVersion: remoteVersion)
        case "Darwin":
            if let macHelperURL, fm.isReadableFile(atPath: macHelperURL.path) {
                return macHelperURL
            }
            throw MuxSshError.missingBundledBinary(host: host, os: remoteOS, arch: remoteArch, remoteVersion: remoteVersion)
        default:
            throw MuxSshError.unsupportedRemotePlatform(os: remoteOS, arch: remoteArch)
        }
    }

    private static func gzipCompress(_ data: Data) -> Data? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
        process.arguments = ["-1", "-c"]
        let inPipe = Pipe()
        let outPipe = Pipe()
        process.standardInput = inPipe
        process.standardOutput = outPipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let outBox = LockedData()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            outBox.set(outPipe.fileHandleForReading.readDataToEndOfFile())
            group.leave()
        }
        let handle = inPipe.fileHandleForWriting
        var offset = 0
        while offset < data.count {
            let end = min(data.count, offset + 64 * 1024)
            do {
                try handle.write(contentsOf: data.subdata(in: offset..<end))
            } catch {
                break
            }
            offset = end
        }
        try? handle.close()
        process.waitUntilExit()
        group.wait()
        guard process.terminationStatus == 0 else { return nil }
        let result = outBox.get()
        return result.isEmpty ? nil : result
    }

    struct SshCommandResult {
        let status: Int32
        let stdout: String
        let stderr: String
    }

    static func runSshCommand(
        host: String,
        command: String,
        stdinData: Data?
    ) throws -> SshCommandResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = [
            "-T",
            "-o", "BatchMode=yes",
            "-o", "ClearAllForwardings=yes",
            "-o", "ConnectTimeout=15",
            "-o", "ServerAliveInterval=15",
            "-o", "ServerAliveCountMax=3",
            "--", host, command,
        ]
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        let inPipe: Pipe?
        if stdinData != nil {
            let pipe = Pipe()
            process.standardInput = pipe
            inPipe = pipe
        } else {
            process.standardInput = FileHandle.nullDevice
            inPipe = nil
        }

        try process.run()

        // Drain stdout/stderr concurrently while writing stdin so large uploads never deadlock.
        let group = DispatchGroup()
        let outDataBox = LockedData()
        let errDataBox = LockedData()

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            outDataBox.set(outPipe.fileHandleForReading.readDataToEndOfFile())
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            errDataBox.set(errPipe.fileHandleForReading.readDataToEndOfFile())
            group.leave()
        }

        if let stdinData, let inPipe {
            let handle = inPipe.fileHandleForWriting
            let chunkSize = 64 * 1024
            var offset = 0
            while offset < stdinData.count {
                let end = min(stdinData.count, offset + chunkSize)
                do {
                    try handle.write(contentsOf: stdinData.subdata(in: offset..<end))
                } catch {
                    break
                }
                offset = end
            }
            try? handle.close()
        }

        process.waitUntilExit()
        group.wait()

        return SshCommandResult(
            status: process.terminationStatus,
            stdout: String(decoding: outDataBox.get(), as: UTF8.self),
            stderr: String(decoding: errDataBox.get(), as: UTF8.self)
        )
    }

    private final class LockedData: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        func set(_ value: Data) { lock.lock(); data = value; lock.unlock() }
        func get() -> Data { lock.lock(); defer { lock.unlock() }; return data }
    }
}
