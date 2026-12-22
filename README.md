# cterm

A minimal, native macOS terminal emulator built in Swift/AppKit on top of [Ghostty](https://github.com/ghostty-org/ghostty)'s `GhosttyKit` renderer and `libghostty-vt` terminal engine.

## Features

- **Native macOS chrome:** Custom dark titlebar tab strip with live drag-to-reorder, drag-between-windows, and drag-out-to-new-window (preserving running shells and split trees).
- **App-managed split panes:** Arbitrarily nested horizontal/vertical `NSSplitViewController` splits (`80pt` minimum pane thickness), inactive-pane dimming, temporary pane maximize with tab + top-right overlay indicators, and one-shot split equalization.
- **Smart tab titles:** Displays `<executable> <dir>` (or `<executable> <title>` when a program sets OSC 0/2 title) with manual per-tab rename (`⌘⇧I`).
- **Ghostty rendering & terminal engine:** Hardcoded dark palette (`#000000` background), `Monaco 12` font with font thickening, `copy-on-select` to clipboard, link hover previews with untrusted-URL safety checks, Secure Keyboard Entry, and 500 MB scrollback.
- **Background sessions:** An embedded per-user `cterm-mux` owns PTYs, terminal state, TSP documents, and layout, so quitting, crashing, or replacing the GUI does not interrupt running programs.
- **Bounded retention:** Terminal scrollback and TSP state share one daemon-wide 256 MiB retained-state pool, pruned largest-first.
- **Self-contained config:** All Ghostty settings are compiled in (`cterm/GhosttyBridge/GhosttyRuntime.swift`); no external config files are read.

## Shortcuts

| Shortcut | Action |
|---|---|
| `⌃⌥O` (global) | Show / hide the quick omp window: a floating panel running `omp` in `~/temp/adhoc`, with **History** (`omp -r`); `Esc` hides it when the composer is empty and omp is idle |
| `⌘N` | New Window |
| `⌘T` | New Tab |
| `⌘W` | Close Pane (closes tab/window on last pane) |
| `⌘D` / `⌘⇧D` | Split Right / Split Down |
| `⌘⇧↩` | Maximize / Restore Pane |
| `⌘⇧0` | Equalize Panes |
| `⌘⌥←` `→` `↑` `↓` / `⌘⌃←` `→` `↑` `↓` | Focus Pane Left / Right / Up / Down |
| `⌘⇧[` / `⌘⇧]` | Previous / Next Tab |
| `⌘⇧I` | Rename Tab (blank resets to automatic title) |
| `⌘⇧=` / `⌘⇧-` | Increase / Decrease Font Size |
| `⌘K` | Clear Terminal |
| `⌘F` / `⌘G` / `⌘⇧G` / `⌘E` | Find / Next / Previous / Use Selection |
| `⌘⇧.` | Start / Stop Dictation |
| `⌘X` / `⌘C` / `⌘V` / `⌘A` | Cut / Copy / Paste / Select All |
| `⌘⌃F` | Toggle Full Screen |
| `⇧↩` | Send newline (`\n`) |

## Building

### Prerequisites

- macOS 13+ (Apple Silicon or Intel)
- Xcode (with `xcodebuild`)
- Zig `0.17.1` (to build `GhosttyKit.xcframework` and `GhosttyVt.xcframework` from the pinned Ghostty `v1.4.0` commit)

### Steps

```sh
git clone https://github.com/cmlad/cterm.git
cd cterm

# 1. Clone pinned Ghostty v1.4.0 and build GhosttyKit + GhosttyVt
./Scripts/build-ghostty.sh

# 2. Stage pinned universal2 macOS sherpa-onnx C-API + onnxruntime dylibs
./Scripts/build-sherpa-onnx.sh

# 3. Build Release app
xcodebuild -project cterm.xcodeproj -scheme cterm -configuration Release -derivedDataPath .build/DerivedData build

# 4. Launch
open .build/DerivedData/Build/Products/Release/cTerm.app
```

### Tests

```sh
xcodebuild -project cterm.xcodeproj -scheme cterm -configuration Debug -derivedDataPath .build/DerivedData -only-testing:ctermTests/PaneTreeTests test
```

## Background multiplexer

Bundled builds register the per-user `com.cmlad.cterm.mux` LaunchAgent on demand. Development builds use a detached `cterm-mux` process. The daemon and GUI communicate over a user-only Unix socket at `~/Library/Application Support/cterm/mux-v1.sock`; `CTERM_MUX_SOCKET` or `--mux-socket <path>` selects an existing endpoint. Override endpoints are never auto-started.

Debug builds are a separate app (`com.cmlad.cterm.dev`, shown as "cTerm Dev") with their own detached daemon at `~/Library/Application Support/cterm-dev/mux-v1.sock`, so developing cterm never attaches to or replaces the daemon of an installed Release build.

Application quit only detaches mirrors. Explicitly closing a pane, tab, or window destroys its daemon-owned process. The newest compatible client is the sole attached client. Sessions are in memory and do not survive daemon exit, reboot, or logout.

### Remote Linux & macOS over SSH / Tailscale

Build static Linux `cterm-mux` binaries (`x86_64` and `arm64`, zero runtime dependencies) on macOS using Zig + Docker before building `cterm.app`:

```sh
./Scripts/build-linux-mux.sh
```

Xcode automatically bundles `.build/linux-mux/cterm-mux-linux-{x86_64,arm64}` into `cterm.app/Contents/Resources/`.

To connect from macOS `cterm.app`:

1. Choose **File → Connect to Server…** (`⇧⌘K`) and pick a recently connected host or one from `~/.ssh/config` (or type any `hostname` / `user@host`), or launch with `--ssh <host>`.
2. `cterm` connects via `/usr/bin/ssh` (honoring `~/.ssh/config`, keys, `ProxyJump`, and Tailscale SSH), installs or updates `~/.local/bin/cterm-mux` on the remote host automatically when needed, starts the remote multiplexer, and opens a single remote window labeled `[host]`.
3. cterm never stops a running remote multiplexer. When it runs an older build than the app ships, the tab bar shows `host *`; **File → Restart Server on host to Update…** (which ends that host's sessions) switches it to the installed build.
4. Closing that remote window or choosing **File → Disconnect from Server** detaches cleanly without terminating remote sessions. On Linux hosts with `systemd-logind` (`KillUserProcesses=yes`), enable lingering once (`loginctl enable-linger "$USER"`) so detached sessions survive SSH logout.

Manual OpenSSH Unix-socket forwarding against `cterm-mux serve` + `--mux-socket` remains supported as well.

Checkpoint streaming is bounded. If live output grows faster than a forwarded connection can carry it during bootstrap, cterm disconnects and retries from a fresh complete checkpoint rather than truncating retained state; a continuously saturated link may therefore keep retrying until it can catch up.

### Remote Access & Relay (`cterm-net`)

**File → Configure Mesh…** sets up a private peer-to-peer mesh over `cterm-net` (bundled in `cterm.app`, built via `./Scripts/build-net.sh`):

- **Relay setup (Linux host over SSH):** Installs `~/.local/bin/cterm-net`, creates its relay CA (`cterm-net relay ca --ip <ip>`), and installs a **systemd user service** at `${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/cterm-relay.service` (`ExecStart=%h/.local/bin/cterm-net relay serve --ip <ip>`). It runs `systemctl --user daemon-reload`, `enable`, and `restart`, enables lingering (`loginctl enable-linger "$USER"`) so the relay survives SSH logout, and initializes the mesh (`cterm-net relay init-swarm`). Requires a working systemd user manager on the relay host.
- **Required relay ports:** `TCP/UDP 40000` (HTTPS relay and QUIC address discovery) and `TCP 40001` (pinned TLS 1.3 mesh control plane).
- **Adding Linux servers:** Installs `~/.local/bin/cterm-net` and `cterm-mux`, enrolls the host in the mesh, and installs/verifies a `systemctl --user` service at `${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/cterm-net.service` pinned to `--state-dir ${XDG_CONFIG_HOME:-$HOME/.config}/cterm/remote`.
- **macOS host:** No systemd service is created locally; Release builds register the `com.cmlad.cterm.net` LaunchAgent when hosting is enabled (Debug builds run `cterm-net serve` as a child process).
- **Invitations:** Closing Configure Mesh cancels an unsent approval. If it was already submitted, reopen Configure Mesh and refresh to confirm the outcome before inviting again. Kick any unintended member.
- **Kick** revokes one device identity and disconnects its relay connections. **Leave and Revoke** stops hosting, revokes this Mac and replaces its local identity. Another admin must remain. If the relay is offline, retry later. **Forget Locally** replaces the local key without revoking copies; ask another admin to kick the old identity.

### CLI & Agent Control

`cTerm.app` bundles a standalone `cterm` CLI at `Contents/Helpers/cterm` (`Scripts/ship.sh` symlinks `~/.local/bin/cterm` to it) that talks directly to `cterm-mux` without displacing an attached GUI window:

- Discover reachable hosts (local, paired `cterm-net` peers with no SSH, and SSH hosts): `cterm hosts`
- List, create, split, focus, rename, and close tabs/panes: `cterm ls`, `cterm new`, `cterm split`, `cterm focus`, `cterm tab rename`, `cterm close`
- Run one-shot commands with lossless PTY output and exit codes: `cterm [-H <host>] run -- <cmd> [args...]`
- Drive interactive sessions via linked stdio (`--link` / `cterm attach`) or turn-based `cterm send` / `cterm wait` / `cterm read`
- Install the agent skill into `~/.agents/skills/cterm/SKILL.md`: `cterm skill setup`

## Architecture

- `cterm/AppDelegate.swift` — Application lifecycle, mux attachment, workspace projection, window registry, and menus.
- `ctermMux/` — Headless daemon, PTY ownership, authoritative terminal/TSP state, checkpoint streaming, and shared retained-state accounting.
- `cterm/Mux/` — Versioned framing/manifest contract, app client, shared terminal profile, and POSIX process shim.
- `cterm/TerminalWindowController.swift` — Per-window tab/layout editor and daemon-backed structural operations.
- `cterm/PaneTree.swift` — Binary AppKit split tree with stable mux import/export.
- `cterm/GhosttyBridge/` — AppKit bridge using external Ghostty surfaces as daemon-fed mirrors.

## License

`cterm` embeds Ghostty (`Vendor/ghostty`, MIT — see `cterm/Resources/Ghostty-LICENSE.txt`).
