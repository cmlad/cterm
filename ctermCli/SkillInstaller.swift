import Foundation

nonisolated enum SkillInstaller {
    static let skillContent = """
---
name: cterm
description: Control local and remote cterm terminal tabs, panes, and processes via the cterm CLI. Discover hosts (including paired cterm-net hosts reachable with no SSH), transfer single files over the mesh or SSH (upload/download), run one-shot commands with lossless output and exit codes, drive interactive/REPL sessions via linked stdio or turn-based send/wait/read, split panes, and focus or close panes without disturbing the user's GUI window.
---

# cterm CLI

Use `cterm` to inspect and operate local or remote `cterm-mux` sessions directly — even when no GUI window is open, and even on remote hosts that have **no direct SSH** (via paired `cterm-net` hosts over iroh/QUIC/relay).

## Host Discovery & Targeting

List every reachable host (local, paired `cterm-net` peers, recent SSH hosts, and `~/.ssh/config` aliases):

```sh
cterm hosts
cterm hosts --json
```

Target any host with `-H` / `--host` (or `--socket PATH` for a specific local Unix socket):
- Omit `--host` or pass `-H local` for the local multiplexer.
- Pass a paired `cterm-net` host name, `peer:<name>`, or `peer:<node-id-prefix>` to work on remote compute **with zero SSH**.
- Pass `ssh:<host>` or a configured SSH host alias to proxy over SSH (`cterm-mux` must already be installed on the remote host).

Bare host names check paired `cterm-net` hosts first, then SSH hosts.

## Listing Tabs and Panes

```sh
cterm ls
cterm -H my-gpu-box ls --json
```

## Addressing Panes and Tabs

Explicit targeting is required for destructive and input commands (`send`, `read`, `wait`, `attach`, `focus`, `close`). Valid pane selectors:
- `@self` — the current pane (`$CTERM_PANE_ID`)
- `@focused` — the focused pane of the active window's selected tab
- Full UUID or unique `>=4`-hex UUID prefix
- Exact case-insensitive custom tab title

New tabs and splits do **not** steal focus by default; pass `--focus` to opt in.

## One-Shot Execution (`cterm run`)

Run a command in a fresh ephemeral tab or split, stream its raw PTY output from byte 0, forward stdin to the pane's PTY (without closing the pane on stdin EOF), propagate the child's exact exit code (`124` on `--timeout`), and clean up the pane automatically on exit (unless `--keep-open` is passed):

```sh
# Direct argv (no shell-profile side effects; strict --cwd)
cterm -H gpu-box run --cwd /workspace -- pytest -q

# Login-shell command (-c)
cterm -H gpu-box run -c 'source .venv/bin/activate && python train.py --steps 10'

# Run in a split beside an existing pane and keep it visible after exit
cterm run --split @focused right --keep-open -- make test

# Return Ghostty plain-text formatted screen instead of raw PTY bytes, or JSON summary
cterm run --screen -- ls -la
cterm run --json -- /bin/echo hello
```

Output modes:
- Default: `\r\n` → `\n` normalized PTY bytes
- `--raw`: untouched PTY bytes (with `--json`, encoded losslessly as `outputBase64`)
- `--screen`: Ghostty plain-text rendered screen (including scrollback) fetched on exit

## Continuous / Interactive Execution

### Mode A: Linked stdio (`--link` / `attach`)

Link local stdin/stdout directly to a pane's PTY (raw bytes, full duplex; `Ctrl-]` detaches on a TTY):

```sh
cterm new --link -- python3 -i
cterm split @focused right --link -- htop
cterm attach <pane>
cterm attach <pane> --close-on-eof
```

### Mode B: Turn-based (`new` / `split` + `send` + `wait` + `read`)

Ideal for tool-calling agents driving interactive REPLs, debuggers, or long-running processes:

```sh
pane=$(cterm -H gpu-box new --title repl --json -- python3 -i | jq -r .paneID)
cterm -H gpu-box send "$pane" --enter 'import torch; print(torch.cuda.is_available())'
cterm -H gpu-box wait "$pane" --until idle=300 --timeout 30
cterm -H gpu-box read "$pane" --lines 40
cterm -H gpu-box close "$pane"
```

Useful `read` and `wait` flags:
- `cterm send <pane> [--enter] [--json] [TEXT...]` (`--json` returns `outputSeq` for `--since`)
- `cterm read <pane> [--scrollback] [--lines N] [--ansi] [--json]`
- `cterm wait <pane> [--until exit|prompt|output|idle=MS] [--since SEQ] [--timeout SEC] [--json]` (default: `--until exit`)

## File Transfers (`cterm upload` / `cterm download`)

Transfer individual files to or from any reachable host — including paired `cterm-net` mesh hosts with no SSH. Transfers are file-by-file (no globs or recursive directory copy), write atomically via a temporary file in the destination directory, and preserve file permissions:

```sh
# Upload a local file to a remote path (or into an existing remote directory)
cterm -H gpu-box upload ./train.py /workspace/train.py
cterm -H gpu-box upload ./config.yaml /workspace/

# Download a remote file (omitting LOCAL saves into the current working directory)
cterm -H gpu-box download /workspace/metrics.json ./metrics.json
cterm -H gpu-box download /workspace/checkpoint.pt

# Refuse to overwrite an existing destination file, or get machine-readable JSON
cterm -H gpu-box upload --no-clobber ./notes.txt /workspace/notes.txt
cterm -H gpu-box download --json /workspace/metrics.json ./metrics.json
```

Useful flags:
- `-n` / `--no-clobber`: fail if the destination file already exists (default overwrites atomically)
- `--timeout SEC`: overall transfer timeout in seconds
- `--json`: emit `{"ok": true, "localPath": "...", "remotePath": "...", "bytes": N}`
- Relative remote paths resolve against the remote user's `$HOME`; `~` and `~/...` expand on the remote host.

## Workspace Management

```sh
cterm split [PANE] [right|down] [--ratio 0.5] [--cwd DIR] [--env K=V] [--focus] [-c CMD | -- ARGV...]
cterm focus <pane>
cterm tab rename [TAB] "Build"
cterm close <pane...>
cterm close --tab <tab>
```

## Notes & Pitfalls

- **Interactive prompts during `cterm run`**: `cterm run` allocates a real PTY, so tools like `brew`, `apt`, or `ssh` see `isatty(0) == true` and may pause on `[y/n]` prompts. Either pipe answers (`printf 'y\n' | cterm run -- ...` / `yes | cterm run -- ...`), pass non-interactive flags/env (e.g. `NONINTERACTIVE=1` for Homebrew), or answer a live/backgrounded `cterm run` pane **without stopping it** via `cterm send`: pass `--title <name>` on `cterm run` so you can run `cterm -H <host> send <name> --enter y`, or locate its pane ID with `cterm -H <host> ls` and run `cterm -H <host> send <pane-id> --enter y`.
- **Direct argv `PATH` (`--`)**: `cterm run -- <cmd> ...` executes directly using the daemon's `PATH` without sourcing shell profiles; on Linux hosts, tools installed only in `~/.local/bin`, conda, cargo, etc. need `-c` or absolute paths.
- **Synchronizing turn-based `send` → `wait` → `read`**: `cterm send` acknowledges PTY enqueueing, not child execution. `--until output` without `--since` waits for future output after subscription; pass `seq=$(cterm send "$pane" --enter --json 'cmd' | jq -r .outputSeq)` then `cterm wait "$pane" --until output --since "$seq"` to catch responses that arrive before `wait` subscribes. `--until idle=MS` ignores standard canonical kernel PTY echo after `send` before timing silence, but raw PTY quiet is not proof of completion (very large pastes, custom line disciplines, userspace-echoing REPLs, or slow multi-stage commands can still satisfy quiet/output early) — use `--until exit`, a unique output sentinel, or `--until prompt` (`--until prompt` works only if your shell emits OSC 133).
- **Direct SSH prerequisite**: `cterm -H ssh:<host>` uses a 1-RTT BatchMode SSH proxy and requires `~/.local/bin/cterm-mux` already installed on the host (connect once in cTerm.app if missing).
- **Paired `cterm-net` daemon upgrades**: Remote `cterm-mux` daemons reached only over `cterm-net` cannot be restarted remotely; if `cterm` reports an older daemon lacking the `"control"` or `"fileTransfer"` capability, update and restart `cterm-mux` on the host itself (`File > Restart Server` on macOS, or `cterm-mux stop` on Linux).
"""

    static func defaultSkillDirectory() -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return (home as NSString).appendingPathComponent(".agents/skills/cterm")
    }

    static func install(directory: String?) throws -> String {
        let dir = directory ?? defaultSkillDirectory()
        try FileManager.default.createDirectory(
            atPath: dir,
            withIntermediateDirectories: true,
            attributes: nil
        )
        let target = (dir as NSString).appendingPathComponent("SKILL.md")
        try Data(skillContent.utf8).write(to: URL(fileURLWithPath: target), options: .atomic)
        return target
    }

    static func remove(directory: String?) throws -> (path: String, removed: Bool) {
        let dir = directory ?? defaultSkillDirectory()
        let target = (dir as NSString).appendingPathComponent("SKILL.md")
        guard FileManager.default.fileExists(atPath: target) else {
            return (target, false)
        }
        try FileManager.default.removeItem(atPath: target)
        // Clean up empty directory if nothing else remains.
        if let contents = try? FileManager.default.contentsOfDirectory(atPath: dir), contents.isEmpty {
            try? FileManager.default.removeItem(atPath: dir)
        }
        return (target, true)
    }
}
