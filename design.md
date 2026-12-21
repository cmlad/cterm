# Multi-Client Session Attachment Design

## 1. Problem, Goals, and Non-Goals

### Problem
Today `cterm-mux` supports multiple concurrent CLI/agent **control** connections, but enforces a strict **single GUI viewer** (`MuxServer.client: Client?`). Whenever a second GUI client attaches to the same `cterm-mux` instance — for example, opening a Mac session from iOS (`ctermIOS`), connecting from a second Mac over SSH or `cterm-net`, or attaching a second viewer to a shared Linux host — the daemon displaces the existing viewer with `.displaced`. Users cannot view or interact with the same pane, tab, or window from multiple clients at once.

### Goals
1. **Simultaneous multi-client attachment:** Multiple GUI clients (macOS local, macOS remote via SSH/`cterm-net`, iOS via `cterm-net`) attach to the same `cterm-mux` daemon concurrently without displacing one another.
2. **Real-time shared updates:** Every attached GUI client sees live updates to shared panes, tabs, and windows:
   - Terminal output (`paneDisplayLive`), terminal clears (`paneClearApplied`), process metadata, exit status, and TSP updates (`tspApplied`).
   - Interactive input (`paneInput`) and TSP interactions (`tspInteraction`) from any attached client take effect in the shared PTY/TSP session and reflect live on all other attached clients.
   - Structural and shared layout changes (new/closed/split panes, new/closed/reordered/renamed tabs, cross-window tab moves, split ratios, window creation/removal) from any GUI or control client converge live across all attached GUI clients.
3. **Independent client navigation:** Each attached client preserves its own local viewport navigation (active window, selected tab, focused pane, and window screen frame) unless its selected tab/pane is removed or a control client explicitly requests focus.
4. **Socket backpressure isolation:** One slow, stalled, or disconnecting client (e.g., iOS over a cellular relay) never blocks socket I/O, corrupts state, or disconnects other attached clients.
5. **Backward compatibility:** Protocol major version remains `1`. Mixed-version deployments (new client with un-restarted old daemon, or legacy client with new daemon) degrade cleanly to existing single-client displacement semantics.

### Explicit Non-Goals
- **Per-client scoped attachment / partial-manifest filtering:** GUI clients continue to attach at the workspace level and receive the workspace manifest (iOS already displays a single selected tab/pane locally while tracking the workspace manifest).
- **Per-client virtual PTY sizing / independent reflow:** A POSIX PTY (`TIOCSWINSZ`) and `MuxPane`'s authoritative `GhosttyTerminal` have one `(rows, columns)` geometry.
- **Same-app duplicate remote windows, presence UI, or collaborative primitives:** No duplicate remote sessions within one `cTerm.app` instance, no viewer badges/cursors/permissions, and no live syncing of unsent local TSP composer drafts.
- **New transport or network layers:** Local Unix sockets, SSH `cterm-mux proxy`, and `cterm-net serve` already multiplex concurrent independent connections to `MuxServer`.
- **User-configurable resize policies:** Ship one deterministic resize ownership model with no extra settings.

---

## 2. Recommended Approach & Component Interaction

`cterm-mux` already has most of the machinery required for multi-client sessions:
- `MuxServer.Client` already isolates per-client outbound queues, `MuxLiveTransferBudget` backpressure, `CheckpointSpool` state, and bootstrap event buffering.
- `MuxServer` already manages concurrent `controlClients` with `paneSubscribers` fan-out.
- Both macOS (`MuxWorkspaceSession.applyWorkspaceSync`) and iOS (`IosWorkspaceSession.reconcileWorkspace`) already converge unsolicited workspace updates via `MuxMessage.workspaceSync` and use `manifestRevision` / `baseRevision` optimistic concurrency.
- Ghostty's external mirror backend (`ghostty_surface_external_resize`) applies daemon-authoritative grids without emitting a resize-request echo back to the daemon.

The smallest clean design promotes `MuxServer`'s singular `client: Client?` to a set of attached GUI clients (`guiClients`) and enforces six explicit invariants across the daemon and client boundaries:

```
  Client A (macOS local)          Client B (iOS / remote Mac)        CLI / Agent
         │                                    │                           │
         │ Unix socket                        │ cterm-net / SSH           │ Unix socket
         ▼                                    ▼                           ▼
  ┌──────────────────────────────────────────────────────────────────────────────┐
  │                            cterm-mux (MuxServer)                             │
  │                                                                              │
  │  guiClients: [ObjectIdentifier: Client]   controlClients: [...]              │
  │   - per-client queues, activeSpool (sole bootstrap ACK authority),           │
  │     focusedPanes, visiblePanes, desiredPaneSizes                             │
  │                                                                              │
  │  Shared State & Arbitration Invariants:                                      │
  │   1. Single revision contract for all shared workspace writes                │
  │   2. Smallest-visible per-pane sizing -> broadcast paneResizeApplied         │
  │   3. Aggregated focus & visibility (logical OR across guiClients)            │
  │   4. Single-target OSC 52 clipboard routing (eligible focused/visible viewer)│
  │   5. Single monotonic TSP producer watermark; transient reveal/scroll hints  │
  │   6. Fan-out of display/TSP/clear/metadata/exit/notif/resync to guiClients   │
  │                                                                              │
  │  Authoritative State: manifest + manifestRevision, panes: [MuxPaneID:MuxPane]│
  └──────────────────────────────────────────────────────────────────────────────┘
```

### Core Flows & Invariants

1. **Attachment, Reconnect, and Legacy Displacement Lifecycle:**
   - Clients and daemon negotiate `MuxCapability.multiClient` in `clientHello` / `serverHello` (protocol major `1`).
   - **Normal multi-client attach:** A `multiClient` GUI client connecting with `.attach(kind: .newOrReplace, token:)` is added to `guiClients` without displacing existing `multiClient` viewers, and its `token` is recorded in an in-memory, process-lifetime set of accepted multi-client tokens (not persisted; removed on explicit `.detach`).
   - **Reconnect / resume after socket loss:** Clients (notably iOS returning from background) close their socket without sending `.detach` and reconnect to the same daemon instance with `.attach(kind: .resume, token:)`. If `token` is in the accepted set, `MuxServer` accepts the resume — replacing any still-open stale socket holding the same `token` — and re-bootstraps the client's mirrors.
   - **Legacy takeover, resume & detach:** If either the incoming client or an existing attached GUI client lacks `multiClient`, `MuxServer` falls back to single-client semantics: any live displaced clients receive `.displaced`, and the accepted multi-client token set is cleared. Any backgrounded client that missed `.displaced` and later attempts `.resume` with a pre-takeover token is rejected with `attachRejected(code: "displaced")`, forcing an explicit user reattach (`.newOrReplace`). While a legacy client is the sole attached viewer, its own `.resume(token)` (matching the active legacy token) and `.detach(finalManifest)` preserve existing single-client behavior unchanged.

2. **Single Acknowledged Commit Contract for All Shared Workspace Writes:**
   - **One acknowledged write path:** Route all shared workspace mutations — both structural changes (create/close/split pane, create/close/move tab, create/close window) and discrete shared layout edits (tab rename, tab reorder, settled split-divider ratio) — through the existing acknowledged `structuralCommit` / `structuralResult` path (with empty `launches` and `destroy` for non-structural edits). Continuous gestures (e.g., split-divider dragging) coalesce locally so at most one shared commit is in flight per client. Every shared write therefore has an explicit outcome (accepted with new `manifestRevision`, rebased/retried, or visibly rejected) — never silently dropped.
   - **Publication & surviving viewers:** On commit acceptance, `MuxServer` increments `manifestRevision`, sends `.structuralResult(..., revision)` to the originator (if still connected), and broadcasts `.workspaceSync(manifest, revision, requestFocus: nil)` to all other attached GUI clients — including when the originator disconnected while pane launch was in flight (surviving viewers converge via `workspaceSync` instead of being disconnected). Newly created panes are queued for bootstrap on all attached GUI clients *after* `workspaceSync` is enqueued; destroyed panes retire across all clients.
   - **Bounded retry for `staleManifest` and `commitBusy`:** Because a failed competing launch returns an error only to its originator and emits no `workspaceSync`, a losing client receiving `commitBusy` must not wait indefinitely for `workspaceSync`; it retries `staleManifest` and `commitBusy` with a short bounded timer/backoff (or immediately if `workspaceSync` arrives first), recomputing against the latest authoritative manifest.
   - **Client-local fields across all write paths:** `activeWindowID`, `selectedTabID`, `focusedPaneID`, window `frame` (and `zoomedPaneID` if client-local) are treated as client-local across every write path (including `structuralCommit` and `workspaceSync`): receivers preserve their local navigation unless `requestFocus == true` or the target tab/pane was removed. `layoutUpdate` and `.detach` never overwrite shared workspace state in multi-client mode (they remain solo-client local persistence only).
   - **Remote single-window projection boundary (`isSingleWindow`):** On macOS remote sessions, flattening multiple host windows into one display window is strictly a local view projection across **every** write path (`attach`, `layoutUpdate`, `structuralCommit`, and `detach`). Shared commits map back to the authoritative `windowID` / `tabID` in `muxClient.manifest` so a remote Mac never collapses a host Mac's multi-window layout.

3. **Workspace-Level Mirror Preservation Across Cross-Window Tab Moves:**
   - When `workspaceSync` moves a live tab/pane from Window A to Window B (without creating or destroying the pane), macOS must reconcile existing `GhosttySurfaceView` mirrors at the **workspace** level (by `MuxPaneID`) rather than per window — detaching the live surface from Window A and adopting it into Window B without shutting it down. Otherwise, Window A would destroy the mirror and Window B would instantiate an empty mirror that never receives a bootstrap.
   - The daemon guarantees `workspaceSync` is always enqueued ahead of any bootstrap frames for newly created panes on the same stream.

4. **Smallest-Visible Per-Pane Resize Arbitration & Fresh Attach Sync:**
   - **Fresh state on every attach/resume:** Because reused macOS mirrors (`canReuseMirrors`) deduplicate `focus`/`visibility` locally and do not re-emit `external_resize_request` without a layout change, every client connection must cache and publish fresh `paneVisibility`, `paneFocus`, and locally measured `paneResize` on attach/resume. On iOS, measure the active pane's viewport and report its visibility and size before presenting the terminal — and wait for that active pane's effective grid rather than waiting for every background pane's `attachReady` — so the first rendered iOS frame is never clipped to a Mac-sized checkpoint.
   - **Effective grid computation:** `MuxServer` records `desiredPaneSizes[paneID]` on `paneResize` even if `visiblePanes` does not yet contain `paneID` (clients may emit resize before visibility). Whenever `desiredPaneSizes[paneID]` changes, a client toggles `paneVisibility(paneID, ...)`, or a client disconnects, `MuxServer` recomputes across all attached `guiClients` with `visiblePanes.contains(paneID)` that have reported a size:
     - Shared dimensions: `rows = min(desired.rows)`, `columns = min(desired.columns)`.
     - If no attached client currently displays the pane, the pane retains its last grid size.
     - Whenever `(rows, columns)` changes, `MuxServer` calls `pane.resize(effectiveSize)` and broadcasts `paneResizeApplied(paneID, effectiveSize)` to **all** attached GUI clients.
   - **Shared `(rows, cols)` vs. local display cell metrics:** Separate authoritative `(rows, columns)` from local display cell pixel metrics. Because Ghostty's external mirror derives renderer geometry from supplied cell pixel metrics, each client must apply the daemon's authoritative `(rows, columns)` using its **own** local cell pixel metrics rather than another device's DPI/font pixel size. `MuxPane.resize` uses the constraining client's metrics only for PTY `TIOCSWINSZ` pixel hints and authoritative TSP producer geometry.
   - **TSP distinction:** Native TSP views still lay out to each client's local viewport width, while `MuxPane.resize` updates the authoritative `TspSession` geometry (`cols`, `cellW`, `cellH`) reported to listening TSP producers. As soon as iOS switches tabs, backgrounds, or disconnects, `MuxServer` recomputes immediately and macOS snaps back to its full dimensions.

5. **Aggregated Focus & Visibility, Single-Consumer Effects, and Bootstrap Isolation:**
   - **Focus & visibility:** `MuxServer.Client` tracks `focusedPanes` and `visiblePanes`. `MuxPane.setFocus` and `MuxPane.setVisibility` receive the logical OR across all attached GUI clients, invoked only on state transitions.
   - **OSC 52 clipboard (eligibility vs. authorization):** Never broadcast and never fall back silently to another device's clipboard. Clients implementing clipboard (macOS) advertise `MuxCapability.clipboard` so non-clipboard clients (iOS) are never selected. Keep existing single-viewer behavior when only one GUI client is attached. When multiple GUI clients are attached, route to one eligible clipboard-capable focused/visible viewer, bind `clipboardChunk`/`clipboardResponse` strictly to `(requestID, clientID)`, and deny if no eligible viewer exists or the owner disconnects. For OSC 52 **reads** in multi-viewer mode, force fresh user approval on the selected device whenever the read cannot be attributed to that viewer (do not bypass prompting via a prior `granted` state), or deny the read.
   - **TSP:** `tspApplied` fans out to all attached GUI clients (respecting each client's bootstrap buffer). Keep one authoritative producer watermark (`lastRenderedUpdateSequence`): any visible viewer's `tspRendered` may advance it without waiting for slower viewers, keeping the producer unblocked. `pendingReveal` and `pendingScroll` are transient delivery hints consumed on first render, not durable state that every late joiner must replay.
   - **Bootstrap ACKs & resync:** Use each client's `activeSpool` `(paneID, generation)` — with a monotonic server counter assigned per spool — as the sole authority for validating `paneBootstrapReady`, removing the shared `MuxServer.generations[paneID]` check that would otherwise break concurrent bootstraps of the same pane. `onNeedsResync` restarts bootstrap across all attached GUI clients.
   - **Quick OMP protection (preserving fresh-launch vs. resume):** Do not prune `isQuickOmp` on a generic `0 → 1` viewer transition (which also happens when a sole local Mac loses its socket and resumes). Instead, retire orphaned `isQuickOmp` windows server-side (before sending `.attachManifest`) only on a **fresh** `.newOrReplace` attach when no other GUI viewer is attached, and remove client-side `prunesQuickOmp` entirely — single source of truth, preserving `isQuickOmp` across `.resume` reconnects and never killing another active viewer's Quick OMP pane.
   - **Per-client pre-commit sizes:** Pre-commit pane size requests (`requestedPaneSizes`) are scoped per client (`desiredPaneSizes`) rather than cleared globally on any single client's disconnect.

---

## 3. Key Decisions & Rationale

- **Smallest-visible per-pane sizing (`min(rows)`, `min(cols)`) with local display cell metrics:** Explicitly chosen so iOS always displays the full terminal screen when viewing a pane simultaneously with macOS without clipping, while separating shared `(rows, cols)` from per-device cell pixel metrics so mixed-DPI displays render accurately. Mac recovers full dimensions immediately when iOS hides the pane, backgrounds, or disconnects.
- **Reuse `structuralCommit` for all shared workspace writes:** Consolidating structural changes and discrete shared layout edits (rename, reorder, settled split drag) onto one acknowledged commit path eliminates silent drops, writer staleness, and dual retry logic with zero new message types.
- **Workspace-level mirror reconciliation on macOS:** Preserving `GhosttySurfaceView` instances by `MuxPaneID` across windows handles cross-window tab moves cleanly without introducing ad-hoc per-pane rebootstrap messages.
- **In-memory accepted token set for resume/revocation:** Handles backgrounded socket loss (iOS) and missed-displacement revocation on legacy takeover without a persistent client registry or protocol v2.
- **Capability negotiation (`multiClient`, `clipboard`) on protocol v1:** Safe rollout against already-running `cterm-mux` daemons until restarted (`File > Restart Server`).

---

## 4. Assumptions, Feasibility Gates & Open Questions

### Feasibility Gates (Must Validate Before Implementation)
1. **Smaller-grid mixed-DPI rendering & hit-testing on macOS (`GhosttySurfaceView`):** We verified `ghostty_surface_external_resize` causes no resize echo loop, but we must validate that Ghostty's Metal renderer and mouse hit-testing/selection behave cleanly when applying smaller authoritative `(rows, cols)` with Mac's local cell pixel metrics inside a larger `NSView` (e.g., 3x Retina iOS and 2x Retina Mac simultaneously viewing the same pane) and recover cleanly when iOS hides or disconnects.
2. **TSP multi-viewer watermark:** Validate that no TSP producer relies on all attached viewers rendering an update before advancing, and that clearing transient `pendingReveal`/`pendingScroll` on the first viewer's `tspRendered` does not degrade UX on a simultaneously attached second viewer.

### Trade-Offs & Risks
- **Temporary desktop shrink while co-viewing with a smaller device:** Under smallest-visible sizing, a Mac pane shrinks to the iPhone's `(rows, cols)` while iOS actively displays that pane, snapping back immediately when iOS switches tabs, backgrounds, or disconnects. Native TSP views still lay out to each device's viewport, though producer-side geometry hints reflect the smallest-visible `cols`.
- **Synchronous checkpoint formatting on shared mux queue:** Per-client queues isolate socket backpressure (a stalled socket cannot block or evict another viewer), but `pane.checkpointSpool()` runs synchronously on `MuxServer`'s queue. A reconnecting client on a pane with large retained scrollback can briefly delay other viewers on that queue. Measure this separately from stalled-socket isolation; do not add an async checkpoint scheduler unless latency measurements prove it necessary.
- **Full-workspace fan-out:** Sending display updates for all panes in the workspace to every attached GUI client keeps the protocol uniform and minimal, at the cost of extra bandwidth for background panes on mobile connections (unchanged from iOS behavior today).
- **Daemon restart required:** Enabling multi-client on existing local or remote hosts requires restarting `cterm-mux` (`File > Restart Server`); `daemonBuildTag` flags outdated remote servers with `*`.

### Open Questions
1. **`zoomedPaneID` scope:** Recommend treating `zoomedPaneID` as client-local (preserving `zoomedLeaf` alongside `selectedTabIndex` and `focusedSurface` in `applyWorkspaceSync` when `requestFocus == false`) so zooming a split on a laptop does not hide splits on an attached desktop monitor; confirm whether mirroring zoom is preferred instead.

---

## 5. Minimal Implementation Footprint

Changes stay strictly within four existing boundaries — no new modules, transports, persistence, dependencies, or configuration:

1. **Protocol capability boundary (`MuxProtocol`):** Add `MuxCapability.multiClient` and `MuxCapability.clipboard` on protocol major `1`.
2. **Daemon server boundary (`MuxServer` / `MuxServer+Control`):** Multi-GUI-client lifecycle (`guiClients`, in-memory accepted resume tokens, legacy takeover invalidation and solo-legacy preservation), fan-out of pane/workspace events, acknowledged `structuralCommit` publication (including surviving-client publication on origin disconnect), smallest-visible per-pane resize recomputation (`min(rows)`, `min(cols)`), logical-OR focus/visibility aggregation, consent-safe single-target clipboard routing, `activeSpool`-authoritative bootstrap ACKs, and fresh-launch-only `isQuickOmp` cleanup.
3. **macOS client boundary (`MuxClient`, `MuxWorkspaceSession`, `TerminalWindowController`, `GhosttySurfaceView`):** Advertise `multiClient` + `clipboard`, cache and publish fresh visibility/focus/size on every attach/resume (including `canReuseMirrors`), apply authoritative `(rows, cols)` with local cell pixel metrics, route discrete shared layout edits through acknowledged `structuralCommit` (coalescing drags), retry `commitBusy` with bounded backoff alongside `staleManifest`, preserve local navigation (and `zoomedLeaf` if client-local) on non-focus `workspaceSync`, reconcile mirrors at workspace scope across cross-window tab moves, enforce `isSingleWindow` projection on all write paths, and remove obsolete client-side `isQuickOmp` pruning.
4. **iOS client boundary (`IosWorkspaceSession`):** Advertise `multiClient` (without `clipboard`), measure and report active pane visibility/size before initial presentation (without waiting for background panes' `attachReady`), and publish fresh visibility/focus/size on attach/resume.

---

## 6. Validation Matrix

| Scenario | What Must Hold |
|---|---|
| **Concurrent workspace edits + cross-window tab move** | Two clients concurrently split/rename/reorder/close panes (including a failed competing launch producing `commitBusy` with no `workspaceSync`) converge to identical `(manifest, manifestRevision)` with no silent drops or hung retries. Dragging a live tab from Window 1 to Window 2 on Mac A preserves the live mirror on Mac B. A remote `isSingleWindow` Mac editing a tab never collapses a host Mac's multi-window manifest. |
| **Reconnect after socket loss & legacy displacement** | Backgrounding/foregrounding iOS and reconnecting a sole Mac (preserving its `isQuickOmp` pane) both republish fresh visibility/focus/size and resume without displacement. A legacy attach displaces live viewers, invalidates backgrounded stale `.resume` tokens with `attachRejected(code: "displaced")`, and preserves solo-legacy `.resume`/`.detach` semantics. |
| **Stalled socket vs. large-history checkpoint** | A client with a blocked/slow socket hitting the 8 MiB `serverQueueBytes` budget during checkpoint spooling or live fan-out is evicted cleanly while healthy viewers suffer zero stalls or disconnects. Separately, measure checkpoint-spool latency on large retained history to verify acceptable queue responsiveness for co-attached viewers. |
| **Mac + iOS mixed-DPI co-viewing & OSC 52 consent** | iOS measures and displays the active pane at the smallest-visible `(rows, cols)` from its very first rendered frame (zero clipping). Mac renders that smaller `(rows, cols)` using its own local cell pixel metrics cleanly (Metal render + hit-testing feasibility gate) and snaps back immediately when iOS hides, backgrounds, or disconnects. In multi-viewer mode, an unattributed OSC 52 read cannot silently bypass approval via a prior `granted` state, and OSC 52 never wedges when iOS is the only viewer. |
