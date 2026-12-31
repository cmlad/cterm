import Foundation

nonisolated enum SshConfigParser {
    static func hostAliases(
        fromConfigAt path: String = "~/.ssh/config",
        fileManager: FileManager = .default
    ) -> [String] {
        let expanded = (path as NSString).expandingTildeInPath
        let baseDir = (expanded as NSString).deletingLastPathComponent
        var visited = Set<String>()
        return loadFile(at: expanded, baseDirectory: baseDir, depth: 0, maxDepth: 4, visited: &visited, fileManager: fileManager)
    }

    static func parseHosts(
        contents: String,
        baseDirectory: String,
        maxIncludeDepth: Int = 4,
        visited: inout Set<String>,
        fileManager: FileManager = .default
    ) -> [String] {
        parseLines(
            contents: contents,
            baseDirectory: baseDirectory,
            depth: 0,
            maxDepth: maxIncludeDepth,
            visited: &visited,
            fileManager: fileManager
        )
    }

    private static func loadFile(
        at path: String,
        baseDirectory: String,
        depth: Int,
        maxDepth: Int,
        visited: inout Set<String>,
        fileManager: FileManager
    ) -> [String] {
        guard depth <= maxDepth else { return [] }
        let standardized = (path as NSString).standardizingPath
        guard visited.insert(standardized).inserted else { return [] }
        guard let contents = try? String(contentsOfFile: standardized, encoding: .utf8) else {
            return []
        }
        return parseLines(
            contents: contents,
            baseDirectory: baseDirectory,
            depth: depth,
            maxDepth: maxDepth,
            visited: &visited,
            fileManager: fileManager
        )
    }

    private static func parseLines(
        contents: String,
        baseDirectory: String,
        depth: Int,
        maxDepth: Int,
        visited: inout Set<String>,
        fileManager: FileManager
    ) -> [String] {
        var result: [String] = []
        var seen = Set<String>()

        func addHost(_ candidate: String) {
            let trimmed = candidate.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            guard !trimmed.isEmpty,
                  !trimmed.hasPrefix("!"),
                  !trimmed.contains("*"),
                  !trimmed.contains("?"),
                  seen.insert(trimmed).inserted else { return }
            result.append(trimmed)
        }

        for rawLine in contents.components(separatedBy: .newlines) {
            let line = stripComment(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            let tokens = splitDirective(line)
            guard tokens.count >= 2 else { continue }
            let keyword = tokens[0].lowercased()
            if keyword == "host" {
                for pattern in tokens.dropFirst() {
                    addHost(pattern)
                }
            } else if keyword == "include", depth < maxDepth {
                for rawPattern in tokens.dropFirst() {
                    for matchedPath in expandIncludePattern(rawPattern, baseDirectory: baseDirectory, fileManager: fileManager) {
                        for host in loadFile(
                            at: matchedPath,
                            baseDirectory: baseDirectory,
                            depth: depth + 1,
                            maxDepth: maxDepth,
                            visited: &visited,
                            fileManager: fileManager
                        ) {
                            addHost(host)
                        }
                    }
                }
            }
        }
        return result
    }

    private static func stripComment(_ line: String) -> String {
        var inQuotes = false
        for index in line.indices {
            let ch = line[index]
            if ch == "\"" {
                inQuotes.toggle()
            } else if ch == "#", !inQuotes {
                return String(line[..<index])
            }
        }
        return line
    }

    private static func splitDirective(_ line: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var inQuotes = false
        var sawFirst = false
        for ch in line {
            if ch == "\"" {
                inQuotes.toggle()
                continue
            }
            if !inQuotes && (ch == " " || ch == "\t" || (!sawFirst && ch == "=")) {
                if !current.isEmpty {
                    tokens.append(current)
                    current.removeAll(keepingCapacity: true)
                    sawFirst = true
                }
                continue
            }
            current.append(ch)
        }
        if !current.isEmpty { tokens.append(current) }
        return tokens
    }

    private static func expandIncludePattern(
        _ pattern: String,
        baseDirectory: String,
        fileManager: FileManager
    ) -> [String] {
        let expanded: String
        if pattern.hasPrefix("~") {
            expanded = (pattern as NSString).expandingTildeInPath
        } else if pattern.hasPrefix("/") {
            expanded = pattern
        } else {
            expanded = (baseDirectory as NSString).appendingPathComponent(pattern)
        }
        guard expanded.contains("*") || expanded.contains("?") else {
            return fileManager.fileExists(atPath: expanded) ? [expanded] : []
        }
        let dir = (expanded as NSString).deletingLastPathComponent
        let filePattern = (expanded as NSString).lastPathComponent
        guard let entries = try? fileManager.contentsOfDirectory(atPath: dir) else { return [] }
        return entries
            .sorted()
            .filter { wildcardMatch($0, pattern: filePattern) }
            .map { (dir as NSString).appendingPathComponent($0) }
    }

    private static func wildcardMatch(_ text: String, pattern: String) -> Bool {
        let t = Array(text)
        let p = Array(pattern)
        var ti = 0
        var pi = 0
        var starIndex = -1
        var matchIndex = 0
        while ti < t.count {
            if pi < p.count && (p[pi] == "?" || p[pi] == t[ti]) {
                ti += 1
                pi += 1
            } else if pi < p.count && p[pi] == "*" {
                starIndex = pi
                matchIndex = ti
                pi += 1
            } else if starIndex != -1 {
                pi = starIndex + 1
                matchIndex += 1
                ti = matchIndex
            } else {
                return false
            }
        }
        while pi < p.count && p[pi] == "*" { pi += 1 }
        return pi == p.count
    }
}

nonisolated enum MuxSshRemoteScripts {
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

    /// Shell prologue that makes `systemctl --user` usable (enabling linger if the user manager
    /// is not running yet), or runs `unavailable` when the host has no systemd user manager.
    static func linuxSystemdUserPreamble(unavailable: String) -> String {
        """
        if [ ! -d /run/systemd/system ] || ! command -v systemctl >/dev/null 2>&1; then \(unavailable); fi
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
        if ! systemctl --user show-environment >/dev/null 2>&1; then \(unavailable); fi
        """
    }

    static func linuxUserServiceInstallCommand() -> String {
        """
        \(linuxSystemdUserPreamble(unavailable: "exit 0"))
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

    /// Installs `<name>.service` as a systemd user unit, enables it and (re)starts it so it runs
    /// the current binary. Unlike the mux unit this one is required: the script fails when the
    /// host has no systemd user manager or the service does not stay up.
    static func linuxUserUnitInstallCommand(name: String, unit: String) -> String {
        """
        \(linuxSystemdUserPreamble(unavailable: "echo 'systemd user services are not available on this host' >&2; exit 3"))
        unit_dir="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
        mkdir -p "$unit_dir"
        cat <<'CTERM_UNIT_EOF' > "$unit_dir/\(name).service"
        \(unit)
        CTERM_UNIT_EOF
        systemctl --user daemon-reload
        systemctl --user enable \(name).service >/dev/null 2>&1
        systemctl --user restart \(name).service
        sleep 1
        if ! systemctl --user is-active --quiet \(name).service; then
            journalctl --user -u \(name).service -n 5 --no-pager >&2 2>/dev/null || true
            echo '\(name).service did not stay running' >&2
            exit 4
        fi
        if command -v loginctl >/dev/null 2>&1 && [ "$(loginctl show-user "$user" -p Linger --value 2>/dev/null)" != "yes" ]; then
            loginctl enable-linger "$user" >/dev/null 2>&1 || true
        fi
        """
    }

    /// A user unit running `~/.local/bin/<command>`, restarted when it fails. `KillMode=process`:
    /// stopping or restarting it (reinstalling cterm-net) ends only this process, never a
    /// `cterm-mux` that `cterm-mux proxy` started from it, nor that mux's terminals.
    /// `CPUWeight=500` keeps remote transport responsive under heavy build CPU load.
    static func linuxUserUnit(description: String, command: String) -> String {
        """
        [Unit]
        Description=\(description)
        StartLimitIntervalSec=60
        StartLimitBurst=5

        [Service]
        Type=simple
        ExecStart=%h/.local/bin/\(command)
        Restart=on-failure
        RestartSec=2
        KillMode=process
        CPUWeight=500

        [Install]
        WantedBy=default.target
        """
    }

    /// Stops the remote default daemon. The XDG_RUNTIME_DIR fallback matches `proxyCommand`'s
    /// Linux endpoint resolution and is a no-op on macOS (no /run/user).
    static let stopCommand = #"/bin/sh -c 'uid=$(id -u); if [ -z "${XDG_RUNTIME_DIR:-}" ] && [ -d "/run/user/$uid" ] && [ -w "/run/user/$uid" ]; then export XDG_RUNTIME_DIR="/run/user/$uid"; fi; exec "$HOME/.local/bin/cterm-mux" stop'"#

    static func proxyCommand(remoteOS: String) -> String {
        if remoteOS == "Linux" {
            return #"/bin/sh -c 'uid=$(id -u); if [ -z "${XDG_RUNTIME_DIR:-}" ] && [ -d "/run/user/$uid" ] && [ -w "/run/user/$uid" ]; then export XDG_RUNTIME_DIR="/run/user/$uid"; fi; exec "$HOME/.local/bin/cterm-mux" proxy'"#
        }
        return #"/bin/sh -c 'exec "$HOME/.local/bin/cterm-mux" proxy'"#
    }
}
