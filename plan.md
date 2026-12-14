# cterm Background Multiplexer — Implementation Plan

## Objective

Move PTY, child-process, authoritative terminal, TSP, and reconnectable workspace ownership out of `cterm.app` into one per-user `cterm-mux` process. Quitting, crashing, or replacing the app must detach the GUI without terminating running programs. A later compatible GUI must reconstruct the daemon's windows, tabs, splits, panes, terminal history retained under one shared 256 MiB pool, and TSP presentation.

The first implementation is macOS-only and in-memory. Bundled default-local startup uses a per-user LaunchAgent and a protected Unix-domain socket; unbundled development uses detached spawn. Remote use connects to the same socket protocol through OpenSSH Unix-socket forwarding, including SSH to a Tailscale address. cterm does not expose TCP or implement a second authentication layer.

### In-scope behavior

- The GUI starts one local daemon on demand and attaches as its sole client.
- PTYs remain drained while detached. Running programs and the latest accepted workspace manifest survive GUI quit, crash, and app-bundle replacement.
- Attach and newly created panes use one ordered bootstrap: register the pane, reset the mirror, apply the authoritative grid, replay both complete retained screens/history plus continuation, restore canonical TSP/presentation/process state, then wait for a Ghostty mailbox completion barrier before mounting or accepting input.
- Explicit pane/tab/window close is destructive and daemon-confirmed. Application termination is a non-destructive detach.
- The newest successful attach displaces the previous client. A displaced client cannot reclaim the workspace even if it missed the final displacement frame.
- The GUI continues using Ghostty's renderer and input encoder through an external surface. The daemon is the only terminal responder and only writer of parser/device/TSP replies to the real PTY.
- `--mux-socket <path>` and `CTERM_MUX_SOCKET` select an existing endpoint. Override endpoints are never auto-started or removed by the GUI.
- `cterm-mux serve [--socket <path>]` supports a manually started remote daemon that waits indefinitely for its first client.
- Bundled default-local launches go through a per-user `launchd` LaunchAgent so the daemon inherits cterm's TCC identity without keeping the GUI marked “Running in Background”; unbundled and custom-endpoint launches use detached/disclaimed spawn.

### Non-goals

- No daemon-crash, reboot, logout, or on-disk process/session resurrection.
- No live daemon upgrade, successor handoff, state log, rescue protocol, or replacement of a live protocol-major endpoint.
- No multiple simultaneous viewers, collaborative input, session sharing, or size arbitration.
- No TCP listener, TLS/authentication layer, Tailscale API integration, managed SSH tunnel, remote installer, host picker, or persisted remote endpoint.
- No Linux daemon in this change.
- No tmux/screen compatibility, general RPC framework, automation API, database, or renderer replacement.
- No lossless restoration of non-VT graphics such as Kitty images.

## Repository findings

- `GhosttySurfaceView` currently creates a normal Ghostty surface; freeing it owns and terminates the process. `TerminalWindowController.TerminalTab` and `PaneTree` are the only workspace/layout model.
- `GhosttyRuntime` already defines the required child environment (`TERM=xterm-256color`, no Ghostty shell integration, cterm `TERM_PROGRAM`) and owns existing GUI URL/clipboard/notification policy.
- `TspSession`, `TspDocument`, and `TspWire` are Foundation-only authority/model code. `TspSurfaceView` is the AppKit presentation and can remain GUI-only.
- The existing patch recognizes TSP APC but `terminal/stream_terminal.zig` consumes `.tsp`; libghostty-vt cannot currently deliver it to the daemon's unknown-sequence callback. That action's payload already excludes the `tsp;` prefix.
- `GhosttyKit.xcframework` deliberately excludes libghostty-vt. Ghostty already supports a separate `-Demit-lib-vt=true` XCFramework with module `GhosttyVt`.
- libghostty-vt exposes replay-safe continuation and `ghostty_terminal_vt_write_until`, but its public VT formatter only selects the active screen and its C API has no `Termio.clearScreen` equivalent.
- The pinned VT clipboard callback path is synchronous and its request/reply context is borrowed. GUI policy for reads or writes cannot block the parser; a narrow deferred-completion seam must copy fields and never retain callback context.
- `Surface.setCellSize` and `Surface.resize` can enqueue local termio resize independently of Swift view geometry; `Termio.Thread` debounces that resize. External mode must gate those actual producers and apply daemon resize immediately.
- `Termio.changeConfig` can emit a color-scheme report, and `Exec.queueWrite` performs CR-to-CRLF conversion in linefeed mode. External mode must suppress the former and preserve the latter.
- `Surface.processLinks` opens detected/OSC 8 links from a GUI user gesture. That path must remain local and continue through the existing `UntrustedURL` policy; it is not a daemon escape-sequence effect.
- `TspReassembler` currently permits a 400 MB frame before document admission. TSP reassembly, blobs, retained state, canonical replay, and transport encoding all need one bounded accounting story.
- `AppDelegate.finishTabDrag` currently mutates two windows directly. `renameTab` and `equalizePanes` mutate local state only. No divider-drag-end or window-live-resize-end manifest hook currently exists.
- `AgentAttentionTracker` now consumes program-status/progress, prompt-start/full-reset, and process-exit callbacks. External checkpoint replay must update this presentation state without re-posting desktop attention notifications.
- The pinned Ghostty C API exposes `GHOSTTY_TERMINAL_DATA_MEMORY_USAGE` and immediate page-granular scrollback reclamation through `GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES`; the daemon can enforce a shared retained-state pool without adding memory-reporting APIs.

## Architecture and ownership

1. Add a Swift command-line target, `cterm-mux`, embedded in the app's Executables directory and started through a bundled per-user LaunchAgent for the default endpoint. It owns one in-memory workspace, one libghostty-vt terminal and authoritative `TspSession` per pane, and PTY/child state opened by a small C shim.
2. Add one versioned, length-framed Unix-stream protocol shared by app, daemon, and tests. Control payloads use additive JSON; high-volume bytes use binary payloads rather than Base64.
3. Add an external GhosttyKit backend. A mux-backed surface retains rendering, selection, search, IME, and keyboard/mouse encoding but owns no child. It emits tagged user bytes and accepts checkpoint/live display input under an effect policy.
4. Keep AppKit as layout editor. Project it to stable window/tab/pane IDs and a compact binary split tree. Pane-set/topology changes are daemon-confirmed before local finalization; focus, selection, zoom, titles, frames, and divider state apply locally immediately and are coalesced to the daemon.
5. Move TSP reassembly, validation, retention, blobs, replies, and acknowledgements into the daemon. The GUI applies accepted canonical updates and reports only typed interactions and the surface/update it actually rendered.
6. Use a user-only Unix socket locally and standard OpenSSH Unix-socket forwarding remotely.

## Shared protocol and data model

These types live in `cterm/Mux/MuxProtocol.swift` and are compiled into app, daemon, and tests.

### Endpoint

- `MuxProtocolVersion.major == 1`; the default socket name includes `v1`.
- `MuxEndpoint.resolve(arguments:environment:)` uses `--mux-socket`, then `CTERM_MUX_SOCKET`, then `~/Library/Application Support/cterm/mux-v1.sock`.
- The default daemon creates `~/Library/Application Support/cterm` mode `0700`; every bound socket and `<socket>.lock` file is mode `0600`.
- The daemon opens `<socket>.lock` close-on-exec and holds `flock(LOCK_EX)` before probing/removing/binding that endpoint. Reject an existing non-socket; unlink an existing socket only after a connection probe fails with `ECONNREFUSED`. A live endpoint, including an incompatible one, is never replaced.
- For `cterm-mux serve --socket`, the chosen parent directory is the user's responsibility; cterm neither chmods nor imposes policy beyond successful bind and socket mode.
- Reject paths that do not fit `sockaddr_un.sun_path` rather than silently choosing another endpoint.

### Stable workspace model

- `MuxWindowID`, `MuxTabID`, and `MuxPaneID` are UUID wrappers encoded as UUID strings.
- `MuxWorkspaceManifest`: ordered `[MuxWindowManifest]`.
- `MuxWindowManifest`: stable ID, frame as four `Double`s, ordered tabs, selected tab ID.
- `MuxTabManifest`: stable ID, optional custom title, root split node, focused pane ID, optional zoomed pane ID.
- `MuxPaneNode`: recursive `.pane(id)` or `.split(axis, firstFraction, first, second)`. `firstFraction` is normalized from a laid-out split.
- `MuxPaneSize` carries rows, columns, cell width/height in pixels for PTY/VT reports, and cell width/height in points for TSP geometry on Retina displays.
- `MuxPaneLaunch` carries pane ID, optional `inheritWorkingDirectoryFrom` pane ID, and initial size. Initial windows launch in home. A split deliberately adopts the finalized design's new behavior: the daemon resolves the source pane's latest process working directory and falls back to home if unavailable. There is no unused arbitrary initial-directory field or direct-command branch.
- `MuxProcessMetadata` carries `foregroundPID: Int32?`, `executableBasename: String?`, `workingDirectory: String?`, and `echoEnabled: Bool`. Snapshot and live messages use the same type; `nil` preserves the last known display value only when the daemon query itself is temporarily unavailable, while child exit clears process display state.
- `MuxStructuralCommit` carries a commit UUID, complete replacement manifest, launches, and pane IDs to destroy.

### Framing and limits

Every frame is `UInt32` big-endian payload length, a stable `UInt8` tag, then payload. `MuxFrameDecoder` handles partial reads, rejects a length over 4 MiB before allocation, and skips unknown post-handshake tags. JSON control structs use `JSONEncoder`/`JSONDecoder`; pane bytes use a 16-byte pane UUID plus bytes.

Retained-state and transport limits serve different purposes:

- One 256 MiB daemon-wide retained-state pool covers every pane's terminal and TSP state. For a terminal, count `primary_resident_bytes + alternate_resident_bytes + primary_image_bytes + alternate_image_bytes` from `GHOSTTY_TERMINAL_DATA_MEMORY_USAGE`; for TSP, count decoded retained documents plus blob `Data`.
- Each new terminal starts with `GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES = 256 MiB`; this is only a per-terminal ceiling. `MuxServer` periodically balances the shared pool by lowering oversized panes temporarily and restoring that ceiling.
- 4 MiB mux frame; terminal checkpoints, TSP bodies, input, paste, and clipboard payloads are split into at most 1 MiB chunks.
- 24 MiB maximum encoded/reassembled **single TSP producer message**. It is not a retained document/blob or attach cap.
- 8 MiB daemon-to-GUI live/socket output queue, 16 MiB GUI-to-daemon socket queue, and 1 MiB pending PTY-write queue per pane. Partially written frames remain counted.

`MuxServer` captures and streams one pane at a time. A checkpoint is represented as 1 MiB chunks outside the live socket queue; the writer admits at most 8 MiB and discards each accepted chunk. PTY reads continue after capture and post-capture output uses the bounded client queue. If it overflows during bootstrap, close the client and restart ordinary attach from a fresh checkpoint; do not shorten retained history for SSH.

There is no per-pane checkpoint/history/TSP budget, total attach budget, or `workspaceTooLarge`/`bootstrapTooLarge` path in v1. Attach streams all state that survived shared-pool reclamation.

The owner queue reads/parses a fixed PTY chunk per readiness turn. All socket and PTY writes are nonblocking and writable-source-driven; `SO_NOSIGPIPE` is set on app and daemon sockets.

### Messages and pane readiness

Client handshake message:

- `clientHello`: protocol major only.

Server pre-attachment message:

- `serverHello`: protocol major and stable daemon-instance UUID, sent before attachment authorization.

Client post-hello messages:

- After comparing instances, `attach(kind: .newOrReplace | .resume, token)`; the client generates the opaque token before its first attach and always knows it even if the response is lost. Ordinary reconnect to the same instance uses `.resume` with that token. A newly launched GUI or a client that detected a different daemon instance uses `.newOrReplace` with a new token.
- `layoutUpdate(manifest)`, `detach(finalManifest)`, and `paneBootstrapReady(paneID, generation)`. Layout updates contain the unchanged pane set, are coalesced to the latest unsent value, and have no response; detach applies its final manifest before releasing the client.
- `structuralCommit` only for pane creation/destruction or topology moves that must be daemon-confirmed.
- `paneInput` (never retained/replayed after ambiguous transport loss).
- `paneResize`, `paneFocus`, `paneVisibility`, and `paneClear`.
- `tspInteraction(surfaceID, incarnation, event)` and `tspRendered(surfaceID, incarnation, updateSequence, consumedTransients)`.
- chunked clipboard responses.

Server post-attachment messages:

- `attachManifest` and `structuralResult`: authoritative manifest or bounded error/unchanged manifest.
- `paneBootstrapBegin(paneID, generation)`, `paneReset`, `paneBootstrapGrid(MuxPaneSize)`, chunked `paneCheckpoint`, chunked `tspApplied`, `paneProcessSnapshot` containing foreground PID, executable basename, process working directory, and echo/secure-input state, optional `paneExit`, and `paneBootstrapEnd`.
- `attachReady` only after every mirror reports its Ghostty completion barrier and the client sends every pane-ready acknowledgement.
- `paneDisplayLive`, `paneResizeApplied`, `paneClearApplied`, live process metadata with the same fields, and `paneExit`.
- `tspApplied` with surface incarnation and applied-update sequence.
- chunked clipboard requests/writes and desktop-notification requests.
- `attachRejected`, `displaced`, and bounded protocol/operation errors.

Receiving `paneBootstrapEnd` is not readiness: socket order cannot prove the asynchronous Ghostty termio/surface mailboxes applied earlier bytes and presentation actions. The client enqueues one external barrier on that mailbox; only its main-thread completion mounts/enables the pane and sends `paneBootstrapReady`. The daemon then releases post-capture deltas. This is a narrow applied-completion signal, not an input/output acknowledgement. New mirrors stay off-tree until completion, and attach windows remain hidden until every pane and `attachReady`.

There is no generic RPC layer, manifest revision, controller lease, input acknowledgement, or PTY output sequence. Ordered stream position orders transport; structural commits, bootstrap generations/applied completion, attachment tokens, and clipboard operations carry only their required correlation.

## File-by-file changes

### Modified: `Patches/ghostty-tsp.patch`

Keep the patch as the source of truth; do not edit ignored `Vendor/ghostty` sources directly.

#### External surface and input ownership

- In patched `include/ghostty.h`, add:
  - an external surface-backend selection in `ghostty_surface_config_s`;
  - `ghostty_surface_external_reset(...)`, `ghostty_surface_external_input(...)`, and `ghostty_surface_external_resize(...)`, all enqueued on the same termio mailbox;
  - `ghostty_surface_external_barrier(surface, generation)` and `GHOSTTY_ACTION_EXTERNAL_INPUT_COMPLETE`, emitted through the surface mailbox only after prior reset/grid/input work and its presentation messages;
  - `ghostty_surface_external_clear(...)` for the same ordered, PTY-silent mirror mutation as daemon clear;
  - `GhosttyExternalInputPolicy` (`checkpoint`, `live`);
  - `GHOSTTY_ACTION_EXTERNAL_WRITE` for encoded GUI user bytes;
  - `GHOSTTY_ACTION_EXTERNAL_RESIZE_REQUEST` carrying desired rows/columns, pixel cell dimensions, and point cell dimensions to Swift;
- Add patched `src/termio/External.zig` and extend `src/termio/backend.zig`/`src/termio.zig`. It owns no process/PTY. Its user-write path emits `GHOSTTY_ACTION_EXTERNAL_WRITE`; process metadata is unavailable.
- Factor the existing CR-to-CRLF linefeed conversion used by `Exec.queueWrite` into a small shared termio helper and use it before the external-write action, preserving input behavior without an `Exec` backend.
- Extend patched `src/Surface.zig`, `src/apprt/embedded.zig`, `src/termio/message.zig`, `src/termio/Thread.zig`, and `src/termio/Termio.zig` for external input/resize.
- In external mode, `Surface.setCellSize` and `Surface.resize` still update renderer screen/padding/font state but do not queue the normal debounced IO resize. They emit one resize-request action. `ghostty_surface_external_resize` applies the authoritative terminal grid immediately on the termio thread without `Thread.handleResize` debounce and without PTY/backend resize or a size report.

#### Reply and side-effect gates

- Tag user-originated writes separately from parser/device writes. Only user key/mouse/paste/IME bytes can reach `GHOSTTY_ACTION_EXTERNAL_WRITE`.
- At the actual producers, suppress external-mode focus, visibility, size, color-scheme/config-change, device, clipboard, TSP, and clear-at-prompt reports that would write to a PTY. A config reload may update mirror colors/rendering but cannot emit a report.
- Carry `GhosttyExternalInputPolicy` through `StreamHandler`: checkpoint input may emit retained title, PWD, progress, program-status, prompt-start, and full-reset presentation actions; live input may additionally emit bell. Both suppress parser replies, raw TSP, clipboard, notification, and secure-input side effects.
- Do not suppress `Surface.processLinks`/`openUrl` actions caused by GUI clicks. They remain in the app and continue through `GhosttyRuntime`'s existing URL policy.
- Remove the cterm-specific GUI TSP handoff from the patch (`tsp_sync_cb`, `GHOSTTY_ACTION_TSP_APC`, and raw payload dispatch) because every cterm surface is external and canonical TSP now comes from the daemon. Keep `GHOSTTY_ACTION_TSP_RESET` prompt-start/full-reset presentation actions. Normal non-cterm exec backend behavior outside those removed cterm hooks remains unchanged.

#### Headless TSP and deferred clipboard

- Change patched `src/terminal/stream_terminal.zig` so `.tsp` invokes the existing unknown-APC callback with exactly the complete bytes after `tsp;`, rather than consuming them. Invoke the callback directly from the recognized TSP builder, whose per-APC 262,144-byte limit applies, rather than routing through/truncating at `unknown_max_bytes`; larger TSP messages remain TSP-level multipart APCs. The daemon passes the payload directly to `TspSession.handleApcPayload` and must not prepend `tsp;` again.
- Add deferred libghostty-vt clipboard read **and write** APIs in patched `include/ghostty/vt/terminal.h`, terminal implementation, C bridge, and `src/lib_vt.zig`:
  - deferred callbacks receive a terminal-generated token and borrowed fields, which the daemon copies during the callback;
  - the parser returns immediately while the terminal retains only its own reply state;
  - `ghostty_terminal_clipboard_read_complete(...)` and `ghostty_terminal_clipboard_write_complete(...)` complete later on the terminal owner queue and return `GHOSTTY_NO_VALUE` for invalidated tokens;
  - reset/free invalidates pending tokens, and the terminal caps pending requests so an unresponsive GUI cannot grow state without bound.
- Leave existing synchronous APIs intact for other embedders. `cterm-mux` uses deferred options, denies immediately while detached, and completes denial for outstanding requests on detach, displacement, or pane exit. No parser queue waits for GUI/modal/SSH latency.
#### Checkpoint formatting and ordered clear

- In patched `include/ghostty/vt/formatter.h`, `src/terminal/c/formatter.zig`, `src/terminal/formatter.zig`, and `src/lib_vt.zig`, add/export only the daemon-facing `ghostty_formatter_terminal_checkpoint_new(...)`. Its formatter internally selects primary and alternate screens without mutating authority, emits palette/default/effective colors and global non-switch modes once, includes all retained primary history plus each screen's current/saved cursor state, and synthesizes the reachable exact 47/1047/1049 bits and active buffer. It never invents 1049 saved-cursor state; if the final switch perturbs a cursor, it reapplies that screen's state. It streams synchronously through `GhosttyWriter`, whose daemon sink stores wire-sized chunks in the unlinked checkpoint spool rather than a socket callback.
- Add/export `ghostty_terminal_clear_screen(...)` for authority and `ghostty_surface_external_clear(...)` for mirror, both matching `Termio.clearScreen`: alternate no-op; optional primary history clear; non-prompt erase above cursor; prompt full clear with form-feed written only by daemon. `paneClearApplied` orders mirror mutation before later output; clear does not rebuild screens/TSP.
- Add/export narrow `ghostty_terminal_set_focus(...)` and `ghostty_terminal_set_visibility(...)` helpers that consult authoritative modes and emit focus/mode-2033 reports through the registered PTY-write callback.
- Add focused Zig tests for: complete retained checkpoint bytes fed into a second terminal followed by matching 47/1047/1049 exits, comparing both screens, current/saved cursors, modes, and palette; synchronous prefix-free TSP unknown-APC handling before the next DA1 PTY write; and deferred clipboard read/write invalidation. External-surface/report/clear behavior stays in targeted manual acceptance because a full embedded runtime test would add disproportionate harness.

### Modified: `Scripts/build-ghostty.sh`

- Keep the pinned commit, dependency preparation, caches, patch application, and current GhosttyKit build.
- Run a second universal XCFramework build with `-Demit-lib-vt=true -Demit-xcframework=true` and the same target/optimization/cache settings.
- Install `zig-out/lib/ghostty-vt.xcframework` as generated `Vendor/ghostty/macos/GhosttyVt.xcframework` next to GhosttyKit. Fail if either expected framework is absent.

### Modified: `cterm.xcodeproj/project.pbxproj`

- Add a Swift 6 command-line target/product `cterm-mux` with the app deployment target and `SWIFT_DEFAULT_ACTOR_ISOLATION = nonisolated` (unlike the app target's MainActor default).
- Compile daemon sources, `cterm/Mux/MuxTerminalProfile.swift`, shared mux types, `cterm/Tsp/TspWire.swift`, `TspDocument.swift`, `TspSession.swift`, `MuxProcess.c`, and `ctermMux/MuxWorkspaceTransaction.swift`; use `ctermMux/ctermMux-Bridging-Header.h`; link Foundation and `GhosttyVt.xcframework`.
- Compile `MuxTerminalProfile.swift`, `MuxProtocol.swift`, `MuxClient.swift`, and `MuxProcess.c` into the app with `cterm/cterm-Bridging-Header.h`; link ServiceManagement in the app target.
- Add an app dependency on `cterm-mux` and a **Code Sign On Copy** phase with destination **Executables**, producing the self-contained `cterm.app/Contents/MacOS/cterm-mux` used by the LaunchAgent.
- Add `cterm/Resources/com.cmlad.cterm.mux.plist` to a Copy Files phase whose wrapper subpath is `Contents/Library/LaunchAgents`, not the Resources phase.
- Add `MuxProtocol.swift`, `MuxWorkspaceTransaction.swift`, and `ctermTests/MuxTests.swift` to tests; do not link GhosttyVt or compile daemon terminal/socket code into the app-hosted test bundle.
- Add `GhosttyVt.xcframework` only to the daemon. GhosttyKit remains app-only.

### Added: `cterm/Resources/com.cmlad.cterm.mux.plist`

- Define on-demand per-user job `com.cmlad.cterm.mux` with `BundleProgram = Contents/MacOS/cterm-mux`, arguments `cterm-mux serve --auto-started`, `AssociatedBundleIdentifiers = [com.cmlad.cterm]`, `ProcessType = Interactive`, `AbandonProcessGroup = true`, and `MaterializeDatalessFiles = true`.
- Omit `RunAtLoad`, `KeepAlive`, socket activation, and network listeners. `MuxClient` registers the bundled plist with `SMAppService` and explicitly kickstarts the job only after default-endpoint connect failure.

### Added: `cterm/Mux/MuxProtocol.swift`

- Define endpoint, limits, IDs, manifests, pane sizes/launches, complete process/effect/TSP envelopes, stable tags, and bounded errors as explicit `nonisolated` `Sendable` values.
- Add `MuxFrameEncoder`/incremental `MuxFrameDecoder`; each chunked raw transfer carries pane/request identity, transfer ID, monotonic offset, and final flag. Reject gaps, overlaps, duplicate finals, aggregate-limit overflow, and a new transfer while the same logical stream is unfinished before appending payload bytes.
- Represent bootstrap state in the owning client pane record with generation, transport-ended, applied-complete, and ready flags. A newer begin supersedes stale-generation callbacks; the server is the trusted ordered peer, so there is no separate defensive decoder/state-machine type.
- Keep pure `MuxPaneNode` replacing/removing helpers for app structural proposals. Equalization uses existing `PaneTree.equalizeAllPanes()`.

### Added: `ctermMux/MuxWorkspaceTransaction.swift`

- Move daemon-only manifest validation and `MuxWorkspaceTransaction` here: reject duplicate/dangling IDs, stage asynchronous launches, publish only after every login exec succeeds, and roll back/reap all staged children on failure.
- Compile this file into daemon and tests only; injected launch/status/rollback closures keep its rollback test independent of sockets, Ghostty, and real children.

### Added: `cterm/Mux/MuxTerminalProfile.swift`

- Define the existing cterm terminal identity/environment, RGB foreground/background/cursor, and 16 palette overrides once as Foundation-only values. `GhosttyRuntime` builds its current configuration arguments from these values; `MuxPane` seeds libghostty-vt defaults/overrides from the same values before the first PTY byte. Keep font, selection, and render-only settings in `GhosttyRuntime`; Ghostty supplies the unchanged remaining 256-color defaults.

### Added: `cterm/Mux/MuxProcess.h`

- `cterm_pty_spawn` accepting initial rows/columns/pixel `winsize` and returning PTY fd, pid, and a nonblocking close-on-exec status fd immediately after fork;
- resize, foreground pid, echo/termios, wait, and process-group termination helpers;
- `cterm_spawn_detached_mux(executablePath, socketPath)` for the unbundled development fallback.

Return errno-style failures and out parameters. Do not allocate C error strings or call Swift/Foundation after `fork`.

### Added: `cterm/Mux/MuxProcess.c`

- Before `forkpty`, resolve passwd username/home/shell, `.hushlogin`, argv, optional inherited process cwd, complete environment vector, and initial `winsize`; create a close-on-exec status pipe and pass size to `forkpty`.
- Return parent PTY/pid/status fd without waiting. A dispatch source reads status asynchronously: EOF means `/usr/bin/login` successfully exec'd; stage+errno means setup/exec failure.
- Post-fork child performs only async-signal-safe signal/mask reset, `chdir`, `write`/`close`, `execve`, and `_exit`; never `setenv`, lookup, allocation, Swift, or Foundation.
- Child attempts the inherited source cwd when present, then passwd home, then `/`. Initial windows therefore start in home. The prepared environment preserves inherited values while overriding `TERM=xterm-256color`, `COLORTERM=truecolor`, `TERM_PROGRAM=cterm`, and current daemon/app version.
- Match current login-shell behavior: `/usr/bin/login`, optional `-q`, `-flp`, username, then `/bin/bash --noprofile --norc -c "exec -l <shell>"`. No direct-command branch.
- Parent/status/PTY descriptors are nonblocking/close-on-exec. `cterm_spawn_detached_mux` uses `posix_spawn` with `cterm-mux serve --socket <default> --auto-started`, `/dev/null` standard streams, a new process group, close-on-exec defaults, and macOS responsibility disclaiming; bundled default startup does not use it.

### Added: `cterm/cterm-Bridging-Header.h`

- Import `MuxProcess.h` for the unbundled detached fallback.

### Added: `cterm/Mux/MuxClient.swift`

Add `@MainActor final class MuxClient`:

- States: disconnected, connecting, bootstrapping, attached(instance), displaced, failed.
- Nonblocking socket sources, incremental decoder, 16 MiB outbound queue (partially written frames counted), latest unsent layout update, expected daemon instance UUID, and client-generated attachment token. Set `SO_NOSIGPIPE`.
- `startDefaultDaemon()` runs off the main actor. For a packaged app, it verifies the helper and `Contents/Library/LaunchAgents/com.cmlad.cterm.mux.plist`, registers `SMAppService.agent(plistName:)` when needed, then invokes `/bin/launchctl kickstart gui/<uid>/com.cmlad.cterm.mux`. If kickstart exits nonzero while service status is enabled, unregister/register once and retry to refresh a moved or re-signed app's launch constraint; a disabled service or second failure is surfaced rather than silently creating a Dock-background process. When bundle artifacts are absent, call `cterm_spawn_detached_mux`. Coalesce simultaneous retries. Socket overrides never call either path.
- Retry default `ENOENT`/`ECONNREFUSED` only after startup; other connect failures and every override failure are terminal until the user retries.
- Read `serverHello` before authorization. On the same instance, ordinary reconnect sends `.resume(currentToken)`; invalid resume means displacement. On a different instance, mark old mirrors exited, generate a new token, and use `.newOrReplace` for the replacement daemon rather than interpreting token mismatch as displacement.
- Attach and structural handling create per-pane bootstrap records before delivery, ignore stale generations, and wait for `GHOSTTY_ACTION_EXTERNAL_INPUT_COMPLETE`, not transport end, before ready/input/mount.
- `detach(finalManifest:)`, coalesced layout update, structural commit, and chunked pane/TSP/clipboard methods. Outbound overflow closes the transport with an input-loss error; written input is never replayed.
- Stop on explicit/same-instance invalid-resume displacement. Rebuild only authoritative state after a different instance.
- Clipboard requests are copied to app-owned values, performed through existing GUI policy, and answered by request UUID. Pending requests are cancelled locally on disconnect; daemon completion handles denial/invalidation.

### Added: `ctermMux/ctermMux-Bridging-Header.h`

- Import `MuxProcess.h`.

### Added: `ctermMux/main.swift`

- Parse `serve`, optional `--socket`, and private `--auto-started`. Malformed arguments exit nonzero.
- Resolve endpoint through shared rules, capture version/environment values needed by future pane launches, and run `MuxServer`.
- Manual `serve` ignores `SIGHUP` before entering the run loop so a daemon intentionally started over SSH outlives that login session. Auto-started mode exits after a fixed startup timeout only if no handshake succeeds.
- Keep the live daemon self-contained: profile/protocol/TSP behavior is compiled in, and after startup it never reopens its executable, framework, plist, app `Info.plist`, or other bundle resources. Explicit stop cleans the socket and may terminate panes; daemon-stop survival is a non-goal.

### Added: `ctermMux/MuxServer.swift`

Add `final class MuxServer` with one serial dispatch queue as listener/client/workspace/terminal owner:

- Open and `flock` `<socket>.lock`, then validate/probe the endpoint and bind mode `0600`; lock/listener/accepted-client descriptors are close-on-exec so children cannot retain ownership.
- Own instance UUID, manifest, panes, active attachment token, per-client 8 MiB live-output queue, checkpoint-spool cursor, one-second retained-state timer, and idle timers. Accepted sockets use `SO_NOSIGPIPE`.
- `retainedBytes()` sums each pane's Ghostty resident+image fields and `TspSession.retainedMemoryBytes`. `rebalanceRetainedState(reserving:for:protection:)` sets `target = max(0, (256 MiB - reservedGrowth) / paneCount)`, sorts panes largest first, asks each pane above target to reclaim while total+reservation exceeds the pool, remeasures, and repeats until within budget or a full pass frees nothing. Protection applies only to the TSP operation currently seeking admission.
- Run balancing every second and synchronously before admitting TSP growth. If no terminal history or eligible settled TSP/blob state remains, return false so only the proposed TSP growth receives a protocol error; terminal parsing/live screens continue.
- After `clientHello` major validation, send `serverHello` before accepting attachment authorization. `.newOrReplace(token)` atomically installs the caller's already-known token before displacing the predecessor; `.resume(token)` succeeds only when instance and current token match. A same-instance stale resume is rejected without replacing the current client. The token is therefore effective even if the successful attach response is lost.
- On replacement, stop enqueueing old output. If no frame is partially written, discard its queued live data and best-effort flush `displaced`; otherwise close immediately rather than corrupt framing. Token rotation is the correctness mechanism when the terminal reason cannot be delivered.
- On detach, displacement, or transport loss, close client/spool sources, deny outstanding deferred GUI effects, mark every pane detached/hidden so authoritative TSP immediately acknowledges already-applied frames waiting on a render watermark, and retain panes/manifest.
- `applyStructuralCommit` uses asynchronous `MuxWorkspaceTransaction`. Existing panes keep draining while login status sources resolve. A staged pane whose login exec succeeds arms bounded PTY reads into unpublished state; if any launch fails, terminate/reap all staged panes and publish no events.
- Success atomically publishes the replacement manifest, sends `structuralResult`, bootstraps creates into off-tree mirrors through their checkpoint spools, and terminates/removes destroyed panes. AppKit applies the corresponding proposal only after result and create readiness.
- Attach captures/streams one pane at a time and sends `attachReady` after Ghostty-barrier ready acknowledgements.
- Apply `layoutUpdate` only when it references the current pane set, replacing stored layout without response. `detach(finalManifest)` applies the same update if still valid but always releases the client if a concurrent structural result made it stale. Visibility comes only from `paneVisibility`.
- Read/parse bounded PTY work inline; drive bounded socket and PTY queues with writable sources. The checkpoint spool feeds only as queue room opens. A partially written frame is completed or connection is closed, never replaced with a displacement frame.
- Route input/resize/focus/visibility/clear/TSP. Visibility updates both authoritative TSP and `ghostty_terminal_set_visibility`; focus uses the authoritative helper.
- Forward chunked deferred clipboard reads/writes and notifications only attached; link-click URLs remain GUI-local.
- Emit exit only after PTY EOF/final parse. Retain exited panes until the GUI removes them with a later structural commit.
- Exit after the fixed grace only when no panes/client remain after at least one attach.

### Added: `ctermMux/MuxPane.swift`

Add `final class MuxPane`, confined to the server queue:

- Own PTY/PID/status source, `GhosttyTerminal`, authoritative `TspSession`, seeded profile, geometry, retained title/OSC 7/progress/program status, title-owner PID, internal prompt state, current `MuxProcessMetadata`, bounded queues, deferred clipboard tokens, and bootstrap generation/deltas.
- Before arming reads, set `GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES` to 256 MiB, seed VT colors and initial VT/PTY/TSP geometry, and install callbacks for PTY writes, size, dark color scheme, device attributes, title/PWD/progress/program status, prompt/reset, deferred clipboard, notification, and prefix-correct TSP APC.
- `retainedMemoryUsage()` reads `GhosttyTerminalMemoryUsage` and adds both screen resident/image byte fields to `TspSession.retainedMemoryBytes`.
- `reclaimRetainedState(toward:protection:)` first sets a temporary terminal scrollback limit of `max(0, primaryResidentBytes - requestedReclaimBytes)`, remeasures, and halves that limit until the pane reaches target or zero; it then restores the normal 256 MiB ceiling. If more is needed, ask TSP to remove oldest eligible settled `main` children and unreferenced oldest blobs. Emit canonical `del` updates before returning. Never remove live-screen state, nodes/blob references protected by an unrendered producer frame, or the target/ancestor/blob set of a currently preflighted operation.
- Size returns current rows/columns/pixel cells. Device attributes match `StreamHandler`: `ESC[?62;22;52c` and `ESC[>1;10;0c`.
- Status-pipe and PTY sources remain asynchronous on the owner queue; no spawn wait blocks existing panes.
- `readReady()` parses a bounded chunk inline. Replies and mirror bytes retain parser order.
- Input writes once. Resize updates ioctl/VT/TSP then mirror; focus/visibility use authority helpers. Clear sends ordered external clear and writes form-feed only at a prompt.
- Deferred clipboard completion/denial stays on owner queue.
- On bootstrap and every 0.75 seconds while a client is attached, query foreground PID, `proc_pidpath` basename, `proc_pidinfo(PROC_PIDVNODEPATHINFO)` cwd, and PTY echo. Emit changed `MuxProcessMetadata`. This is remote-host state; the GUI performs no local proc lookup.
- On terminal-title callback, retain the current foreground PID as title owner. When a later metadata poll changes PID, clear retained title and send an ordered mirror-only empty OSC title, matching current title reset without writing the PTY. Split inheritance reads the latest process cwd, not OSC 7.

`beginBootstrap(generation:)`:

1. Register the bounded post-capture delta queue while PTY reading continues.
2. Create a close-on-exec mode-`0600` temporary file, immediately unlink it, and spool begin/reset/grid plus `ghostty_formatter_terminal_checkpoint_new` output in at-most-1-MiB transfer chunks. Formatting includes seeded/effective palette and global non-switch modes once, both selected screens with **all** currently retained primary history, exact saved/current cursor state, and the authority's actual active screen/47/1047/1049 bits.
3. Append retained title/OSC 7/progress/program-status sequences, replay-safe continuation, canonical TSP, complete process metadata, optional exit, and transport end to the same spool. Close it on disconnect or superseding generation; it is transport scratch, not persistent session state. A create/format/write/seek failure closes the partial spool and client with a bounded bootstrap error while leaving authoritative pane state untouched.
4. Re-arm PTY reads, then let `MuxServer` drain the spool into the bounded socket queue while subsequent ordered output accumulates in the delta queue.
5. Client enqueues the Ghostty barrier after transport end. Hold deltas/input until its main-thread completion sends pane-ready, then flush.

Unavailable continuation still uses `vt_write_until(...GROUND...)` to cut at the first exact safe boundary and starts a new barrier-delimited generation.

### Modified: `cterm/Tsp/TspWire.swift`

- Replace the 400 MB frame reassembly allowance with the 24 MiB encoded single-message cap for every verb, using overflow-safe `limit - currentCount` checks before append.
- Keep poisoned-chunk behavior so later chunks are discarded without retaining capacity and one bounded error is returned.
- Add helpers that split canonical `b` and large `f` bodies into valid existing TSP `c`/`m` chunks below the 1 MiB mux data-chunk size; Base64 splits occur on valid boundaries.

### Modified: `cterm/Tsp/TspDocument.swift`

- Change `applyFrame` to return `TspFrameApplyResult` with errors, the change in existing `totalEstimatedBytes` accounting, and an ordered canonical operation stream.
- Before each growing `add`, `set`, `text`, or `splice`, validate and calculate the delta, then call the authoritative session's capacity-reservation closure with the target, ancestor, and referenced-blob IDs protected until commit. Capacity rejection leaves that operation and existing state unchanged; non-growing delete/settle/focus/suspend operations remain available.
- Track the producer sequence that last mutated each retained node. Add `reclaimSettledMainChildren(bytes:acknowledgedThrough:excluding:)`, which removes oldest settled direct children only when all subtree mutations are producer-acknowledged and no protected node is in the subtree, then returns IDs/freed byte count for canonical `del` emission. A later frame may recreate an already-ordered evicted ID.
- `canonicalRestoreOps(now:)` emits parent-ordered creation/properties plus settled markers, suspension/resume, and focus using existing TSP operations. Partition restore into independently valid `f` messages below the 24 MiB single-message cap; rebuild accumulated long text with bounded splice operations rather than one oversized frame. For `ageStarts`, encode current elapsed age, including nested stat/tool/retry nodes. Omit transient reveal/scroll requests; do not create a second snapshot schema.

### Modified: `cterm/Tsp/TspSession.swift`

- Remove unconditional `@MainActor`; each instance is externally confined (GUI main actor or daemon server queue).
- Add roles:
  - authoritative: multipart input, hello/query state, validation, shared-pool admission/reclamation, daemon-host blob resolution, producer replies, interactions, applied-update emission, and acknowledgements;
  - mirror: trusted canonical update application, typed interaction forwarding, and rendered-surface watermarks; no producer parsing/replies/independent eviction.
- `TspAppliedUpdate` carries update sequence, surface ID and **incarnation** when applicable, optional producer frame sequence, transient-operation IDs when present, and an existing TSP verb/params/body chunk. Increment incarnation on every open so a close/reopen of the same surface ID cannot satisfy an old render watermark.
- Canonical live/restore delivery includes:
  - `q;hello` app/version/features state, applied by the mirror without replying;
  - retained blobs as bounded `b` chunks before frames that reference them;
  - complete open metadata for inline/screen surfaces;
  - document restore ops including settled/suspended state;
  - close/reset removals.
- In authoritative role, inspect accepted image/blob-reference operations, resolve a missing 64-hex blob from daemon-host `$TERN_BLOB_DIR` with bounded read/hash validation, and emit its canonical blob before the referencing frame. Apply the same path to blob queries. Mirror `blobData` reads only delivered bytes and never the GUI host's environment.
- Treat reveal/scroll as live one-shot operations: emit them to the visible mirror once, have `TspSurfaceView` report consumption in the incarnation watermark, and then clear authority retention. Hidden/detached occurrences are applied/acknowledged but not restored later.
- A pool-rejected growing operation emits the normal per-op TSP error, but later operations in the same frame still run and the accepted frame sequence is acknowledged under the usual visible/hidden watermark rule.
- Expose `retainedMemoryBytes`, `requestRetainedCapacity: (Int, TspReclaimProtection) -> Bool`, and `reclaimRetainedState(toward:protection:)`. `TspReclaimProtection` keys protected node IDs by surface and separately records blob IDs for the operation being admitted. Count document estimates plus decoded blob bytes. Before storing a blob or positive document delta, authority asks `MuxServer` to rebalance the **daemon-wide** pool; on failure, emit the TSP error and leave state unchanged. Mirror role trusts server updates and has no local pool.
- Reclamation visits largest documents first, uses `reclaimSettledMainChildren`, then removes blobs no longer referenced by retained nodes and the oldest standalone blobs. Never reclaim a node or referenced blob covered by an unrendered producer frame or current admission protection. Emit each canonical `del` before a later admitted growth update so the mirror observes the same order.
- Keep the existing 16 MiB single decoded-blob bound as a consequence of the separate 24 MiB encoded-message limit; remove `maxTotalBlobBytes` and its independent LRU loop.
- Track update watermarks per `(surfaceID, incarnation)`. Authority acknowledges a visible producer frame only when that incarnation's render watermark covers it; hidden/detached surfaces acknowledge after authoritative apply.
- Remove the GUI-only `synchronousHelloReply` shortcut and any `onGUIEffect` role callback. The authoritative path owns hello replies; terminal clipboard/notification effects belong to `MuxPane`, not TSP.
- On prompt/reset/exit, emit canonical removals, invalidate blob/reassembly/incarnation state, and preserve existing no-reply-after-exit behavior.

### Modified: `cterm/GhosttyBridge/GhosttyRuntime.swift`

- Build terminal identity and color configuration from `MuxTerminalProfile`.
- Remove `ghosttyTspSyncCallback`, GUI `tsp_sync_cb`, and raw producer TSP routing. Handle `GHOSTTY_ACTION_TSP_RESET` only as prompt/reset presentation for agent attention; it must never mutate the mirror `TspSession`, whose canonical daemon updates alone own TSP close/reset.
- Handle `GHOSTTY_ACTION_EXTERNAL_WRITE` by copying callback bytes once and forwarding through the owning surface to `MuxClient`.
- Handle `GHOSTTY_ACTION_EXTERNAL_RESIZE_REQUEST` and send pixel and point cell metrics to the daemon.
- Handle `GHOSTTY_ACTION_EXTERNAL_INPUT_COMPLETE` in callback order and route the generation to its surface's main-thread bootstrap completion.
- Keep mirror title/PWD/progress/program-status/bell presentation callbacks and clicked-link `open_url` handling; do not add duplicate metadata channels.
- Expose clipboard write/read-prompt and notification helpers to `MuxClient`, reusing current policy. Remove runtime-wide quit confirmation based on local Ghostty processes.

### Modified: `cterm/GhosttyBridge/GhosttySurfaceView.swift`

- Replace process-owning init with `init(runtime:muxClient:paneID:)`, selecting external backend and stable server pane ID.
- Construct mirror-role `TspSession`; remove `writePtyRaw`, raw APC authority, local TSP retention, and replies.
- Add bootstrap methods for reset, grid, checkpoint/TSP chunks, complete process metadata, exit, transport end, and `GHOSTTY_ACTION_EXTERNAL_INPUT_COMPLETE`. A newer generation supersedes stale callbacks; reject input until applied completion.
- Keep `isApplyingCheckpoint` through completion. Presentation callbacks update attention state but post/withdraw no notifications during replay. Prompt/reset presentation never mutates mirror TSP.
- Route external-write bytes exactly once.
- Local layout updates renderer size; only ordered daemon resize changes terminal grid. `paneClearApplied` uses PTY-silent external clear.
- Apply daemon foreground PID, executable basename, process cwd, and echo directly to `executableName`, `workingDirectory`, and title refresh. Enable Secure Keyboard Entry only when this mirror is attached, ready, focused, not exited, and authoritative echo is off; disable it on blur/disconnect/bootstrap/exit. Remove local `titleOwnerPid`/`refreshForegroundProcess`; daemon sends title reset. OSC 7 may update presentation between polls, but process metadata restores foreground cwd.
- Track `hasExited`; `needsConfirmQuit` is `!hasExited && ghostty_surface_needs_confirm_quit(...)`. `applyExit` marks it and calls `owner.surfaceProcessDidExit` without a new Ghostty C API.
- `shutdown()` frees only mirror/TSP presentation. Explicit close belongs to a structural commit.

### Modified: `cterm/PaneTree.swift`

- Add `muxNode(paneID:)` export and `init(muxNode:leaf:)` reconstruction using ordered children, axes, and normalized divider fractions. Apply restored fractions after nonzero layout.
- Extend `TerminalSplitView.mouseDown(with:)`: capture divider positions, call `super.mouseDown(with:)` so AppKit owns its native tracking loop, then invoke `onDividerTrackingEnded` once if a divider moved. `PaneTree` forwards one manifest-dirty callback. Do not rely on a later `mouseUp`, which native tracking consumes.
- Keep AppKit node/controller classes non-Codable and retain existing focus/zoom/dimming/divider mechanics.

### Modified: `cterm/TerminalWindowController.swift`

- Add stable IDs to `TerminalWindowController` and `TerminalTab`; change `TerminalTab.init(surface:)` to accept its tab ID and reconstructed `PaneTree`, and add mux client, readiness, and pending-mutation state.
- Replace the process-owning convenience initializer with one for `MuxWindowManifest` plus a pane factory; add `manifest()` export.
- Refactor `addNewTab()`, `splitFocusedPane(axis:)`, `closeFocusedPane(_:)`/`removeSurface(_:)`, `closeTab(at:)`, and `windowShouldClose(_:)` into proposal → daemon commit → bootstrap if created → local finalization. Split launch deliberately requests the source pane's daemon-reported process cwd.
- `windowShouldClose(_:)` returns false, uses mirror `needsConfirmQuit`, submits destruction, and closes only after authoritative success.
- `renameTab(_:)`, `equalizePanes(_:)`, and same-window `moveTab(from:to:)` apply locally and enqueue a coalesced layout projection.
- `selectTab(at:)`, focus/zoom callbacks, `windowDidResize(_:)`, and post-`super.mouseDown` divider fractions likewise publish coalesced layout.
- On exit, update local state and ask `AppDelegate` to schedule no-confirm destruction after final output.
- Attention callbacks suppress notification transitions during checkpoint replay.
- Remove `titleRefreshTimer`/`refreshTabTitlesFromForegroundProcesses` and local proc polling; daemon metadata events update titles. Keep proposal/apply helpers needed for daemon-confirmed pane/topology changes and separate mirror detach from destruction.

### Modified: `cterm/AppDelegate.swift`

- Own `MuxClient`, authoritative manifest, pane registry, one pending structural commit, collected child-exit pane IDs, and one latest layout projection.
- `applicationDidFinishLaunching(_:)` starts endpoint connection and creates no windows until bootstrap. Empty attach and `newWindow(_:)` submit an initial/new-window commit; nonempty attach reconstructs controllers/mirrors and shows windows only after `attachReady`.
- Replace direct `finishTabDrag(from:tabIndex:screenPoint:detached:)` mutations with one workspace structural commit; finalize source/destination/new-window changes only after success/readiness.
- Route pane/bootstrap/live/TSP/process/clipboard/notification events by pane ID. After attach, collect every already-exited pane and submit one destroy commit for all.
- Layout-only changes replace the latest unsent projection. A structural commit supersedes pending layout; while one is pending, accumulate exits and old-pane projections. After result, recompute and submit one follow-up destroy for all still-present exited panes, then one current layout projection. Concurrent exits cannot be stranded.
- Ordinary disconnect disables structural mutation and reconnects. Displacement stops reconnecting; a different instance discards old mirrors and rebuilds returned state.
- `applicationShouldTerminate` returns `.terminateLater`, stops mutation, waits only a short fixed deadline for an already-sent structural result, sends `detach(finalManifest:)`, waits for flush/deadline, then performs local teardown. Lost transport proceeds without claiming acceptance.
- Remove the quit-terminates-processes warning; preserve menus, drag UX, URL policy, notifications, and attention behavior.

### Modified: `cterm/Tsp/TspSurfaceView.swift`

- Continue resolving images through mirror `session.blobData`, containing only daemon-delivered blobs.
- After applying live reveal/scroll in `renderNow`, consume it once and report its update sequence with current incarnation.
- Change `didDrawFrame` to report `(surfaceID, incarnation, highestAppliedSequence)` so a reused surface ID cannot acknowledge old frames.

### Modified: `ctermTests/PaneTreeTests.swift`

- Add one nested export/reconstruct test for stable pane order, axes, and non-default divider fractions.

### Modified: `ctermTests/TspTests.swift`

- Update direct `applyFrame` assertions for `TspFrameApplyResult` and sessions for explicit authority role; remove compatibility overloads.
- Delete the obsolete GUI synchronous-hello test; prefix-free TSP-before-DA1 ordering is covered in the patched Zig parser test.
- Keep focused cases for canonical program/open/settled/suspended/direct-cached-blob restore; retained-byte deltas; acknowledged settled reclaim plus current-operation/unrendered-frame protection; shared-pool admission rejection with no mutation; canonical eviction-before-growth convergence; elapsed ages; no transient restore and one-shot consumption; incarnation watermarks; bounded single-message/blob rejection; reset/exit cleanup.
- Keep existing recording/render tests; no generic AppKit permutations.

### Modified: `ctermTests/AgentAttentionTests.swift`

- Construct explicit authoritative TSP role in the prompt-enrichment fixture. Keep existing assertions; checkpoint notification suppression remains a manual reattach acceptance check.

### Added: `ctermTests/MuxTests.swift`

- Incremental frame decoding, chunk ordering, and oversized rejection before allocation.
- Asynchronous second-spawn failure rolls back the first staged child and leaves the old manifest unchanged.

### Modified: `README.md`

- Document the embedded daemon, generated GhosttyVt framework, per-user LaunchAgent/default launch and development fallback, shared 256 MiB retained-state policy, detach/destructive close, sole client, in-memory boundary, and socket override.
- Document remote macOS through a private local directory: `dir="$(mktemp -d)" && chmod 700 "$dir"`, remote `cterm-mux serve`, `ssh -NT -L "$dir/mux.sock":<remote-socket> user@tailscale-host`, then `open -n ... --args --mux-socket "$dir/mux.sock"`.
- State that cterm does not manage SSH, credentials, remote installation, reboot persistence, or remote reopening.

## End-to-end flows

### Startup and endpoint ownership

1. `AppDelegate` resolves the selected Unix endpoint and connects.
2. A default-local `ENOENT`/`ECONNREFUSED` asks `MuxClient.startDefaultDaemon()`: packaged cterm registers/kickstarts `com.cmlad.cterm.mux`; an unbundled build detached-spawns the helper. Override endpoints never auto-start.
3. The daemon locks, safely probes/binds mode `0600`, and the client retries. A disabled/failed packaged LaunchAgent is reported; it does not fall back to an app-owned background process.
4. Client sends protocol major; server returns instance UUID before authorization. Same-instance transport recovery uses the already-known resume token. New GUI/different instance generates a replacement token before requesting attach.
5. Server commits a replacement token before displacement. Missing response/EOF therefore cannot make that replacement reconnect tokenless or let a stale client steal back.
6. Empty daemon accepts an initial atomic commit; existing daemon returns manifest and starts pane bootstrap.

### Spawn and structural commit

1. Controller/AppDelegate build a complete proposal without local mutation.
2. Server validates post-commit pane references and starts every `cterm_pty_spawn`; status pipes and existing PTYs remain independently serviced.
3. Exec-status EOF is required for staged success. Any setup/exec failure kills/reaps every staged child, publishes no events, and returns unchanged manifest.
4. Success publishes manifest, returns result, and bootstraps creates off-tree; AppKit finalizes only after Ghostty applied-completion. Removed panes terminate after commit publication.
5. Child exits arriving during a pending commit accumulate into one recomputed follow-up destroy commit.

### Output, input, and ordering

1. Owner queue drains a bounded PTY chunk and parses it synchronously into authoritative VT/TSP.
2. Parser/device/TSP replies enter bounded nonblocking PTY queue; raw display bytes enter bounded live/bootstrap-delta output only after authority.
3. Mirror parses display bytes under checkpoint/live policy with every generated terminal report gated.
4. Ghostty-encoded user input returns as external-write and is queued/written once. Resize/focus/visibility/clear are typed operations; authority mutates/replies first and sends ordered mirror mutation.
5. Process status waits for PTY EOF/final parse; exit follows all final display/TSP bytes and GUI schedules layout destruction.
6. Socket queue overflow disconnects the GUI, bootstrap-delta overflow restarts ordinary attach, and PTY-reply overflow terminates that pane; PTYs otherwise keep draining and retained history is not carrier-truncated.

### Attach/resynchronization

1. Client registers mirrors off-tree with input disabled.
2. Each pane receives reset, authoritative grid, global terminal state/palette, both screens plus all primary history surviving shared-pool pruning with exact active switch-mode semantics, retained presentation prefix, continuation, canonical TSP, process state/exit, then transport end.
3. Client enqueues Ghostty barrier after all terminal chunks. The same mailbox processes reset/grid/bytes/barrier, and the main-thread completion action follows their presentation actions.
4. Only completion clears checkpoint mode and sends pane-ready. Server flushes held deltas; `attachReady` shows/enables windows after all panes.
5. Later alternate-screen exit bytes reproduce authority because global mode output excluded switch modes and replay used the authority's actual 47/1047/1049 state rather than unconditional 1049.
6. Unavailable continuation withholds through the first exact ground boundary, then sends a new barrier-delimited generation and resumes after that offset.

### Shared retained-state pool

1. The one-second pass sums Ghostty resident/image bytes and decoded TSP documents/blobs for every pane.
2. Above 256 MiB, the server orders panes largest-first and repeatedly asks each oversized pane to approach equal share.
3. A pane temporarily lowers its Ghostty scrollback ceiling and restores 256 MiB after old pages are reclaimed, then evicts acknowledged settled TSP children and eligible blobs, emitting canonical deletes if attached.
4. TSP growth invokes the same balancing synchronously before mutation. It is rejected only when the pool is still exhausted and a full pass found no eligible terminal history or settled/acknowledged TSP state; live screen and unacknowledged state are retained.

### Clipboard, links, and notifications

1. Terminal clipboard read/write creates daemon deferred state; parser returns immediately.
2. Attached GUI performs policy/prompt and exchanges bounded chunks. Detach/displacement/exit denies or invalidates pending tokens; borrowed callback context never escapes.
3. Notifications are forwarded only live/attached. Clicked links remain local mirror actions through existing URL policy.

### TSP

1. Prefix-free payload reaches authority once; multipart reassembly is bounded before admission.
2. Authority computes retained growth and asks the daemon-wide pool to reserve it. Any reclaiming canonical `del` update precedes admitted growth; if no eligible state remains, the operation receives an error without mutation.
3. Authority resolves direct/query blobs on the daemon host, writes replies only to the PTY, and emits canonical updates. Mirror applies them without replying/evicting; restore recomputes ages and omits reveal/scroll.
4. Visible ack waits for matching `(surfaceID, incarnation, sequence)` render watermark; hidden/detached ack follows authoritative apply, and only acknowledged settled state becomes reclaimable.

### Termination

1. Explicit pane/tab/window close waits for accepted destruction before AppKit removal.
2. Quit sends `detach(finalManifest)` after a bounded pending-commit wait and frees only mirrors; crash/lost transport needs no message.
3. Daemon retains PTYs/layout until explicit closes remove final pane, then idle exit permits next bundled daemon version.

## Implementation order

1. Patch Ghostty for prefix-correct TSP, complete checkpoint state/screen formatting, ordered external barriers/clear, deferred clipboard, authoritative focus/visibility responders, and external backend/reply/resize gates; update dual-framework build.
2. Implement shared framing/data values, per-pane bootstrap generation flags, endpoint safety, daemon-only manifest transaction, and focused pure tests.
3. Add the C spawn/exec-status boundary, packaged LaunchAgent registration/kickstart, and unbundled detached fallback.
4. Implement daemon pane/server ownership, checkpoint spooling, bounded queues, and shared 256 MiB reclamation.
5. Split TSP authority/mirror roles, pool admission/reclamation, and canonical/blob replay.
6. Add app client and convert Ghostty surfaces to external mirrors.
7. Add PaneTree projection/hooks and convert window/app structural lifecycle, drag, rename, equalize, and quit.
8. Run focused tests and packaged local/SSH acceptance; update README.

## Testing and validation

### Automated

1. `Scripts/build-ghostty.sh`
2. `xcodebuild -project cterm.xcodeproj -scheme cterm -configuration Debug -derivedDataPath .build/DerivedData build`
3. `xcodebuild -project cterm.xcodeproj -scheme cterm -configuration Debug -derivedDataPath .build/DerivedData -only-testing:ctermTests/MuxTests -only-testing:ctermTests/PaneTreeTests -only-testing:ctermTests/TspTests -only-testing:ctermTests/AgentAttentionTests test`
4. Run only patched Ghostty checkpoint-formatter, TSP-before-DA1, and deferred-clipboard test filters in the pinned checkout.

### Manual acceptance

- From a packaged app, trigger first startup, approve the background item if macOS requires it, and confirm `com.cmlad.cterm.mux` is launchd-parented. Quit/relaunch and replace the GUI around a live shell/long command; confirm PID/workspace continuity, cterm is not left as “Running in Background” in the Dock, and child shells retain expected cterm TCC access. Repeat an unbundled build to exercise detached/disclaimed fallback.
- Reattach in primary and alternate screens under 47, 1047, and 1049, including split UTF-8/escape continuation; feed the matching later exit and confirm primary content/cursor, terminal modes, palette, and every retained history row.
- Fill several panes with unequal terminal scrollback and TSP documents until accounting crosses 256 MiB. Confirm largest-first pruning approaches equal share at Ghostty page granularity, the normal per-terminal ceiling returns to 256 MiB, settled acknowledged TSP/blobs emit deletes, and live screens/unrendered TSP remain. With no reclaimable state, confirm only new TSP growth receives an error.
- Test busy output over constrained SSH and forced socket stalls. Confirm every shared-pool-retained chunk is sent without an SSH/attach cap, spool/socket/delta queues stay bounded, partially written accounting is correct, no SIGPIPE/PTY-read starvation occurs, and delta overflow restarts from a fresh checkpoint without truncating authority.
- Exercise initial/changed geometry, XTWINOPS/in-band size, exact DA1/DA2, dark color-scheme response, mode-2033 visibility, focus, backing-scale resize, linefeed input, clear at/non-prompt, secure input, clipboard read/write, notification, OSC 8 click, and TSP; confirm one PTY responder and no checkpoint side effects.
- Reattach a pane with waiting/progress/program-status history and confirm its tab/pane attention state is restored without posting a new desktop notification; verify prompt-start/full-reset and process exit still clear/update attention normally.
- Without OSC 7, change the foreground shell/process directory and executable locally and over the SSH-forwarded endpoint; confirm remote basename/cwd titles, initial home launch, and deliberate split inheritance from the source process cwd.
- Detach with a pending clipboard prompt; confirm parser keeps draining and request is denied/invalidated. Repeat with pane exit.
- Start two GUIs, stall the old client's reads until its queue/partial write prevents a displacement frame, attach the new client, and confirm the old client cannot reconnect/steal back.
- Race first launches and stale endpoints; confirm one launchd/default owner, non-sockets are preserved/rejected, and shell children cannot retain listener/lock descriptors.
- Force the second staged spawn to fail; confirm first staged child is reaped and old manifest remains.
- Through private-directory OpenSSH Unix forwarding to another Mac/Tailscale host, repeat process/TSP/app-replacement and complete-retained-checkpoint checks; confirm override never starts a local daemon.
- Explicitly close pane/tab/final window and confirm destruction only after accepted commit and eventual idle daemon exit.

## Assumptions and risks

### Assumptions

- SSH Unix-socket forwarding over ordinary OpenSSH, including to a Tailscale address or Tailscale SSH host, is the complete first-release remote transport.
- Remote hosts are Macs for this release.
- The bundled helper and LaunchAgent retain cterm's application responsibility/TCC identity; the detached responsibility-disclaimed path is only the documented development/custom-launch fallback.
- The 256 MiB retained pool, 24 MiB single TSP message limit, and socket/PTY queue limits are fixed product constants, not preferences.

### Risks / validation gates

- Missing a Ghostty producer/responder can create duplicate replies or grid divergence; exact DA/size/visibility/focus tests and manual validation gate release.
- Checkpoint formatting must preserve effective palette, complete retained history, screen-mode bits, cursor/save semantics, and later 47/1047/1049 exits; validate against real full-screen apps.
- Applied-completion depends on the external barrier traversing termio → surface mailbox → embedded callback after earlier presentation messages; the manual quiet/busy attach checks must verify no pane mounts or accepts input before that callback.
- Deferred clipboard state must invalidate safely on reset/free/disconnect without retaining borrowed data or bypassing queue bounds.
- Shared-pool accounting is logical Ghostty resident/image plus decoded TSP bytes, not process RSS; macOS may reclaim freed physical pages lazily. Release gates are correct accounting, convergence to 256 MiB whenever eligible state exists, and TSP-growth rejection when only non-evictable live/unacknowledged state keeps the pool exhausted.
- TSP restore must include program/blob/surface/settled/suspended state and elapsed ages, omit transient reveal/scroll, and preserve watermark protection plus eviction-before-growth order.
- LaunchAgent registration/kickstart, Dock background status, TCC inheritance, and replacement reattach must be validated from a signed packaged app; failure blocks the bundled lifecycle rather than silently changing ownership.
- Shared values/authority must stay `Sendable` and queue-confined under daemon nonisolated default; GUI mirrors remain main-actor-only.
- Protocol v1 must remain speakable while any v1 daemon owns panes; a later major needs an access path to live v1 panes.
