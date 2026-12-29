# Design: Native `omp` Agents Tray, Work Tape, and Shortcut Forwarding

## 1. Problem, Goals, and Non-Goals

### Problem
cTerm's native `omp` TSP surface (`TspSurfaceView`) does not yet advertise or render `omp`'s **Agents Tray & Work Tape** (`tray` capability feature, `omp.tray`, `omp.tape`), and its native AppKit composer (`TspEditorTextView`) intercepts keyboard input before Ghostty sees it:
1. **`Alt+A` prints `å`** — `TspEditorTextView.keyDown(with:)` only intercepts `Option+P`; all other `Option+<key>` chords fall through to `NSTextView` and invoke macOS Option-key character composition.
2. **`Ctrl+S` does nothing** — `TspEditorTextView.keyDown(with:)` only forwards a 7-key `Ctrl+<char>` allowlist (`c`, `o`, `l`, `r`, `.`, `d`, `f`), so `Ctrl+S` (which opens `omp`'s Agent Hub) is silently swallowed by `NSTextView`.
3. **No native Agents Tray or Work Tape** — Because `"tray"` is absent from `TspCapabilities.supportedFeatures`, `omp` never emits the docked live subagent/job card strip (`omp.tray`), its inline peek drawer (`omp.tray.peek`), or the full-pane Work Tape timeline (`omp.overlay.tape` / `omp.tape`).

### Goals
- Advertise `"tray"` in TSP `hello` capabilities so `omp` enables its native tray and Work Tape pipeline.
- Render `omp.tray` as a high-craft, native AppKit docked card strip above the composer with live status indicators, timers, tool counts, overflow/context actions (including per-agent `switchModel`), inline `omp.tray.peek` detail drawer, `omp.composer.to` steering indicator, keyboard navigation (`focus` counter), and multi-select grouped `tray.batch.*` actions.
- Render `omp.tape` inside `omp.overlay.tape` (`size: "full", modal: true`) as a crisp, interactive native AppKit timeline with agent and job lanes, state-colored spans, nested command bars, live playhead, hover inspection, zoom/follow controls, and click-to-open navigation.
- Fix keyboard shortcut forwarding in `TspEditorTextView` so `Alt+A`, `Ctrl+S`, and other `omp` `Alt`/`Ctrl` bindings reach `omp` reliably without inserting composed Option characters or breaking standard macOS text editing.
- Add comprehensive automated UI test coverage (unit/interaction tests and offscreen 2× Retina snapshots with `ViewLayoutAudit`) across wide/narrow panes, tray states, peek/batch modes, and Work Tape.

### Non-Goals
- **No custom Agent Hub renderer (`omp.hub`)**: Verified against `omp v19.8.16`, the Agent Hub opened by `Ctrl+S` / `agents.open` is emitted as a standard `picker` (`size: "lg"` with tabs, scopes, columns, and side preview), which `TspPickerView` already renders once shortcuts reach `omp`.
- **No changes to `omp` or speculative TSP extensions**: Strictly implement the protocol `omp v19.8.16` already emits.
- **No other roadmap items**: Out of scope are `media`, `web`, `math`, `menu`, `doc`, `hovercard`, `el`, and `annotate`.
- **No user-facing configuration**: No new settings, keybinding remappers, or layout toggles beyond what `omp` drives on the wire.

---

## 2. Validated Protocol Contract (`omp v19.8.16`)

All protocol shapes below were verified directly against the installed `/Users/chris/.bun/bin/omp` (`omp/19.8.16`):

| Area | Wire Contract |
|---|---|
| **Feature gate** | `omp` enables the tray/tape pipeline when `host.feature("tray") === true`. |
| **Prop mapping** | `propRef` in `omp` TSX serializes to `"ref"` in TSP JSON props. |
| **Dock placement** | `omp` mounts `omp.tray` in the dock's `"tray"` slot immediately above `"composer"`. When `omp.tray` is non-empty and not `quiet`, `omp.hud.activity` also receives an `omp.tray.caption` text child (e.g. `"2 agents in the background"`). |
| **`omp.tray` root (`col`)** | Props: `hub: true`, `batch?: true`, `hidden?: true`, `quiet?: true`, `main?: "idle" \| "working" \| "waiting"`, `focus?: Int` (monotonic counter incremented on `Alt+A` via `focusTray()`), `peek?: String` (currently peeked card `ref`). Children: card nodes + optional `omp.tray.peek` node. |
| **`omp.tray.card` (`col`)** | Props: `item: "agent" \| "done"`, `ref: String`, `status: "queued" \| "running" \| "done" \| "failed" \| "stopped"`, `tone: "accent" \| "success" \| "error" \| "muted"`, `acted?: Bool`, `waiting?: Bool`, `switchModel?: true`, `look?: false` (omitted when peekable), `count?: Int` (for `done` rollup card), `actions.menu?: [{id, label, danger}]`, `aria: String`. Sub-roles: `omp.tray.head` (`omp.tray.dot`, `omp.tray.name`, `omp.tray.unread`, `omp.tray.time`, `omp.tray.tools`), `omp.tray.doing` (`omp.tray.call`, `omp.tray.outcome`), `omp.tray.meta` (`omp.tray.model`, `omp.tray.stats`), `omp.tray.why`, `omp.tray.acts`. |
| **`omp.tray.peek` (`col`)** | Props: `ref`. Children: `omp.tray.peek.head` (status dot, name, `omp.tray.peek.meta`, `omp.tray.time`, action buttons: Open / Stop turn / Kill / Dismiss / Close) plus either agent detail (`omp.tray.peek.task`, `omp.tray.tail` of `omp.tray.ev` rows with `state`, `omp.tray.ev.tool`, `omp.tray.ev.text`, `omp.tray.time`) or `omp.tray.done` rollup (`omp.tray.done.item` rows with `ref`, `status`, click `tray.open=<id>`, and `omp.tray.done.more`). |
| **`omp.composer.to` (`row`)** | Steering target indicator emitted above the composer when steering one or more agents: `ref?`, `status`, `title`, children `omp.composer.to.name` and `omp.composer.to.doing`. |
| **Tray & Tape actions (`ev: "action"`)** | Single-item: `tray.peek` (`<ref>` or `""` to close), `tray.open`, `tray.thread`, `tray.retry`, `tray.stop`, `tray.kill`, `tray.dismiss`, `tray.dismiss_all`, `tray.model`, `agent.steer`, `agents.open`, `jobs.open`, `fleet.open`, `fleet.tape` (`"on"` / `"off"`). Grouped batch: `tray.batch.steer`, `tray.batch.model`, `tray.batch.stop`, `tray.batch.kill` — `value` is a **JSON-encoded string array** of agent `ref`s (e.g. `["a1","a2"]`), parsed by `omp` with `JSON.parse` and filtered to running/queued agents. |
| **Work Tape (`omp.overlay.tape` → `omp.tape`)** | Hosted in a modal layer overlay with `{ role: "omp.overlay.tape", size: "full", modal: true }`. Root `omp.tape` (`col`): `start` (epoch ms), `now` (epoch ms), `follow: true`. Children: `omp.tape.lane` (`col`: `ref`, `name`, `kind: "agent" \| "job"`, `status`, `meta?`) → `omp.tape.span` (`row`: `t0`, `t1?` omitted while running, `state: "run" \| "ok" \| "err"`, `label`, `target?`, `tool?`) → optional `omp.tape.cmd` (`row`: `t0`, `t1?`, `state`, `label`). |
| **Keybindings (`omp` defaults)** | `app.agents.hub` = `alt+a` (calls `showAgentHub({ trayFirst: true })` → focuses tray when `"tray"` is supported and tray has items, else opens hub); `app.session.observe` = `ctrl+s` (opens full Agent Hub directly). |

---

## 3. Recommended Approach & Component Interactions

```
  omp (TSP producer)
    │  hello ("tray") / frames (dock: omp.tray, omp.composer.to; layer: omp.overlay.tape -> omp.tape)
    ▼
  TspSession  ──(ev: "action", act + value)──▶  omp
    │
    ▼
  TspSurfaceView
    ├── Dock region (existing dockContainer, 48% cap)
    │     ├── omp.hud.activity  (renders omp.tray.caption cleanly)
    │     ├── omp.tray          ──▶ TspTrayRenderer (in TspSurfaceView+Agent / TspTrayView)
    │     │     ├── Header/toolbar (main status indicator, Work Tape / Hub / Dismiss All)
    │     │     ├── Horizontal scrollable card strip (omp.tray.card: agent + done rollup)
    │     │     ├── Contextual multi-select batch bar (tray.batch.{steer,model,stop,kill})
    │     │     └── Inline peek drawer (omp.tray.peek: event tail or done list)
    │     ├── omp.composer.to   (steering target pill above editor)
    │     └── omp.editor        ──▶ TspEditorTextView (fixed Alt/Ctrl shortcut forwarding)
    │
    └── Layer region (existing layerHost)
          └── omp.overlay.tape (new `size: "full"` modal layout)
                └── omp.tape    ──▶ TspTapeView (native AppKit timeline canvas + lane list)
```

### 3.1 Capabilities & Wire Layer (`TspSession`)
- Add `"tray"` to `TspCapabilities.supportedFeatures`.
- No new wire verbs or parser machinery are required. `TspSession.sendAction(surfaceId:nodeId:rawAction:)` already splits `act=value` and emits `ev: "action"`. For `tray.batch.*`, pass `act` and a JSON-encoded `["ref1","ref2"]` `value` directly (using an explicit `(act, value)` overload or helper so `=` characters inside values cannot mis-split).

### 3.2 Docked Agents Tray (`omp.tray`)
- **Role routing & state ownership**: Route `omp.tray` (and `omp.composer.to`) through the existing `TspSurfaceView+Agent` role-dispatch boundary (`buildAgentRole`), keeping transient view-local tray state (last seen `focus` counter, whether tray keyboard focus is active, focused card `ref`, multi-selected `ref` set, horizontal strip scroll offset) on `TspAgentUiState` so it survives incremental dock rebuilds without inventing a new session/controller layer.
- **Visual design & layout**:
  - When `hidden` is true or there are zero cards and no peek, collapse to zero height cleanly.
  - **Card strip**: A horizontal, single-row `NSScrollView` (no vertical bounce, subtle auto-hiding scroller, mouse-wheel horizontal scroll support) containing fixed-min/max-width cards (~220–260 pt wide, compact ~76–88 pt height) with subtle dark-aqua elevation, 1 pt semantic border (accent tint when focused/selected, error tint when failed, muted when quiet/done), and crisp typography matching `TspPalette`.
  - **Card anatomy**:
    1. *Header*: animated/static status glyph (`omp.tray.dot` — pulsing accent dot when `running && !waiting`, ring when `queued`/`waiting`, check when `done`, triangle when `failed`, square when `stopped`), bold truncated `name`, optional warning `unread` pill, live `elapsed` timer wired into the existing `dockLiveClockUpdaters` loop, and `/N` tool counter with gear icon.
    2. *Activity line*: `omp.tray.call` (strong tool name + truncated detail) + right-aligned `omp.tray.outcome` (`+N −M` diff counts or `failed`).
    3. *Footer*: truncated `model` + compact `stats`, plus inline action buttons (`Retry`, `Log`, `Result`) when `omp.tray.acts` is present, and a subtle `⋯` trigger (and right-click context menu) opening the existing `TspOptionMenuPopover` populated from `actions.menu` (which includes `Switch model` when `switchModel: true`, `Steer`, `Stop turn`, `Kill`).
    4. *Done rollup card (`item: "done"`)*: quieter muted surface showing count and comma-separated names; clicking toggles its `omp.tray.peek` list.
  - **Compact tray header rail**: A single 22 pt slim strip above the cards showing the `main` activity state badge when relevant (`working` / `waiting`), selection count when multi-selecting, and quiet trailing icon/text buttons for **Work Tape** (`fleet.tape=on`), **Hub** (`agents.open`), and **Clear done** (`tray.dismiss_all`, shown only when dismissible non-running cards exist).
  - **Inline Peek Drawer (`omp.tray.peek`)**: Docked directly beneath the card strip (above the composer) inside a bordered elevated container with a capped scrollable body (~140–180 pt max height so the dock never crowds out the transcript): header with full metadata + timer + action buttons (`Open`, `Stop turn`/`Kill`, `Dismiss`, `Close`), followed by either the agent's task summary and live tool-event tail (`omp.tray.tail`) or the scrollable `omp.tray.done` finished-agent list.
  - **Steering pill (`omp.composer.to`)**: Compact tinted pill right above `omp.composer.line` showing the target agent name / count, truncated activity, and `Esc` hint.
  - **Activity caption (`omp.tray.caption`)**: Styled cleanly in `buildHudActivity` as muted secondary text so it never collides with `omp.hud.status` or `omp.hud.todo`.

### 3.3 Tray Keyboard Navigation & Multi-Select Batch Actions
- **Focus handoff via `focus` counter**:
  - When `omp.tray`'s `focus` prop increments beyond `agentUi.lastSeenTrayFocus`, cTerm enters **tray keyboard focus mode** (preserving `focusedRef` if still present, else selecting the first card). Clicking a card's body toggles peek (`tray.peek`); `Cmd+Click` (or `Shift+Click`) toggles multi-select; double-clicking opens (`tray.open` / `tray.thread`).
  - While tray focus is active, a lightweight local key handler (installed on `TspSurfaceView` / `TspEditorTextView` routing, reusing the existing modal/menu key-routing pattern rather than stealing Ghostty's responder contract) intercepts tray keys:
    - `←` / `→` (or `h` / `l`): move selection across cards and scroll the focused card into view.
    - `Space`: toggle multi-select on the focused card (eligible only for `item == "agent"` with `status` in `queued`/`running`).
    - `Enter`: open (`tray.open` if openable, else `tray.thread`, or toggle peek for `done` rollup).
    - `p` / `↓` / `↑`: toggle peek drawer (`tray.peek=<ref>` or `tray.peek=`) when `look != false`.
    - `s`: steer focused agent (`agent.steer`) or batch-steer (`tray.batch.steer`) when selection is non-empty.
    - `m`: switch model (`tray.model` if `switchModel`, or `tray.batch.model` when all selected cards have `switchModel`).
    - `x` / `Backspace`: stop turn (`tray.stop` / `tray.batch.stop`) for active items, or `tray.dismiss` for finished items.
    - `k`: kill (`tray.kill` / `tray.batch.kill`).
    - `t`: open Work Tape (`fleet.tape=on`).
    - `a`: open full Agent Hub (`agents.open`).
    - `Esc`: layered unwind — clear multi-select if non-empty → close peek (`tray.peek=`) if open → exit tray keyboard focus and restore focus to `TspEditorTextView`.
  - Any regular typing or clicking into `TspEditorTextView` exits tray keyboard focus seamlessly.
- **Contextual Batch Action Bar**:
  - Shown only when `omp.tray` has `batch: true` and ≥1 running/queued agent cards are selected (pruning stale refs automatically whenever cards finish or disappear on frame updates).
  - Displays `"N selected"` + **Steer**, **Switch model** (enabled iff every selected card advertises `switchModel: true`), **Stop turn**, **Kill**, and **Clear**. Clicking any action emits `tray.batch.<op>` with the JSON-encoded array of selected `ref`s and clears the selection.

### 3.4 Work Tape Timeline (`omp.overlay.tape` & `omp.tape`)
- **Full-pane overlay layout**:
  - Extend `TspSurfaceView.LayerOverlayLayout` with a `.fullModal` case for overlays with `props["size"] == "full"` (including `omp.overlay.tape`), filling the pane with a balanced inset (e.g. `20–24 pt` margin, clamped to sensible minimums on narrow panes) and a dimmed backdrop. Previously, `size: "full"` fell through to the 320×260 small modal bucket.
- **Native Timeline View (`TspTapeView`)**:
  - **Chrome**: Top header bar with title (`Work Tape`), lane/span summary, zoom controls (`−`, `Fit`, `+`), live **Follow** toggle (initialized from `follow: true`, automatically released if the user scrolls left), and Close (`Esc` / `×`, emitting `fleet.tape=off`).
  - **Two-column synchronized body**:
    - *Left lane header column* (fixed ~180–220 pt, narrower on compact panes): one row per `omp.tape.lane` (~34–38 pt height) with status dot, lane name, subtle `agent`/`job` kind indicator, and truncated `meta` (duration · cost or job id · type). Clicking a lane emits `fleet.open=<lane.ref>`.
    - *Right timeline viewport*: synchronized vertical scroll + horizontal scrollable/zoomable Core Graphics canvas drawing:
      - Crisp top time ruler (`+0s`, `+10s`, `+1m`, …) and subtle vertical gridlines.
      - Rounded span bars for each `omp.tape.span` mapped linearly from `[start, now]` (with `t1 == nil` extending to the live `now` playhead), tinted by `state` (`run` accent with subtle live highlight, `ok` neutral/success, `err` error), with clipped inline `tool` / `label` text when wide enough.
      - Nested `omp.tape.cmd` sub-bar drawn along the bottom edge of its parent span when present.
      - Vertical accent `now` playhead line.
  - **Hover / Inspector footer**: A quiet 24 pt bottom detail strip that updates on pointer hover over any span/cmd (showing `tool`, `label`, `target`, exact duration, and nested command label) without floating popover flicker; clicking a span emits `fleet.open=<lane.ref>`.
  - **Live ticks**: Wire `TspTapeView`'s playhead redraw into `TspSurfaceView`'s existing `clockTimer` when any span has `t1 == nil`, updating `now` smoothly in place without rebuilding the overlay tree.
  - **Empty state**: Clean centered empty message if `lanes` is empty.

### 3.5 Keyboard Shortcut Forwarding (`TspEditorTextView`)
- **Root cause**: `TspEditorTextView.keyDown(with:)` sits ahead of Ghostty's `GhosttySurfaceView.keyDown(with:)`. Because `NSTextView` interprets `Option+<letter>` as composed Unicode input (`Option+A` → `å`) and ignores unbound `Ctrl+<letter>` chords (`Ctrl+S`), `omp` never receives them.
- **Forwarding rules** (preserving all standard macOS editing bindings):
  1. **`Option+<key>` (and `Option+Shift+<key>`)**:
     - Keep standard macOS text-editing chords inside `NSTextView`: `Option+Left/Right` (word move), `Option+Shift+Left/Right` (word select), `Option+Backspace/Delete` (delete word), `Option+Up/Down` (unless `omp` dequeue is needed — note `Shift+Up` already handles dequeue).
     - For `omp`'s `Alt` shortcut keys (at minimum: `Alt+A`, `Alt+P`, `Alt+Shift+P`, `Alt+H`, `Alt+N`, `Alt+G`, `Alt+R`, `Alt+I`, `Alt+S`, `Alt+O`, `Alt+/`, `Alt+PageUp`, `Alt+PageDown`), flush acknowledged edits (`whenEditsAcknowledged`) and send the raw ESC-prefixed meta sequence (`0x1B` + ASCII byte) via `onSendRawPty`, reusing the exact proven mechanism already used for `Alt+P` (`0x1B, 0x70`).
  2. **`Ctrl+<key>` (and `Ctrl+Shift+<key>`)**:
     - Keep standard Cocoa/Emacs editor cursor & kill bindings inside `NSTextView` (`Ctrl+A`, `Ctrl+E`, `Ctrl+B`, `Ctrl+F` when no ghost text, `Ctrl+N`/`Ctrl+P` when no caret overlay, `Ctrl+K`, `Ctrl+U`, `Ctrl+W`, `Ctrl+H`, `Ctrl+T`, `Ctrl+Y`, `Ctrl+D` when non-empty).
     - Forward `omp` app shortcuts via `forwardKey(event)`: expand the existing allowlist (`c`, `o`, `l`, `r`, `.`, empty `d`, ghost-text `f`) to include **`s`** (Agent Hub / observe), **`g`** (external editor), **`q`** (follow-up / approve), **`Ctrl+Shift+O`** (cycle tool visibility), and **`Ctrl+Enter`** (follow-up / approve).
  3. **When a modal overlay (`omp.overlay.tape`, Agent Hub `picker`) is active**:
     - `TspSurfaceView` already returns first responder to `GhosttySurfaceView` when `session.hasModalLayerOverlay` is true, so `Esc` and overlay shortcuts flow directly to `omp` (with `TspTapeView` also handling `Esc`/zoom/close cleanly if clicked).

### 3.6 UI Test Architecture
Reuse the existing `XCTest` targets (`ctermTests`) and offscreen snapshot harness (`UiSnapshotTests` + `ViewLayoutAudit` + `ViewSnapshotter`) with zero new test dependencies:
- **Protocol & Interaction Unit Tests (`TspAgentTests` / `TspTests`)**:
  - `TspCapabilities.supportedFeatures` advertises `"tray"`.
  - `TspEditorTextView` shortcut tests: `Option+A` sends `ESC a` via `onSendRawPty` and leaves editor text unchanged (no `å`); `Ctrl+S` invokes `onForwardKey`; `Ctrl+A`/`Ctrl+E` and `Option+Left/Right` still perform native text navigation.
  - `omp.tray` interaction tests: `focus` counter increment activates tray focus; arrow navigation updates selection; `Space` toggles multi-select (ignoring `done`/`failed` cards); `tray.batch.steer` / `tray.batch.model` / `tray.batch.stop` / `tray.batch.kill` emit JSON-encoded ref arrays; `tray.batch.model` is disabled when any selected card lacks `switchModel`; `Esc` unwinds selection → peek → focus.
  - `omp.tape` model & interaction tests: span geometry math (including running spans with `t1 == nil`), nested `omp.tape.cmd` placement, lane/span click emitting `fleet.open=<ref>`, Close/`Esc` emitting `fleet.tape=off`.
- **Offscreen 2× Retina Snapshot & `ViewLayoutAudit` Tests (`UiSnapshotTests`)**:
  - `tsp_agents_tray_docked_wide` (1040×780): live running/waiting/failed/done cards, unread badge, done rollup card, `omp.tray.caption`, and `omp.composer.to` steering pill.
  - `tsp_agents_tray_docked_narrow` (560×740): verifies horizontal strip scrolling, truncation, and zero horizontal overflow/clipping under `ViewLayoutAudit`.
  - `tsp_agents_tray_peek_and_batch` (1040×780): inline `omp.tray.peek` drawer open (with `omp.tray.tail` tool events) + multi-select batch action bar active.
  - `tsp_work_tape_overlay` (1040×780) and `tsp_work_tape_overlay_narrow` (620×640): `omp.overlay.tape` (`size: "full"`) with multiple agent & job lanes, `run`/`ok`/`err` spans, nested `omp.tape.cmd` bars, and live playhead.

---

## 4. Key Decisions & Rationale

| Decision | Choice | Why |
|---|---|---|
| **Where tray & tape renderers live** | Route through existing `TspSurfaceView+Agent` (`buildAgentRole`), adding at most one focused AppKit view file for `TspTrayView` / `TspTapeView` if needed to keep `TspSurfaceView+Agent` readable. | Matches existing subsystem boundaries (`+Agent`, `+Ask`, `+Tools`, `+Usage`, `TspPickerView`). Zero new architectural layers. |
| **Tray keyboard focus mechanism** | View-local focus mode driven by `omp.tray`'s `focus` counter, intercepting keys inside `TspSurfaceView` / `TspEditorTextView` rather than making each card an `NSResponder`. | Avoids fighting `TspSurfaceView`'s strict first-responder invariant (`nativeEditorView` vs `GhosttySurfaceView`) and survives dock rebuilds without losing focus. |
| **`Option+<key>` forwarding strategy** | Forward `omp`'s specific `Option+<key>` shortcut set via `onSendRawPty` (`0x1B` + ASCII), rather than unconditionally capturing all `Option+<letter>` keys. | Fixes `Alt+A` (`å`) and every `omp` `Alt` binding regardless of Ghostty's `macos-option-as-alt` setting, while still allowing users to type macOS Option characters on non-`omp` keys if needed. |
| **Work Tape rendering technology** | Native AppKit + Core Graphics custom timeline view (`TspTapeView`) instead of `WKWebView` or nested `NSStackView`s per span. | Instant offscreen 2× Retina snapshotting (`ViewSnapshotter`), zero WebKit startup latency/memory overhead, crisp sub-pixel gridlines, and smooth live playhead ticks. |
| **Batch action encoding** | Emit `ev: "action"` with `act: "tray.batch.<op>"` and `value: "<json array of refs>"`. | Matches `omp v19.8.16`'s exact `#y(e, t)` parser (`JSON.parse(t)` expecting `string[]`). |

---

## 5. Assumptions

### Validated (against `omp v19.8.16` and `cterm` source)
- `omp` gates tray and Work Tape strictly on `features` containing `"tray"`.
- `propRef` in `omp` is serialized on the TSP wire as `"ref"`.
- `Alt+A` (`app.agents.hub`) calls `showAgentHub({ trayFirst: true })`, which increments `omp.tray`'s `focus` prop when `"tray"` is supported and items exist, and falls back to opening the Agent Hub `picker` otherwise.
- `Ctrl+S` (`app.session.observe`) opens the Agent Hub as a standard `picker` (`size: "lg"`), which `TspPickerView` already renders.
- `tray.batch.*` expects `value` to be a JSON-encoded array of string `ref`s.
- `omp.overlay.tape` is emitted with `{ role: "omp.overlay.tape", size: "full", modal: true }` and `TspSurfaceView` currently lacks a `"full"` modal sizing case.
- `TspEditorTextView` currently intercepts only `Option+P` and 7 `Ctrl` keys, directly explaining both `Alt+A → å` and `Ctrl+S` no-op.

### Needs Validation During Implementation
- **Ghostty `Ctrl+S` PTY encoding**: Verify in live `cterm` + `omp` that `forwardKey(event)` for `Ctrl+S` reaches `omp` cleanly (and is not intercepted by XON/XOFF flow control on the PTY; `omp` puts the PTY in raw mode, which disables IXON, so `forwardKey` should work identically to `Ctrl+O`/`Ctrl+R`).
- **Dock height budget when tray + peek + working row + composer are all visible simultaneously**: Verify on 780 pt and 640 pt pane heights that the existing 48% `dockMaxHeightConstraint` leaves comfortable room without squeezing `nativeEditorBox` or triggering `ViewLayoutAudit` clipping.
- **`omp.tape` `t0`/`t1` clock skew**: Verify whether `start`/`now`/`t0`/`t1` are always monotonic epoch-ms from `omp`'s `Date.now()` so live playhead extrapolation (`now + deltaMs`) aligns seamlessly between `omp` refresh ticks.

---

## 6. Trade-offs, Risks, and Open Questions

- **Trade-off — Allowlisted `Option` shortcuts vs. blanket `Option`-as-Alt**: Allowlisting `omp`'s `Alt` bindings preserves macOS Option diacritics on unbound keys, at the cost of needing to add a key if `omp` introduces a brand-new `Alt+<letter>` binding later. If users configure custom `Alt` keybindings in `omp`, we could optionally respect Ghostty's `macos-option-as-alt` setting in the future, though that is not required for this task.
- **Risk — Dock rebuild churn during live subagent streaming**: `omp` refreshes the tray frequently as subagents emit tool calls. Rebuilding the entire dock on every tick could jitter horizontal scroll position or close an open `TspOptionMenuPopover`.
  - *Mitigation*: Persist tray scroll offset, focused `ref`, and multi-selection on `TspAgentUiState`; reuse `dockLiveClockUpdaters` for elapsed timers; and preserve open popover state cleanly across non-structural updates.
- **Risk — Visual density on narrow panes (< 600 pt)**: Cards and Work Tape lane headers can easily clip or overflow in narrow split panes.
  - *Mitigation*: Enforce strict `ViewLayoutAudit` checks on narrow snapshot fixtures (560–620 pt) for both the docked tray and Work Tape overlay; adapt lane header width and card width cleanly when pane width is tight.
- **Open Question**: None blocking. All protocol contracts and keybindings are verified against the installed `omp v19.8.16`.

---

## 7. Minimal Implementation Footprint

The smallest set of existing boundaries that must change:
1. **TSP capabilities & action emission (`TspSession`)**: Advertise `"tray"` in `supportedFeatures`; ensure `sendAction` supports explicit `(act, value)` cleanly for JSON batch payloads.
2. **Keyboard shortcut forwarding (`TspEditorTextView`)**: Expand `Option+<key>` (`onSendRawPty`) and `Ctrl+<key>` (`forwardKey`) handling for `omp`'s shortcuts (`Alt+A`, `Ctrl+S`, etc.) plus tray-focus key routing when tray keyboard mode is active.
3. **Full-size modal overlay layout (`TspSurfaceView`)**: Add `.fullModal` handling in `LayerOverlayLayout` for `size: "full"` overlays (`omp.overlay.tape`), and wire `TspTapeView` live playhead updates into the existing `clockTimer`.
4. **Agents Tray & Work Tape renderers (`TspSurfaceView+Agent` + focused view helper(s) for `TspTrayView` / `TspTapeView`)**: Handle `omp.tray`, `omp.tray.card`, `omp.tray.peek`, `omp.tray.caption` (in `buildHudActivity`), `omp.composer.to`, and `omp.tape` (`omp.tape.lane`, `omp.tape.span`, `omp.tape.cmd`), storing transient tray UI state on `TspAgentUiState`.
5. **Automated tests (`TspAgentTests`, `TspTests`, `UiSnapshotTests`)**: Unit/interaction tests for capabilities, shortcut forwarding, tray navigation/batching, and tape geometry/actions, plus 2× Retina offscreen snapshots audited by `ViewLayoutAudit`.
