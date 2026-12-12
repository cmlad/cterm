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
| `⌘N` | New Window |
| `⌘T` | New Tab |
| `⌘W` | Close Pane (closes tab/window on last pane) |
| `⌘D` / `⌘⇧D` | Split Right / Split Down |
| `⌘⇧↩` | Maximize / Restore Pane |
| `⌘⇧0` | Equalize Panes |
| `⌘⇧←` `→` `↑` `↓` | Focus Pane Left / Right / Up / Down |
| `⌘⇧[` / `⌘⇧]` | Previous / Next Tab |
| `⌘⇧I` | Rename Tab (blank resets to automatic title) |
| `⌘⇧=` / `⌘⇧-` | Increase / Decrease Font Size |
| `⌘K` | Clear Terminal |
| `⌘F` / `⌘G` / `⌘⇧G` / `⌘E` | Find / Next / Previous / Use Selection |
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

# 2. Build Release app
xcodebuild -project cterm.xcodeproj -scheme cterm -configuration Release -derivedDataPath .build/DerivedData build

# 3. Launch
open .build/DerivedData/Build/Products/Release/cterm.app
```

### Tests

```sh
xcodebuild -project cterm.xcodeproj -scheme cterm -configuration Debug -derivedDataPath .build/DerivedData -only-testing:ctermTests/PaneTreeTests test
```

## Background multiplexer

Bundled builds register the per-user `com.cmlad.cterm.mux` LaunchAgent on demand. Development builds use a detached `cterm-mux` process. The daemon and GUI communicate over a user-only Unix socket at `~/Library/Application Support/cterm/mux-v1.sock`; `CTERM_MUX_SOCKET` or `--mux-socket <path>` selects an existing endpoint. Override endpoints are never auto-started.

Application quit only detaches mirrors. Explicitly closing a pane, tab, or window destroys its daemon-owned process. The newest compatible client is the sole attached client. Sessions are in memory and do not survive daemon exit, reboot, or logout.

### Remote macOS

Start `cterm-mux serve` on the remote Mac, forward its Unix socket through OpenSSH (the SSH host may be a Tailscale IP or MagicDNS name), and launch a second cterm instance against the forwarded socket:

```sh
dir="$(mktemp -d)" && chmod 700 "$dir"
ssh -NT -L "$dir/mux.sock":'/Users/remote/Library/Application Support/cterm/mux-v1.sock' user@tailscale-host
open -n /Applications/cterm.app --args --mux-socket "$dir/mux.sock"
```

cterm does not manage SSH credentials, host verification, remote installation, tunnel lifetime, reboot persistence, or automatic reopening of remote endpoints.

Checkpoint streaming is bounded. If live output grows faster than a forwarded connection can carry it during bootstrap, cterm disconnects and retries from a fresh complete checkpoint rather than truncating retained state; a continuously saturated link may therefore keep retrying until it can catch up.

## Architecture

- `cterm/AppDelegate.swift` — Application lifecycle, mux attachment, workspace projection, window registry, and menus.
- `ctermMux/` — Headless daemon, PTY ownership, authoritative terminal/TSP state, checkpoint streaming, and shared retained-state accounting.
- `cterm/Mux/` — Versioned framing/manifest contract, app client, shared terminal profile, and POSIX process shim.
- `cterm/TerminalWindowController.swift` — Per-window tab/layout editor and daemon-backed structural operations.
- `cterm/PaneTree.swift` — Binary AppKit split tree with stable mux import/export.
- `cterm/GhosttyBridge/` — AppKit bridge using external Ghostty surfaces as daemon-fed mirrors.

## License

`cterm` embeds Ghostty (`Vendor/ghostty`, MIT — see `cterm/Resources/Ghostty-LICENSE.txt`).
