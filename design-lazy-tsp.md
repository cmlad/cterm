# Lazy TSP history: tail-first load, history on demand, daemon search

Status: design. The authoring host has no Swift toolchain, so nothing here has been compiled or run.

## Problem

Resuming a long omp session in a pane is slow over a slow link, such as SSH to a remote `cterm-mux` or iOS over the relay. Two costs add up.

1. **Producer round trips.** omp's TSP producer stops after `credits` unacknowledged frames. The shipped omp binary (`packages/tui/src/native/backend.ts`) drops this to **1** while a reconcile batch is still pending, and packs frames toward about 512 KiB (a target, not a limit). For a visible pane, the daemon's authoritative `TspSession` acks a frame only after a GUI client reports `tspRendered` (`applyRenderedWatermark` → `flushAck`). So every replayed frame costs one full client round trip: transfer, apply, render, report.
2. **Bytes.** Every GUI client that attaches or re-bootstraps receives the whole document and every blob (`canonicalRestoreUpdates` → checkpoint spool). Every live op goes to every client. A client that overflows the connection's 8 MiB live budget is disconnected (`queueLiveEvent` → `closeClient`).

omp cannot re-send history, and its source cannot be changed. Paging must therefore be served by the daemon, which already holds the full authoritative `TspDocument`.

## Goals

1. omp's session replay completes at daemon-local speed whenever no legacy client is rendering the pane. Normal live streaming keeps today's render-paced acks. The any-client watermark semantics stay as they are, and so does the hidden-pane behavior of acking frames as soon as they are applied.
2. Each lazy-capable GUI client initially receives only the recent tail of the omp transcript, plus everything outside it, together with the blobs that content references. This applies on bootstrap and after a replay. Ops that land in history the client has not loaded have no effect on its mirror. A backlogged client gets a fresh snapshot instead of being disconnected.
3. A client can load older transcript history on demand. It can also search the daemon's retained transcript and load back to a hit. Both are capability-negotiated, so any old peer keeps today's full-load behavior.
4. macOS `TspSurfaceView` and iOS `TspIosSurfaceView` load older history when the user scrolls to or near the top, and keep the visible content in place. macOS Find counts and reaches hits in history that has not been loaded.

## Non-goals

- Changing omp, or the TSP protocol between omp and the daemon.
- Paging anything except the direct children of `main` on the **chat surface** (`TspSurface.chat`, which is omp's transcript). Screen surfaces (pickers, pages), `dock`, and `layer` are always sent in full.
- Unloading history once it is loaded, or loading non-contiguous ranges.
- A Find UI on iOS. iOS has no Find today; it gets load-on-scroll only.
- New user-visible configuration.

## Current architecture (validated against code)

- **Authoritative pipeline.** `MuxPane` owns `TspSession(role: .authoritative)`. Producer frames become canonical `TspAppliedUpdate`s through `TspDocument.applyFrame`. Reclaim deletes are published directly. `MuxServer` sends every update to every GUI client.
- **Mirror apply.** The client mirror applies ops one by one and skips any op that names a node it does not have. `set`, `text`, `splice`, `del` and `settle` fail with "unknown node". `add` fails on an unknown parent or a `before` sibling that is not loaded. The mirror's `emitError` does nothing.
- **Acks.** Render-gated acking is recorded only while the pane is visible. Hidden panes are acked on apply (`handleFrame`). The rendered watermark advances on *any* client's render. Reclaim only removes settled history that has been acknowledged (`lastAckedSeq`).
- **Bootstrap.** Restore ops are captured eagerly when the iterator is created; only blob encoding is lazy. The spool is pulled when the live queue is empty (`drainCheckpoint`). Live deltas that arrive during the capture are buffered (`bootstrapEvents`, which has its own per-pane limit) and released after `paneBootstrapReady`.
- **Restore encoding.** Restore emits `add … null` (append), and may split a single child across several updates, with trailing long-text `splice` ops.
- **Reset scope.** A `reset` on the mirror tears down **both** surfaces and the shared blob store.
- **Live budget.** The live budget is connection-wide: queued events and already-encoded `outbound` bytes share 8 MiB. A partially framed event must finish.
- **Blob delivery.** `handleFrame` forwards a blob only when the authoritative session first stores it.
- **Scroll.**
  - macOS restores a numeric scroll origin after rendering. Item anchoring (`withMainScrollAnchor`) is used only when mounting slots. `mainClipBoundsDidChange` acts only when the clip origin moves.
  - iOS appends table rows incrementally and calls `reloadData()` for any other structural change.
- **Find.** Find's matching (`TspFindText`) is pure Foundation code, but it lives in an AppKit file.
- **Retention.** The daemon's retention pool is a shared 256 MiB (`MuxLimits.retainedBytes`).

## Approach

Everything is per client and gated by a single capability, `tspWindow`.

- **Window.** For each lazy client and each pane's chat surface incarnation, the daemon tracks a window: the contiguous suffix of `main` children the client has.
- **Transfers.** The window grows only through **transfers**. A transfer is one loop that sends `main` children newest-first, each as an atomic unit inserted before the client's oldest loaded child. A transfer may be preceded by an atomic header.
- **Stale state.** A per-(client, pane) **stale** state replaces streaming whenever streaming is either pointless (a replay) or impossible (overflow). A stale pane is brought back by one header-plus-tail transfer.
- **Ack rule.** Producer acks are decoupled by one rule: a frame that no visible client was handed is acked on apply.

```
omp ─f─▶ TspSession(auth) ─update─▶ MuxServer fan-out, per client:
             ▲   │                     legacy      → stream (today)
             │   │                     lazy        → stream; mirror skips ops on nodes it lacks;
             │   │                                   daemon checks only move / reveal / scroll / focus
             │   │                     lazy, stale → nothing (replay or overflow) → header+tail later
             │   └─ ack on apply if no visible client was handed it
             └─ tspRendered (clamped to live traffic) ◀─ client
transfers: [header] + main children newest-first, one child per atomic unit, pulled when the queue drains
```

### 1. Transfers

- **Header** (bootstrap and resync only). It is enqueued as one unit and has the same scope as the mirror's `reset`:
  - the reset itself, the TSP hello, and the opens of all surfaces;
  - full restores of non-chat surfaces;
  - the chat surface's `main` node (with no children), `dock`, `layer`, and focus/suspend state.
- **Children.** `main` children go newest-first, starting from the child just before the client's oldest loaded child, or from the newest child after a header. Each child is captured when it is pulled. All of its restore updates are enqueued together as one unit, with the inserting `add` placed before the client's current oldest loaded child (or appended if the window is empty). The child joins the window at that instant.
  - Live `add`s at the tail stay correctly ordered.
  - A live op cannot fall between a child's base and its trailing `splice`s.
  - A live op on a child that has not been sent yet is skipped by the mirror, and the child's later capture already includes its effect.
- **Pacing.** Units are pulled only when the client's live queue is empty, at the existing `drainCheckpoint` point. This keeps transfers inside the live budget and gives a stale pane its turn on a busy connection.
- **Budget.** A transfer stops after a **soft budget** of about 256 KiB of children (always at least one), or once it reaches a requested target. It always ends with `tspWindow(olderCount)`, even when it was cancelled by a reset or a new incarnation, so the client always clears its pending state.
- **Client drawing.** After a header, the client holds off drawing until the closing `tspWindow`, so no blank or half-built tail is shown. On macOS this uses the existing `isApplyingCheckpoint` pattern, and on iOS `pendingBootstrapTspUpdates`. Older-history units are drawn as they arrive.
- **Blobs.**
  - For each pane, the daemon records which blob IDs each lazy client has.
  - Live `b` updates are not forwarded to lazy clients.
  - Before any unit or live frame goes to a lazy client, the blobs it references that the client lacks are sent first. `handleFrame` already resolves the referenced IDs.
  - This also covers a new live node that reuses a blob previously referenced only by unloaded history.
- **Credit.** Transfers never carry producer mappings. The daemon clamps each lazy client's `tspRendered` to the last live update that client was handed. Rendering synthetic traffic therefore never acks undrawn frames, and acks stay cumulative and monotonic.

### 2. Live ops on history the client has not loaded

Lazy clients receive the ordinary live stream. The mirror already skips, op by op, every op that names a node it does not have, which is exactly the required effect. The daemon looks only at the few op kinds the mirror cannot get right by skipping:

- **`move`** where exactly one of the source and destination top-level children is in the client's window. The session records the moved node's top-level child before applying the move. Either direction marks the pane **stale**, because the mirror would keep a node it should drop, or never receive one it needs.
- **`reveal`, `scroll` and `focus`** aimed at a node that has not been loaded. A load-through to that node's top-level child is captured and enqueued immediately, ahead of the op, and then the op is forwarded. These ops are rare, and if the queue overflows the normal overflow path takes over.

**Recorded choice.** The objective literally says that live ops touching non-loaded history "are not sent". Instead, such ops are sent, and they are no-ops on the client. They are rare and small (for example, `collapsed` toggles and reclaim deletes). Filtering them would require tagging every op and re-encoding frames per client, only to save those bytes. The user's actual problem (slow resume, and loading only on scroll or search) is fully solved without it.

### 3. Stale state and resync

A pane becomes stale for a lazy client in two cases:

- **(a) Replay admission.** The chat surface opens a new incarnation (`o`). For omp, this is session start, resume, or a re-open after a lost message.
- **(b) Overflow.** Queuing a TSP event fails the connection-wide live-budget admission, or the pane's bootstrap buffer limit. The client's unframed TSP events in `liveEvents` (and its buffered bootstrap TSP events) are discarded, and each pane that had any becomes stale. Bytes that are already framed finish normally. Overflow from non-TSP traffic still closes the client, as today.

A stale pane receives no TSP traffic. Its resync is a header-plus-tail transfer:

- **Overflow staleness** resyncs at the next drain point.
- **Replay staleness** resyncs only after the pane's producer has been quiet for a short debounce (about 100 ms). The debounce is what keeps the client stale for the whole replay. Without it, the first early snapshot would end staleness, and the rest of the replay would be streamed and render-gated again. A cap (about 1 s) bounds how long a client stays stale while output never pauses. Neither timer affects correctness: any snapshot is followed by ordinary streaming.

### 4. Producer ack decoupling

The fan-out reports whether any **visible** client was handed the update. If none was, `TspSession` acks the frame on apply through the existing hidden-pane path. Otherwise the ack waits on `tspRendered`, as today. Legacy clients always count as handed. This means:

- During a replay, every lazy client is stale under (a), so omp's whole replay at one credit per frame is acked locally, whatever its frame packing.
- Live streaming stays render-paced. That matters on slow links, because omp flushes per dirty change (`frameInterval` 0) and relies on the round trip to coalesce.

### 5. Protocol

The capability `tspWindow` is advertised in both the client and server hello. Behavior applies only between peers that both advertised it. Messages:

- **Client → daemon: load history.** `tspLoadHistory(surface, incarnation, through?)`. Without `through`, it loads one older budget; with it, it loads through the target's top-level child.
- **Daemon → client: window state.** `tspWindow(surface, incarnation, olderCount)`. It ends every transfer.
- **Client → daemon: search.** `tspSearch(surface, incarnation, requestID, query)`.
- **Daemon → client: search result.** `tspSearchResult(requestID, total, hits)`.
  - It covers only the client's unloaded children.
  - `hits` holds per-child match counts for the children nearest the window, capped far below the 4 MiB frame limit.
  - `total` counts all matches in the unloaded children.

Matching is `TspFindText` (case-insensitive, same fields, hidden nodes skipped). Its Foundation-only part moves into `TspDocument.swift`, so the daemon and the clients share one definition without adding a new mux source file.

**Recorded choice.** The search stays on the daemon. The simpler alternative, "while Find is open, keep pulling history and let local Find count it", pulls the whole session over the slow link: exactly the cost the user asked to avoid.

### 6. Clients

- **Load trigger.** The client requests an older page while the top of `main` is within about one viewport of the visible top. It checks this after each render and on upward scroll input, not only when the clip origin moves. A tail shorter than the viewport therefore keeps loading until it fills or `olderCount` reaches 0.
- **Prepends.** Both platforms keep a stable visible item at its on-screen offset when older history is prepended, rather than restoring a numeric scroll origin.
  - macOS applies the prepend through the item anchoring in `withMainScrollAnchor`.
  - iOS inserts rows at the top. On the `reloadData()` path, it restores the first visible row and its offset, because the rows have estimated heights.
- **macOS Find.**
  - **Requesting.** While a query is active and `olderCount > 0`, Find also asks the daemon to search unloaded history. It asks again after every `tspWindow`, and ignores stale `requestID`s. The total and the nearest per-child counts extend the existing hit count and stepping.
  - **Reaching a hit.** Stepping into unloaded history loads through the nearest child that has hits, then continues with local hits.
  - **Counts are hints.** Remote counts can be stale because live ops on unloaded history are not tracked. If a target has been reclaimed or changed, Find moves to the next available hit.
- **`dump_tsp`** keeps dumping the client's mirror, which is now the loaded window. `AGENTS.md`'s dump workflow note says to scroll the pane to the top first (e.g. the `scroll` control command with `to_top`, repeated until no older history remains) so the dump captures the whole document.

## Compatibility and rollout

| Daemon | Client | Behavior |
|---|---|---|
| new | new | Lazy, as above. |
| new | old | Full restore, full stream, render-gated acks, disconnect on overflow. Same as today. |
| old | new | The client never sends the new messages; `olderCount` stays 0; Find is local only. Same as today. |
| new | mixed | Per client. Acks wait on render while a legacy client that has the pane visible is handed the update. |

The new messages go only to peers that advertised the capability. The change touches code that runs in `cterm-mux` (`MuxServer`, `MuxPane`, `MuxProtocol.swift`, `TspDocument.swift`, `TspSession.swift`), so lazy loading and fast replay take effect only after a **daemon restart**, which ends every terminal on that server. Restart through File > Restart Server, once locally and once per remote host. Until then, updated clients behave as today. Remote Linux hosts need the rebuilt `cterm-mux` and the `daemonBuildTag` bump from `ship.sh`. From then on, every change to Find matching is also a mux change.

## Key decisions

- **`dump_tsp` stays a mirror dump.** Capturing a whole document means scrolling to the top first, documented in `AGENTS.md`. No new control-path behavior.
- **Replay is admitted by a protocol boundary (a new chat incarnation), not inferred from frame sizes.** Overflow is a separate recovery path, with no cost heuristics.
- **Ack on "no visible client was handed it".** This frees omp exactly when the daemon has chosen not to stream, and keeps today's pacing everywhere else.
- **One transfer loop: newest-first, one atomic unit per child, inserted before the oldest loaded child.** Ordering against live traffic is correct by construction. Bootstrap, resync, and load-more differ only in whether a header comes first. The newest turn is drawn first.
- **The client's skip-unknown semantics handle history ops.** The daemon inspects only `move`, `reveal`, `scroll`, and `focus`. There is no per-op tagging and no per-client re-encoding.
- **A resync has the same scope as a reset:** all surfaces and the blobs they need.
- **Windows are contiguous suffixes, and only the chat surface is paged.** The cost is that a search hit far back loads everything in between.

## Assumptions (and how to validate)

1. **omp replays after opening a new chat surface incarnation**, for both `omp --resume` and in-app session switching. omp's backend sends `o` on start and on re-open, which makes this plausible. *Validate:* log `o` and frame traffic in an isolated instance. A path that replays into an already-open surface keeps today's speed (streamed and render-gated). That is a stated limitation, not a failure.
2. **Replay frames arrive with gaps under the debounce when acked on apply.** If they don't, the cost is an extra tail snapshot, not incorrectness.
3. **Live ops on loaded history rarely move nodes across the window edge.** *Validate:* count resyncs from `move` over a long isolated session.
4. **Direct children of `main` are turns or entries**, so a byte-bounded suffix reads as "the last few turns". *Validate* with `dump_tsp`.
5. **A daemon search over the retained transcript is fast enough on the mux serial queue.** The transcript is bounded by the shared 256 MiB pool. *Validate:* time a worst case. If it stalls I/O, scan in bounded slices across queue turns behind the same messages.
6. **Linux `NSString` case-insensitive matching agrees closely enough with Apple Foundation.** A mismatch only skews a remote count.

## Trade-offs and risks

- **A resync resets the client's view of the pane's TSP state.** Local folds are cleared, and a reader scrolled up is returned to the tail. This happens on replay or overflow, where the alternatives today are a long stall or a disconnect.
- **History becomes reclaimable earlier.** Acking on apply lets reclaim remove settled history sooner, as happens today for hidden panes. Search and loads cover only **retained** history, so a target can disappear before it loads.
- **Small byte costs.** First paint after a replay waits for the debounce. Ops on unloaded history still cost their (small) bytes. A load-through to an old hit sends all the history in between.

## Open questions

- **Constants:** are the ~256 KiB budget, ~100 ms debounce, and ~1 s cap right on a slow link (iOS over the relay)?

## Minimal footprint

- **TSP model (`TspDocument`, authoritative `TspSession`):** per-child restore units inserted before an anchor, plus the header. The pre-apply source of each `move`. Ack on apply when fan-out reports no visible delivery. Hosts the shared `TspFindText`.
- **`MuxServer` (through `MuxPane`):** for each lazy client and pane, the window, stale state, and the set of blobs sent. Stale transitions on new incarnation, overflow, and edge-crossing `move`. Units pulled at the existing drain point. The `tspRendered` clamp. Handlers for load and search.
- **`MuxProtocol`:** the capability and four messages.
- **Clients:** `olderCount` in the mirror. The load trigger and item-anchored prepend on macOS and iOS. Deferred drawing after a header. Remote search results in macOS Find.

**Tests** live in the existing suites:

- **`TspTests`:** per-child units inserted before an anchor replay into a mirror identical to the daemon's suffix.
- **`MuxTests`:**
  - A one-credit producer replaying into a new chat incarnation, with no render reported, must still be acked.
  - An older-page load interleaved with live mutation and reclaim must leave the mirror matching the daemon's window.
- **`ControlServerTests` (one case):** attach to a large injected document, assert that only the tail is mirrored, scroll to the top, and assert that older children load while the visible item stays put.
