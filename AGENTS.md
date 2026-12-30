# cterm Agent Instructions

## Session Safety (CRITICAL)
- Agents often run **inside** a live `cterm` session. NEVER run `pkill`/`killall` on `cterm` or `cterm-mux`, and NEVER touch the default mux socket (`~/Library/Application Support/cterm/mux-v1.sock`).
- Always isolate test runs with explicit `--socket /tmp/...` (for `cterm-mux`) and `--mux-socket /tmp/... --control-socket /tmp/... --no-activate` (for `cterm.app`), scrubbing inherited `CTERM_MUX_SOCKET`, `CTERM_CONTROL_SOCKET`, `TERN_PANE_SOCKET`, and `TERN_BLOCK_ID` env vars, and terminate only child PIDs you spawned.

## Mandatory Worktrees (Always, Not Only "Parallel")
- For ANY code edit (unless read-only investigation or explicitly told "in main checkout"), create and work in a fresh worktree (`git worktree add ../cterm-wt/<task> -b <branch>`, then `ln -s ~/src/cterm/Vendor ../cterm-wt/<task>/Vendor` for the gitignored GhosttyKit build): edits, `.build/` DerivedData, snapshots, and e2e shots stay isolated from other agents and the shared checkout.
- NEVER share a `-derivedDataPath`, `CTERM_SNAPSHOT_DIR`, or `CTERM_E2E_SHOTS_DIR` with another agent (lock fights on `build.db`; binaries and PNGs overwritten mid-run). Always suffix each with a unique task name (`.build/DerivedData-<task>`).
- Pass env overrides to `xcodebuild test` with the `TEST_RUNNER_` prefix (`TEST_RUNNER_CTERM_SNAPSHOT_DIR=…`); bare variables do not reach the test process.
- After landing a worktree branch onto `origin/main`, remove the worktree (`git worktree remove`) and delete the feature branch; fast-forward the main checkout if it is clean.

## UI Change Gate (Required Before Reporting Done or Shipping)
Whenever editing any file under `cterm/Tsp/`, `cterm/*View*.swift`, `cterm/*WindowController*.swift`, `cterm/TabBar*.swift`, or `ctermIOS/`:
1. **Run the full visual audit:** `Scripts/verify-ui.sh` (runs `UiSnapshotTests` + `RequestResponseVerificationSuiteTests`, both invoking `ViewLayoutAudit` and `VisualInvariantAudit` at 2x and 1x). If touching interactive behavior (hover, popups, copy, shortcuts, focus, lazy TSP, `connect_panel`, `remote_access`), also run the relevant `ControlServerTests`.
2. **Inspect rendered pixels:** `read` the generated `.png` snapshot(s) for both the changed surface and adjacent chrome to catch color, contrast, font, or padding collateral damage.
3. **Preview before shipping aesthetics:** For layout, styling, redesign, or alignment changes, embed the rendered `<img src="…">` screenshot directly in your reply and wait for approval before running `Scripts/ship.sh` — UNLESS the user explicitly asked to ship (`"ship it"`, `"auto-ship when green"`).
4. **No global magic nudges:** Never tune `TspAlignedIconView.verticalNudge` or add ad-hoc per-view baseline hacks to fix one icon. Use shared CoreText ink-alignment helpers and verify every fixture stays green at both 2x and 1x.

## Bug Fix & Regression Protocol
1. **Reproduce in a test first:** Before fixing any reported bug, add a failing test in `UiSnapshotTests`, `RequestResponseVerificationSuiteTests`, `TspTests`, or `ControlServerTests` that asserts the actual observable behavior (e.g. `NSPasteboard` contents after clicking copy, outside-click dismissal on popovers, 1x/2x ink metrics for alignment).
2. **Fix the class, not the instance:** Before finishing, grep sibling views/popups/rows for the same pattern and apply consistently.
3. **Mandatory paired review for high-risk code:** Before shipping changes to `ctermMux/`, `cterm/Mux/`, `cterm/Tsp/TspSession.swift`, `ctermNet/`, or >3 UI files, run a `review-neon` + `review-sol` pass and address real findings.
4. **iOS parity note:** When changing macOS native OMP UI (`cterm/Tsp/`), state in one line whether `ctermIOS/` needs the same change (port small fixes in the same pass).

## "Ship" / "Push to prod" / "I want to see it" / "Show me" / "Commit"
Any of these phrases (including a bare "commit") means: run `Scripts/ship.sh -m "<commit message>"` (commits all changes, rebases onto `origin/<branch>` and, on a feature branch, `origin/main`, runs a path-aware fast test gate before pushing/building unless `--skip-tests` is passed for non-code/emergency ships, pushes, rebuilds GhosttyKit when `Patches/ghostty-tsp.patch` or `Scripts/build-ghostty.sh` changed (needs Zig and the Metal Toolchain), rebuilds the Linux `cterm-mux` and bumps `daemonBuildTag` when mux sources changed (needs Docker and Zig), builds Release, installs into `/Applications/cTerm.app`). In a shared checkout, commit only your own changes first and run it without `-m`. On a rebase conflict, resolve it, `git rebase --continue`, and rerun. It never quits or relaunches the running cTerm; tell the user to relaunch it.

Feature branches (in worktrees) are fine, but NEVER open a pull request: land finished work by rebasing onto `origin/main` and pushing straight to `main` (`git push origin HEAD:main`), then delete the feature branch.

## Mux Restarts (MUST report)
Relaunching cTerm never restarts a running `cterm-mux`: the local daemon (`cterm-mux serve --auto-started`) and every remote one keep running their old code until restarted, and restarting ends every terminal on that server.
- Whenever a shipped change touches code that runs in `cterm-mux` (`ctermMux/`, `cterm/Mux/MuxProcess.*`, `MuxProtocol.swift`, `MuxTerminalProfile.swift`, `cterm/Tsp/Tsp{Wire,Document,Session}.swift`; `ship.sh` prints a `RESTART REQUIRED` banner then), the final reply MUST state in its own clearly marked callout, not buried in prose:
  - **Local server:** restart needed or not, and why (which behavior stays old until then).
  - **Remote servers:** restart needed or not, the hosts affected (connected ones show `host *` in the tab bar), and why.
  - **How:** File > Restart Server, once in a local window and once per remote host's window; it closes every terminal and process on that server.
- When no mux code changed, say so explicitly ("no mux restart needed; relaunch cTerm only").

## Don't Disturb the User's Desktop
- NEVER launch `cTerm.app` without `--no-activate` (no `open`, no bare binary). `--no-activate` windows are accessory, placed off every screen (never visible on the desktop or in Mission Control), render as if shown, ignore real mouse input, and never change the system cursor; drive them only through the control socket.
- The test bundle (`TestDesktopGuard`) runs with a prohibited activation policy and fails any test that leaves a window on a real screen: keep test windows unordered (no `makeKeyAndOrderFront`/`orderFront`), or offscreen if a test truly needs one ordered in.
- `screenshot` mode `screencapture` captures the real screen, so it cannot see offscreen `--no-activate` windows; use `view`/`window`/`content`.

## Autonomous Testing & Visual Verification

Run tests via `xcodebuild` (allowlisted in `saferun`) with an `-derivedDataPath` of your own (see Parallel Agents); `.build/DerivedData-test` below stands for that path.

### 1. Fast UI & Visual Invariant Audit (Offscreen Snapshots — ~2-4s, no app rebuild)
Run `Scripts/verify-ui.sh` (uses the lightweight `ctermTests` scheme — skips rebuilding `cterm.app` and `cterm-mux`) after editing TSP views, `TabBarView`, `PaneTree` chrome, popovers, or AppKit layout/styling:
```sh
Scripts/verify-ui.sh
# Or narrow while iterating (run the full command before declaring done):
Scripts/verify-ui.sh --filter ctermTests/UiSnapshotTests/testSnapshotTabBarRemoteServer
```
- Runs both `ctermTests/UiSnapshotTests` and `ctermTests/RequestResponseVerificationSuiteTests` (26 full request/response scenarios), rendering 2x Retina PNGs into `.build/snapshots-verify-ui/` (override with `--snapshots-dir`).
- Automatically enforces both `ViewLayoutAudit` (no `NaN`/negative frames, zero-sized text/controls, vertical text clipping, horizontal overflow, sibling overlap, single-line newline voids) AND `VisualInvariantAudit` (`ctermTests/VisualInvariantAudit.swift`: 2x and 1x vertical ink alignment for horizontal `.centerY` rows, tab bar remote icons, inline attachments/pills, composer footer font uniformity, and duplicate paste-chip icons).
- Inspect the generated PNGs directly with `read` to catch typography, spacing, clipping, contrast, or layout bugs visually, or diff before/after captures with `magick compare -metric AE before.png after.png diff.png`.
- Add new fixtures in `ctermTests/UiSnapshotTests.swift` or `ctermTests/RequestResponseVerificationSuiteTests.swift` whenever fixing a visual or behavioral regression so it stays covered.
- Real omp documents: capture a live pane with the `dump_tsp` control command (e.g. resume a session with `omp --resume <copy-of-session.jsonl>` inside an isolated `cterm.app`), then render every page offscreen with `TEST_RUNNER_CTERM_TSP_DUMPS=/path/a.json:/path/b.json` (optional `TEST_RUNNER_CTERM_TSP_DUMP_WIDTH`) and `-only-testing:ctermTests/UiSnapshotTests/testRenderRecordedTspDumps` → `<snapshots>/dump-<name>/NNN.png`.

### 2. Live Isolated E2E (`cterm-mux` + `cterm.app` — ~2s, no focus steal)
Run `ControlServerTests` to verify full-stack behavior (isolated `cterm-mux` + `cterm.app --no-activate --control-socket`, real PTY execution, pane splits, tabs, TSP injection, layout audit, and live window/pane/tabbar screenshots):
```sh
xcodebuild -project cterm.xcodeproj -scheme cterm -configuration Debug \
  -derivedDataPath .build/DerivedData-test \
  -only-testing:ctermTests/ControlServerTests test
```
- Writes live captures to `.build/e2e-shots/` (override dir with `TEST_RUNNER_CTERM_E2E_SHOTS_DIR`; `e2e-window.png`, `e2e-tsp.png`, `e2e-tabbar.png`). Inspect with `read`.
- To add a new end-to-end test scenario that runs without `saferun` prompts, add a test method in `ctermTests/ControlServerTests.swift` using the existing isolated `Process` + `sendControl` pattern.

### 2b. iOS Client (`ctermIOS` / `ctermIOSTests`)
The `ctermIOS` target links `.build/net/CtermNet.xcframework` (generated, gitignored). In a fresh checkout or after editing `ctermNet/`, run `Scripts/build-net.sh ios` before building `ctermIOS`:
```sh
Scripts/build-net.sh ios
xcodebuild -project cterm.xcodeproj -scheme ctermIOS -configuration Debug \
  -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath .build/DerivedData-ios build-for-testing
```

### 3. Targeted Unit Tests (use `-scheme ctermTests` for fast runs)
Run only the relevant test class(es) instead of the full suite during iteration:
- `ctermTests/TspTests` — TSP wire protocol, document model, native editor behavior
- `ctermTests/PaneTreeTests` — split tree geometry and mutations
- `ctermTests/MuxTests` — `cterm-mux` protocol, framing, and reconnect behavior
- `ctermTests/AgentAttentionTests` — tab/pane attention badges
- `ctermTests/OmpForkServerTests` — fork IPC server

### 4. Interactive Control Socket & Standalone E2E Scripts
Both `Scripts/cterm-e2e.sh` and `Scripts/cterm-ctl.sh` are allowlisted in `~/config/saferun.yaml`:
- `Scripts/cterm-e2e.sh [--no-build] [--config Debug|Release] [--shots-dir <dir>] [--derived-data <dir>]`
- `Scripts/cterm-ctl.sh <control.sock> <ping|state|wait_idle|screenshot|audit|action|send_pty|inject_tsp|dump_tsp|key|click|click-node|hover|hover-node|scroll|drag|read_terminal|view_tree|raw> ...`

Control socket (`--control-socket <path>` / `CTERM_CONTROL_SOCKET`, NDJSON over Unix socket, `0600`) commands:
- `ping`, `state`, `wait_idle` (`timeout_ms`)
- `screenshot` (`path`, `target`: `window|content|pane|tsp|tabbar`, `mode`: `view|window|content|screencapture`, `scale`) — note: `view`/`window`/`content` use `cacheDisplay` (pure AppKit/TSP); `screencapture` captures Ghostty Metal surfaces when Screen Recording is granted
- `read_terminal` (`pane`, `scope`: `viewport|active|screen|selection`) — reads Ghostty terminal text + grid dimensions directly without Metal/Screen Recording capture
- `view_tree` (`target`: `window|content|pane|tsp|tabbar`, `max_depth`) — dumps AppKit view hierarchy, frames, text, and `tsp:<node-id>` identifiers
- `audit` (`target`: `window|content|pane|tsp|tabbar`) — runs `ViewLayoutAudit` (invalid frames, zero-size texts/controls, clipped texts, horizontal overflows including inside vertical-only scroll views)
- `action` (`name`: `new_window`, `toggle_quick_omp` (the `⌃⌥O` quick omp window; the hotkey itself is off under `--no-activate`), `quick_omp_history`, `restart_server` (default local endpoint only; ends all local panes), `connect_peer` (`id`, `label`, optional `addrs[]`: opens a window on a paired host through `cterm-net dial`; `CTERM_NET_PATH` in the app's environment replaces the bundled `cterm-net`), `new_tab`, `close_pane`, `split_right`, `split_down`, `toggle_maximize`, `equalize`, `focus_left|right|up|down|next|prev`, `next_tab`, `prev_tab`, `select_tab`, `rename_tab` (`title`), `focus_pane`, `open_search` (`query`), `close_search`, `search_query` (`query`), `search_next`, `search_prev`, `resize_window` (`width`, `height`), `clear`, `increase_font`, `decrease_font`, `reset_font`, `quit`)
- `screenshot`/`audit` also take `target: remote_access` (optional `pairing_code` to show the pairing QR): the File › Remote Access window, rendered without showing it.
- `remote_access` (`op`: `status`, `setup_relay` (`ssh_host`, optional `ip`), `hosting` (`enabled`), `pair_offer` (returns `code`, which also lists this Mac's Linux servers; the paired device is authorized on each), `pair_with` (`code`; pairs, saves the host and the Linux servers it shares, then opens the host), `enable_linux_host` (`ssh_host`)) — the Remote Access window's operations. On Linux hosts, `setup_relay` and `enable_linux_host` install `systemctl --user` units (`cterm-relay.service` and `cterm-net.service` under `~/.config/systemd/user/`, with `loginctl enable-linger`, ports `40000` TCP/UDP and `40001` TCP); nothing is installed via `systemctl` on macOS. Set `CTERM_NET_STATE_DIR` in an isolated instance's environment so it does not use the dev build's remote-access identity.
- `send_pty` (`text` or `base64`), `inject_tsp` (`payload` or `payloads[]`, `reset`), `dump_tsp` (`path`: writes the client's loaded TSP mirror as a JSON array of replayable `inject_tsp` payloads). For a full document, scroll the pane to the top first (e.g. `scroll` with `to_top`), repeating until no older history remains.
- `key` (`chars`, `key_code`, `modifiers` or `mods`, `chars_ignoring_mods`, `send_key_up`)
- `click` (`target`, `x`, `y` or `node_id`, `button`: `left|right`, `clicks`, `modifiers`/`mods`, `origin`: `top_left|bottom_left`)
- `hover` (`target`, `x`, `y` or `node_id`, or `clear: true`)
- `scroll` (`target`: `tsp|pane`, `dx`, `dy`, `to_y`, `to_top`, `to_bottom`)
- `drag` (`target`, `from_x`, `from_y`, `to_x`, `to_y`, `steps`, `modifiers`/`mods`)

Launch flags for non-disruptive testing:
- `cterm-mux serve --socket /tmp/<unique>.sock` (note `--socket`, not `--mux-socket`)
- `cTerm.app/Contents/MacOS/cTerm --mux-socket /tmp/<unique>.sock --control-socket /tmp/<unique>.ctrl.sock --no-activate`
