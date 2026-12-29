# cTerm Roadmap — `omp` Native UI (TSP)

Unsupported TSP features and component kinds in cTerm, baselined against `omp v19.8.16` (2026-12-29).

## Quick Wins

- [x] **Advertise `chart` + add `bars`/`marks`** — `buildChart` (`cterm/Tsp/TspSurfaceView+Usage.swift`) already renders `spark`, `heatmap`, and `scatter`, but `"chart"` is omitted from `TspCapabilities.supportedKinds` (`cterm/Tsp/TspSession.swift`). Add `bars` + horizontal `marks` and advertise `"chart"`.
- [x] **`strike` span token** — Render `strike` in `TspTextFormatter` as strikethrough in the current foreground color (distinct from red-tinted `del`, used for plan-covered prices in `/model`).
- [x] **`md` `links` routing (`links` feature)** — Respect `md.p.links` custom schemes and emit `action` (`act: "link"`, `value: href`) back to `omp` instead of opening externally.
- [x] **`diff` `stream` flag** — Keep `mode: "auto"` unified while `stream: true` so late long lines do not flip the layout mid-stream.
- [x] **Advertise `adopt` feature** — `TspSession` already parses `o` with `adopt: true`; verify behavior and advertise `"adopt"` in `supportedFeatures`.

## High Priority

- [x] **Windowed pickers (`window` feature + `range` event)** — Support `picker.p.window = { at, size }` with placeholder rows and `ev: "range"` requests on scroll for fast `/resume` and large pickers.
- [x] **Editable composer paste chips + chip preview popover** — Support `omp.composer.chip` (`kind: "paste"`, `expansion`) preview/editing popover emitting `ev: "change"`.
- [ ] **Native `/settings` (`prefs` kind + `aside` feature + `change` event)** — Implement `TspPrefsView` (sidebar pages, search, switches, choices, numbers, text, keybinds, multi-select, actions), `aside` docking, and `ev: "change"`.
- [ ] **Agents tray & Work Tape (`tray` feature, `omp.tray`, `omp.tape`)** — Docked live subagent/job card strip over the composer with keyboard navigation, peek, per-agent `switchModel`, grouped `tray.batch.*` actions, and `omp.tape` timeline.

## Medium Priority

- [ ] **Inline `media`, `web`, and `attachment` kinds** — Native viewer for local/git-rev media files (`media`: video/audio/PDF/SVG/images with linked pan/zoom), inline WKWebView embeds (`web`), and rich file attachment chips/tiles (`attachment`).
- [ ] **Native LaTeX math (`math` kind)** — Render inline and display math natively instead of raw TeX fallback.
- [ ] **Dropdown command menus (`menu` kind)** — Trigger buttons with dropdown menus, submenus, check/radio items, and split-button integration (`buttons` `variant: "split"`).
- [ ] **Rich `code` annotations (`nums`, `folds`, `marks`, `overview`)** — Non-contiguous line numbers (`…` gaps), collapsible folds with heat sparklines, `heat`/`wash` line highlights, and clickable overview minimap strip.
- [ ] **Editable/commentable Markdown docs (`doc` kind)** — Support double-click in-place editing (`ev: "change"`, `ev: "editing"`) and selection-anchored comments (`ev: "comment"`, `ev: "uncomment"`).
- [ ] **Rich `hovercard` popovers** — Mount arbitrary `TspPropNode` trees in a floating popover on hover instead of flattening `hovercard` to plain tooltip text.

## Low Priority / Niche

- [ ] **`el` kind + program stylesheets (`styles` feature, `s` verb)** — HTML/CSS surfaces (currently used in `omp` for the `/resume` fork conversation graph).
- [ ] **Image annotator (`annotate` feature)** — In-terminal draw/crop annotator on `image` nodes returning `TspPicture` via `ev: "change"`.
- [ ] **Remote live audio (`live-audio` feature)** — WebRTC audio routing from remote viewers for `/live` (`audio-endpoints`, `live-offer`/`live-answer`/`live-mute`/`live-close`, `live-levels`, `live-ended`).
- [ ] **Misc protocol additions** — `tree` kind, `flow` surface mode, `editor.sendable` + `ev: "send"`, `editor.typeahead`, `omp.composer.bar` `hostChips` + `ev: "checkout"`, `ev: "features"`.
