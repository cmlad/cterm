import Darwin
import Foundation

nonisolated enum MuxSshError: LocalizedError {
    case invalidHost(String)
    case sshFailed(String)
    case unsupportedRemotePlatform(os: String, arch: String)
    case missingBundledBinary(os: String, arch: String)
    case uploadFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidHost(let message): message
        case .sshFailed(let message): message
        case .unsupportedRemotePlatform(let os, let arch):
            "Remote platform \(os)/\(arch) is not supported."
        case .missingBundledBinary(let os, let arch):
            "cterm-mux binary for \(os)/\(arch) is not bundled in cterm.app. Run Scripts/build-linux-mux.sh and rebuild."
        case .uploadFailed(let message):
            "Failed to install cterm-mux on remote host: \(message)"
        }
    }
}

nonisolated struct MuxSshConnection: Sendable {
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
    ) async throws -> MuxSshConnection {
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
                    detail.isEmpty ? "ssh to \(host) exited with status \(probe.status)" : detail
                )
            }

            let lines = probe.stdout
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            guard lines.count >= 3 else {
                throw MuxSshError.sshFailed("Unexpected SSH probe output from \(host).")
            }
            let remoteOS = lines[0]
            let remoteArch = lines[1]
            let remoteHasGunzip = lines[2] == "gz"
            let remoteVersion = lines.count >= 4 ? lines[3] : ""

            if remoteVersion != MuxProtocolVersion.daemonBuildTag {
                let localBinaryURL = try resolveLocalBinary(
                    remoteOS: remoteOS,
                    remoteArch: remoteArch,
                    resourcesURL: resourcesURL,
                    macHelperURL: macHelperURL
                )
                onStatus("Installing cterm-mux on \(host) (\(remoteOS) \(remoteArch))…")
                let rawBinaryData = try Data(contentsOf: localBinaryURL)
                try Task.checkCancellation()
                let compressed = remoteHasGunzip ? gzipCompress(rawBinaryData) : nil
                let uploadData = compressed ?? rawBinaryData
                let unpacker = compressed != nil ? "gunzip" : "cat"
                let installCmd = #"/bin/sh -c 'mkdir -p "$HOME/.local/bin" && tmp="$HOME/.local/bin/.cterm-mux.$$" && "# + unpacker + #" > "$tmp" && chmod 700 "$tmp" && mv -f "$tmp" "$HOME/.local/bin/cterm-mux"'"#
                let install = try runSshCommand(host: host, command: installCmd, stdinData: uploadData)
                try Task.checkCancellation()
                guard install.status == 0 else {
                    let detail = install.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    throw MuxSshError.uploadFailed(
                        detail.isEmpty ? "exit status \(install.status)" : detail
                    )
                }
            }

            if remoteOS == "Linux" {
                onStatus("Ensuring systemd user service on \(host)…")
                // Best-effort: sets up ~/.config/systemd/user/cterm-mux.service and
                // loginctl enable-linger on systemd hosts so sessions survive SSH logout.
                // Non-systemd hosts (e.g. containers) exit 0 and fall back to detached proxy spawn.
                _ = try? runSshCommand(
                    host: host,
                    command: "/bin/sh -s",
                    stdinData: Data(linuxUserServiceInstallCommand().utf8)
                )
                try Task.checkCancellation()
            }

            onStatus("Starting multiplexer on \(host)…")
            var sockFD: Int32 = -1
            var errFD: Int32 = -1
            var pid: pid_t = -1
            let proxyCmd = proxyCommand(remoteOS: remoteOS)
            let rc = cterm_spawn_ssh_proxy(host, proxyCmd, &sockFD, &errFD, &pid)
            guard rc == 0, sockFD >= 0, pid > 0 else {
                throw MuxSshError.sshFailed("Failed to launch ssh proxy: \(String(cString: strerror(rc)))")
            }
            return MuxSshConnection(socketFD: sockFD, stderrFD: errFD, pid: pid)
        }.value
    }

    static let linuxSystemdUserServiceUnit = """
    [Unit]
    Description=cterm background terminal multiplexer
    StartLimitIntervalSec=60
    StartLimitBurst=5

    [Service]
    Type=simple
    ExecStart=%h/.local/bin/cterm-mux serve
    Restart=on-failure
    RestartSec=2
    KillMode=process
    TimeoutStopSec=10

    [Install]
    WantedBy=default.target
    """

    static func linuxUserServiceInstallCommand() -> String {
        """
        if [ ! -d /run/systemd/system ] || ! command -v systemctl >/dev/null 2>&1; then exit 0; fi
        uid=$(id -u)
        user=$(id -un)
        if [ -z "${XDG_RUNTIME_DIR:-}" ] && [ -d "/run/user/$uid" ] && [ -w "/run/user/$uid" ]; then
            export XDG_RUNTIME_DIR="/run/user/$uid"
        fi
        if ! systemctl --user show-environment >/dev/null 2>&1; then
            if command -v loginctl >/dev/null 2>&1; then
                loginctl enable-linger "$user" >/dev/null 2>&1 || true
            fi
            if [ -d "/run/user/$uid" ] && [ -w "/run/user/$uid" ]; then
                export XDG_RUNTIME_DIR="/run/user/$uid"
            fi
            n=0
            while [ "$n" -lt 10 ] && ! systemctl --user show-environment >/dev/null 2>&1; do
                sleep 1
                n=$((n + 1))
            done
        fi
        if ! systemctl --user show-environment >/dev/null 2>&1; then exit 0; fi
        unit_dir="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
        unit_path="$unit_dir/cterm-mux.service"
        mkdir -p "$unit_dir"
        tmp_unit="$unit_path.$$"
        cat <<'CTERM_MUX_UNIT_EOF' > "$tmp_unit"
        \(linuxSystemdUserServiceUnit)
        CTERM_MUX_UNIT_EOF
        changed=0
        if [ ! -f "$unit_path" ] || ! cmp -s "$tmp_unit" "$unit_path" 2>/dev/null; then
            mv -f "$tmp_unit" "$unit_path"
            changed=1
        else
            rm -f "$tmp_unit"
        fi
        if [ "$changed" -eq 1 ]; then
            systemctl --user daemon-reload >/dev/null 2>&1 || true
        fi
        systemctl --user enable cterm-mux.service >/dev/null 2>&1 || true
        sock="${XDG_RUNTIME_DIR:-/tmp/cterm-$uid}/cterm/mux-v1.sock"
        if ! systemctl --user is-active --quiet cterm-mux.service; then
            if ! (command -v flock >/dev/null 2>&1 && [ -e "${sock}.lock" ] && ! flock -n "${sock}.lock" true); then
                systemctl --user start cterm-mux.service >/dev/null 2>&1 || true
            fi
        fi
        if command -v loginctl >/dev/null 2>&1; then
            linger=$(loginctl show-user "$user" -p Linger --value 2>/dev/null || true)
            if [ "$linger" != "yes" ]; then
                loginctl enable-linger "$user" >/dev/null 2>&1 || true
            fi
        fi
        """
    }

    static func proxyCommand(remoteOS: String) -> String {
        if remoteOS == "Linux" {
            return #"/bin/sh -c 'uid=$(id -u); if [ -z "${XDG_RUNTIME_DIR:-}" ] && [ -d "/run/user/$uid" ] && [ -w "/run/user/$uid" ]; then export XDG_RUNTIME_DIR="/run/user/$uid"; fi; exec "$HOME/.local/bin/cterm-mux" proxy'"#
        }
        return #"/bin/sh -c 'exec "$HOME/.local/bin/cterm-mux" proxy'"#
    }

    private static func resolveLocalBinary(
        remoteOS: String,
        remoteArch: String,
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
            throw MuxSshError.missingBundledBinary(os: remoteOS, arch: remoteArch)
        case "Darwin":
            if let macHelperURL, fm.isReadableFile(atPath: macHelperURL.path) {
                return macHelperURL
            }
            throw MuxSshError.missingBundledBinary(os: remoteOS, arch: remoteArch)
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

    private struct SshCommandResult {
        let status: Int32
        let stdout: String
        let stderr: String
    }

    private static func runSshCommand(
        host: String,
        command: String,
        stdinData: Data?
    ) throws -> SshCommandResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = [
            "-T",
            "-o", "BatchMode=yes",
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
