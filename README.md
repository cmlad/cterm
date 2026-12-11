# cterm

A minimal, native macOS terminal emulator built in Swift/AppKit on top of [Ghostty](https://github.com/ghostty-org/ghostty)'s `GhosttyKit` (`libghostty`).

## Features

- **Native macOS chrome:** Custom dark titlebar tab strip with live drag-to-reorder, drag-between-windows, and drag-out-to-new-window (preserving running shells and split trees).
- **App-managed split panes:** Arbitrarily nested horizontal/vertical `NSSplitViewController` splits (`80pt` minimum pane thickness), inactive-pane dimming, temporary pane maximize with tab + top-right overlay indicators, and one-shot split equalization.
- **Smart tab titles:** Displays `<executable> <dir>` (or `<executable> <title>` when a program sets OSC 0/2 title) with manual per-tab rename (`⌘⇧I`).
- **Ghostty rendering & terminal engine:** Hardcoded dark palette (`#000000` background), `Monaco 12` font with font thickening, `copy-on-select` to clipboard, link hover previews with untrusted-URL safety checks, Secure Keyboard Entry, and 500 MB scrollback.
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
- Zig `0.17.1` (to build `GhosttyKit.xcframework` from the pinned Ghostty `v1.4.0` commit)

### Steps

```sh
git clone https://github.com/cmlad/cterm.git
cd cterm

# 1. Clone pinned Ghostty v1.4.0 into Vendor/ghostty and build GhosttyKit.xcframework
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

## Architecture

- `cterm/AppDelegate.swift` — Application lifecycle, window registry, cross-window tab drag coordination, and menu bar.
- `cterm/TerminalWindowController.swift` — Per-window tab management, titlebar layout, split/maximize/focus/rename actions, and foreground process polling.
- `cterm/TabBarView.swift` — Custom titlebar tab strip (`200pt` max width, close button, maximize indicator, drag reorder/transfer/tear-off).
- `cterm/PaneTree.swift` — Binary split tree over `NSSplitViewController` with dimming, maximize badge, and link preview overlays.
- `cterm/GhosttyBridge/` — Thin AppKit bridge around `GhosttyKit` (`GhosttyRuntime`, `GhosttySurfaceView`, input/IME, Secure Input, untrusted URL gate).

## License

`cterm` embeds Ghostty (`Vendor/ghostty`, MIT — see `cterm/Resources/Ghostty-LICENSE.txt`).
