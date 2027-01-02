import AppKit
import Foundation
import XCTest

/// Offscreen AppKit UI snapshot & layout-invariant test suite for `TspSurfaceView` and `TabBarView`.
///
/// Renders realistic recorded TSP / tab bar fixtures into `.build/snapshots/*.png` (or `CTERM_SNAPSHOT_DIR`)
/// without stealing window focus, and asserts layout invariants (zero invalid frames, zero collapsed text,
/// zero horizontal overflow, proper scroll/focus retention).
@MainActor
final class UiSnapshotTests: XCTestCase {
    private static var snapshotDirectory: URL {
        if let envDir = ProcessInfo.processInfo.environment["CTERM_SNAPSHOT_DIR"], !envDir.isEmpty {
            return URL(fileURLWithPath: envDir, isDirectory: true)
        }
        // Resolve repo root from this test source file path (`<repo>/ctermTests/UiSnapshotTests.swift`).
        let sourceURL = URL(fileURLWithPath: #filePath)
        let repoRoot = sourceURL.deletingLastPathComponent().deletingLastPathComponent()
        return repoRoot.appendingPathComponent(".build/snapshots", isDirectory: true)
    }

    private func makeOffscreenWindow(width: CGFloat, height: CGFloat, contentView: NSView) -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = .black
        contentView.frame = NSRect(x: 0, y: 0, width: width, height: height)
        window.contentView = contentView
        contentView.layoutSubtreeIfNeeded()
        return window
    }

    private func renderAndAudit(
        name: String,
        view: NSView,
        window: NSWindow,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        _ = window
        view.layoutSubtreeIfNeeded()
        let audit = ViewLayoutAudit.audit(view)
        XCTAssertTrue(
            audit.invalidFrames.isEmpty,
            "[\(name)] invalid frames: \(audit.invalidFrames)",
            file: file,
            line: line
        )
        XCTAssertTrue(
            audit.zeroSizeVisibleTexts.isEmpty,
            "[\(name)] zero-sized visible texts: \(audit.zeroSizeVisibleTexts)",
            file: file,
            line: line
        )
        XCTAssertTrue(
            audit.zeroSizeVisibleControls.isEmpty,
            "[\(name)] zero-sized visible controls: \(audit.zeroSizeVisibleControls)",
            file: file,
            line: line
        )
        XCTAssertTrue(
            audit.clippedVisibleTexts.isEmpty,
            "[\(name)] clipped visible texts: \(audit.clippedVisibleTexts)",
            file: file,
            line: line
        )
        XCTAssertTrue(
            audit.horizontalOverflows.isEmpty,
            "[\(name)] horizontal overflows: \(audit.horizontalOverflows)",
            file: file,
            line: line
        )
        XCTAssertTrue(
            audit.siblingOverlaps.isEmpty,
            "[\(name)] sibling overlaps: \(audit.siblingOverlaps)",
            file: file,
            line: line
        )
        XCTAssertTrue(
            audit.singleLineMultilineVoids.isEmpty,
            "[\(name)] single-line newline voids: \(audit.singleLineMultilineVoids)",
            file: file,
            line: line
        )
        let rep2x = try ViewSnapshotter.captureBitmap(view, scale: 2.0)
        VisualInvariantAudit.audit(view, name: name, preRendered2x: rep2x, file: file, line: line)

        if ProcessInfo.processInfo.environment["CTERM_SKIP_SNAPSHOT_WRITE"] == "1" {
            XCTAssertGreaterThan(rep2x.pixelsWide, 0, file: file, line: line)
            XCTAssertGreaterThan(rep2x.pixelsHigh, 0, file: file, line: line)
        } else {
            let outURL = Self.snapshotDirectory.appendingPathComponent("\(name).png")
            let dims = try ViewSnapshotter.writeBitmap(rep2x, to: outURL)
            XCTAssertGreaterThan(dims.width, 0, file: file, line: line)
            XCTAssertGreaterThan(dims.height, 0, file: file, line: line)
            XCTAssertTrue(FileManager.default.fileExists(atPath: outURL.path), file: file, line: line)
        }
    }

    // MARK: - Fixture 1: Full Conversation (Markdown, Code, Diff, Tool Card, Composer Dock)

    func testSnapshotTspConversationCodeDiffAndComposer() throws {
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:conv","mode":"inline","title":"cterm — Autonomous Harness"}"#.utf8))

        let frame = #"""
        f;{"sf":"s:conv","s":1,"ops":[
          ["add","main","s:conv",null,{"id":"main","k":"col"}],
          ["add","u1","main",null,{"id":"u1","k":"card","p":{"tone":"user","title":"You"},"c":[
            {"id":"u1/md","k":"md","p":{"text":"Add `--control-socket` and an offscreen snapshot harness so UI regressions are caught automatically."}}
          ]}],
          ["add","t1","main",null,{"id":"t1","k":"tool","p":{"title":"edit cterm/AppDelegate.swift","status":"done","tone":"success","summary":"+42 -6 lines"},"c":[
            {"id":"t1/diff","k":"diff","p":{"text":"@@ -40,6 +40,10 @@\n static func main() {\n-    application.setActivationPolicy(.regular)\n+    let config = ControlLaunchConfig.parse()\n+    application.setActivationPolicy(config.noActivate ? .accessory : .regular)\n     application.run()\n }"}}
          ]}],
          ["add","a1","main",null,{"id":"a1","k":"card","p":{"title":"Assistant"},"c":[
            {"id":"a1/md","k":"md","p":{"text":"### Implemented Control Socket + Snapshot Tests\n\n- `--control-socket <path>` speaks NDJSON over a user-only Unix socket.\n- `--no-activate` launches as an accessory app so your desktop focus stays untouched.\n- Deterministic 2x Retina snapshots render directly into `.build/snapshots/`."}},
            {"id":"a1/code","k":"code","p":{"lang":"bash","text":"Scripts/cterm-e2e.sh --config Debug\nScripts/cterm-ctl.sh /tmp/ctrl.sock screenshot /tmp/out.png tsp"}}
          ]}],
          ["add","dock","s:conv",null,{"id":"dock","k":"col"}],
          ["add","ed","dock",null,{"id":"ed","k":"col","p":{"role":"omp.editor"},"c":[
            {"id":"line","k":"row","p":{"role":"omp.composer.line"},"c":[
              {"id":"input","k":"editor","p":{"text":"Run snapshot suite and inspect diff","cursor":35,"placeholder":"Ask"}}
            ]},
            {"id":"bar","k":"status","p":{"role":"omp.status"},"c":[
              {"id":"seg1","k":"seg","p":{"text":"main","icon":"branch","tone":"success"}},
              {"id":"seg2","k":"seg","p":{"text":"gemini-4-neon","icon":"model","tone":"info"}},
              {"id":"seg3","k":"seg","p":{"text":"18% ctx","tone":"muted"}}
            ]}
          ]}],
          ["focus","input"]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))

        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        view.workingDirectoryProvider = { "~/src/cterm" }
        view.sessionNameProvider = { "Autonomous Harness" }
        let window = makeOffscreenWindow(width: 1040, height: 780, contentView: view)
        view.renderNow()

        let state = view.debugInspectionState
        XCTAssertEqual(state["active"] as? Bool, true)
        XCTAssertEqual(state["using_native_editor"] as? Bool, true)
        XCTAssertEqual(state["native_editor_text"] as? String, "Run snapshot suite and inspect diff")
        XCTAssertTrue(window.firstResponder is TspEditorTextView, "Native editor should hold focus")

        try renderAndAudit(name: "tsp_conversation_code_diff", view: view, window: window)
    }

    // MARK: - Fixture 2: Narrow Pane (Working Timer, Table, Checklist, Stats, Toast)

    func testSnapshotTspNarrowWorkingTableChecklistToast() throws {
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:narrow","mode":"inline","title":"Narrow Pane"}"#.utf8))

        let frame = #"""
        f;{"sf":"s:narrow","s":1,"ops":[
          ["add","main","s:narrow",null,{"id":"main","k":"col"}],
          ["add","stats","main",null,{"id":"stats","k":"stats","p":{"items":[
            {"label":"Tests","value":"42/42","tone":"success"},
            {"label":"Latency","value":"1.4s","tone":"info"},
            {"label":"Overflows","value":"0","tone":"muted"}
          ]}}],
          ["add","tbl","main",null,{"id":"tbl","k":"table","p":{"headers":["Target","Time","Status"],"rows":[
            ["PaneTreeTests","0.4s","PASS"],
            ["TspTests","1.9s","PASS"],
            ["UiSnapshotTests","1.1s","PASS"]
          ]}}],
          ["add","chk","main",null,{"id":"chk","k":"checklist","p":{"items":[
            {"label":"Build Debug app","status":"done"},
            {"label":"Run offscreen snapshots","status":"done"},
            {"label":"Verify live E2E socket","status":"active"},
            {"label":"Visual inspection","status":"pending"}
          ]}}],
          ["add","toast","main",null,{"id":"toast","k":"toast","p":{"text":"Snapshots saved to .build/snapshots/","tone":"info"}}],
          ["add","dock","s:narrow",null,{"id":"dock","k":"col"}],
          ["add","working","dock",null,{"id":"working","k":"row","p":{"role":"omp.working","align":"center","gap":"sm"},"c":[
            {"id":"w/spin","k":"spinner","p":{"style":"starburst","tone":"accent"}},
            {"id":"w/elapsed","k":"elapsed","p":{"age":14200,"format":"short"}},
            {"id":"w/sep","k":"text","p":{"text":"·","role":"omp.working.sep"}},
            {"id":"w/label","k":"shimmer","p":{"spans":[{"t":"Running E2E smoke check..."}],"role":"omp.working.label"}},
            {"id":"w/fill","k":"row","p":{"grow":1}},
            {"id":"w/stop","k":"row","p":{"role":"omp.working.stop","gap":"xs","align":"center"},"c":[
              {"id":"w/stop/k","k":"kbd","p":{"keys":["esc"]}},
              {"id":"w/stop/t","k":"text","p":{"text":"Stop"}}
            ]}
          ]}],
          ["add","ed","dock",null,{"id":"ed","k":"col","p":{"role":"omp.editor"},"c":[
            {"id":"line","k":"row","p":{"role":"omp.composer.line"},"c":[
              {"id":"input","k":"editor","p":{"text":"","cursor":0,"placeholder":"Ask anything"}}
            ]}
          ]}],
          ["focus","input"]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))

        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        let window = makeOffscreenWindow(width: 580, height: 740, contentView: view)
        view.renderNow()

        try renderAndAudit(name: "tsp_working_table_checklist_narrow", view: view, window: window)
    }

    // MARK: - Fixture 3: Overlay / Picker Screen

    func testSnapshotTspPickerOverlay() throws {
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:pick","mode":"screen","title":"Command Picker"}"#.utf8))

        let frame = #"""
        f;{"sf":"s:pick","s":1,"ops":[
          ["add","main","s:pick",null,{"id":"main","k":"col"}],
          ["add","p1","main",null,{"id":"p1","k":"picker","p":{"title":"Switch Session","placeholder":"Filter sessions...","query":"cterm","selected":"i1","items":[
            {"id":"i0","label":"isolate-cloud — node-tracker","detail":"~/src/isolate-cloud"},
            {"id":"i1","label":"cterm — autonomous e2e harness","detail":"~/src/cterm"},
            {"id":"i2","label":"ghostty — tsp patch rebase","detail":"~/src/cterm/Vendor/ghostty"}
          ]}}],
          ["add","dock","s:pick",null,{"id":"dock","k":"col"}],
          ["add","hints","dock",null,{"id":"hints","k":"row","p":{"gap":"md","align":"center"},"c":[
            {"id":"h1","k":"kbd","p":{"keys":["↑","↓"]}},
            {"id":"h1t","k":"text","p":{"text":"Navigate","tone":"muted"}},
            {"id":"h2","k":"kbd","p":{"keys":["↵"]}},
            {"id":"h2t","k":"text","p":{"text":"Open","tone":"muted"}},
            {"id":"h3","k":"kbd","p":{"keys":["esc"]}},
            {"id":"h3t","k":"text","p":{"text":"Cancel","tone":"muted"}}
          ]}]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))

        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        let window = makeOffscreenWindow(width: 860, height: 560, contentView: view)
        view.renderNow()

        try renderAndAudit(name: "tsp_picker_overlay", view: view, window: window)
    }

    func testSnapshotTspModelPickerSnugPopup() throws {
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:mpop","mode":"inline","title":"omp"}"#.utf8))

        let frame = #"""
        f;{"sf":"s:mpop","s":1,"ops":[
          ["add","main","s:mpop",null,{"id":"main","k":"col"}],
          ["add","layer","s:mpop",null,{"id":"layer","k":"col"}],
          ["add","p1","layer",null,{"id":"p1","k":"picker","p":{
            "density":"snug",
            "noun":"models",
            "total":549,
            "placeholder":"Search, @ for roles...",
            "query":"",
            "selected":"m1",
            "columns":[{"id":"speed"},{"id":"price"}],
            "tabs":[
              {"id":"anthropic","label":"Anthropic","count":23},
              {"id":"vertex","label":"Google Vertex AI","count":43},
              {"id":"openai","label":"OpenAI","count":18}
            ],
            "order":[
              {"group":"recent","label":"Recent","count":18},
              "m1","m2","m3"
            ],
            "items":[
              {"id":"m1","label":"Gemini 4 Neon","mono":true,"facts":{"speed":"59 · 73","price":"$3·15"}},
              {"id":"m2","label":"Gemini Helium","mono":true,"facts":{"speed":"55 · 108","price":"$1.5·7.5"}},
              {"id":"m3","label":"GPT-6.2 Sol","mono":true,"facts":{"speed":"54 · 62","price":"$2·10"}}
            ],
            "actions":[
              {"id":"roles","label":"Task / Main","keys":["alt p"]}
            ]
          }}]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))

        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        let window = makeOffscreenWindow(width: 860, height: 560, contentView: view)
        view.renderNow()

        try renderAndAudit(name: "tsp_model_picker_snug_popup", view: view, window: window)
    }

    /// Model picker side preview: multi-character badges (capabilities and wrapping Roles pills)
    /// must size to their full label width instead of collapsing to square pills.
    func testSnapshotTspModelPickerSidePreviewBadges() throws {
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:mp","mode":"screen","title":"Select Model"}"#.utf8))

        let roles = ["default", "smol", "slow", "vision", "plan", "commit", "tiny", "mini", "task", "opus", "neon", "sol", "helium", "astra"]
        let roleNodes = roles.enumerated().map { idx, name in
            #"{"id":"role_\#(idx)","k":"badge","p":{"text":"\#(name)","tone":"muted"}}"#
        }.joined(separator: ",")

        let frame = #"""
        f;{"sf":"s:mp","s":1,"ops":[
          ["add","main","s:mp",null,{"id":"main","k":"col"}],
          ["add","p1","main",null,{"id":"p1","k":"picker","p":{"title":"Select Model","size":"screen","preview":"side","selected":"m1","items":[
            {"id":"m1","label":"Gemini 4 Neon","detail":"google-vertex/gemini-4-neon"},
            {"id":"m2","label":"Claude Opus 5.5","detail":"anthropic/claude-opus-5-5"}
          ]},"c":[
            {"id":"pv","k":"col","p":{"gap":"sm"},"c":[
              {"id":"pv_title","k":"text","p":{"text":"Gemini 4 Neon"}},
              {"id":"pv_id","k":"text","p":{"spans":[{"t":"google-vertex/gemini-4-neon","s":"mono"}]}},
              {"id":"pv_caps","k":"row","p":{"gap":"xs","wrap":true},"c":[
                {"id":"cap_cur","k":"badge","p":{"text":"current","tone":"success"}},
                {"id":"cap_rea","k":"badge","p":{"text":"reasoning","tone":"muted"}},
                {"id":"cap_vis","k":"badge","p":{"text":"vision","tone":"muted"}},
                {"id":"cap_sq","k":"badge","p":{"text":"V","tone":"muted"}}
              ]},
              {"id":"pv_roles_lbl","k":"text","p":{"text":"Roles","tone":"muted"}},
              {"id":"pv_roles","k":"row","p":{"gap":"xs","wrap":true},"c":[\#(roleNodes)]}
            ]}
          ]}]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))

        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        let window = makeOffscreenWindow(width: 900, height: 560, contentView: view)
        view.renderNow()

        try renderAndAudit(name: "tsp_model_picker_side_preview_badges", view: view, window: window)

        func findView(withIdentifier id: String, in root: NSView) -> NSView? {
            if root.identifier?.rawValue == id { return root }
            for sub in root.subviews {
                if let hit = findView(withIdentifier: id, in: sub) { return hit }
            }
            return nil
        }

        for id in ["tsp:cap_cur", "tsp:cap_rea", "tsp:cap_vis", "tsp:role_0", "tsp:role_5", "tsp:role_12"] {
            let badge = try XCTUnwrap(findView(withIdentifier: id, in: view), "Missing badge \(id)")
            let label = try XCTUnwrap(badge.subviews.compactMap { $0 as? NSTextField }.first, "Missing label in \(id)")
            XCTAssertGreaterThanOrEqual(
                label.bounds.width,
                label.intrinsicContentSize.width - 1,
                "Badge \(id) (\(label.stringValue)) clipped: bounds=\(label.bounds.width) intrinsic=\(label.intrinsicContentSize.width)"
            )
            XCTAssertGreaterThan(badge.bounds.width, badge.bounds.height + 8, "Multi-char badge \(id) should be wider than square")
        }

        let squareBadge = try XCTUnwrap(findView(withIdentifier: "tsp:cap_sq", in: view))
        XCTAssertGreaterThanOrEqual(squareBadge.bounds.width, squareBadge.bounds.height - 0.5)
    }

    /// Full `/model` picker workflow: Scopes sidebar + Tabs + aligned columns + role chips + Pareto frontier
    /// scatter chart -> Role assignment strip -> Thinking level strip -> Roles scope with wrapping footer & text strip.
    func testSnapshotTspModelPickerFullWorkflow() throws {
        var sentPayloads: [String] = []
        let session = TspSession(role: .authoritative) { data in
            sentPayloads.append(String(decoding: data, as: UTF8.self))
        }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:models","mode":"inline","title":"omp"}"#.utf8))

        let openFrame = #"""
        f;{"sf":"s:models","s":1,"ops":[
          ["add","main","s:models",null,{"id":"main","k":"col"}],
          ["add","layer","s:models",null,{"id":"layer","k":"col"}],
          ["add","layer/0","layer",null,{"id":"layer/0","k":"picker","p":{
            "title":"Models",
            "icon":"cpu",
            "size":"lg",
            "layout":"rows",
            "preview":"side",
            "focus":"scopes",
            "scope":"all",
            "tab":"all",
            "noun":"models",
            "total":878,
            "query":"",
            "cursor":0,
            "placeholder":"Search models…",
            "selected":"google-vertex/gemini-4-neon",
            "current":["google-vertex/gemini-4-neon"],
            "columns":[
              {"id":"int","head":"Int","format":"num","priority":4},
              {"id":"speed","head":"t/s","format":"num","priority":3},
              {"id":"ctx","head":"Ctx","format":"num","priority":1},
              {"id":"price","head":"$/M","format":"price","priority":2}
            ],
            "tabs":[
              {"id":"all","label":"All","count":878},
              {"id":"chat","label":"Chat","count":550},
              {"id":"tiny","label":"Tiny","count":8},
              {"id":"image","label":"Image","count":84},
              {"id":"stt","label":"STT","count":20},
              {"id":"judge","label":"Judge","count":75}
            ],
            "scopes":[
              {"id":"roles","label":"Roles","icon":"sparkles","count":21},
              {"id":"all","label":"All models","icon":"list","count":878},
              {"id":"provider:anthropic","label":"Anthropic","group":"Providers","count":23,"dot":"success","mark":{"text":"An","seed":"anthropic"}},
              {"id":"provider:google-vertex","label":"Google Vertex AI","group":"Providers","count":43,"dot":"success","mark":{"text":"GV","seed":"google-vertex"}},
              {"id":"provider:openai-codex","label":"OpenAI Codex","group":"Providers","count":17,"dot":"success","mark":{"text":"OC","seed":"openai-codex"}},
              {"id":"provider:openrouter","label":"OpenRouter","group":"Providers","count":710,"dot":"success","mark":{"text":"Op","seed":"openrouter"}},
              {"id":"provider:cerebras","label":"Cerebras","group":"Not signed in","disabled":"Sign in with /login","dot":"muted","mark":{"text":"Ce","seed":"cerebras"}}
            ],
            "items":[
              {"id":"google-vertex/gemini-4-neon","label":"Google Vertex AI/gemini-4-neon","mono":true,"mark":{"text":"GV","seed":"google-vertex"},"facts":{"int":"59","speed":"73","ctx":1048576,"price":"$3·15"},"chips":[{"text":"default","on":true,"dot":"thinkingMedium"},{"text":"advisor","on":true,"dot":"thinkingHigh"},{"text":"neon","on":true,"dot":"thinkingMedium"}]},
              {"id":"google-vertex/gemini-helium","label":"Google Vertex AI/gemini-helium","mono":true,"mark":{"text":"GV","seed":"google-vertex"},"facts":{"int":"55","speed":"108","ctx":1048576,"price":"$1.5·7.5"},"chips":[{"text":"smol","on":true,"dot":"thinkingMedium"},{"text":"tiny","on":false,"auto":true,"dot":"thinkingMedium"},{"text":"helium","on":true,"dot":"thinkingMedium"}]},
              {"id":"openai-codex/gpt-6.2-sol","label":"OpenAI Codex/gpt-6.2-sol","mono":true,"mark":{"text":"OC","seed":"openai-codex"},"facts":{"int":"54","speed":"62","ctx":500000,"price":"$2·10"},"chips":[{"text":"slow","on":true,"dot":"thinkingHigh"},{"text":"task","on":true,"dot":"thinkingMedium"},{"text":"sol","on":true,"dot":"thinkingMedium"}]},
              {"id":"anthropic/claude-opus-5-5","label":"Anthropic/claude-opus-5-5","mono":true,"mark":{"text":"An","seed":"anthropic"},"facts":{"int":"55","speed":"100","ctx":1048576,"price":"$4·20"},"chips":[{"text":"opus","on":true,"dot":"thinkingMedium"}]}
            ],
            "actions":[
              {"id":"assign","label":"Assign role","keys":["enter"],"primary":true},
              {"id":"close","label":"Close","keys":["esc"],"end":true}
            ]
          },"c":[
            {"id":"layer/0/frontier","k":"chart","p":{"kind":"scatter","size":"lg","xLog":true,"xUnit":"$","xLabel":"$/M","yLabel":"Int","frontier":"up-left","selected":"google-vertex/gemini-4-neon","points":[
              {"id":"openrouter/tiny","label":"Tiny Fast","x":0.15,"y":28,"size":240},
              {"id":"google-vertex/gemini-helium","label":"Gemini Helium","x":1.5,"y":55,"size":108},
              {"id":"openai-codex/gpt-6.2-sol","label":"GPT-6.2 Sol","x":2.1,"y":54,"size":62},
              {"id":"google-vertex/gemini-4-neon","label":"Gemini 4 Neon","x":3.15,"y":59,"size":73},
              {"id":"anthropic/claude-opus-5-5","label":"Claude Opus 5.5","x":4.2,"y":55,"size":100},
              {"id":"openai-codex/gpt-6.3-astra","label":"GPT-6.3 Astra","x":8.4,"y":61,"size":45}
            ]}},
            {"id":"layer/0/1","k":"text","p":{"role":"omp.picker.title","text":"Gemini 4 Neon"}},
            {"id":"layer/0/2","k":"text","p":{"spans":[{"t":"google-vertex/gemini-4-neon","s":"mono"}]}},
            {"id":"layer/0/3","k":"row","p":{"wrap":true,"gap":"xs"},"c":[
              {"id":"layer/0/3/0","k":"badge","p":{"text":"current","tone":"success"}},
              {"id":"layer/0/3/1","k":"badge","p":{"text":"reasoning"}},
              {"id":"layer/0/3/2","k":"badge","p":{"text":"vision"}}
            ]},
            {"id":"layer/0/4","k":"kv","p":{"items":[
              {"k":[{"t":"Context","s":"muted"}],"v":[{"t":"1,048,576","s":"mono"}]},
              {"k":[{"t":"Price","s":"muted"}],"v":[{"t":"$3 in · $15 out","s":"mono"}]}
            ]}}
          ]}]
        ]}
        """#
        session.handleApcPayload(Data(openFrame.utf8))

        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        let window = makeOffscreenWindow(width: 1200, height: 800, contentView: view)
        view.renderNow()
        try renderAndAudit(name: "tsp_model_picker_open", view: view, window: window)

        // 2. Role assignment strip (`focus: "strip"`, 18 roles wrapped in flow strip)
        let roleStripFrame = #"""
        f;{"sf":"s:models","s":2,"ops":[
          ["set","layer/0",{
            "focus":"strip",
            "actions":[
              {"id":"stripApply","label":"Assign / clear","keys":["enter"],"primary":true},
              {"id":"close","label":"Cancel","keys":["esc"],"end":true}
            ],
            "strip":{
              "label":[{"t":"Assign ","s":"muted"},{"t":"gemini-4-neon","s":"mono"},{"t":" to","s":"muted"}],
              "selected":"1",
              "items":[
                {"id":"0","label":"default","on":true,"dot":"thinkingMedium"},
                {"id":"1","label":"smol"},
                {"id":"2","label":"slow"},
                {"id":"3","label":"vision"},
                {"id":"4","label":"plan"},
                {"id":"5","label":"commit"},
                {"id":"6","label":"tiny"},
                {"id":"7","label":"memory"},
                {"id":"8","label":"task"},
                {"id":"9","label":"advisor","on":true,"dot":"thinkingHigh"},
                {"id":"10","label":"widget"},
                {"id":"11","label":"judge"},
                {"id":"12","label":"opus"},
                {"id":"13","label":"neon","on":true,"dot":"thinkingMedium"},
                {"id":"14","label":"sol"},
                {"id":"15","label":"helium"},
                {"id":"16","label":"astra"},
                {"id":"17","label":"fallback"}
              ]
            }
          }]
        ]}
        """#
        session.handleApcPayload(Data(roleStripFrame.utf8))
        view.renderNow()
        try renderAndAudit(name: "tsp_model_picker_role_strip", view: view, window: window)

        // Verify clicking a strip chip emits `act: "strip", value: "1"`
        func findInteractiveBox(withLabel text: String, in root: NSView) -> TspInteractiveBox? {
            if let box = root as? TspInteractiveBox {
                for sub in box.subviews {
                    if let lbl = sub as? NSTextField, lbl.stringValue == text {
                        return box
                    }
                }
            }
            for sub in root.subviews {
                if let hit = findInteractiveBox(withLabel: text, in: sub) { return hit }
            }
            return nil
        }
        let smolChip = try XCTUnwrap(findInteractiveBox(withLabel: "smol", in: view), "Role strip chip 'smol' must be mounted")
        let clickEvent = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ))
        sentPayloads.removeAll()
        smolChip.onClick?(clickEvent)
        XCTAssertTrue(
            sentPayloads.contains { $0.contains(#""act":"strip""#) && $0.contains(#""value":"1""#) },
            "Clicking role strip chip must emit action strip=1, got \(sentPayloads)"
        )

        // 3. Thinking level strip (`focus: "strip"`, thinking levels with dots)
        let thinkingStripFrame = #"""
        f;{"sf":"s:models","s":3,"ops":[
          ["set","layer/0",{
            "focus":"strip",
            "actions":[
              {"id":"stripApply","label":"Apply","keys":["enter"],"primary":true},
              {"id":"close","label":"Keep","keys":["esc"],"end":true}
            ],
            "strip":{
              "label":[{"t":"Thinking for ","s":"muted"},{"t":"smol","s":"strong"},{"t":" · ","s":"muted"},{"t":"gemini-4-neon","s":"mono"}],
              "selected":"3",
              "items":[
                {"id":"0","label":"inherit"},
                {"id":"1","label":"auto"},
                {"id":"2","label":"low","dot":"thinkingLow"},
                {"id":"3","label":"medium","on":true,"dot":"thinkingMedium"},
                {"id":"4","label":"high","dot":"thinkingHigh"},
                {"id":"5","label":"xhigh","dot":"thinkingXhigh"}
              ]
            }
          }]
        ]}
        """#
        session.handleApcPayload(Data(thinkingStripFrame.utf8))
        view.renderNow()
        try renderAndAudit(name: "tsp_model_picker_thinking_strip", view: view, window: window)

        // 4. Roles scope with 9 wrapping footer actions + styled subtitle spans + text-input strip
        let rolesScopeFrame = #"""
        f;{"sf":"s:models","s":4,"ops":[
          ["set","layer/0",{
            "focus":"strip",
            "scope":"roles",
            "subtitle":[{"t":"Assigning "},{"t":"DEFAULT","s":"strong"}],
            "columns":[
              {"id":"model","head":"Model","format":"text","priority":2},
              {"id":"thinking","head":"Thinking","format":"dim","priority":1}
            ],
            "items":[
              {"id":"role:default","label":"DEFAULT","detail":"Default","badges":[{"text":"cycle 2","tone":"accent"}],"facts":{"model":"google-vertex/gemini-4-neon","thinking":"medium"}},
              {"id":"role:smol","label":"SMOL","detail":"Fast","badges":[{"text":"cycle 1","tone":"accent"}],"facts":{"model":"google-vertex/gemini-helium","thinking":"medium"}},
              {"id":"role:vision","label":"VISION","detail":"Vision","tone":"muted","facts":{"model":"—"}}
            ],
            "selected":"role:default",
            "strip":{
              "items":[],
              "label":[{"t":"New role name ","s":"muted"},{"t":"review","s":"mono"},{"t":"▏","s":"accent"},{"t":"  letters, digits, - and _","s":"dim"}]
            },
            "actions":[
              {"id":"roles:pick","label":"Pick model","keys":["enter"]},
              {"id":"roles:fallback","label":"Add fallback","keys":["f"]},
              {"id":"roles:clear","label":"Clear","keys":["x"]},
              {"id":"roles:thinking","label":"Thinking","keys":["t"]},
              {"id":"roles:compaction","label":"Compaction limit","keys":["k"]},
              {"id":"roles:cycle","label":"Leave cycle","keys":["c"]},
              {"id":"roles:new","label":"New role","keys":["n"]},
              {"id":"roles:save","label":"Save preset","keys":["s"]},
              {"id":"close","label":"Close","keys":["esc"],"end":true}
            ]
          }]
        ]}
        """#
        session.handleApcPayload(Data(rolesScopeFrame.utf8))
        view.renderNow()
        try renderAndAudit(name: "tsp_model_picker_roles_scope", view: view, window: window)
    }

    /// `Alt+P` compact session model picker: full-width list (omitting the `preview: "aside"`
    /// Frontier chart), `p.level` thinking selector bar, `head: true` Task/Main action, provider
    /// scope chips with "All", provider labels on rows, and role chips.
    func testSnapshotTspAltPModelPicker() throws {
        var sentPayloads: [String] = []
        let session = TspSession(role: .authoritative) { data in
            sentPayloads.append(String(decoding: data, as: UTF8.self))
        }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:altp","mode":"inline","title":"omp"}"#.utf8))

        let frame = #"""
        f;{"sf":"s:altp","s":1,"ops":[
          ["add","main","s:altp",null,{"id":"main","k":"col"}],
          ["add","layer","s:altp",null,{"id":"layer","k":"col"}],
          ["add","layer/0","layer",null,{"id":"layer/0","k":"picker","p":{
            "size":"md",
            "density":"snug",
            "preview":"aside",
            "scope":"all",
            "scopeStyle":"rail",
            "noun":"models",
            "total":550,
            "query":"neo",
            "cursor":3,
            "placeholder":"Search, @ for roles…",
            "selected":"google-vertex/gemini-4-neon",
            "current":["google-vertex/gemini-4-neon"],
            "hits":{"google-vertex/gemini-4-neon":[[9,13]]},
            "columns":[
              {"id":"int","head":"Int","format":"num","priority":4},
              {"id":"speed","head":"t/s","format":"num","priority":3},
              {"id":"ctx","head":"Ctx","format":"num","priority":1},
              {"id":"price","head":"$/M","format":"price","priority":2}
            ],
            "scopes":[
              {"id":"provider:anthropic","label":"Anthropic","count":23,"mark":{"text":"An","seed":"anthropic"}},
              {"id":"provider:google-vertex","label":"Google Vertex AI","count":43,"mark":{"text":"GV","seed":"google-vertex"}},
              {"id":"provider:openai-codex","label":"OpenAI Codex","count":16,"mark":{"text":"OC","seed":"openai-codex"}}
            ],
            "items":[
              {"id":"google-vertex/gemini-4-neon","label":"Gemini 4 Neon","mono":true,"mark":{"text":"GV","seed":"google-vertex"},"facts":{"int":"59","speed":"74","ctx":1048576,"price":"$3·15"},"chips":[{"text":"default","on":true,"dot":"thinkingMedium"},{"text":"advisor","on":true,"dot":"thinkingHigh"}]},
              {"id":"openai-codex/gpt-6.2-sol","label":"GPT-6.2 Sol","mono":true,"mark":{"text":"OC","seed":"openai-codex"},"facts":{"int":"54","speed":"62","ctx":500000,"price":"$2·10"},"chips":[{"text":"slow","on":true,"dot":"thinkingHigh"},{"text":"task","on":true,"dot":"thinkingMedium"}]}
            ],
            "level":{
              "icon":"brain",
              "label":"Thinking",
              "value":"medium",
              "keys":["left","right"],
              "steps":[
                {"id":"auto","label":"Auto"},
                {"id":"low","label":"Low"},
                {"id":"medium","label":"Med"},
                {"id":"high","label":"High"},
                {"id":"xhigh","label":"XHigh"}
              ]
            },
            "actions":[
              {"id":"task","head":true,"icon":"users","label":"Task / Main","keys":["alt","p"],"on":false}
            ]
          },"c":[
            {"id":"layer/0/frontier-head","k":"text","p":{"role":"omp.picker.title","text":"Frontier"}},
            {"id":"layer/0/frontier","k":"chart","p":{"kind":"scatter","xLog":true,"xUnit":"$","xLabel":"$/M","yLabel":"Int","frontier":"up-left","selected":"google-vertex/gemini-4-neon","points":[
              {"id":"google-vertex/gemini-helium","label":"Gemini Helium","x":1.5,"y":55,"size":108},
              {"id":"google-vertex/gemini-4-neon","label":"Gemini 4 Neon","x":3.15,"y":59,"size":73},
              {"id":"openai-codex/gpt-6.2-sol","label":"GPT-6.2 Sol","x":2.1,"y":54,"size":62}
            ]}}
          ]}]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))

        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        let window = makeOffscreenWindow(width: 980, height: 640, contentView: view)
        view.renderNow()
        try renderAndAudit(name: "tsp_model_picker_alt_p", view: view, window: window)

        // Verify clicking a level step emits `act: "level", value: "high"`
        func findInteractiveBox(withLabel text: String, in root: NSView) -> TspInteractiveBox? {
            if let box = root as? TspInteractiveBox {
                for sub in box.subviews {
                    if let lbl = sub as? NSTextField, lbl.stringValue == text {
                        return box
                    }
                }
            }
            for sub in root.subviews {
                if let hit = findInteractiveBox(withLabel: text, in: sub) { return hit }
            }
            return nil
        }
        let highStep = try XCTUnwrap(findInteractiveBox(withLabel: "High", in: view), "Level bar 'High' pill must be mounted")

        // Model rows must display their provider name (resolved from scopes/mark) alongside the model name.
        func collectTableLabels(in root: NSView) -> [String] {
            if let table = root as? NSTableView {
                var out: [String] = []
                func walk(_ v: NSView) {
                    if let tf = v as? NSTextField, !tf.isHidden, !tf.stringValue.isEmpty {
                        out.append(tf.stringValue)
                    }
                    for sub in v.subviews { walk(sub) }
                }
                walk(table)
                return out
            }
            return root.subviews.flatMap { collectTableLabels(in: $0) }
        }
        let rowLabels = collectTableLabels(in: view)
        XCTAssertTrue(
            rowLabels.contains { $0.contains("Gemini 4 Neon") && $0.contains("Google Vertex AI") },
            "Model row must show provider 'Google Vertex AI' alongside 'Gemini 4 Neon', got: \(rowLabels)"
        )
        XCTAssertTrue(
            rowLabels.contains { $0.contains("GPT-6.2 Sol") && $0.contains("OpenAI Codex") },
            "Model row must show provider 'OpenAI Codex' alongside 'GPT-6.2 Sol', got: \(rowLabels)"
        )

        // Thinking level pills at the bottom must have comfortable bottom padding (not flush with modal edge).
        func findPicker(in root: NSView) -> TspPickerView? {
            if let p = root as? TspPickerView { return p }
            for sub in root.subviews {
                if let hit = findPicker(in: sub) { return hit }
            }
            return nil
        }
        let picker = try XCTUnwrap(findPicker(in: view), "TspPickerView must be mounted")
        let highRectInPicker = highStep.convert(highStep.bounds, to: picker)
        let bottomPad = picker.bounds.maxY - highRectInPicker.maxY
        XCTAssertGreaterThanOrEqual(
            bottomPad,
            7,
            "Thinking level pills must have >= 7pt bottom padding from modal edge, got \(bottomPad)pt (pill=\(highRectInPicker), picker=\(picker.bounds))"
        )

        let levelClickEvent = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ))
        sentPayloads.removeAll()
        highStep.onClick?(levelClickEvent)
        XCTAssertTrue(
            sentPayloads.contains { $0.contains(#""act":"level""#) && $0.contains(#""value":"high""#) },
            "Clicking level step must emit action level=high, got \(sentPayloads)"
        )
    }

    /// omp's secret-paste prompt: the masked value (head · censor · tail mono runs in a gapless row)
    /// reads as one token, not three words split by the row's default gap.
    func testSnapshotTspSecretPasteValueIsOneToken() throws {
        var writes: [String] = []
        let session = TspSession(role: .authoritative) { writes.append(String(decoding: $0, as: UTF8.self)) }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:sec","mode":"inline","title":"omp","role":"omp.session"}"#.utf8))
        let frame = #"""
        f;{"sf":"s:sec","s":1,"ops":[
          ["add","main","s:sec",null,{"id":"main","k":"col"}],
          ["add","dock","s:sec",null,{"id":"dock","k":"col"}],
          ["add","o","dock",null,{"id":"o","k":"col","p":{"role":"omp.overlay.hook-select"},"c":[
            {"id":"o/head","k":"col","p":{"role":"omp.hook-select.head","gap":"xs"},"c":[
              {"id":"o/line","k":"row","p":{"role":"omp.secret-paste.line","align":"center","gap":"md"},"c":[
                {"id":"o/title","k":"text","p":{"role":"omp.hook-select.title","spans":[{"t":"Looks like a secret"}]}},
                {"id":"o/value","k":"row","p":{"role":"omp.secret-paste.value","align":"center"},"c":[
                  {"id":"o/value/head","k":"text","p":{"spans":[{"t":"ghp_","s":"mono"}]}},
                  {"id":"o/value/censor","k":"text","p":{"role":"omp.secret-paste.censor","spans":[{"t":"xK3mQ9pLw2","s":"mono"}]}},
                  {"id":"o/value/tail","k":"text","p":{"spans":[{"t":"a1B9","s":"mono"}]}}]},
                {"id":"o/facts","k":"text","p":{"role":"omp.secret-paste.facts","spans":[{"t":"GitHub token · 40 chars","s":"muted"}]}}]}]},
            {"id":"o/field","k":"row","p":{"role":"omp.hook-select.field","align":"center","tone":"accent"},"c":[
              {"id":"o/field/icon","k":"icon","p":{"name":"lock"}},
              {"id":"o/field/name","k":"input","p":{"placeholder":"ephemeral","sendable":false,"text":"","cursor":0}},
              {"id":"o/field/detail","k":"text","p":{"role":"omp.hook-select.field-detail","spans":[{"t":"Session only · type to save","s":"muted"}],"truncate":"end","lines":1}}]},
            {"id":"o/list","k":"list","p":{"role":"omp.hook-select.options","selected":null},"c":[
              {"id":"o/list/plain","k":"item","p":{"icon":"eye","label":"Not a secret","detail":[{"t":"Paste it as ordinary text the model can read","s":"muted"}]}}]},
            {"id":"o/actions","k":"row","p":{"role":"omp.actions","align":"center","gap":"sm"},"c":[
              {"id":"o/actions/help","k":"text","p":{"spans":[{"t":"Esc pastes it as text","s":"muted"}],"truncate":"end","lines":1}},
              {"id":"o/actions/sp","k":"spacer","p":{"grow":1}},
              {"id":"o/actions/confirm","k":"button","p":{"role":"omp.btn","text":"Protect","tone":"accent","actions":{"click":"confirm"},"keys":["enter"]}}]}]}]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))

        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        let window = makeOffscreenWindow(width: 760, height: 320, contentView: view)
        view.renderNow()

        try renderAndAudit(name: "tsp_secret_paste_value", view: view, window: window)
        func find(_ id: String, in root: NSView) -> NSView? {
            if root.identifier?.rawValue == id { return root }
            for sub in root.subviews { if let hit = find(id, in: sub) { return hit } }
            return nil
        }
        let value = try XCTUnwrap(find("tsp:o/value", in: view) as? NSTextField)
        XCTAssertEqual(value.stringValue, "ghp_…xK3mQ9pLw2…a1B9")

        // "Not a secret" is a button: one click selects it, which omp answers by pasting as text.
        let plain = try XCTUnwrap(find("tsp:o/list/plain", in: view) as? TspInteractiveBox)
        XCTAssertEqual(plain.layer?.borderWidth, 1)
        let click = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
        writes.removeAll()
        plain.onClick?(click)
        let select = try XCTUnwrap(writes.first { $0.contains(#""ev":"select""#) })
        XCTAssertTrue(select.contains(#""id":"o/list""#), select)
        XCTAssertTrue(select.contains(#""item":"o/list/plain""#), select)
    }

    /// Inline `omp.overlay.hook-select` (e.g. `cfg://` setting-change approval) in `dock` disables
    /// the dock composer below it and shows the standard `esc Cancel` hint.
    func testSnapshotTspInlineHookSelectDisablesComposer() throws {
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:cfg","mode":"inline","title":"omp","role":"omp.session"}"#.utf8))
        let frame = #"""
        f;{"sf":"s:cfg","s":1,"ops":[
          ["add","main","s:cfg",null,{"id":"main","k":"col"}],
          ["add","dock","s:cfg",null,{"id":"dock","k":"col","c":[
            {"id":"o","k":"col","p":{"role":"omp.overlay.hook-select"},"c":[
              {"id":"o/head","k":"col","p":{"role":"omp.hook-select.head","gap":"xs"},"c":[
                {"id":"o/title","k":"text","p":{"role":"omp.hook-select.title","spans":[{"t":"Allow setting change?"}]}}
              ]},
              {"id":"o/list","k":"list","p":{"role":"omp.hook-select.options","selected":"o/list/1","max":{"lines":6}},"c":[
                {"id":"o/list/0","k":"item","p":{"label":[{"t":"Always for this session"}]}},
                {"id":"o/list/1","k":"item","p":{"label":[{"t":"Allow once"}]}},
                {"id":"o/list/2","k":"item","p":{"label":[{"t":"Deny"}]}}
              ]}
            ]},
            {"id":"k.input","k":"editor","p":{"text":"","cursor":0}}
          ]}],
          ["focus","o"]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))

        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        let window = makeOffscreenWindow(width: 760, height: 320, contentView: view)
        view.renderNow()
        XCTAssertFalse(view.isUsingNativeEditor)
        XCTAssertNil(view.nativeEditorBox.superview)
        try renderAndAudit(name: "tsp_inline_hook_select_disabled_composer", view: view, window: window)
    }

    /// omp's docked ask in a short pane: question tabs that outgrow the line (a sideways strip), radio
    /// and check rows with a tag and details, the countdown ring, and the footer kept in the pane while
    /// the options scroll.
    func testSnapshotTspDockedAskInShortPane() throws {
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:ask","mode":"inline","title":"omp","role":"omp.session"}"#.utf8))
        var options: [String] = []
        for i in 0..<9 {
            let tag = i == 1 ? #","value":[{"t":"Recommended"}]"# : ""
            let tone = i < 2 ? #","tone":"accent""# : ""
            options.append(#"{"id":"8.q1/option:\#(i)","k":"item","p":{"role":"omp.ask.check","label":[{"t":"Option \#(i) with "},{"t":"code::path","s":"code"}],"detail":[{"t":"Why option \#(i) might be the one to land with the fix."}]\#(tag)\#(tone)}}"#)
        }
        options.append(#"{"id":"8.q1/other","k":"item","p":{"role":"omp.ask.other.check","label":[{"t":"Other…"}],"detail":[{"t":"Type your own answer"}]}}"#)
        let frame = #"""
        f;{"sf":"s:ask","s":1,"ops":[
          ["add","main","s:ask",null,{"id":"main","k":"col","c":[{"id":"u","k":"card","p":{"role":"omp.user","tone":"user"},"c":[{"id":"u/0","k":"md","p":{"text":"wire credit-based flow control into the session"}}]}]}],
          ["add","dock","s:ask",null,{"id":"dock","k":"col"}],
          ["add","8","dock",null,{"id":"8","k":"col","p":{"role":"omp.editor.ask","gap":"md"},"c":[
            {"id":"8.head","k":"row","p":{"role":"omp.ask.head","align":"center"},"c":[{"id":"8.head/tabs","k":"tabs","p":{"role":"omp.ask.questions","active":"1","actions":{"click":"select"},"items":[
              {"id":"0","label":[{"t":"✓ ","s":"success"},{"t":"Replay buffer: what should it hold?"}]},
              {"id":"1","label":[{"t":"Tests: which should land with the fix?"}]},
              {"id":"2","label":[{"t":"Rollout: when does it turn on?"}]},
              {"id":"3","label":[{"t":"Anything I should watch for in review?"}]},
              {"id":"submit","label":[{"t":"Review"}]}]}}]},
            {"id":"8.question","k":"md","p":{"role":"omp.ask.question","text":"Which tests should land with the fix?"}},
            {"id":"8.q1","k":"list","p":{"role":"omp.ask.options","selected":"8.q1/option:6"},"c":[\#(options.joined(separator: ","))]},
            {"id":"8.actions","k":"row","p":{"role":"omp.actions","gap":"sm","align":"center"},"c":[
              {"id":"8.actions/timer","k":"meter","p":{"value":0.6,"style":"ring","size":"sm","label":"28s"}},
              {"id":"8.actions/hide","k":"button","p":{"role":"omp.btn","text":"Hide","actions":{"click":"hide"},"keys":["alt","h"]}},
              {"id":"8.actions/1","k":"spacer","p":{"grow":1}},
              {"id":"8.actions/note","k":"row","p":{"role":"omp.btn","gap":"xs","align":"center","actions":{"click":"note"}},"c":[{"id":"8.actions/note/0","k":"text","p":{"text":"Note"}},{"id":"8.actions/note/1","k":"kbd","p":{"keys":["n"]}}]},
              {"id":"8.actions/cancel","k":"button","p":{"role":"omp.btn","text":"Skip","actions":{"click":"cancel"}}},
              {"id":"8.actions/next","k":"button","p":{"role":"omp.btn","text":"Next","tone":"accent","actions":{"click":"next"}}}]}]}]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))

        // A pane holds the surface at its frame (the window's content view would grow to fit it).
        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        let pane = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 520))
        view.translatesAutoresizingMaskIntoConstraints = true
        view.autoresizingMask = [.width, .height]
        view.frame = pane.bounds
        pane.addSubview(view)
        let window = makeOffscreenWindow(width: 640, height: 520, contentView: pane)
        NSLayoutConstraint.activate([
            pane.widthAnchor.constraint(equalToConstant: 640),
            pane.heightAnchor.constraint(equalToConstant: 520),
        ])
        view.renderNow()

        try renderAndAudit(name: "tsp_docked_ask_short_pane", view: view, window: window)
        XCTAssertEqual(view.frame.height, 520)
        XCTAssertLessThanOrEqual(view.dockContainer.frame.height, 520 * 0.6 + 1, "a tall ask stays inside the dock's cap")
        XCTAssertGreaterThan(view.dockContainer.frame.height, 520 * 0.48, "the ask may take more of the pane than the composer")
        func find(_ id: String, in root: NSView) -> NSView? {
            if root.identifier?.rawValue == id { return root }
            for sub in root.subviews { if let hit = find(id, in: sub) { return hit } }
            return nil
        }
        let footer = try XCTUnwrap(find("tsp:8.actions", in: view))
        let footerFrame = footer.convert(footer.bounds, to: view)
        XCTAssertTrue(view.bounds.contains(footerFrame), "the ask's actions stay in the pane: \(footerFrame)")
    }

    /// omp's `<booldeck>` card: its round ↺ ✕ ✎ ♥ buttons (and the icon-only skip) read as a list of
    /// worded answers taken from their titles, answers first and Back last.
    func testSnapshotTspSwipeDeckAnswersReadAsWords() throws {
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:deck","mode":"inline","title":"omp","role":"omp.session"}"#.utf8))
        func card(_ key: String, role: String, title: String, text: String) -> String {
            #"{"id":"t.deck/\#(key)","k":"col","p":{"role":"\#(role)","actions":{"swipe":{"left":"no","right":"yes","up":"note"}}},"c":[{"id":"t.deck/\#(key)/copy","k":"col","p":{"role":"omp.swipe.copy","gap":"xs"},"c":[{"id":"t.deck/\#(key)/copy/t","k":"text","p":{"role":"omp.swipe.title","wrap":"word","text":"\#(title)"}},{"id":"t.deck/\#(key)/copy/1","k":"text","p":{"role":"omp.ask.text","wrap":"word","text":"\#(text)"}}]},{"id":"t.deck/\#(key)/yes","k":"text","p":{"role":"omp.swipe.stamp","tone":"success","text":"Remove"}},{"id":"t.deck/\#(key)/no","k":"text","p":{"role":"omp.swipe.stamp","tone":"error","text":"Keep"}}]}"#
        }
        let frame = #"""
        f;{"sf":"s:deck","s":1,"ops":[
          ["add","main","s:deck",null,{"id":"main","k":"col"}],
          ["add","t","main",null,{"id":"t","k":"col","p":{"role":"omp.ask.card","gap":"md"},"c":[
            {"id":"t.head","k":"row","p":{"role":"omp.ask.card.head","gap":"sm"},"c":[{"id":"t.head/0","k":"text","p":{"role":"omp.ask.card.tag","spans":[{"t":"ask","s":"accent"}]}},{"id":"t.head/1","k":"text","p":{"role":"omp.ask.card.progress","spans":[{"t":"1 of 8","s":"muted"}]}}]},
            {"id":"t.body","k":"col","p":{"role":"omp.ask.card.body","gap":"lg"},"c":[
              {"id":"t.deck","k":"col","p":{"role":"omp.swipe.deck"},"c":[
                \#(card("k1", role: "omp.swipe.next", title: "billing-fix-212", text: "Branch has unpushed commits.")),
                \#(card("k0", role: "omp.swipe.card", title: "analytics-plat-9034", text: "PR 1068 MERGED, clean, nothing unpushed. Also delete local branch."))
              ]},
              {"id":"t.buttons","k":"row","p":{"role":"omp.swipe.buttons","align":"center","gap":"md"},"c":[
                {"id":"t.buttons/undo","k":"button","p":{"label":"↺","tone":"warning","title":"Back  ↓","disabled":"This is the first card","actions":{"click":"undo"}}},
                {"id":"t.buttons/no","k":"button","p":{"label":"✕","tone":"error","title":"Keep  ←","actions":{"click":"no"}}},
                {"id":"t.buttons/note","k":"button","p":{"label":"✎","tone":"accent","title":"Note  ↑","actions":{"click":"note"}}},
                {"id":"t.buttons/yes","k":"button","p":{"label":"♥","tone":"success","title":"Remove  →","actions":{"click":"yes"}}},
                {"id":"t.buttons/skip","k":"button","p":{"label":"","icon":"frame-next","tone":"info","title":"Skip  s","actions":{"click":"skip"}}}
              ]}
            ]}
          ]}]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))

        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        let window = makeOffscreenWindow(width: 760, height: 560, contentView: view)
        view.renderNow()
        try renderAndAudit(name: "tsp_swipe_deck_answers", view: view, window: window)

        func find(_ id: String, in root: NSView) -> NSView? {
            if root.identifier?.rawValue == id { return root }
            for sub in root.subviews { if let hit = find(id, in: sub) { return hit } }
            return nil
        }
        func texts(in root: NSView) -> [String] {
            ((root as? NSTextField).map { [$0.stringValue] } ?? []) + root.subviews.flatMap { texts(in: $0) }
        }
        let noBtn = try XCTUnwrap(find("tsp:t.buttons/no", in: view))
        let yesBtn = try XCTUnwrap(find("tsp:t.buttons/yes", in: view))
        let undoBtn = try XCTUnwrap(find("tsp:t.buttons/undo", in: view))
        let noteBtn = try XCTUnwrap(find("tsp:t.buttons/note", in: view))
        let skipBtn = try XCTUnwrap(find("tsp:t.buttons/skip", in: view))
        XCTAssertEqual(texts(in: noBtn), ["←", "Keep"])
        XCTAssertEqual(texts(in: yesBtn), ["→", "Remove"])
        XCTAssertEqual(texts(in: undoBtn), ["↓", "Back"])
        XCTAssertEqual(texts(in: noteBtn), ["↑", "Note"])
        XCTAssertEqual(texts(in: skipBtn), ["s", "Skip"])
        let noFrame = noBtn.convert(noBtn.bounds, to: view)
        let yesFrame = yesBtn.convert(yesBtn.bounds, to: view)
        let undoFrame = undoBtn.convert(undoBtn.bounds, to: view)
        XCTAssertEqual(noFrame.minX, yesFrame.minX, accuracy: 2, "primary answers align left on separate lines")
        XCTAssertEqual(noFrame.width, yesFrame.width, accuracy: 2, "primary answers share full option width")
        if view.isFlipped {
            XCTAssertGreaterThan(noFrame.minY, yesFrame.maxY, "no sits on its own line below yes")
            XCTAssertGreaterThan(undoFrame.minY, noFrame.maxY, "secondary controls sit below primary answers")
        } else {
            XCTAssertLessThan(noFrame.maxY, yesFrame.minY, "no sits on its own line below yes")
            XCTAssertLessThan(undoFrame.maxY, noFrame.minY, "secondary controls sit below primary answers")
        }
        XCTAssertNotNil(find("tsp:ask.esc.cancel", in: view), "ask card header shows esc Cancel hint")
    }

    /// Reproduces real omp's `<booldeck yes="Fix" no="Skip">` wire tree:
    /// small intro title, bold current question directly below with no bubble, answer buttons,
    /// and omp's nested `col { row { text(role: "omp.swipe.pips")... } }` dots grouped on the left
    /// below the answers; omit button disambiguates to "Pass".
    func testSnapshotTspSwipeDeckSkipDisambiguationAndCenteredPips() throws {
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:deck2","mode":"inline","title":"omp","role":"omp.session"}"#.utf8))
        let frame = #"""
        f;{"sf":"s:deck2","s":1,"ops":[
          ["add","main","s:deck2",null,{"id":"main","k":"col"}],
          ["add","t","main",null,{"id":"t","k":"col","p":{"role":"omp.ask.card","gap":"md"},"c":[
            {"id":"t.body","k":"col","p":{"role":"omp.ask.card.body","gap":"lg"},"c":[
              {"id":"t.intro","k":"col","p":{"role":"omp.ask.intro","gap":"md"},"c":[
                {"id":"t.intro/0","k":"text","p":{"role":"omp.ask.text","wrap":"word","text":"Fix the clipboard bug?"}}
              ]},
              {"id":"t.deck","k":"col","p":{"role":"omp.swipe.deck"},"c":[
                {"id":"t.deck/0","k":"col","p":{"role":"omp.swipe.card"},"c":[
                  {"id":"t.deck/0/c","k":"col","p":{"role":"omp.swipe.copy","gap":"xs"},"c":[
                    {"id":"t.deck/0/t","k":"text","p":{"role":"omp.swipe.title","wrap":"word","spans":[{"t":"Add a regression test in "},{"t":"MuxTests","s":"code"},{"t":" for the read path"}]}}
                  ]}
                ]}
              ]},
              {"id":"t.pips","k":"col","p":{"align":"center"},"c":[
                {"id":"t.pips/row","k":"row","p":{"align":"center","gap":"sm"},"c":[
                  {"id":"t.pips/0","k":"text","p":{"role":"omp.swipe.pips","spans":[{"t":"●","s":"success"}],"actions":{"click":"jump:0"}}},
                  {"id":"t.pips/1","k":"text","p":{"role":"omp.swipe.pips","spans":[{"t":"●","s":"success"}],"actions":{"click":"jump:1"}}},
                  {"id":"t.pips/2","k":"text","p":{"role":"omp.swipe.pips","spans":[{"t":"●","s":"accent"}]}},
                  {"id":"t.pips/3","k":"text","p":{"role":"omp.swipe.pips","spans":[{"t":"●","s":"dim"}],"actions":{"click":"jump:3"}}}
                ]}
              ]},
              {"id":"t.buttons","k":"row","p":{"role":"omp.swipe.buttons","align":"center","gap":"md"},"c":[
                {"id":"t.buttons/undo","k":"button","p":{"label":"↺","tone":"warning","title":"Back  ↓","actions":{"click":"undo"}}},
                {"id":"t.buttons/no","k":"button","p":{"label":"✕","tone":"error","title":"Skip  ←","actions":{"click":"no"}}},
                {"id":"t.buttons/note","k":"button","p":{"label":"✎","tone":"accent","title":"Note  ↑","actions":{"click":"note"}}},
                {"id":"t.buttons/yes","k":"button","p":{"label":"♥","tone":"success","title":"Fix  →","actions":{"click":"yes"}}},
                {"id":"t.buttons/skip","k":"button","p":{"label":"","icon":"frame-next","tone":"info","title":"Skip  s","actions":{"click":"skip"}}}
              ]}
            ]},
            {"id":"t.actions","k":"row","p":{"role":"omp.actions","align":"center","gap":"sm"},"c":[
              {"id":"t.actions/sp","k":"spacer","p":{"grow":1}},
              {"id":"t.actions/cancel","k":"button","p":{"label":"Cancel","actions":{"click":"cancel"}}},
              {"id":"t.actions/submit","k":"button","p":{"label":"Submit","tone":"accent","actions":{"click":"submit"}}}
            ]}
          ]}]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))

        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        let window = makeOffscreenWindow(width: 760, height: 420, contentView: view)
        view.renderNow()
        try renderAndAudit(name: "tsp_swipe_deck_skip_disambig", view: view, window: window)

        func find(_ id: String, in root: NSView) -> NSView? {
            if root.identifier?.rawValue == id { return root }
            for sub in root.subviews { if let hit = find(id, in: sub) { return hit } }
            return nil
        }
        func texts(in root: NSView) -> [String] {
            ((root as? NSTextField).map { [$0.stringValue] } ?? []) + root.subviews.flatMap { texts(in: $0) }
        }
        let pips = try (0..<4).map { try XCTUnwrap(find("tsp:t.pips/\($0)", in: view)) }
        let pipFrames = pips.map { $0.convert($0.bounds, to: view) }
        let spread = (pipFrames.map(\.maxX).max() ?? 0) - (pipFrames.map(\.minX).min() ?? 0)
        XCTAssertLessThan(spread, 80, "all 4 progress pips stay grouped tightly together: \(pipFrames)")
        let firstPipMinX = pipFrames.map(\.minX).min() ?? 0
        XCTAssertLessThan(firstPipMinX, view.bounds.midX - 100, "progress pips align left")

        let introView = try XCTUnwrap(find("tsp:t.intro/0", in: view))
        let questionView = try XCTUnwrap(find("tsp:t.deck/0/t", in: view))
        let introFrame = introView.convert(introView.bounds, to: view)
        let questionFrame = questionView.convert(questionView.bounds, to: view)
        let undoBtn = try XCTUnwrap(find("tsp:t.buttons/undo", in: view))
        let undoFrame = undoBtn.convert(undoBtn.bounds, to: view)
        if view.isFlipped {
            XCTAssertLessThan(questionFrame.minY - introFrame.maxY, 8, "question sits right below title with no extra space")
            XCTAssertGreaterThan(pipFrames[0].minY, undoFrame.maxY, "progress pips sit below the answers")
        } else {
            XCTAssertLessThan(introFrame.minY - questionFrame.maxY, 8, "question sits right below title with no extra space")
            XCTAssertLessThan(pipFrames[0].maxY, undoFrame.minY, "progress pips sit below the answers")
        }

        let noBtn = try XCTUnwrap(find("tsp:t.buttons/no", in: view))
        let yesBtn = try XCTUnwrap(find("tsp:t.buttons/yes", in: view))
        let skipBtn = try XCTUnwrap(find("tsp:t.buttons/skip", in: view))
        let cancelBtn = try XCTUnwrap(find("tsp:t.actions/cancel", in: view))
        let submitBtn = try XCTUnwrap(find("tsp:t.actions/submit", in: view))
        XCTAssertEqual(texts(in: noBtn), ["←", "Skip"])
        XCTAssertEqual(texts(in: yesBtn), ["→", "Fix"])
        XCTAssertEqual(texts(in: skipBtn), ["s", "Pass"], "omit button disambiguates when no is labeled Skip")
        XCTAssertEqual(texts(in: cancelBtn), ["esc", "Cancel"])
        XCTAssertEqual(texts(in: submitBtn), ["↵", "Submit"])
        XCTAssertFalse(submitBtn is TspInteractiveBox, "Submit stays disabled until all swipe deck cards are done")
        XCTAssertLessThan(submitBtn.alphaValue, 0.5, "Disabled Submit dims instead of showing primary accent")
    }

    /// Done screen (`omp.swipe.done`): plain text summary with margin below the title (no bubble),
    /// only enabled Back button, and progress pips grouped on the left below Back.
    func testSnapshotTspSwipeDeckDoneScreen() throws {
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:deck3","mode":"inline","title":"omp","role":"omp.session"}"#.utf8))
        let frame = #"""
        f;{"sf":"s:deck3","s":1,"ops":[
          ["add","main","s:deck3",null,{"id":"main","k":"col"}],
          ["add","t","main",null,{"id":"t","k":"col","p":{"role":"omp.ask.card","gap":"md"},"c":[
            {"id":"t.body","k":"col","p":{"role":"omp.ask.card.body","gap":"lg"},"c":[
              {"id":"t.intro","k":"col","p":{"role":"omp.ask.intro","gap":"md"},"c":[
                {"id":"t.intro/0","k":"text","p":{"role":"omp.ask.text","wrap":"word","text":"Fix the clipboard bug?"}}
              ]},
              {"id":"t.deck","k":"col","p":{"role":"omp.swipe.deck"},"c":[
                {"id":"t.deck/done","k":"col","p":{"role":"omp.swipe.done","gap":"sm","align":"center"},"c":[
                  {"id":"t.deck/done/0","k":"text","p":{"role":"omp.swipe.done.title","text":"That's every card"}},
                  {"id":"t.deck/done/1","k":"text","p":{"role":"omp.swipe.done.tally","spans":[{"t":"4 Fix","s":"success"}]}},
                  {"id":"t.deck/done/keys","k":"col","p":{"role":"omp.swipe.done.keys","align":"center"},"c":[
                    {"id":"t.deck/done/2","k":"text","p":{"role":"omp.ask.text","spans":[{"t":"↵ sends your answers","s":"muted"}]}},
                    {"id":"t.deck/done/3","k":"text","p":{"role":"omp.ask.text","spans":[{"t":"↺ or a dot goes back to a card","s":"muted"}]}}
                  ]}
                ]}
              ]},
              {"id":"t.pips","k":"col","p":{"align":"center"},"c":[
                {"id":"t.pips/row","k":"row","p":{"align":"center","gap":"sm"},"c":[
                  {"id":"t.pips/0","k":"text","p":{"role":"omp.swipe.pips","spans":[{"t":"●","s":"success"}],"actions":{"click":"jump:0"}}},
                  {"id":"t.pips/1","k":"text","p":{"role":"omp.swipe.pips","spans":[{"t":"●","s":"success"}],"actions":{"click":"jump:1"}}},
                  {"id":"t.pips/2","k":"text","p":{"role":"omp.swipe.pips","spans":[{"t":"●","s":"success"}],"actions":{"click":"jump:2"}}},
                  {"id":"t.pips/3","k":"text","p":{"role":"omp.swipe.pips","spans":[{"t":"●","s":"success"}],"actions":{"click":"jump:3"}}}
                ]}
              ]},
              {"id":"t.buttons","k":"row","p":{"role":"omp.swipe.buttons","align":"center","gap":"md"},"c":[
                {"id":"t.buttons/undo","k":"button","p":{"label":"↺","tone":"warning","title":"Back  ↓","actions":{"click":"undo"}}},
                {"id":"t.buttons/no","k":"button","p":{"label":"✕","tone":"error","title":"Skip  ←","disabled":"No cards left","actions":{"click":"no"}}},
                {"id":"t.buttons/note","k":"button","p":{"label":"✎","tone":"accent","title":"Note  ↑","disabled":"No cards left","actions":{"click":"note"}}},
                {"id":"t.buttons/yes","k":"button","p":{"label":"♥","tone":"success","title":"Fix  →","disabled":"No cards left","actions":{"click":"yes"}}},
                {"id":"t.buttons/skip","k":"button","p":{"label":"","icon":"frame-next","tone":"info","title":"Skip  s","disabled":"No cards left","actions":{"click":"skip"}}}
              ]}
            ]},
            {"id":"t.actions","k":"row","p":{"role":"omp.actions","align":"center","gap":"sm"},"c":[
              {"id":"t.actions/sp","k":"spacer","p":{"grow":1}},
              {"id":"t.actions/cancel","k":"button","p":{"label":"Cancel","actions":{"click":"cancel"}}},
              {"id":"t.actions/submit","k":"button","p":{"label":"Submit","tone":"accent","actions":{"click":"submit"}}}
            ]}
          ]}]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))

        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        let window = makeOffscreenWindow(width: 760, height: 420, contentView: view)
        view.renderNow()
        try renderAndAudit(name: "tsp_swipe_deck_done", view: view, window: window)

        func find(_ id: String, in root: NSView) -> NSView? {
            if root.identifier?.rawValue == id { return root }
            for sub in root.subviews { if let hit = find(id, in: sub) { return hit } }
            return nil
        }
        let introView = try XCTUnwrap(find("tsp:t.intro/0", in: view))
        let doneTitleView = try XCTUnwrap(find("tsp:t.deck/done/0", in: view))
        let introFrame = introView.convert(introView.bounds, to: view)
        let doneTitleFrame = doneTitleView.convert(doneTitleView.bounds, to: view)
        let titleGap = view.isFlipped ? (doneTitleFrame.minY - introFrame.maxY) : (introFrame.minY - doneTitleFrame.maxY)
        XCTAssertGreaterThanOrEqual(titleGap, 8, "done text keeps margin below the intro title")

        let undoBtn = try XCTUnwrap(find("tsp:t.buttons/undo", in: view))
        let undoFrame = undoBtn.convert(undoBtn.bounds, to: view)
        let pips = try (0..<4).map { try XCTUnwrap(find("tsp:t.pips/\($0)", in: view)) }
        let pipFrames = pips.map { $0.convert($0.bounds, to: view) }
        let spread = (pipFrames.map(\.maxX).max() ?? 0) - (pipFrames.map(\.minX).min() ?? 0)
        XCTAssertLessThan(spread, 80, "all 4 progress pips stay grouped tightly together on done screen: \(pipFrames)")
        if view.isFlipped {
            XCTAssertGreaterThan(pipFrames[0].minY, undoFrame.maxY, "progress pips sit below Back on done screen")
        } else {
            XCTAssertLessThan(pipFrames[0].maxY, undoFrame.minY, "progress pips sit below Back on done screen")
        }

        XCTAssertNil(find("tsp:t.buttons/yes", in: view), "disabled card actions are hidden on done screen")
        XCTAssertNil(find("tsp:t.buttons/no", in: view), "disabled card actions are hidden on done screen")
        XCTAssertNil(find("tsp:t.buttons/skip", in: view), "disabled card actions are hidden on done screen")
        XCTAssertNil(find("tsp:t.buttons/note", in: view), "disabled card actions are hidden on done screen")
        func allTexts(in root: NSView) -> [String] {
            ((root as? NSTextField).map { [$0.stringValue] } ?? []) + root.subviews.flatMap { allTexts(in: $0) }
        }
        let doneTexts = allTexts(in: view).joined(separator: " ")
        XCTAssertFalse(doneTexts.contains("sends your answers"), "done instruction hints are hidden")
        XCTAssertFalse(doneTexts.contains("goes back to a card"), "done instruction hints are hidden")
        let submitBtn = try XCTUnwrap(find("tsp:t.actions/submit", in: view))
        XCTAssertTrue(submitBtn is TspInteractiveBox, "Submit enables once swipe deck reaches done screen")
        XCTAssertEqual(submitBtn.alphaValue, 1.0, accuracy: 0.01)
    }

    /// Inline normal question (`omp.ask.card` in `main`) disables the dock composer and shows `esc Cancel`.
    func testSnapshotTspInlineAskCardDisablesComposer() throws {
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","undo","send"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:askcard","mode":"inline","title":"omp","role":"omp.session"}"#.utf8))
        let frame = #"""
        f;{"sf":"s:askcard","s":1,"ops":[
          ["add","main","s:askcard",null,{"id":"main","k":"col","c":[
            {"id":"t","k":"col","p":{"role":"omp.ask.card","gap":"md"},"c":[
              {"id":"t.head","k":"row","p":{"role":"omp.ask.card.head","gap":"sm"},"c":[
                {"id":"t.head/0","k":"text","p":{"role":"omp.ask.card.tag","spans":[{"t":"ask","s":"accent"}]}},
                {"id":"t.head/1","k":"text","p":{"role":"omp.ask.card.progress","spans":[{"t":"1 of 2","s":"muted"}]}}
              ]},
              {"id":"t.open","k":"col","p":{"role":"omp.ask.open"},"c":[
                {"id":"t.q","k":"md","p":{"role":"omp.ask.question","text":"Which storage backend should we use?"}},
                {"id":"t.opts","k":"list","p":{"role":"omp.ask.options","selected":"t.opts/0"},"c":[
                  {"id":"t.opts/0","k":"item","p":{"role":"omp.ask.option","label":[{"t":"SQLite"}],"value":[{"t":"Recommended"}],"detail":[{"t":"Embedded, zero external dependencies."}]}},
                  {"id":"t.opts/1","k":"item","p":{"role":"omp.ask.option","label":[{"t":"Postgres"}],"detail":[{"t":"Shared across multiple hosts."}]}}
                ]}
              ]}
            ]}
          ]}],
          ["add","dock","s:askcard",null,{"id":"dock","k":"col","c":[
            {"id":"ed","k":"editor","p":{"text":"","cursor":0,"placeholder":"Message omp..."}}
          ]}],
          ["focus","t"]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))

        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        let window = makeOffscreenWindow(width: 680, height: 420, contentView: view)
        view.renderNow()
        try renderAndAudit(name: "tsp_inline_ask_disables_composer", view: view, window: window)
        XCTAssertFalse(view.isUsingNativeEditor, "dock composer must be disabled while ask card is active")
        XCTAssertNil(view.nativeEditorBox.superview, "native editor must not be mounted in disabled dock composer")
    }

    /// Inline ask card with `Other…` selected renders its embedded text box inside the option row
    /// while the disabled dock composer keeps its full 64pt height aligned beside the mic/send buttons.
    func testSnapshotTspInlineAskCardOtherSelectedAndComposerStable() throws {
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","undo","send"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:askother","mode":"inline","title":"omp","role":"omp.session"}"#.utf8))
        let frame = #"""
        f;{"sf":"s:askother","s":1,"ops":[
          ["add","main","s:askother",null,{"id":"main","k":"col","c":[
            {"id":"t","k":"col","p":{"role":"omp.ask.card","gap":"md"},"c":[
              {"id":"t.open","k":"col","p":{"role":"omp.ask.open"},"c":[
                {"id":"t.q","k":"md","p":{"role":"omp.ask.question","text":"Next step?"}},
                {"id":"t.opts","k":"list","p":{"role":"omp.ask.options","selected":"t.opts/other"},"c":[
                  {"id":"t.opts/o0","k":"item","p":{"role":"omp.ask.option","label":[{"t":"Ship "},{"t":"0.72","s":"code"}]}},
                  {"id":"t.opts/o1","k":"item","p":{"role":"omp.ask.option","label":[{"t":"Try another alpha"}]}},
                  {"id":"t.opts/other","k":"item","p":{"role":"omp.ask.option","label":[{"t":"Other…"}]},"c":[
                    {"id":"t.opts/other/input","k":"editor","p":{"placeholder":"type your own","sendable":false,"maxLines":4,"text":"","cursor":0}}
                  ]}
                ]}
              ]},
              {"id":"t.act","k":"row","p":{"role":"omp.actions","gap":"sm","align":"center"},"c":[
                {"id":"t.act/sp","k":"spacer","p":{"grow":1}},
                {"id":"t.act/cancel","k":"button","p":{"role":"omp.btn","text":"Cancel","actions":{"click":"cancel"}}},
                {"id":"t.act/submit","k":"button","p":{"role":"omp.btn","text":"Submit","tone":"accent","actions":{"click":"submit"}}}
              ]}
            ]}
          ]}],
          ["add","dock","s:askother",null,{"id":"dock","k":"col","c":[
            {"id":"comp.line","k":"row","p":{"role":"omp.composer.line"},"c":[
              {"id":"ed","k":"editor","p":{"text":"","cursor":0,"placeholder":"Message omp..."}},
              {"id":"mic","k":"button","p":{"role":"omp.composer.dictation","title":"Dictate","actions":{"click":"dictate"}}}
            ]}
          ]}],
          ["focus","t"]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))

        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        let window = makeOffscreenWindow(width: 680, height: 480, contentView: view)
        view.renderNow()
        try renderAndAudit(name: "tsp_inline_ask_other_selected", view: view, window: window)
        XCTAssertTrue(view.isUsingNativeEditor, "Other… embedded editor must own native editor")
        XCTAssertTrue(view.nativeEditorBox.isDescendant(of: view.mainScrollView), "Other… editor must mount inside ask card")
        func find(_ id: String, in root: NSView) -> NSView? {
            if root.identifier?.rawValue == id { return root }
            for sub in root.subviews { if let hit = find(id, in: sub) { return hit } }
            return nil
        }
        let submitBtn = try XCTUnwrap(find("tsp:t.act/submit", in: view))
        XCTAssertTrue(submitBtn is TspInteractiveBox, "Single-question ask keeps Submit enabled immediately")
        XCTAssertEqual(submitBtn.alphaValue, 1.0, accuracy: 0.01)
    }

    /// Multi-question ask cards (`omp.ask.open` + `omp.ask.fold`, progress-only `N of M`, and docked
    /// `omp.ask.questions` tabs) keep Submit disabled and dimmed until every question has been visited.
    func testSnapshotTspMultiQuestionAskSubmitGating() throws {
        var sentPayloads: [String] = []
        let session = TspSession(role: .authoritative) { data in
            sentPayloads.append(String(decoding: data, as: UTF8.self))
        }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","send"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:multiask","mode":"inline","title":"omp","role":"omp.session"}"#.utf8))

        func makeFoldCardFrame(seq: Int, openIndex: Int) -> String {
            let questions = [
                ("Which storage backend should we use?", "SQLite", "Postgres"),
                ("Which retry policy should we use?", "Exponential backoff", "Fixed delay"),
                ("Should we ship with a feature flag?", "Yes, off by default", "No, on immediately"),
            ]
            let slots: [String] = questions.enumerated().map { idx, q in
                if idx == openIndex {
                    return """
                    {"id":"t.q\(idx)","k":"col","p":{"role":"omp.ask.open"},"c":[
                      {"id":"t.q\(idx).q","k":"md","p":{"role":"omp.ask.question","text":"\(q.0)"}},
                      {"id":"t.q\(idx).opts","k":"list","p":{"role":"omp.ask.options","selected":"t.q\(idx).opts/0"},"c":[
                        {"id":"t.q\(idx).opts/0","k":"item","p":{"role":"omp.ask.option","label":[{"t":"\(q.1)"}],"value":[{"t":"Recommended"}],"tone":"accent"}},
                        {"id":"t.q\(idx).opts/1","k":"item","p":{"role":"omp.ask.option","label":[{"t":"\(q.2)"}]}}
                      ]}
                    ]}
                    """
                } else {
                    return """
                    {"id":"t.q\(idx)","k":"col","p":{"role":"omp.ask.fold","actions":{"click":"open:\(idx)"}},"c":[
                      {"id":"t.q\(idx).head","k":"row","p":{"role":"omp.ask.fold.head","gap":"xs","align":"center"},"c":[
                        {"id":"t.q\(idx).mark","k":"text","p":{"role":"omp.ask.fold.mark","text":"·"}},
                        {"id":"t.q\(idx).title","k":"text","p":{"role":"omp.ask.fold.question","text":"\(q.0)"}}
                      ]},
                      {"id":"t.q\(idx).ans","k":"text","p":{"role":"omp.ask.fold.answer","text":"\(q.1)"}}
                    ]}
                    """
                }
            }
            return """
            f;{"sf":"s:multiask","s":\(seq),"ops":[
              ["del","t"],
              ["add","t","main",null,{"id":"t","k":"col","p":{"role":"omp.ask.card","gap":"md"},"c":[
                {"id":"t.head","k":"row","p":{"role":"omp.ask.card.head","gap":"sm"},"c":[
                  {"id":"t.head/0","k":"text","p":{"role":"omp.ask.card.tag","spans":[{"t":"ask","s":"accent"}]}},
                  {"id":"t.head/1","k":"text","p":{"role":"omp.ask.card.progress","spans":[{"t":"\(openIndex + 1) of 3","s":"muted"}]}}
                ]},
                \(slots.joined(separator: ",")),
                {"id":"t.act","k":"row","p":{"role":"omp.actions","gap":"sm","align":"center"},"c":[
                  {"id":"t.act/sp","k":"spacer","p":{"grow":1}},
                  {"id":"t.act/cancel","k":"button","p":{"label":"Cancel","actions":{"click":"cancel"}}},
                  {"id":"t.act/submit","k":"button","p":{"label":"Submit","tone":"accent","actions":{"click":"submit"}}}
                ]}
              ]}]
            ]}
            """
        }

        func find(_ id: String, in root: NSView) -> NSView? {
            if root.identifier?.rawValue == id { return root }
            for sub in root.subviews { if let hit = find(id, in: sub) { return hit } }
            return nil
        }

        func texts(in root: NSView) -> [String] {
            ((root as? NSTextField).map { [$0.stringValue] } ?? []) + root.subviews.flatMap { texts(in: $0) }
        }

        // Initial frame: mount main + Q1 open (1 of 3). Submit renders as Next and opens Q2.
        session.handleApcPayload(Data(#"f;{"sf":"s:multiask","s":1,"ops":[["add","main","s:multiask",null,{"id":"main","k":"col"}]]}"#.utf8))
        session.handleApcPayload(Data(makeFoldCardFrame(seq: 2, openIndex: 0).utf8))

        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        let window = makeOffscreenWindow(width: 680, height: 480, contentView: view)
        view.renderNow()
        try renderAndAudit(name: "tsp_ask_multi_question_next", view: view, window: window)

        let next1 = try XCTUnwrap(find("tsp:t.act/submit", in: view) as? TspInteractiveBox, "Before all questions are visited, Submit becomes clickable Next")
        XCTAssertEqual(texts(in: next1), ["Next"])
        XCTAssertEqual(next1.subviews.first?.alphaValue ?? 0, 1.0, accuracy: 0.01)
        sentPayloads.removeAll()
        next1.onClick?(NSEvent())
        XCTAssertTrue(sentPayloads.contains { $0.contains("open:1") }, "Clicking Next on Q1 must open Q2: \(sentPayloads)")
        XCTAssertFalse(sentPayloads.contains { $0.contains("submit") }, "Clicking Next must never submit early")

        // Jump straight to Q3 (skipping Q2): button stays Next and wraps around to unvisited Q2.
        session.handleApcPayload(Data(makeFoldCardFrame(seq: 3, openIndex: 2).utf8))
        view.renderNow()
        let next3 = try XCTUnwrap(find("tsp:t.act/submit", in: view) as? TspInteractiveBox, "Skipping Q2 keeps button as Next")
        XCTAssertEqual(texts(in: next3), ["Next"])
        sentPayloads.removeAll()
        next3.onClick?(NSEvent())
        XCTAssertTrue(sentPayloads.contains { $0.contains("open:1") }, "Clicking Next on Q3 must jump to unvisited Q2: \(sentPayloads)")

        // Visit Q2: now all 3 questions have been visited -> button becomes Submit.
        session.handleApcPayload(Data(makeFoldCardFrame(seq: 4, openIndex: 1).utf8))
        view.renderNow()
        try renderAndAudit(name: "tsp_ask_multi_question_submit_enabled", view: view, window: window)
        let submitAll = try XCTUnwrap(find("tsp:t.act/submit", in: view) as? TspInteractiveBox, "Submit must appear once all 3 questions are visited")
        XCTAssertEqual(texts(in: submitAll), ["↵", "Submit"])
        XCTAssertEqual(submitAll.subviews.first?.alphaValue ?? 0, 1.0, accuracy: 0.01)

        // Going back to Q1 keeps button as Submit.
        session.handleApcPayload(Data(makeFoldCardFrame(seq: 5, openIndex: 0).utf8))
        view.renderNow()
        let submitBack = try XCTUnwrap(find("tsp:t.act/submit", in: view) as? TspInteractiveBox, "Revisiting Q1 must keep Submit enabled")
        XCTAssertEqual(texts(in: submitBack), ["↵", "Submit"])
        sentPayloads.removeAll()
        submitBack.onClick?(NSEvent())
        XCTAssertTrue(sentPayloads.contains { $0.contains("submit") }, "Clicking enabled Submit must emit submit action")

        // Dismissing the ask and starting a fresh ask with the same node ID resets visited state.
        session.handleApcPayload(Data(#"f;{"sf":"s:multiask","s":6,"ops":[["del","t"]]}"#.utf8))
        view.renderNow()
        session.handleApcPayload(Data(makeFoldCardFrame(seq: 7, openIndex: 0).utf8))
        view.renderNow()
        let resetBtn = try XCTUnwrap(find("tsp:t.act/submit", in: view) as? TspInteractiveBox)
        XCTAssertEqual(texts(in: resetBtn), ["Next"], "New ask reusing node ID must reset back to Next")

        // Progress-only card ("1 of 2" -> "2 of 2") without folded rows.
        session.handleApcPayload(Data(#"""
        f;{"sf":"s:multiask","s":8,"ops":[
          ["del","t"],
          ["add","p","main",null,{"id":"p","k":"col","p":{"role":"omp.ask.card","gap":"md"},"c":[
            {"id":"p.head","k":"row","p":{"role":"omp.ask.card.head","gap":"sm"},"c":[
              {"id":"p.head/0","k":"text","p":{"role":"omp.ask.card.tag","spans":[{"t":"ask","s":"accent"}]}},
              {"id":"p.head/1","k":"text","p":{"role":"omp.ask.card.progress","spans":[{"t":"1 of 2","s":"muted"}]}}
            ]},
            {"id":"p.open","k":"col","p":{"role":"omp.ask.open"},"c":[
              {"id":"p.q","k":"md","p":{"role":"omp.ask.question","text":"First question?"}}
            ]},
            {"id":"p.act","k":"row","p":{"role":"omp.actions","gap":"sm","align":"center"},"c":[
              {"id":"p.act/sp","k":"spacer","p":{"grow":1}},
              {"id":"p.act/submit","k":"button","p":{"label":"Submit","tone":"accent","actions":{"click":"submit"}}}
            ]}
          ]}]
        ]}
        """#.utf8))
        view.renderNow()
        XCTAssertFalse(try XCTUnwrap(find("tsp:p.act/submit", in: view)) is TspInteractiveBox, "Progress 1 of 2 disables Submit")

        session.handleApcPayload(Data(#"f;{"sf":"s:multiask","s":9,"ops":[["set","p.head/1",{"spans":[{"t":"2 of 2","s":"muted"}]}]]}"#.utf8))
        view.renderNow()
        XCTAssertTrue(try XCTUnwrap(find("tsp:p.act/submit", in: view)) is TspInteractiveBox, "Progress 2 of 2 enables Submit")

        // Docked ask (`omp.editor.ask`) with `omp.ask.questions` tabs.
        session.handleApcPayload(Data(#"""
        f;{"sf":"s:multiask","s":10,"ops":[
          ["del","p"],
          ["add","dock","s:multiask",null,{"id":"dock","k":"col","c":[
            {"id":"d","k":"col","p":{"role":"omp.editor.ask","gap":"md"},"c":[
              {"id":"d.head","k":"row","p":{"role":"omp.ask.head","align":"center"},"c":[
                {"id":"d.tabs","k":"tabs","p":{"role":"omp.ask.questions","active":"0","items":[
                  {"id":"0","label":[{"t":"Q1"}]},
                  {"id":"1","label":[{"t":"Q2"}]},
                  {"id":"submit","label":[{"t":"Review"}]}
                ]}}
              ]},
              {"id":"d.q","k":"md","p":{"role":"omp.ask.question","text":"Docked Q1?"}},
              {"id":"d.act","k":"row","p":{"role":"omp.actions","gap":"sm","align":"center"},"c":[
                {"id":"d.act/sp","k":"spacer","p":{"grow":1}},
                {"id":"d.act/submit","k":"button","p":{"role":"omp.btn","text":"Submit","tone":"accent","actions":{"click":"submit"}}}
              ]}
            ]}
          ]}]
        ]}
        """#.utf8))
        view.renderNow()
        let dockedNext = try XCTUnwrap(find("tsp:d.act/submit", in: view) as? TspInteractiveBox, "Docked ask turns Submit into Next before all tabs are visited")
        XCTAssertEqual(texts(in: dockedNext), ["Next"])
        sentPayloads.removeAll()
        dockedNext.onClick?(NSEvent())
        XCTAssertTrue(sentPayloads.contains { $0.contains("d.tabs") && $0.contains("\"1\"") }, "Clicking docked Next must select tab 1: \(sentPayloads)")

        session.handleApcPayload(Data(#"f;{"sf":"s:multiask","s":11,"ops":[["set","d.tabs",{"active":"1"}]]}"#.utf8))
        view.renderNow()
        let dockedSubmit = try XCTUnwrap(find("tsp:d.act/submit", in: view) as? TspInteractiveBox, "Docked ask restores Submit once all question tabs are visited")
        XCTAssertEqual(texts(in: dockedSubmit), ["↵", "Submit"])
    }

    /// Docked `omp.ask.card` with `Other…` editor below `omp.tray` in a short pane scrolls cleanly
    /// inside the dock's ask height cap without crushing the question title or tray card pills.
    func testSnapshotTspDockedAskCardWithTrayAndOther() throws {
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","undo","send"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:dockask","mode":"inline","title":"omp","role":"omp.session"}"#.utf8))
        let frame = #"""
        f;{"sf":"s:dockask","s":1,"ops":[
          ["add","main","s:dockask",null,{"id":"main","k":"col","c":[
            {"id":"m1","k":"md","p":{"text":"Working on `ctermNet/src/swarm.rs`..."}}
          ]}],
          ["add","dock","s:dockask",null,{"id":"dock","k":"col","c":[
            {"id":"st","k":"row","p":{"role":"omp.status"},"c":[
              {"id":"st.t","k":"text","p":{"text":"1m 23s · Working..."}}
            ]},
            {"id":"tray","k":"col","p":{"role":"omp.tray"},"c":[
              {"id":"tray.c1","k":"col","p":{"role":"omp.tray.card","ref":"ReviewServerColor","item":"agent","status":"done","tone":"success"},"c":[
                {"id":"tray.c1.head","k":"row","p":{"role":"omp.tray.head"},"c":[
                  {"id":"tray.c1.name","k":"text","p":{"role":"omp.tray.name","text":"ReviewServerColor"}}
                ]},
                {"id":"tray.c1.doing","k":"text","p":{"role":"omp.tray.doing","text":"Complete assignment thoroughly: Run..."}},
                {"id":"tray.c1.meta","k":"text","p":{"role":"omp.tray.meta","text":"google/gemini-4-neon · 91K tok · $0.530"}},
                {"id":"tray.c1.acts","k":"row","p":{"role":"omp.tray.acts"},"c":[
                  {"id":"tray.c1.look","k":"button","p":{"label":"Look","actions":{"click":"tray.peek=ReviewServerColor"}}}
                ]}
              ]}
            ]},
            {"id":"a","k":"col","p":{"role":"omp.ask.card","gap":"md"},"c":[
              {"id":"a.open","k":"col","p":{"role":"omp.ask.open"},"c":[
                {"id":"a.q","k":"md","p":{"role":"omp.ask.question","text":"Add `color` to `MemberRecord` in `ctermNet/src/swarm.rs`?"}},
                {"id":"a.opts","k":"list","p":{"role":"omp.ask.options","selected":"a.opts/other"},"c":[
                  {"id":"a.opts/o0","k":"item","p":{"role":"omp.ask.option","label":[{"t":"Do it"}]}},
                  {"id":"a.opts/o1","k":"item","p":{"role":"omp.ask.option","label":[{"t":"Skip"}]}},
                  {"id":"a.opts/other","k":"item","p":{"role":"omp.ask.other","label":[{"t":"Other…"}],"tone":"accent"},"c":[
                    {"id":"a.opts/other/input","k":"editor","p":{"text":"how about all remote config is in the mesh config","cursor":49,"sendable":false}}
                  ]}
                ]}
              ]}
            ]},
            {"id":"comp.line","k":"row","p":{"role":"omp.composer.line"},"c":[
              {"id":"ed","k":"editor","p":{"text":"","cursor":0,"placeholder":"Message omp..."}},
              {"id":"mic","k":"button","p":{"role":"omp.composer.dictation","title":"Dictate","actions":{"click":"dictate"}}}
            ]}
          ]}],
          ["focus","a"]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))

        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        let window = makeOffscreenWindow(width: 780, height: 820, contentView: view)
        view.renderNow()
        try renderAndAudit(name: "tsp_docked_ask_card_with_tray_and_other", view: view, window: window)
        XCTAssertTrue(view.isUsingNativeEditor, "Other… embedded editor must own native editor")
        XCTAssertTrue(view.nativeEditorBox.isDescendant(of: view.dockContainer), "Other… editor must mount inside dock ask card")
    }

    /// Clicking a path chip opens the file and leaves the chip in its own colors: the stock
    /// TextKit 2 field editor that takes over on click painted the whole link run system blue.
    func testSnapshotTspClickedPathChipKeepsItsColors() throws {
        // The click opens only a file that exists on this Mac.
        let file = URL(fileURLWithPath: "/tmp/cterm-none/cterm/Tsp/TspSurfaceView+Ask.md")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: URL(fileURLWithPath: "/tmp/cterm-none")) }
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:p","mode":"inline","title":"omp"}"#.utf8))
        session.handleApcPayload(Data(#"""
        f;{"sf":"s:p","s":1,"ops":[["add","main","s:p",null,{"id":"main","k":"col"}],["add","a1","main",null,{"id":"a1","k":"md","p":{"text":"`/tmp/cterm-none/cterm/Tsp/TspSurfaceView+Ask.md:12` opens the file."}}]]}
        """#.utf8))
        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        let window = makeOffscreenWindow(width: 900, height: 200, contentView: view)
        view.renderNow()
        func labels(_ root: NSView) -> [TspSelectableLabel] {
            ((root as? TspSelectableLabel).map { [$0] } ?? []) + root.subviews.flatMap(labels)
        }
        let label = try XCTUnwrap(labels(view).first)
        var opened: [URL] = []
        view.onOpenURL = { opened.append($0) }
        let pt = label.convert(NSPoint(x: 60, y: label.isFlipped ? 9 : label.bounds.height - 9), to: nil)
        func ev(_ type: NSEvent.EventType, _ p: NSPoint) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        label.mouseDown(with: ev(.leftMouseDown, pt))
        label.mouseUp(with: ev(.leftMouseUp, pt))
        XCTAssertEqual(opened.map(\.lastPathComponent), ["TspSurfaceView+Ask.md"])
        XCTAssertNil(label.currentEditor(), "single-click opens link via transcript selection path without activating a field editor")
        view.layoutSubtreeIfNeeded()
        try renderAndAudit(name: "tsp_path_chip_clicked", view: view, window: window)

        let rep = try XCTUnwrap(label.bitmapImageRepForCachingDisplay(in: label.bounds))
        label.cacheDisplay(in: label.bounds, to: rep)
        // System link blue (red near 0, blue near 1), not the path's own light blue (`TspPalette.link`).
        var blue = 0
        for x in 0..<rep.pixelsWide {
            for y in 0..<rep.pixelsHigh {
                guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if c.blueComponent - c.redComponent > 0.5 { blue += 1 }
            }
        }
        XCTAssertEqual(blue, 0, "the clicked path keeps its own color")
    }

    // MARK: - Fixture 4: TabBarView States

    func testSnapshotTabBarAllStates() throws {
        let tabBar = TabBarView(frame: NSRect(x: 0, y: 0, width: 760, height: 28))
        let items: [TabBarView.Item] = [
            .init(title: "zsh ~/src/cterm", isSelected: true, isMaximized: false, attention: nil),
            .init(title: "omp — Building E2E", isSelected: false, isMaximized: true, attention: .working),
            .init(title: "claude — Needs Approval", isSelected: false, isMaximized: false, attention: .waiting),
            .init(title: "build — Failed", isSelected: false, isMaximized: false, attention: .failed),
            .init(title: "ssh gpu-node-04-very-long-hostname", isSelected: false, isMaximized: false, attention: .finished),
        ]
        let window = makeOffscreenWindow(width: 760, height: 28, contentView: tabBar)
        tabBar.update(items: items, availableWidth: 760)

        try renderAndAudit(name: "tabbar_states", view: tabBar, window: window)
    }

    func testSnapshotQuickOmpTitlebarButtonsAndShortcuts() throws {
        let buttons = QuickOmp.makeButtons(newAction: nil, historyAction: nil)
        XCTAssertEqual(buttons.count, 2)
        XCTAssertEqual(buttons[0].attributedTitle.string, "New ⌘N")
        XCTAssertEqual(buttons[1].attributedTitle.string, "History ⌘H")
        XCTAssertEqual(buttons[0].toolTip, "Start a new omp session (⌘N)")
        XCTAssertEqual(buttons[1].toolTip, "Resume a previous omp session (⌘H)")

        let height: CGFloat = 28
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: height))
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor(srgbRed: 0.12, green: 0.12, blue: 0.13, alpha: 1).cgColor
        var x: CGFloat = 12
        for button in buttons {
            button.setFrameOrigin(NSPoint(x: x, y: floor((height - button.frame.height) / 2)))
            container.addSubview(button)
            x += button.frame.width + 12
        }
        container.frame = NSRect(x: 0, y: 0, width: x, height: height)
        let window = makeOffscreenWindow(width: x, height: height, contentView: container)
        try renderAndAudit(name: "quick_omp_titlebar_buttons", view: container, window: window)

        let quickWindow = QuickOmpWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        quickWindow.keepsOffscreen = true
        var newCount = 0
        var historyCount = 0
        quickWindow.onNewSession = { newCount += 1; return true }
        quickWindow.onHistory = { historyCount += 1; return true }

        func keyEvent(_ chars: String, mods: NSEvent.ModifierFlags, isRepeat: Bool = false) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: mods,
                timestamp: 1,
                windowNumber: quickWindow.windowNumber,
                context: nil,
                characters: chars,
                charactersIgnoringModifiers: chars,
                isARepeat: isRepeat,
                keyCode: 0
            ))
        }

        XCTAssertTrue(quickWindow.performKeyEquivalent(with: try keyEvent("n", mods: [.command])))
        XCTAssertEqual(newCount, 1)
        XCTAssertEqual(historyCount, 0)

        // Repeat events are swallowed without spawning additional sessions.
        XCTAssertTrue(quickWindow.performKeyEquivalent(with: try keyEvent("n", mods: [.command], isRepeat: true)))
        XCTAssertEqual(newCount, 1)

        XCTAssertTrue(quickWindow.performKeyEquivalent(with: try keyEvent("h", mods: [.command])))
        XCTAssertEqual(historyCount, 1)

        XCTAssertTrue(quickWindow.performKeyEquivalent(with: try keyEvent("h", mods: [.command], isRepeat: true)))
        XCTAssertEqual(historyCount, 1)

        // Extra modifiers must not trigger quick omp shortcuts (e.g. ⌥⌘H Hide Others).
        XCTAssertFalse(quickWindow.performKeyEquivalent(with: try keyEvent("n", mods: [.command, .shift])))
        XCTAssertFalse(quickWindow.performKeyEquivalent(with: try keyEvent("h", mods: [.command, .option])))
        XCTAssertEqual(newCount, 1)
        XCTAssertEqual(historyCount, 1)
    }

    func testSnapshotTabBarRemoteServer() throws {
        XCTAssertEqual(TabBarPalette.tintCount, 16)
        XCTAssertNotEqual(
            TabBarPalette.tint(forHost: "swarmbox"),
            TabBarPalette.tint(forHost: "cmbp work"),
            "swarmbox and cmbp work must resolve to distinct hues"
        )
        let routes: [ServerRoute?] = [.ssh, .relay, .direct, nil]
        let sampledTints = Array(stride(from: 0, to: TabBarPalette.tintCount, by: 2))
        for (sampleIndex, tint) in sampledTints.enumerated() {
            let tabBar = TabBarView(frame: NSRect(x: 0, y: 0, width: 600, height: 28))
            tabBar.serverName = "gpu-node-04"
            tabBar.serverRoute = routes[sampleIndex % routes.count]
            tabBar.serverNeedsUpdate = sampleIndex < 3
            tabBar.serverTint = tint
            let items: [TabBarView.Item] = [
                .init(title: "zsh ~", isSelected: true, isMaximized: false),
                .init(title: "htop", isSelected: false, isMaximized: false),
            ]
            let window = makeOffscreenWindow(width: 600, height: 28, contentView: tabBar)
            tabBar.update(items: items, availableWidth: 600)

            // Chrome invariant: remote server name stays crisp full-white while badge icons stay subtler.
            let serverLabel = tabBar.subviews
                .compactMap { $0 as? NSTextField }
                .first { $0.stringValue == "gpu-node-04" }
            let unwrappedLabel = try XCTUnwrap(serverLabel, "Remote server label missing in tab bar")
            let labelRgb = try XCTUnwrap(unwrappedLabel.textColor?.usingColorSpace(.sRGB))
            XCTAssertGreaterThanOrEqual(labelRgb.redComponent, 0.95, "Remote server name must stay white")
            XCTAssertGreaterThanOrEqual(labelRgb.greenComponent, 0.95, "Remote server name must stay white")
            XCTAssertGreaterThanOrEqual(labelRgb.blueComponent, 0.95, "Remote server name must stay white")
            XCTAssertGreaterThanOrEqual(labelRgb.alphaComponent, 0.95, "Remote server name must stay opaque")

            try renderAndAudit(name: "tabbar_remote_tint\(tint)", view: tabBar, window: window)
        }

        // Showcase all route icons with a no-descender host name ("swarmbox") so optical
        // vertical alignment is audited without descenders masking downward drift.
        let showcaseRows: [(host: String, route: ServerRoute, needsUpdate: Bool, tint: Int)] = [
            ("swarmbox", .direct, false, TabBarPalette.tint(forHost: "swarmbox")),
            ("swarmbox", .relay, false, TabBarPalette.tint(forHost: "swarmbox")),
            ("swarmbox", .ssh, false, TabBarPalette.tint(forHost: "swarmbox")),
            ("swarmbox", .direct, true, TabBarPalette.tint(forHost: "swarmbox")),
            ("gpu-node-04", .direct, true, 4),
        ]
        let rowHeight: CGFloat = 28
        let rowGap: CGFloat = 6
        let pad: CGFloat = 8
        let width: CGFloat = 460
        let totalHeight = pad * 2 + CGFloat(showcaseRows.count) * rowHeight + CGFloat(showcaseRows.count - 1) * rowGap
        let showcase = NSView(frame: NSRect(x: 0, y: 0, width: width, height: totalHeight))
        showcase.wantsLayer = true
        showcase.layer?.backgroundColor = NSColor(srgbRed: 0.08, green: 0.08, blue: 0.09, alpha: 1).cgColor
        for (idx, spec) in showcaseRows.enumerated() {
            let y = totalHeight - pad - CGFloat(idx + 1) * rowHeight - CGFloat(idx) * rowGap
            let bar = TabBarView(frame: NSRect(x: pad, y: y, width: width - pad * 2, height: rowHeight))
            bar.serverName = spec.host
            bar.serverRoute = spec.route
            bar.serverNeedsUpdate = spec.needsUpdate
            bar.serverTint = spec.tint
            bar.update(items: [
                .init(title: "zsh ~", isSelected: true, isMaximized: false),
                .init(title: "htop", isSelected: false, isMaximized: false),
            ], availableWidth: width - pad * 2)
            showcase.addSubview(bar)
        }
        let showcaseWindow = makeOffscreenWindow(width: width, height: totalHeight, contentView: showcase)
        try renderAndAudit(name: "tabbar_remote_routes_showcase", view: showcase, window: showcaseWindow)
    }

    func testSnapshotServerColorPicker() throws {
        var pickedTint: Int?
        let grid = ServerColorSwatchGridView(selectedTint: 9) { pickedTint = $0 }
        let containerSize = NSSize(
            width: grid.frame.width + 16,
            height: grid.frame.height + 40
        )
        let container = NSView(frame: NSRect(origin: .zero, size: containerSize))
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor(srgbRed: 0.14, green: 0.14, blue: 0.15, alpha: 1).cgColor

        let header = NSTextField(labelWithString: "Server Color — swarmbox")
        header.font = .systemFont(ofSize: 12, weight: .semibold)
        header.textColor = NSColor(white: 0.85, alpha: 1)
        header.frame = NSRect(x: 22, y: containerSize.height - 28, width: containerSize.width - 44, height: 18)
        container.addSubview(header)

        grid.frame.origin = NSPoint(x: 8, y: 8)
        container.addSubview(grid)

        let window = makeOffscreenWindow(width: containerSize.width, height: containerSize.height, contentView: container)
        try renderAndAudit(name: "server_color_picker_16", view: container, window: window)

        // Hit-test cell 0 (top-left) and cell 15 (bottom-right) in flipped coordinates.
        XCTAssertEqual(grid.tint(at: NSPoint(x: ServerColorSwatchGridView.insetX + 4, y: ServerColorSwatchGridView.insetY + 4)), 0)
        XCTAssertEqual(
            grid.tint(at: NSPoint(
                x: grid.bounds.width - ServerColorSwatchGridView.insetX - 4,
                y: grid.bounds.height - ServerColorSwatchGridView.insetY - 4
            )),
            15
        )
        XCTAssertNil(pickedTint)

        // Preview of Remote Access member rows with clickable color swatches.
        let cardWidth: CGFloat = 460
        let rows: [(name: String, tag: String?, meta: String, tint: Int?)] = [
            ("cmbp work", "(this Mac)", "Mac · hosting · a1b2-c3d4-e5f6-7890", 9),
            ("swarmbox", nil, "Linux · hosting · 1122-3344-5566-7788", 14),
            ("iPhone", nil, "Device · client · 99aa-bbcc-ddee-ff00", nil),
        ]
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        for (idx, item) in rows.enumerated() {
            if idx > 0 {
                let div = NSView()
                div.wantsLayer = true
                div.layer?.backgroundColor = NSColor.separatorColor.cgColor
                div.translatesAutoresizingMaskIntoConstraints = false
                NSLayoutConstraint.activate([
                    div.widthAnchor.constraint(equalToConstant: cardWidth),
                    div.heightAnchor.constraint(equalToConstant: 1),
                ])
                stack.addArrangedSubview(div)
            }
            let row = NSView()
            row.translatesAutoresizingMaskIntoConstraints = false
            let nameLabel = NSTextField(labelWithString: item.name)
            nameLabel.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
            var titleViews: [NSView] = [nameLabel]
            if let tint = item.tint {
                let swatch = MemberColorSwatchButton(tint: tint)
                swatch.translatesAutoresizingMaskIntoConstraints = false
                NSLayoutConstraint.activate([
                    swatch.widthAnchor.constraint(equalToConstant: MemberColorSwatchButton.size),
                    swatch.heightAnchor.constraint(equalToConstant: MemberColorSwatchButton.size),
                ])
                titleViews.append(swatch)
            }
            if let tag = item.tag {
                let tagLabel = NSTextField(labelWithString: tag)
                tagLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
                tagLabel.textColor = .secondaryLabelColor
                titleViews.append(tagLabel)
            }
            let titleRow = NSStackView(views: titleViews)
            titleRow.orientation = .horizontal
            titleRow.alignment = .centerY
            titleRow.spacing = 6
            let metaLabel = NSTextField(labelWithString: item.meta)
            metaLabel.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize - 1, weight: .regular)
            metaLabel.textColor = .secondaryLabelColor
            let leftCol = NSStackView(views: [titleRow, metaLabel])
            leftCol.orientation = .vertical
            leftCol.alignment = .leading
            leftCol.spacing = 2
            leftCol.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(leftCol)
            NSLayoutConstraint.activate([
                row.widthAnchor.constraint(equalToConstant: cardWidth),
                leftCol.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 12),
                leftCol.topAnchor.constraint(equalTo: row.topAnchor, constant: 10),
                leftCol.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -10),
                leftCol.trailingAnchor.constraint(lessThanOrEqualTo: row.trailingAnchor, constant: -12),
            ])
            stack.addArrangedSubview(row)
        }
        let card = NSView()
        card.wantsLayer = true
        card.layer?.backgroundColor = NSColor(srgbRed: 0.14, green: 0.14, blue: 0.15, alpha: 1).cgColor
        card.layer?.cornerRadius = 8
        card.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            stack.topAnchor.constraint(equalTo: card.topAnchor),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor),
        ])
        card.layoutSubtreeIfNeeded()
        let cardSize = card.fittingSize
        card.frame = NSRect(origin: .zero, size: cardSize)
        let cardWindow = makeOffscreenWindow(width: cardSize.width, height: cardSize.height, contentView: card)
        try renderAndAudit(name: "mesh_member_color_rows", view: card, window: cardWindow)
    }

    func testSnapshotTabBarShortcutHints() throws {
        let tabBar = TabBarView(frame: NSRect(x: 0, y: 0, width: 1200, height: 28))
        let items: [TabBarView.Item] = (0..<10).map { index in
            .init(title: "tab \(index + 1) zsh ~/src", isSelected: index == 0, isMaximized: index == 1)
        }
        let window = makeOffscreenWindow(width: 1200, height: 28, contentView: tabBar)
        tabBar.update(items: items, availableWidth: 1200)
        tabBar.showsShortcutHints = true

        try renderAndAudit(name: "tabbar_shortcut_hints", view: tabBar, window: window)

        // cmd+option+1…8 address the first eight tabs; cmd+option+9 always the last, so tab 9 of 10 has no shortcut.
        XCTAssertEqual((0..<10).map { TabBarView.shortcutNumber(forTabAt: $0, count: 10) },
                       [1, 2, 3, 4, 5, 6, 7, 8, nil, 9])
        XCTAssertEqual(TabBarView.tabIndex(forShortcutNumber: 9, count: 10), 9)
        XCTAssertEqual(TabBarView.tabIndex(forShortcutNumber: 3, count: 2), nil)
        XCTAssertEqual(TabBarView.tabIndex(forShortcutNumber: 9, count: 1), 0)
    }

    func testSnapshotInactiveWindowDimming() throws {
        XCTAssertEqual(InactiveWindowDimmingView.alpha, 0.55, accuracy: 0.001)
        let probeDim = InactiveWindowDimmingView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        XCTAssertNil(probeDim.hitTest(NSPoint(x: 50, y: 50)), "Inactive window dimming overlay must pass clicks through")

        func makePreviewColumn(isActive: Bool, remoteTint: Int?) -> NSView {
            let colW: CGFloat = 460
            let barH: CGFloat = 28
            let bodyH: CGFloat = 110
            let root = NSView(frame: NSRect(x: 0, y: 0, width: colW, height: barH + 1 + bodyH))
            root.wantsLayer = true
            root.layer?.backgroundColor = NSColor.black.cgColor

            let tabBar = TabBarView(frame: NSRect(x: 0, y: bodyH + 1, width: colW, height: barH))
            if let remoteTint {
                tabBar.serverName = "gpu-node-04"
                tabBar.serverRoute = .direct
                tabBar.serverTint = remoteTint
            }
            tabBar.isWindowActive = isActive
            tabBar.update(items: [
                .init(title: isActive ? "Active Window — zsh" : "Inactive Window — zsh", isSelected: true, isMaximized: false),
                .init(title: "omp — refactor", isSelected: false, isMaximized: false, attention: .waiting),
            ], availableWidth: colW)
            root.addSubview(tabBar)

            let sep = NSView(frame: NSRect(x: 0, y: bodyH, width: colW, height: 1))
            sep.wantsLayer = true
            sep.layer?.backgroundColor = TabBarPalette.contentSeparator(tint: remoteTint)
            root.addSubview(sep)
            if !isActive {
                let sepDim = InactiveWindowDimmingView(frame: sep.frame)
                sepDim.wantsLayer = true
                root.addSubview(sepDim)
            }

            let body = NSView(frame: NSRect(x: 0, y: 0, width: colW, height: bodyH))
            body.wantsLayer = true
            body.layer?.backgroundColor = NSColor(srgbRed: 0.08, green: 0.08, blue: 0.09, alpha: 1).cgColor
            let title = NSTextField(labelWithString: isActive ? "Active window contents (100%)" : "Inactive window contents (100% — undimmed)")
            title.font = .monospacedSystemFont(ofSize: 13, weight: .medium)
            title.textColor = .white
            title.frame = NSRect(x: 16, y: 66, width: colW - 32, height: 22)
            body.addSubview(title)
            let subtitle = NSTextField(labelWithString: "Only the header dims (0.55 black wash); panes stay crisp.")
            subtitle.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
            subtitle.textColor = NSColor(white: 0.72, alpha: 1)
            subtitle.frame = NSRect(x: 16, y: 36, width: colW - 32, height: 18)
            body.addSubview(subtitle)
            root.addSubview(body)
            return root
        }

        // Verify pixel-level dimming on the tab bar itself (active vs inactive, remote tint 0).
        let activeBar = TabBarView(frame: NSRect(x: 0, y: 0, width: 460, height: 28))
        activeBar.serverName = "gpu-node-04"
        activeBar.serverRoute = .direct
        activeBar.serverTint = 0
        activeBar.isWindowActive = true
        activeBar.update(items: [.init(title: "zsh", isSelected: true, isMaximized: false)], availableWidth: 460)
        let activeWin = makeOffscreenWindow(width: 460, height: 28, contentView: activeBar)
        activeWin.displayIfNeeded()

        let inactiveBar = TabBarView(frame: NSRect(x: 0, y: 0, width: 460, height: 28))
        inactiveBar.serverName = "gpu-node-04"
        inactiveBar.serverRoute = .direct
        inactiveBar.serverTint = 0
        inactiveBar.isWindowActive = false
        inactiveBar.update(items: [.init(title: "zsh", isSelected: true, isMaximized: false)], availableWidth: 460)
        let inactiveWin = makeOffscreenWindow(width: 460, height: 28, contentView: inactiveBar)
        inactiveWin.displayIfNeeded()

        func sampleRed(in view: NSView, pointX: CGFloat, pointY: CGFloat) throws -> CGFloat {
            let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: rep)
            let scaleX = CGFloat(rep.pixelsWide) / max(1, view.bounds.width)
            let scaleY = CGFloat(rep.pixelsHigh) / max(1, view.bounds.height)
            let color = try XCTUnwrap(
                rep.colorAt(x: Int(round(pointX * scaleX)), y: Int(round(pointY * scaleY)))?
                    .usingColorSpace(.sRGB)
            )
            return color.redComponent
        }
        // Sample inside the selected tab background (near the bottom edge, away from text).
        let activeRed = try sampleRed(in: activeBar, pointX: 200, pointY: 24)
        let inactiveRed = try sampleRed(in: inactiveBar, pointX: 200, pointY: 24)
        XCTAssertGreaterThan(activeRed, 0.35, "Expected bright red-tinted active tab fill")
        XCTAssertEqual(inactiveRed / activeRed, 1.0 - InactiveWindowDimmingView.alpha, accuracy: 0.06,
                       "Inactive tab bar must dim by ~\(Int(InactiveWindowDimmingView.alpha * 100))%")

        // Render side-by-side comparison (local + remote) for visual review.
        let canvas = NSView(frame: NSRect(x: 0, y: 0, width: 952, height: 310))
        canvas.wantsLayer = true
        canvas.layer?.backgroundColor = NSColor(white: 0.14, alpha: 1).cgColor

        let localActive = makePreviewColumn(isActive: true, remoteTint: nil)
        localActive.setFrameOrigin(NSPoint(x: 12, y: 160))
        let localInactive = makePreviewColumn(isActive: false, remoteTint: nil)
        localInactive.setFrameOrigin(NSPoint(x: 480, y: 160))

        let remoteActive = makePreviewColumn(isActive: true, remoteTint: 0)
        remoteActive.setFrameOrigin(NSPoint(x: 12, y: 12))
        let remoteInactive = makePreviewColumn(isActive: false, remoteTint: 0)
        remoteInactive.setFrameOrigin(NSPoint(x: 480, y: 12))

        for v in [localActive, localInactive, remoteActive, remoteInactive] {
            canvas.addSubview(v)
        }
        let window = makeOffscreenWindow(width: 952, height: 310, contentView: canvas)
        try renderAndAudit(name: "inactive_window_dimming", view: canvas, window: window)
    }

    // MARK: - Fixture 5: Blockquote After Table + Subtle Typo Underline in Editor

    func testSnapshotTspBlockquoteAndSubtleTypo() throws {
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:quote","mode":"inline","title":"Blockquote & Spellcheck","font":"sans"}"#.utf8))

        let md = """
        | Node | IP | Status | Updated | Owner |
        | --- | --- | --- | --- | --- |
        | `node16` / `b200-node-16` | `198.13.252.65` | `working` | 2026-12-01 18:07 | `faissal` |

        `198.13.252.83` (`node15` / `b200-node-15`) comment (updated `2026-12-12 04:04Z`):
        > Dead B200 GPU `0000:aa:00.0` (serial `1653425088170`) since 2026-11-25 (L2 DBE, Xid 48/79/119; falls back to `10de:2900`, Gen1). BoostRun ticket `BR-261126-9275`; drained/released by Particle (`fal-09`) 2026-12-01. 2026-12-09: BoostRun replacing two GPUs in slots 22 & 23 (VM `207.241.191.110`), waiting on vendor tracking/ETA (`PLAT-8421`).

        Follow-up paragraph below the quote with normal spacing.
        """
        let mdJson = try String(data: JSONSerialization.data(withJSONObject: md, options: [.fragmentsAllowed]), encoding: .utf8)!
        let frame = #"""
        f;{"sf":"s:quote","s":1,"ops":[
          ["add","main","s:quote",null,{"id":"main","k":"col"}],
          ["add","m1","main",null,{"id":"m1","k":"md","p":{"text":\#(mdJson)}}],
          ["add","dock","s:quote",null,{"id":"dock","k":"col"}],
          ["add","ed","dock",null,{"id":"ed","k":"col","p":{"role":"omp.editor"},"c":[
            {"id":"line","k":"row","p":{"role":"omp.composer.line"},"c":[
              {"id":"input","k":"editor","p":{"text":"Check misspeled word in composer","cursor":32,"decor":[{"from":6,"to":15,"s":"typo"}]}}
            ]}
          ]}],
          ["focus","input"]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))

        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        let window = makeOffscreenWindow(width: 820, height: 420, contentView: view)
        view.renderNow()

        try renderAndAudit(name: "tsp_blockquote_and_typo", view: view, window: window)
    }

    // MARK: - Fixture 6: Response Alignment + Deduplicated Compaction + Multi-Paragraph Quote + Working Spinner + Image Chip Dock

    func testSnapshotTspResponseAlignmentAndDockWithImageChipAndSpinner() throws {
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:full","mode":"inline","title":"Full Layout Pass","font":"sans"}"#.utf8))

        let quoteMd = """
        > Hey team, could you check the leaf switch side for Rail 0 on `br-chl1-b200-tlv1-20` (`198.13.252.61`)?
        >
        > - Port: `0000:19:00.0` | MAC `c4:70:bd:50:82:5e` | Optic `MMA1Z00-NS400`
        > - Host `mlxlink` shows it admin UP, stuck in `Polling` / `ETH_AN_FSM_ENABLE`.
        >
        > This node is actively in use, so please don't reboot/take it down directly.
        """
        let quoteJson = try String(data: JSONSerialization.data(withJSONObject: quoteMd, options: [.fragmentsAllowed]), encoding: .utf8)!

        let frame = #"""
        f;{"sf":"s:full","s":1,"ops":[
          ["add","main","s:full",null,{"id":"main","k":"col","c":[
            {"id":"u1","k":"card","p":{"role":"omp.user","tone":"user"},"c":[
              {"id":"u1/m","k":"md","p":{"text":"compose me a short non-slop slack message to send to boostrun"}}
            ]},
            {"id":"c1","k":"section","p":{"role":"omp.compaction","head":[{"t":"\uF0F3 Shaken \u2744 \u00B7 445K \u2192 183K tokens \u00B7 fallback from Spotlight","s":"muted"}]}},
            {"id":"c2","k":"card","p":{"role":"omp.compaction","head":[{"t":"\uF0F3 Shaken \u2744","s":"muted"}]}},
            {"id":"a1","k":"col","p":{"role":"omp.assistant"},"c":[
              {"id":"a1/think","k":"section","p":{"role":"omp.thinking.live","collapsible":true,"collapsed":true},"c":[
                {"id":"a1/think/head","k":"row","p":{"key":"head","gap":"sm"},"c":[
                  {"id":"a1/think/spin","k":"spinner","p":{"style":"starburst","role":"omp.thinking.spin"}},
                  {"id":"a1/think/lbl","k":"text","p":{"spans":[{"t":"Thinking\u2026","s":"muted"}]}},
                  {"id":"a1/think/el","k":"elapsed","p":{"age":12400,"format":"short"}},
                  {"id":"a1/think/rate","k":"rate","p":{"value":42.5,"unit":"tok/s"}}
                ]},
                {"id":"a1/think/body","k":"md","p":{"key":"body","text":"Reasoning..."}}
              ]},
              {"id":"t1","k":"tool","p":{"name":"read","title":"Read","status":"done","frame":"inline","target":"customers/kling/vp/gpu-network-setup.sh.j2","meta":["43 lines"]}},
              {"id":"m1","k":"md","p":{"text":"Yes — this is the `mlx5_8` port down on `fal-13` complaint, separate from `#BR-261126-9275`."}},
              {"id":"q1","k":"md","p":{"text":\#(quoteJson)}}
            ]},
            {"id":"recap","k":"row","p":{"role":"omp.recap"},"c":[{"id":"recap/t","k":"text","p":{"text":"Checked Particle's 16 Node Tracker nodes and drafted a Slack message."}}]}
          ]}],
          ["add","dock","s:full",null,{"id":"dock","k":"col","c":[
            {"id":"status","k":"col","c":[
              {"id":"w","k":"row","p":{"role":"omp.working","align":"center","gap":"sm"},"c":[
                {"id":"w/spin","k":"spinner","p":{"style":"starburst","tone":"accent"}},
                {"id":"w/age","k":"elapsed","p":{"age":114000,"format":"short"}},
                {"id":"w/sep","k":"text","p":{"text":"·","role":"omp.working.sep"}},
                {"id":"w/lbl","k":"shimmer","p":{"spans":[{"t":"Reading omp #we() editor clear logic"}],"role":"omp.working.label"}},
                {"id":"w/fill","k":"row","p":{"grow":1}},
                {"id":"w/stop","k":"row","p":{"role":"omp.working.stop","gap":"xs","align":"center"},"c":[
                  {"id":"w/stop/k","k":"kbd","p":{"keys":["esc"]}},
                  {"id":"w/stop/t","k":"text","p":{"text":"Stop"}}
                ]}
              ]}
            ]},
            {"id":"ed","k":"col","p":{"role":"omp.editor"},"c":[
              {"id":"chips","k":"row","p":{"role":"omp.composer.chips","gap":"sm"},"c":[
                {"id":"chip1","k":"card","p":{"role":"omp.composer.chip","head":[{"t":"#1","s":"strong"}]},"c":[
                  {"id":"chip1/img","k":"image","p":{"alt":"#1"}},
                  {"id":"chip1/dim","k":"text","p":{"text":"1568x293"}}
                ]}
              ]},
              {"id":"line","k":"row","p":{"role":"omp.composer.line"},"c":[
                {"id":"input","k":"editor","p":{"text":"\uF03E #1 Check this layout and\uF03E #2 spacing","cursor":46}}
              ]},
              {"id":"bar","k":"row","p":{"role":"omp.composer.bar"},"c":[
                {"id":"bar/m","k":"row","p":{"role":"omp.composer.model"},"c":[{"id":"bar/m/n","k":"text","p":{"spans":[{"t":"Gemini 4 Neon"}]}}]},
                {"id":"bar/e","k":"row","p":{"role":"omp.composer.effort"},"c":[{"id":"bar/e/l","k":"text","p":{"text":"high"}}]},
                {"id":"bar/u","k":"text","p":{"role":"omp.composer.usage","text":"$1.20"}}
              ]}
            ]}
          ]}],
          ["focus","input"]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))

        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        view.sessionNameProvider = { "SLASH: Fix cterm slash command handling" }
        view.workingDirectoryProvider = { "~/src/cterm" }
        let window = makeOffscreenWindow(width: 820, height: 660, contentView: view)
        view.renderNow()

        try renderAndAudit(name: "tsp_full_alignment_and_dock_chip", view: view, window: window)
    }

    /// The click-to-enlarge lightbox over a transcript with a prompt image and a composer image chip.
    func testImageLightboxOverTranscript() throws {
        let session = try TspTests.makeImageAttachmentSession()
        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        let window = makeOffscreenWindow(width: 820, height: 560, contentView: view)
        view.renderNow()
        view.layoutSubtreeIfNeeded()
        try renderAndAudit(name: "tsp_image_lightbox_closed", view: view, window: window)

        let image = try XCTUnwrap(view.resolvedImage(for: try XCTUnwrap(
            session.activeSurface?.document.nodes.values.first { $0.kind == "image" }
        )))
        view.showImageViewer(image)
        try renderAndAudit(name: "tsp_image_lightbox_open", view: view, window: window)
    }

    /// Wrapping composer text-paste chips must take half the row rather than collapsing to the
    /// narrow "+N lines" footer width.
    func testWrappingComposerPasteChipsSnapshot() throws {
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:paste","mode":"inline","title":"omp"}"#.utf8))
        let frame = #"""
        f;{"sf":"s:paste","s":1,"ops":[
          ["add","main","s:paste",null,{"id":"main","k":"col"}],
          ["add","dock","s:paste",null,{"id":"dock","k":"col","c":[
            {"id":"ed","k":"col","p":{"role":"omp.editor"},"c":[
              {"id":"chips","k":"row","p":{"role":"omp.composer.chips","gap":"sm","wrap":true},"c":[
                {"id":"chip1","k":"card","p":{"role":"omp.composer.chip","head":[{"t":"#1","s":"strong"}]},"c":[
                  {"id":"chip1/p","k":"text","p":{"spans":[{"t":"#11434567890 incident alert\nAlerts: 12 active on cluster\n\nSummary of alert root cause","s":"muted"}],"wrap":"none","lines":4}},
                  {"id":"chip1/n","k":"text","p":{"spans":[{"t":"+12 lines","s":"dim"}],"wrap":"none"}}
                ]}
              ]},
              {"id":"line","k":"row","p":{"role":"omp.composer.line"},"c":[
                {"id":"input","k":"editor","p":{"text":"#1","cursor":2}}
              ]}
            ]}
          ]}],
          ["focus","input"]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))

        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        view.workingDirectoryProvider = { "/Users/chris/src/infra" }
        let window = makeOffscreenWindow(width: 820, height: 340, contentView: view)
        view.renderNow()

        try renderAndAudit(name: "tsp_wrapping_paste_chips", view: view, window: window)
    }

    /// Editable paste chips (`kind:"paste"` / `expansion`) with an inline `\uF15C` icon in `head`
    /// must not duplicate the document icon, indent text, or collapse multiline previews to one clipped line.
    func testSnapshotEditablePasteChipMultiline() throws {
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:epaste","mode":"inline","title":"omp"}"#.utf8))
        let expansion = "workflowz check each file for length and each function within each file for length and cyclomatic complexity and report findings\nLine two of the pasted instructions\nLine three with final details"
        let frame = #"""
        f;{"sf":"s:epaste","s":1,"ops":[
          ["add","main","s:epaste",null,{"id":"main","k":"col"}],
          ["add","dock","s:epaste",null,{"id":"dock","k":"col","c":[
            {"id":"ed","k":"col","p":{"role":"omp.editor"},"c":[
              {"id":"chips","k":"row","p":{"role":"omp.composer.chips","gap":"sm","wrap":true},"c":[
                {"id":"chip1","k":"card","p":{"role":"omp.composer.chip","kind":"paste","head":[{"t":"\uF15C #1","s":"strong"}],"expansion":"\#(expansion.replacingOccurrences(of: "\n", with: "\\n"))"},"c":[
                  {"id":"chip1/p","k":"text","p":{"spans":[{"t":"\#(expansion.replacingOccurrences(of: "\n", with: "\\n"))","s":"muted"}],"wrap":"none","lines":4}}
                ]}
              ]},
              {"id":"line","k":"row","p":{"role":"omp.composer.line"},"c":[
                {"id":"input","k":"editor","p":{"text":"","cursor":0,"placeholder":"Ask"}}
              ]}
            ]}
          ]}],
          ["focus","input"]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))

        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        view.workingDirectoryProvider = { "/Users/chris/src/cterm" }
        let window = makeOffscreenWindow(width: 820, height: 260, contentView: view)
        view.renderNow()

        try renderAndAudit(name: "tsp_editable_paste_chip", view: view, window: window)

        func findAll<T: NSView>(_ type: T.Type, in root: NSView) -> [T] {
            var out: [T] = []
            if let v = root as? T { out.append(v) }
            for sub in root.subviews { out.append(contentsOf: findAll(type, in: sub)) }
            return out
        }
        let chip = try XCTUnwrap(findAll(NSView.self, in: view.dockContainer).first { $0.identifier?.rawValue == "tsp:chip1" })
        XCTAssertTrue(chip is TspInteractiveBox, "editable paste chip must remain clickable")
        XCTAssertTrue(findAll(NSImageView.self, in: chip).isEmpty, "must not duplicate doc.text icon beside headSpans")
        let labels = findAll(NSTextField.self, in: chip)
        let head = try XCTUnwrap(labels.first { $0.stringValue.contains("#1") })
        let preview = try XCTUnwrap(labels.first { $0.stringValue.hasPrefix("workflowz") })
        XCTAssertFalse(preview.usesSingleLineMode, "multiline preview must render all lines")
        let headX = chip.convert(head.bounds, from: head).minX
        let previewX = chip.convert(preview.bounds, from: preview).minX
        XCTAssertEqual(headX, previewX, accuracy: 1.0, "header and preview lines must align on the same leading edge")
    }

    /// Long working status text beside a long HUD todo pill must truncate cleanly with `…`
    /// without overlapping the todo pill or pushing `esc Stop` outside the dock.
    func testSnapshotHudActivityLongWorkingAndTodoNoOverlap() throws {
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:hudlong","mode":"inline","title":"omp"}"#.utf8))
        let longStatus = "Waiting for 3 background jobs: AstraStep3NvmeTiersRackAnd404, AstraStep3S3GatewayAndWarmup, AstraStep3PackBlocksAndInline (3 agents: AstraStep3S3GatewayAndWarmup)"
        let longTask = "Wait for 3 agents: AstraStep3S3GatewayAndWarmup, AstraStep3PackBlocksAndInline, AstraStep3NvmeTiersRackAnd404"
        let frame = #"""
        f;{"sf":"s:hudlong","s":1,"ops":[
          ["add","main","s:hudlong",null,{"id":"main","k":"col"}],
          ["add","dock","s:hudlong",null,{"id":"dock","k":"col","c":[
            {"id":"act","k":"row","p":{"role":"omp.hud.activity","align":"center","gap":"sm"},"c":[
              {"id":"st","k":"col","p":{"role":"omp.hud.status"},"c":[
                {"id":"wk","k":"row","p":{"role":"omp.working","align":"center","gap":"sm"},"c":[
                  {"id":"wk/spin","k":"spinner","p":{"style":"starburst","tone":"accent"}},
                  {"id":"wk/age","k":"elapsed","p":{"age":2714000,"format":"short"}},
                  {"id":"wk/sep","k":"text","p":{"text":"·","role":"omp.working.sep"}},
                  {"id":"wk/lbl","k":"shimmer","p":{"spans":[{"t":"\#(longStatus)"}],"role":"omp.working.label"}},
                  {"id":"wk/fill","k":"row","p":{"grow":1}},
                  {"id":"wk/stop","k":"row","p":{"role":"omp.working.stop","gap":"xs","align":"center"},"c":[
                    {"id":"wk/stop/k","k":"kbd","p":{"keys":["esc"]}},
                    {"id":"wk/stop/t","k":"text","p":{"text":"Stop"}}
                  ]}
                ]}
              ]},
              {"id":"hud.todo","k":"checklist","p":{"mode":"hud","role":"omp.hud.todo","phases":[{"id":"p1","title":"Step 3","items":[
                {"id":"1","text":"Done item","status":"done"},
                {"id":"2","text":"\#(longTask)","status":"active"}
              ]}]}}
            ]},
            {"id":"ed","k":"col","p":{"role":"omp.editor"},"c":[
              {"id":"line","k":"row","p":{"role":"omp.composer.line"},"c":[
                {"id":"input","k":"editor","p":{"text":"","cursor":0,"placeholder":"Ask"}}
              ]}
            ]}
          ]}]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))

        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        view.workingDirectoryProvider = { "/Users/chris/src/cterm" }
        let window = makeOffscreenWindow(width: 960, height: 220, contentView: view)
        view.renderNow()

        try renderAndAudit(name: "tsp_hud_activity_long_no_overlap", view: view, window: window)

        func findAll<T: NSView>(_ type: T.Type, in root: NSView) -> [T] {
            var out: [T] = []
            if let v = root as? T { out.append(v) }
            for sub in root.subviews { out.append(contentsOf: findAll(type, in: sub)) }
            return out
        }
        let labels = findAll(NSTextField.self, in: view.dockContainer)
        let statusLbl = try XCTUnwrap(labels.first { $0.stringValue.hasPrefix("Waiting for 3 background jobs") })
        let stopLbl = try XCTUnwrap(labels.first { $0.stringValue == "Stop" })
        let todoLbl = try XCTUnwrap(labels.first { $0.stringValue.hasPrefix("Wait for 3 agents") })
        let statusRect = view.dockContainer.convert(statusLbl.bounds, from: statusLbl)
        let stopRect = view.dockContainer.convert(stopLbl.bounds, from: stopLbl)
        let todoRect = view.dockContainer.convert(todoLbl.bounds, from: todoLbl)
        XCTAssertLessThanOrEqual(statusRect.maxX, stopRect.minX + 0.5, "working status must truncate before Stop")
        XCTAssertLessThanOrEqual(stopRect.maxX, todoRect.minX + 0.5, "working row must not overlap todo pill")
        XCTAssertLessThanOrEqual(todoRect.maxX, view.dockContainer.bounds.maxX + 0.5, "todo pill must stay inside dock")
    }

    /// Snapshot: `omp.skill` card with lazy collapsed `omp.skill.prompt` disclosure (`▸ prompt`).
    @MainActor
    func testSnapshotSkillCardCollapsiblePrompt() throws {
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"o;{"id":"s:skill","mode":"inline","title":"omp","listen":true}"#.utf8))
        let frame = #"""
        f;{"sf":"s:skill","s":1,"ops":[
          ["add","main","s:skill",null,{"id":"main","k":"col","c":[
            {"id":"sk","k":"card","p":{"role":"omp.skill","tone":"user","head":[{"t":"\uF0EB ","s":"customMessageLabel"},{"t":"requirements-review","s":"customMessageLabel strong"},{"t":"  86 lines","s":"muted"}]},"c":[
              {"id":"sk/draft","k":"md","p":{"text":"use @docs/requirements.md"}},
              {"id":"sk/prompt","k":"section","p":{"role":"omp.skill.prompt","head":[{"t":"prompt","s":"muted"}],"collapsible":true,"collapsed":true}}
            ]}
          ]}]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))

        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        let window = makeOffscreenWindow(width: 600, height: 220, contentView: view)
        view.renderNow()

        try renderAndAudit(name: "tsp_skill_card_prompt", view: view, window: window)
    }

    /// Composer footer bar: every text item (model, effort, rate, cwd, branch, git counts, context, usage)
    /// must share one consistent font size and align vertically with git status icons on both 2x and 1x displays.
    func testSnapshotComposerFooterConsistentFontAndIconAlignment() throws {
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:footer","mode":"inline","title":"omp","font":"sans"}"#.utf8))
        let frame = #"""
        f;{"sf":"s:footer","s":1,"ops":[
          ["add","main","s:footer",null,{"id":"main","k":"col"}],
          ["add","dock","s:footer",null,{"id":"dock","k":"col","c":[
            {"id":"ed","k":"col","p":{"role":"omp.editor"},"c":[
              {"id":"ctx","k":"meter","p":{"role":"omp.composer.context","value":0.32,"label":"32%","total":"200k"}},
              {"id":"line","k":"row","p":{"role":"omp.composer.line"},"c":[
                {"id":"input","k":"editor","p":{"text":"","cursor":0,"placeholder":"Ask"}}
              ]},
              {"id":"bar","k":"row","p":{"role":"omp.composer.bar"},"c":[
                {"id":"bar/m","k":"row","p":{"role":"omp.composer.model"},"c":[{"id":"bar/m/t","k":"text","p":{"spans":[{"t":"Gemini 4 Neon"}]}}]},
                {"id":"bar/e","k":"row","p":{"role":"omp.composer.effort"},"c":[{"id":"bar/e/t","k":"text","p":{"text":"high"}}]},
                {"id":"bar/r","k":"rate","p":{"role":"omp.composer.rate","value":84.2,"unit":"tok/s"}},
                {"id":"bar/ex","k":"row","p":{"role":"omp.composer.extras"},"c":[
                  {"id":"bar/ex/git","k":"seg","p":{"icon":"branch","spans":[{"t":"main","s":"statusLineGit"},{"t":" *1 +2 ?12","s":"dim"}]}}
                ]},
                {"id":"bar/u","k":"text","p":{"role":"omp.composer.usage","text":"$4.20"}}
              ]}
            ]}
          ]}]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))

        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        view.workingDirectoryProvider = { "/home/swarm/src/aitechv2" }
        let window = makeOffscreenWindow(width: 960, height: 180, contentView: view)
        view.renderNow()

        try renderAndAudit(name: "tsp_composer_footer_alignment", view: view, window: window)

        func findAll<T: NSView>(_ type: T.Type, in root: NSView) -> [T] {
            var out: [T] = []
            if let v = root as? T { out.append(v) }
            for sub in root.subviews { out.append(contentsOf: findAll(type, in: sub)) }
            return out
        }

        let barRow = try XCTUnwrap(findAll(TspComposerBarRow.self, in: view.dockContainer).first)
        let footerLabels = findAll(NSTextField.self, in: barRow).filter { !$0.isHiddenOrHasHiddenAncestor && !$0.stringValue.isEmpty }
        XCTAssertGreaterThanOrEqual(footerLabels.count, 8, "expected model, effort, rate, cwd, branch, 3 git counts, context, usage")
        let expectedFont = TspPalette.bodyFont(sans: true, size: TspSurfaceView.composerFooterFontSize)
        for lbl in footerLabels {
            let font = (lbl.attributedStringValue.length > 0
                ? lbl.attributedStringValue.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
                : nil) ?? lbl.font
            XCTAssertEqual(
                font?.pointSize ?? 0,
                TspSurfaceView.composerFooterFontSize,
                accuracy: 0.01,
                "footer label '\(lbl.stringValue)' must use consistent \(TspSurfaceView.composerFooterFontSize)pt font"
            )
            XCTAssertEqual(
                font?.fontName,
                expectedFont.fontName,
                "footer label '\(lbl.stringValue)' must use consistent bodyFont (no tabular digitFont)"
            )
        }

        for token in ["*1", "+2", "?12"] {
            let lbl = try XCTUnwrap(footerLabels.first { $0.stringValue == token }, "expected \(token) git status token")
            let color = (lbl.attributedStringValue.length > 0
                ? lbl.attributedStringValue.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
                : nil) ?? lbl.textColor
            XCTAssertEqual(color, TspPalette.footerFg, "git status token '\(token)' must match footerFg")
        }

        // Verify dot separators sit between logical fields and hide cleanly when context collapses at narrow widths.
        let visibleTopLevel = barRow.arrangedSubviews.filter { !$0.isHidden && $0 !== barRow.flexSpacer }
        let dotCountWide = visibleTopLevel.compactMap { ($0 as? NSTextField)?.stringValue == "·" ? $0 : nil }.count
        XCTAssertEqual(dotCountWide, 4, "Expected 4 dot separators: model/effort · cwd · branch/counts | rate · context · usage")

        window.setContentSize(NSSize(width: 440, height: 180))
        view.frame = NSRect(x: 0, y: 0, width: 440, height: 180)
        view.layoutSubtreeIfNeeded()
        let visibleNarrow = barRow.arrangedSubviews.filter { !$0.isHidden && $0 !== barRow.flexSpacer }
        let adjacentDots = zip(visibleNarrow, visibleNarrow.dropFirst()).contains { a, b in
            (a as? NSTextField)?.stringValue == "·" && (b as? NSTextField)?.stringValue == "·"
        }
        XCTAssertFalse(adjacentDots, "Hiding context at narrow widths must never leave adjacent '· ·' separators")
        XCTAssertNotEqual((visibleNarrow.first as? NSTextField)?.stringValue, "·", "Footer must never start with a leading dot")
        XCTAssertNotEqual((visibleNarrow.last as? NSTextField)?.stringValue, "·", "Footer must never end with a trailing dot")

        window.setContentSize(NSSize(width: 960, height: 180))
        view.frame = NSRect(x: 0, y: 0, width: 960, height: 180)
        view.layoutSubtreeIfNeeded()

        // Measure rendered vertical ink centers at both 2x (Retina) and 1x (non-Retina).
        for scale in [CGFloat(2.0), CGFloat(1.0)] {
            let bounds = barRow.bounds
            let pw = max(1, Int(ceil(bounds.width * scale)))
            let ph = max(1, Int(ceil(bounds.height * scale)))
            let rep = try XCTUnwrap(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: pw, pixelsHigh: ph,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
            ))
            rep.size = bounds.size
            barRow.cacheDisplay(in: bounds, to: rep)

            func inkMidY(of subview: NSView) -> CGFloat {
                let r = subview.convert(subview.bounds, to: barRow)
                let x0 = max(0, Int(floor(r.minX * scale)))
                let x1 = min(pw - 1, Int(ceil(r.maxX * scale)))
                let y0 = max(0, Int(floor((barRow.isFlipped ? r.minY : (bounds.height - r.maxY)) * scale)))
                let y1 = min(ph - 1, Int(ceil((barRow.isFlipped ? r.maxY : (bounds.height - r.minY)) * scale)))
                var minY = ph
                var maxY = -1
                for py in y0...y1 {
                    for px in x0...x1 {
                        let c = rep.colorAt(x: px, y: py)
                        let lum = max(c?.redComponent ?? 0, max(c?.greenComponent ?? 0, c?.blueComponent ?? 0))
                        if lum > 0.12 {
                            if py < minY { minY = py }
                            if py > maxY { maxY = py }
                        }
                    }
                }
                return maxY >= minY ? CGFloat(minY + maxY) / (2.0 * scale) : -1
            }

            let mainLbl = try XCTUnwrap(footerLabels.first { $0.stringValue == "main" })
            let modelLbl = try XCTUnwrap(footerLabels.first { $0.stringValue == "Gemini 4 Neon" })
            let count12 = try XCTUnwrap(footerLabels.first { $0.stringValue == "?12" })
            let refMidY = inkMidY(of: count12)
            XCTAssertGreaterThan(refMidY, 0)
            XCTAssertEqual(inkMidY(of: modelLbl), inkMidY(of: mainLbl), accuracy: 1.0, "model and branch ink centers must align at \(scale)x")
            XCTAssertEqual(refMidY, inkMidY(of: mainLbl), accuracy: 1.0, "git status tokens must vertically align with branch at \(scale)x")
        }
    }

    /// A reply interrupted by a follow-up prompt has no usage row; its gaps to the surrounding
    /// prompt cards must still match.
    func testUsagelessAssistantTurnHasEqualMargins() throws {
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:gap","mode":"inline","title":"Gaps","font":"sans"}"#.utf8))
        let frame = #"""
        f;{"sf":"s:gap","s":1,"ops":[
          ["add","main","s:gap",null,{"id":"main","k":"col","c":[
            {"id":"u1","k":"card","p":{"role":"omp.user","tone":"user"},"c":[
              {"id":"u1/m","k":"md","p":{"text":"can you check how cterm can show tokens per second"}},
              {"id":"u1/tools","k":"row","p":{"role":"omp.user.tools"},"c":[{"id":"u1/tools/t","k":"text","p":{"text":"20:19"}}]}
            ]},
            {"id":"a1","k":"col","p":{"role":"omp.assistant"},"c":[
              {"id":"a1/m","k":"md","p":{"text":"Next, the omp side: what it actually sends over TSP for the composer bar."}}
            ]},
            {"id":"u2","k":"card","p":{"role":"omp.user","tone":"user"},"c":[
              {"id":"u2/m","k":"md","p":{"text":"or not in the footer, up to you"}},
              {"id":"u2/tools","k":"row","p":{"role":"omp.user.tools"},"c":[{"id":"u2/tools/t","k":"text","p":{"text":"20:19"}}]}
            ]}
          ]}]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))

        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        let window = makeOffscreenWindow(width: 820, height: 400, contentView: view)
        view.renderNow()
        try renderAndAudit(name: "tsp_usageless_assistant_gaps", view: view, window: window)

        func find(_ id: String, in root: NSView) -> NSView? {
            if root.identifier?.rawValue == "tsp:\(id)" { return root }
            for sub in root.subviews { if let hit = find(id, in: sub) { return hit } }
            return nil
        }
        func rect(_ v: NSView) -> NSRect { v.convert(v.bounds, to: nil) }
        let u1Card = try XCTUnwrap(find("u1/m", in: view)?.superview?.superview, "u1 card")
        let reply = try XCTUnwrap(find("a1/m", in: view))
        let u2Card = try XCTUnwrap(find("u2/m", in: view)?.superview?.superview, "u2 card")
        // Window coordinates are bottom-left origin.
        let gapAbove = rect(u1Card).minY - rect(reply).maxY
        let gapBelow = rect(reply).minY - rect(u2Card).maxY
        XCTAssertEqual(gapAbove, gapBelow, accuracy: 1.5, "above \(gapAbove) below \(gapBelow)")
    }

    /// Hover-revealed action bars on user prompts (`omp.user.tools`: copy + edit) and assistant turns
    /// (`omp.turn.usage`: copy only) must stay hidden until hovered, sit right-aligned just below each
    /// box without changing the inter-turn margin, and omit metadata text.
    func testTurnMetaHoverPanelsAlignment() throws {
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:hover","mode":"inline","title":"Hover","font":"sans"}"#.utf8))
        let frame = #"""
        f;{"sf":"s:hover","s":1,"ops":[
          ["add","main","s:hover",null,{"id":"main","k":"col","c":[
            {"id":"u1","k":"card","p":{"role":"omp.user","tone":"user"},"c":[
              {"id":"u1/m","k":"md","p":{"text":"ok we need to simplify, i want:"}},
              {"id":"u1/tools","k":"row","p":{"role":"omp.user.tools"},"c":[
                {"id":"u1/tools/copy","k":"icon","p":{"name":"copy","actions":{"click":"copy-message"}}},
                {"id":"u1/tools/edit","k":"icon","p":{"name":"edit","actions":{"click":"edit-message"}}},
                {"id":"u1/tools/dot","k":"text","p":{"text":"·"}},
                {"id":"u1/tools/time","k":"text","p":{"text":"12:30"}}
              ]}
            ]},
            {"id":"a1","k":"col","p":{"role":"omp.assistant"},"c":[
              {"id":"a1/m","k":"md","p":{"text":"Fair point — `main-only` while keeping the gate on `apply`."}},
              {"id":"a1/usage","k":"row","p":{"role":"omp.turn.usage"},"c":[
                {"id":"a1/usage/copy","k":"icon","p":{"name":"copy","actions":{"click":"copy-answer"}}},
                {"id":"a1/usage/dot","k":"text","p":{"text":"·"}},
                {"id":"a1/usage/text","k":"text","p":{"text":"11.7s · 3.6K tok · $0.05 this turn"}}
              ]}
            ]},
            {"id":"u2","k":"card","p":{"role":"omp.user","tone":"user"},"c":[
              {"id":"u2/m","k":"md","p":{"text":"next prompt below"}}
            ]}
          ]}]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))

        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        let window = makeOffscreenWindow(width: 640, height: 320, contentView: view)
        view.renderNow()
        view.layoutSubtreeIfNeeded()

        func find(_ id: String, in root: NSView) -> NSView? {
            if root.identifier?.rawValue == "tsp:\(id)" { return root }
            for sub in root.subviews { if let hit = find(id, in: sub) { return hit } }
            return nil
        }
        func iconImage(in box: NSView) -> NSImageView? {
            if let iv = box as? NSImageView { return iv }
            for sub in box.subviews { if let iv = iconImage(in: sub) { return iv } }
            return nil
        }
        func winRect(_ v: NSView) -> NSRect { v.convert(v.bounds, to: nil) }

        // Both prompt and response hover pills start hidden inside TspHoverRevealContainer.
        let toolsPill = try XCTUnwrap(find("u1/tools", in: view))
        let usagePill = try XCTUnwrap(find("a1/usage", in: view))
        let promptHover = try XCTUnwrap(TspHoverRevealContainer.findContainer(containing: toolsPill), "Prompt pill must be hover-revealed")
        let replyHover = try XCTUnwrap(TspHoverRevealContainer.findContainer(containing: usagePill), "Response pill must be hover-revealed")
        XCTAssertEqual(toolsPill.alphaValue, 0, "Prompt hover pill must start hidden")
        XCTAssertEqual(usagePill.alphaValue, 0, "Response hover pill must start hidden")

        // Reveal both hover pills simultaneously for visual & geometric verification.
        promptHover.revealedView?.alphaValue = 1
        replyHover.revealedView?.alphaValue = 1
        view.layoutSubtreeIfNeeded()

        try renderAndAudit(name: "tsp_turn_meta_hover_panels", view: view, window: window)

        // Prompt hover bar: transparent background, copy + edit only (no dot/timestamp), right-aligned just below card.
        let promptCopyBox = try XCTUnwrap(find("u1/tools/copy", in: view))
        let promptEditBox = try XCTUnwrap(find("u1/tools/edit", in: view))
        XCTAssertNil(find("u1/tools/dot", in: view), "Prompt hover bar must omit separator dot")
        XCTAssertNil(find("u1/tools/time", in: view), "Prompt hover bar must omit timestamp text")
        let promptBody = try XCTUnwrap(find("u1/m", in: view))
        let promptCard = try XCTUnwrap(promptBody.superview?.superview)
        let promptCopyIcon = try XCTUnwrap(iconImage(in: promptCopyBox))
        let promptEditIcon = try XCTUnwrap(iconImage(in: promptEditBox))

        let pCopyRect = winRect(promptCopyIcon)
        let pEditRect = winRect(promptEditIcon)
        let pCardRect = winRect(promptCard)
        let pPillRect = winRect(toolsPill)

        XCTAssertEqual(toolsPill.layer?.backgroundColor, NSColor.clear.cgColor, "Prompt hover bar must have transparent background")
        XCTAssertEqual(pCopyRect.midY, pEditRect.midY, accuracy: 0.5, "Prompt hover icons must share vertical center")
        XCTAssertEqual(pPillRect.maxY, pCardRect.minY, accuracy: 1.0, "Prompt hover bar must sit just below card")
        XCTAssertEqual(pPillRect.maxX, pCardRect.maxX - 8, accuracy: 1.5, "Prompt hover bar must right-align with card")

        // Response hover bar: transparent background, copy only (no dot/stats), right-aligned just below response.
        let replyCopyBox = try XCTUnwrap(find("a1/usage/copy", in: view))
        XCTAssertNil(find("a1/usage/dot", in: view), "Response hover bar must omit separator dot")
        XCTAssertNil(find("a1/usage/text", in: view), "Response hover bar must omit usage text")
        let replyBody = try XCTUnwrap(find("a1/m", in: view))
        let replyCopyIcon = try XCTUnwrap(iconImage(in: replyCopyBox))
        let nextPromptCard = try XCTUnwrap(find("u2/m", in: view)?.superview?.superview)

        let rBodyRect = winRect(replyBody)
        let rPillRect = winRect(usagePill)
        let u2CardRect = winRect(nextPromptCard)
        _ = winRect(replyCopyIcon)

        XCTAssertEqual(usagePill.layer?.backgroundColor, NSColor.clear.cgColor, "Response hover bar must have transparent background")
        XCTAssertEqual(rPillRect.maxX, rBodyRect.maxX, accuracy: 2.0, "Response hover bar must align with right edge of response")
        XCTAssertEqual(rPillRect.maxY, rBodyRect.minY + 3, accuracy: 1.5, "Response hover bar must sit just below response with clearance above next prompt")
        // Margins to the next element stay symmetric and unchanged (14pt above and below response).
        let gapPromptToReply = pCardRect.minY - rBodyRect.maxY
        let gapReplyToNextPrompt = rBodyRect.minY - u2CardRect.maxY
        XCTAssertEqual(gapPromptToReply, 14, accuracy: 1.5, "Prompt-to-response margin must remain unchanged")
        XCTAssertEqual(gapReplyToNextPrompt, 14, accuracy: 1.5, "Response-to-next-prompt margin must remain unchanged")
    }

    /// Agent reactions and badges (`omp.user.badges`) inside user prompt cards must left-align
    /// with the prompt text (never pushed to the far right or stretched across the card), even
    /// when `omp` sends `justify: "end"`.
    func testUserReactionBadgesLeftAligned() throws {
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:react","mode":"inline","title":"Reactions","font":"sans"}"#.utf8))
        let frame = #"""
        f;{"sf":"s:react","s":1,"ops":[
          ["add","main","s:react",null,{"id":"main","k":"col","c":[
            {"id":"u1","k":"card","p":{"role":"omp.user","tone":"user"},"c":[
              {"id":"u1/m","k":"md","p":{"text":"ok makes sense"}},
              {"id":"u1/badges","k":"row","p":{"gap":"xs","justify":"end","role":"omp.user.badges"},"c":[
                {"id":"u1/badges/0","k":"badge","p":{"text":"👍","role":"omp.reaction"}}
              ]}
            ]},
            {"id":"u2","k":"card","p":{"role":"omp.user","tone":"user"},"c":[
              {"id":"u2/m","k":"md","p":{"text":"also ship the iOS fix"}},
              {"id":"u2/badges","k":"row","p":{"gap":"xs","justify":"end","role":"omp.user.badges"},"c":[
                {"id":"u2/badges/0","k":"badge","p":{"text":"steered","tone":"accent","title":"Delivered into the response that was streaming"}},
                {"id":"u2/badges/1","k":"badge","p":{"text":"👍","role":"omp.reaction"}}
              ]}
            ]}
          ]}]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))

        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        let window = makeOffscreenWindow(width: 640, height: 220, contentView: view)
        view.renderNow()
        view.layoutSubtreeIfNeeded()

        try renderAndAudit(name: "tsp_user_reaction_badges", view: view, window: window)

        func find(_ id: String, in root: NSView) -> NSView? {
            if root.identifier?.rawValue == "tsp:\(id)" { return root }
            for sub in root.subviews { if let hit = find(id, in: sub) { return hit } }
            return nil
        }
        func winRect(_ v: NSView) -> NSRect { v.convert(v.bounds, to: nil) }

        let u1Body = try XCTUnwrap(find("u1/m", in: view))
        let u1Badges = try XCTUnwrap(find("u1/badges", in: view))
        let u1Thumb = try XCTUnwrap(find("u1/badges/0", in: view))
        let u1BodyRect = winRect(u1Body)
        let u1BadgesRect = winRect(u1Badges)
        let u1ThumbRect = winRect(u1Thumb)
        XCTAssertEqual(u1ThumbRect.minX, u1BadgesRect.minX, accuracy: 0.5, "Single reaction badge must sit at the leading edge of omp.user.badges")
        XCTAssertEqual(u1ThumbRect.minX, u1BodyRect.minX + 2, accuracy: 1.0, "Single reaction badge must left-align with prompt text ink")
        XCTAssertLessThan(u1ThumbRect.width, 60, "Reaction badge must keep intrinsic pill width and not stretch")

        let u2Body = try XCTUnwrap(find("u2/m", in: view))
        let u2Badges = try XCTUnwrap(find("u2/badges", in: view))
        let u2Steered = try XCTUnwrap(find("u2/badges/0", in: view))
        let u2Thumb = try XCTUnwrap(find("u2/badges/1", in: view))
        let u2BodyRect = winRect(u2Body)
        let u2BadgesRect = winRect(u2Badges)
        let u2SteeredRect = winRect(u2Steered)
        let u2ThumbRect = winRect(u2Thumb)
        XCTAssertEqual(u2SteeredRect.minX, u2BadgesRect.minX, accuracy: 0.5, "First badge must sit at the leading edge of omp.user.badges")
        XCTAssertEqual(u2SteeredRect.minX, u2BodyRect.minX + 2, accuracy: 1.0, "First badge must left-align with prompt text ink")
        XCTAssertEqual(u2ThumbRect.minX - u2SteeredRect.maxX, 4, accuracy: 2.0, "Second badge must sit right after first badge")
        XCTAssertLessThan(u2ThumbRect.maxX, u2BodyRect.midX, "Multiple badges must stay on the left half of the card")
    }

    /// A freshly submitted prompt sits at the bottom of `main` right above the dock's working row.
    func testSubmittedPromptToWorkingRowGap() throws {
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:sub","mode":"inline","title":"Submit","font":"sans"}"#.utf8))
        let frame = #"""
        f;{"sf":"s:sub","s":1,"ops":[
          ["add","main","s:sub",null,{"id":"main","k":"col","c":[
            {"id":"a0","k":"col","p":{"role":"omp.assistant"},"c":[
              {"id":"a0/m","k":"md","p":{"text":"Run the login.\n\nIt prints a URL.\n\nOpen it.\n\nApprove the device code.\n\nThen log in with the OIDC page in your browser."}}
            ]},
            {"id":"u1","k":"card","p":{"role":"omp.user","tone":"user"},"c":[
              {"id":"u1/m","k":"md","p":{"text":"check now"}},
              {"id":"u1/tools","k":"row","p":{"role":"omp.user.tools"},"c":[{"id":"u1/tools/t","k":"text","p":{"text":"18:54"}}]}
            ]}
          ]}],
          ["add","dock","s:sub",null,{"id":"dock","k":"col","c":[
            {"id":"status","k":"col","c":[
              {"id":"wk","k":"row","p":{"role":"omp.working","align":"center","gap":"sm"},"c":[
                {"id":"wk/spin","k":"spinner","p":{"style":"starburst","tone":"accent"}},
                {"id":"wk/age","k":"elapsed","p":{"age":19400,"format":"short"}},
                {"id":"wk/sep","k":"text","p":{"text":"·","role":"omp.working.sep"}},
                {"id":"wk/lbl","k":"shimmer","p":{"spans":[{"t":"Checking vault-ops env invocation semantics"}],"role":"omp.working.label"}},
                {"id":"wk/fill","k":"row","p":{"grow":1}},
                {"id":"wk/stop","k":"row","p":{"role":"omp.working.stop","gap":"xs","align":"center"},"c":[
                  {"id":"wk/stop/k","k":"kbd","p":{"keys":["esc"]}},
                  {"id":"wk/stop/t","k":"text","p":{"text":"Stop"}}
                ]}
              ]}
            ]},
            {"id":"ed","k":"col","p":{"role":"omp.editor"},"c":[
              {"id":"line","k":"row","p":{"role":"omp.composer.line"},"c":[
                {"id":"input","k":"editor","p":{"text":"","cursor":0,"placeholder":"Ask"}}
              ]}
            ]}
          ]}]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))

        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        view.sessionNameProvider = { "HYDRA: Review Hydrahost Brokkr machine onboarding" }
        let window = makeOffscreenWindow(width: 820, height: 260, contentView: view)
        view.renderNow()
        view.layoutSubtreeIfNeeded()
        view.scrollMainToBottom()
        try renderAndAudit(name: "tsp_submitted_prompt_gap", view: view, window: window)

        func find(_ id: String, in root: NSView) -> NSView? {
            if root.identifier?.rawValue == "tsp:\(id)" { return root }
            for sub in root.subviews { if let hit = find(id, in: sub) { return hit } }
            return nil
        }
        func rect(_ v: NSView) -> NSRect { v.convert(v.bounds, to: nil) }
        let card = try XCTUnwrap(find("u1/m", in: view)?.superview?.superview, "u1 card")
        let working = try XCTUnwrap(find("wk", in: view), "working row")
        let state = view.debugInspectionState
        let docHeight = try XCTUnwrap(state["document_height"] as? Double)
        let viewport = try XCTUnwrap(state["viewport_height"] as? Double)
        XCTAssertGreaterThan(docHeight, viewport, "fixture must scroll so the prompt sits flush above the dock")
        // Main bottom inset (10) + dock top inset (4); action pill overlays top-right so it adds no vertical gap.
        let gap = rect(card).minY - rect(working).maxY
        XCTAssertEqual(gap, 14, accuracy: 1, "card→working gap \(gap)")
    }

    // MARK: - Fixture 7: Autocomplete Dropdown (`TspListView`) + Option Menu Popover

    func testSnapshotTspAutocompleteAndOptionMenuPopover() throws {
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:auto","mode":"inline","title":"Autocomplete"}"#.utf8))

        let frame = #"""
        f;{"sf":"s:auto","s":1,"ops":[
          ["add","main","s:auto",null,{"id":"main","k":"col"}],
          ["add","u1","main",null,{"id":"u1","k":"card","p":{"tone":"user","title":"You"},"c":[
            {"id":"u1/md","k":"md","p":{"text":"Show slash command autocomplete and effort menu."}}
          ]}],
          ["add","dock","s:auto",null,{"id":"dock","k":"col"}],
          ["add","ed","dock",null,{"id":"ed","k":"col","p":{"role":"omp.editor"},"c":[
            {"id":"line","k":"row","p":{"role":"omp.composer.line"},"c":[
              {"id":"input","k":"editor","p":{"text":"/sk","cursor":3,"placeholder":"Ask"}}
            ]}
          ]}],
          ["add","layer","s:auto",null,{"id":"layer","k":"col"}],
          ["add","complete","layer",null,{"id":"complete","k":"overlay","p":{"role":"omp.autocomplete","anchor":{"caret":"input"}},"c":[
            {"id":"sel","k":"col","p":{"role":"omp.select"},"c":[
              {"id":"list","k":"list","p":{"selected":"list/skill:review"},"c":[
                {"id":"list/skill:","k":"item","p":{"icon":"skill","label":[{"t":"skill:"}],"detail":[{"t":"Invoke a skill"}]}},
                {"id":"list/skill:review","k":"item","p":{"icon":"skill","label":[{"t":"skill:review"}],"detail":[{"t":"Iterative code review"}]}},
                {"id":"list/skill:pr-green","k":"item","p":{"icon":"skill","label":[{"t":"skill:pr-green"}],"detail":[{"t":"Drive PR checks to green"}]}},
                {"id":"list/model","k":"item","p":{"icon":"model","label":[{"t":"model"}],"detail":[{"t":"Switch active model"}]}}
              ]}
            ]}
          ]}],
          ["focus","input"]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))

        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        let window = makeOffscreenWindow(width: 820, height: 520, contentView: view)
        view.renderNow()

        try renderAndAudit(name: "tsp_autocomplete_dropdown", view: view, window: window)

        // Standalone TspOptionMenuPopover snapshot (effort / model selector).
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 220))
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.black.cgColor
        let popover = TspOptionMenuPopover(
            options: [
                .init(id: "low", label: "Low", detail: "Fast, minimal reasoning", isCurrent: false),
                .init(id: "medium", label: "Medium", detail: "Balanced depth", isCurrent: false),
                .init(id: "high", label: "High", detail: "Deep analysis", isCurrent: true),
                .init(id: "max", label: "Max", detail: "Unbounded effort", isCurrent: false),
            ],
            sans: true
        )
        host.addSubview(popover)
        NSLayoutConstraint.activate([
            popover.centerXAnchor.constraint(equalTo: host.centerXAnchor),
            popover.centerYAnchor.constraint(equalTo: host.centerYAnchor),
            popover.widthAnchor.constraint(equalToConstant: 260),
        ])
        let popWin = makeOffscreenWindow(width: 320, height: 220, contentView: host)
        try renderAndAudit(name: "tsp_option_menu_popover", view: host, window: popWin)
    }

    /// Audits the tasks HUD popover content (`checklistPopoverContent`) in both compact and
    /// scrolling states through `ViewLayoutAudit` + `VisualInvariantAudit` (2x & 1x).
    func testSnapshotTspTasksHudPopoverAudit() throws {
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:tasks-pop","mode":"inline","title":"Tasks Popover"}"#.utf8))

        let compactFrame = #"""
        f;{"sf":"s:tasks-pop","s":1,"ops":[
          ["add","main","s:tasks-pop",null,{"id":"main","k":"col"}],
          ["add","dock","s:tasks-pop",null,{"id":"dock","k":"col","c":[
            {"id":"todo","k":"checklist","p":{"mode":"hud","role":"omp.hud.todo","phases":[
              {"id":"p1","title":"Phase 1 · Setup","collapsed":true,"items":[
                {"id":"1","text":"Create isolated worktree","status":"done"},
                {"id":"2","text":"Inspect snapshot invariants","status":"done"}
              ]},
              {"id":"p2","title":"Phase 2 · Visual & Behavioral Gates","collapsed":false,"items":[
                {"id":"3","text":"Audit tasks popover labels and icons at 2x and 1x","status":"done"},
                {"id":"4","text":"Verify click-to-clipboard copy buttons on prompt, answer, and code blocks","status":"active"},
                {"id":"5","text":"Wait for remote mesh relay host","status":"blocked","note":"Needs peer online"},
                {"id":"6","text":"Drop obsolete alignment shim","status":"dropped"},
                {"id":"7","text":"Run Scripts/verify-ui.sh before shipping","status":"pending"}
              ]}
            ]}}
          ]}]
        ]}
        """#
        session.handleApcPayload(Data(compactFrame.utf8))
        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        _ = makeOffscreenWindow(width: 780, height: 520, contentView: view)
        view.renderNow()

        let doc = try XCTUnwrap(session.activeSurface?.document)
        let todoNode = try XCTUnwrap(doc.node("todo"))
        let popoverVC = view.checklistPopoverContent(todoNode, doc: doc, sans: true)
        let sz = popoverVC.preferredContentSize
        XCTAssertEqual(sz.width, 360, accuracy: 0.5)
        XCTAssertGreaterThan(sz.height, 80)

        let host = NSView(frame: NSRect(x: 0, y: 0, width: sz.width, height: sz.height))
        host.wantsLayer = true
        host.layer?.backgroundColor = TspPalette.cardBg.cgColor
        popoverVC.view.frame = host.bounds
        host.addSubview(popoverVC.view)
        let popWin = makeOffscreenWindow(width: sz.width, height: sz.height, contentView: host)
        try renderAndAudit(name: "tsp_tasks_hud_popover", view: host, window: popWin)

        // Long checklist exceeding the 420pt popover cap must embed in a vertical NSScrollView cleanly.
        let manyItems = (1...22).map { i in
            let st = i <= 6 ? "done" : (i == 7 ? "active" : "pending")
            return #"{"id":"i\#(i)","text":"Task item \#(i) with a longer description that wraps cleanly","status":"\#(st)"}"#
        }.joined(separator: ",")
        let scrollFrame = #"""
        f;{"sf":"s:tasks-pop","s":2,"ops":[
          ["set","todo",{"mode":"hud","role":"omp.hud.todo","phases":[
            {"id":"p_long","title":"Long Phase · Scrolling Popover","collapsed":false,"items":[\#(manyItems)]}
          ]}]
        ]}
        """#
        session.handleApcPayload(Data(scrollFrame.utf8))
        let longTodo = try XCTUnwrap(doc.node("todo"))
        let scrollVC = view.checklistPopoverContent(longTodo, doc: doc, sans: true)
        XCTAssertEqual(scrollVC.preferredContentSize.height, 420, accuracy: 0.5)
        XCTAssertTrue(scrollVC.view is NSScrollView, "Tall tasks popover must wrap in NSScrollView")

        let scrollHost = NSView(frame: NSRect(x: 0, y: 0, width: 360, height: 420))
        scrollHost.wantsLayer = true
        scrollHost.layer?.backgroundColor = TspPalette.cardBg.cgColor
        scrollVC.view.frame = scrollHost.bounds
        scrollHost.addSubview(scrollVC.view)
        let scrollWin = makeOffscreenWindow(width: 360, height: 420, contentView: scrollHost)
        try renderAndAudit(name: "tsp_tasks_hud_popover_scroll", view: scrollHost, window: scrollWin)

        view.closeChecklistPopover()
        XCTAssertNil(view.agentUi.hudPopoverNodeId)
    }

    /// Behavioral UI test: clicking rendered copy buttons on user prompts, assistant responses
    /// (prose + table + code, excluding thinking/tool/usage), and standalone code blocks populates
    /// `NSPasteboard.general` immediately.
    func testCopyButtonsClickPopulatesPasteboardForUserAssistantAndCodeBlock() throws {
        var sentPayloads: [String] = []
        let session = TspSession(role: .authoritative) { data in
            sentPayloads.append(String(decoding: data, as: UTF8.self))
        }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","send"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:copy-ui","mode":"inline","chat":true,"role":"omp.session"}"#.utf8))

        let frame = #"""
        f;{"sf":"s:copy-ui","s":1,"ops":[
          ["add","main","s:copy-ui",null,{"id":"main","k":"col","c":[
            {"id":"u1","k":"card","p":{"role":"omp.user","tone":"user"},"c":[
              {"id":"u1/m","k":"md","p":{"text":"Verify every copy button puts the right text on the clipboard."}},
              {"id":"u1/tools","k":"row","p":{"role":"omp.user.tools"},"c":[
                {"id":"u1/tools/copy","k":"icon","p":{"name":"copy","actions":{"click":"copy-message"}}},
                {"id":"u1/tools/edit","k":"icon","p":{"name":"edit","actions":{"click":"edit-message"}}}
              ]}
            ]},
            {"id":"a1","k":"col","p":{"role":"omp.assistant"},"c":[
              {"id":"a1/th","k":"section","p":{"role":"omp.thinking","head":[{"t":"Thought for 0.8s","s":"muted"}]},"c":[
                {"id":"a1/th/m","k":"md","p":{"text":"PRIVATE_THINKING_MUST_NOT_COPY"}}
              ]},
              {"id":"a1/tool","k":"tool","p":{"title":"read Scripts/ship.sh","status":"done"}},
              {"id":"a1/m1","k":"md","p":{"text":"### Gate Summary\n\nPre-ship checks now block regressions."}},
              {"id":"a1/tbl","k":"table","p":{"headers":["Check","Scope"],"rows":[["UiSnapshotTests","2x & 1x ink"],["MuxTests","daemon wire"]]}},
              {"id":"a1/code","k":"code","p":{"lang":"bash","text":"Scripts/verify-ui.sh\necho OK"}},
              {"id":"a1/m2","k":"md","p":{"text":"All checks passed."}},
              {"id":"a1/usage","k":"row","p":{"role":"omp.turn.usage"},"c":[
                {"id":"a1/usage/copy","k":"icon","p":{"name":"copy","actions":{"click":"copy-answer"}}},
                {"id":"a1/usage/text","k":"text","p":{"text":"1.1s · $0.01"}}
              ]}
            ]}
          ]}]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))

        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        let window = makeOffscreenWindow(width: 820, height: 680, contentView: view)
        view.renderNow()
        view.layoutSubtreeIfNeeded()

        func findById(_ id: String, in root: NSView) -> NSView? {
            if root.identifier?.rawValue == id { return root }
            for sub in root.subviews {
                if let hit = findById(id, in: sub) { return hit }
            }
            return nil
        }
        func findByAccessibilityId(_ id: String, in root: NSView) -> NSView? {
            if root.accessibilityIdentifier() == id { return root }
            for sub in root.subviews {
                if let hit = findByAccessibilityId(id, in: sub) { return hit }
            }
            return nil
        }
        func click(_ target: NSView) {
            let centerInWindow = target.convert(NSPoint(x: target.bounds.midX, y: target.bounds.midY), to: nil)
            let down = NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: centerInWindow,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: 1
            )!
            let up = NSEvent.mouseEvent(
                with: .leftMouseUp,
                location: centerInWindow,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 2,
                clickCount: 1,
                pressure: 0
            )!
            target.mouseDown(with: down)
            target.mouseUp(with: up)
        }

        let pb = NSPasteboard.general
        let saved = pb.string(forType: .string)
        defer {
            pb.clearContents()
            if let saved { pb.setString(saved, forType: .string) }
        }

        // 1. User prompt copy button
        let userCopy = try XCTUnwrap(findById("tsp:u1/tools/copy", in: view) as? TspInteractiveBox)
        pb.clearContents()
        pb.setString("SENTINEL", forType: .string)
        click(userCopy)
        XCTAssertEqual(
            pb.string(forType: .string),
            "Verify every copy button puts the right text on the clipboard."
        )

        // 2. Assistant turn copy button (full markdown: heading, table, fenced code, trailing para; no thinking/usage)
        let answerCopy = try XCTUnwrap(findById("tsp:a1/usage/copy", in: view) as? TspInteractiveBox)
        pb.clearContents()
        pb.setString("SENTINEL", forType: .string)
        click(answerCopy)
        let copiedAnswer = try XCTUnwrap(pb.string(forType: .string))
        XCTAssertTrue(copiedAnswer.contains("### Gate Summary"), "Missing heading in copied answer: \(copiedAnswer)")
        XCTAssertTrue(copiedAnswer.contains("| Check | Scope |"), "Missing table in copied answer: \(copiedAnswer)")
        XCTAssertTrue(copiedAnswer.contains("```bash\nScripts/verify-ui.sh\necho OK\n```"), "Missing code block: \(copiedAnswer)")
        XCTAssertTrue(copiedAnswer.contains("All checks passed."), "Missing trailing paragraph: \(copiedAnswer)")
        XCTAssertFalse(copiedAnswer.contains("PRIVATE_THINKING_MUST_NOT_COPY"), "Leaked thinking section!")
        XCTAssertFalse(copiedAnswer.contains("$0.01"), "Leaked usage metadata!")

        // 3. Standalone code block copy button
        let codeCopy = try XCTUnwrap(findByAccessibilityId("tsp.code.copy", in: view))
        pb.clearContents()
        pb.setString("SENTINEL", forType: .string)
        click(codeCopy)
        XCTAssertEqual(pb.string(forType: .string), "Scripts/verify-ui.sh\necho OK")

        XCTAssertFalse(sentPayloads.isEmpty, "Copy clicks should also emit TSP activation events")
    }

    // MARK: - Fixture 8: Welcome, Compaction, Recap, Request Marker, Responsive Composer Bar

    func testSnapshotTspWelcomeCompactionRecapAndComposerBar() throws {
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:roles","mode":"inline","title":"cterm · #42","font":"sans"}"#.utf8))

        let frame = #"""
        f;{"sf":"s:roles","s":1,"ops":[
          ["add","main","s:roles",null,{"id":"main","k":"col"}],
          ["add","w","main",null,{"id":"w","k":"col","p":{"role":"omp.welcome"},"c":[
            {"id":"w/t","k":"text","p":{"text":"cterm + omp","tone":"accent"}},
            {"id":"w/s","k":"text","p":{"text":"Native AppKit TSP surface ready","tone":"muted"}}
          ]}],
          ["add","mk","main",null,{"id":"mk","k":"row","p":{"role":"omp.marker.request"},"c":[
            {"id":"mk/t","k":"text","p":{"text":"Session resumed from checkpoint"}}
          ]}],
          ["add","cmp","main",null,{"id":"cmp","k":"card","p":{"role":"omp.compaction","title":"Compacted 18 earlier turns"},"c":[
            {"id":"cmp/m","k":"md","p":{"text":"Preserved ControlServer protocol, snapshot tests, and mux socket invariants."}}
          ]}],
          ["add","rcp","main",null,{"id":"rcp","k":"card","p":{"role":"omp.recap","title":"Recap"},"c":[
            {"id":"rcp/m","k":"md","p":{"text":"- Added `read_terminal` and `view_tree`\n- Audited vertical scroll containers"}}
          ]}],
          ["add","dock","s:roles",null,{"id":"dock","k":"col"}],
          ["add","ed","dock",null,{"id":"ed","k":"col","p":{"role":"omp.editor"},"c":[
            {"id":"line","k":"row","p":{"role":"omp.composer.line"},"c":[
              {"id":"input","k":"editor","p":{"text":"","cursor":0,"placeholder":"Ask anything"}}
            ]},
            {"id":"cbar","k":"row","p":{"role":"omp.composer.bar"},"c":[
              {"id":"m","k":"row","p":{"role":"omp.composer.model"},"c":[
                {"id":"m/t","k":"text","p":{"text":"gemini-4-neon"}}
              ]},
              {"id":"ef","k":"row","p":{"role":"omp.composer.effort"},"c":[
                {"id":"ef/t","k":"text","p":{"text":"high"}}
              ]},
              {"id":"ex","k":"row","p":{"role":"omp.composer.extras"},"c":[
                {"id":"ex/dir","k":"seg","p":{"icon":"folder","text":"~/src/cterm"}},
                {"id":"ex/git","k":"seg","p":{"icon":"branch","spans":[{"s":"statusLineGitDirty","t":"feature/background-multiplexer"},{"s":"statusLineDirty","t":" *2"},{"s":"statusLineStaged","t":" +1"},{"s":"statusLineUntracked","t":" ?12"}]}}
              ]},
              {"id":"ctx","k":"row","p":{"role":"omp.composer.context"},"c":[
                {"id":"ctx/t","k":"text","p":{"text":"24% · 48k"}}
              ]},
              {"id":"use","k":"text","p":{"role":"omp.composer.usage","text":"$0.14"}}
            ]}
          ]}],
          ["focus","input"]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))

        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        view.workingDirectoryProvider = { "~/src/cterm" }
        view.sessionNameProvider = { "Harness Overhaul · #42" }

        let wideWin = makeOffscreenWindow(width: 960, height: 640, contentView: view)
        view.renderNow()
        try renderAndAudit(name: "tsp_roles_composer_wide", view: view, window: wideWin)

        wideWin.setContentSize(NSSize(width: 540, height: 640))
        view.frame = NSRect(x: 0, y: 0, width: 540, height: 640)
        view.renderNow()
        try renderAndAudit(name: "tsp_roles_composer_narrow", view: view, window: wideWin)
    }

    // MARK: - Fixture 9: Inline SVG + Async Mermaid Diagram

    func testSnapshotTspSvgAndMermaidDiagram() throws {
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:gfx","mode":"inline","title":"SVG & Mermaid"}"#.utf8))

        let svgCode = """
        <svg viewBox="0 0 320 80" xmlns="http://www.w3.org/2000/svg">
          <rect x="8" y="12" width="110" height="56" rx="8" fill="#1e293b" stroke="#60a5fa" stroke-width="2"/>
          <text x="63" y="45" fill="#e2e8f0" font-size="13" text-anchor="middle">cterm.app</text>
          <line x1="118" y1="40" x2="196" y2="40" stroke="#94a3b8" stroke-width="2"/>
          <rect x="196" y="12" width="116" height="56" rx="8" fill="#1e293b" stroke="#34d399" stroke-width="2"/>
          <text x="254" y="45" fill="#e2e8f0" font-size="13" text-anchor="middle">cterm-mux</text>
        </svg>
        """
        let mermaidMd = """
        Architecture flow:

        ```mermaid
        flowchart LR
          Agent[Agent] --> Ctrl[ControlServer]
          Ctrl --> App[cterm.app]
          App --> Mux[cterm-mux]
        ```
        """
        let svgJson = try String(data: JSONSerialization.data(withJSONObject: svgCode, options: [.fragmentsAllowed]), encoding: .utf8)!
        let mdJson = try String(data: JSONSerialization.data(withJSONObject: mermaidMd, options: [.fragmentsAllowed]), encoding: .utf8)!
        let frame = #"""
        f;{"sf":"s:gfx","s":1,"ops":[
          ["add","main","s:gfx",null,{"id":"main","k":"col"}],
          ["add","c1","main",null,{"id":"c1","k":"card","p":{"title":"Diagrams"},"c":[
            {"id":"c1/svg","k":"code","p":{"lang":"svg","text":\#(svgJson)}},
            {"id":"c1/md","k":"md","p":{"text":\#(mdJson)}}
          ]}]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))

        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        let window = makeOffscreenWindow(width: 820, height: 620, contentView: view)
        view.renderNow()

        let mermaidSource = "flowchart LR\n  Agent[Agent] --> Ctrl[ControlServer]\n  Ctrl --> App[cterm.app]\n  App --> Mux[cterm-mux]"
        let deadline = Date().addingTimeInterval(4.0)
        while Date() < deadline && TspMermaidRenderer.shared.cachedResult(for: mermaidSource) == nil {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        view.layoutSubtreeIfNeeded()

        try renderAndAudit(name: "tsp_svg_and_mermaid", view: view, window: window)
    }

    // MARK: - Fixture 10: Scrolled Long Conversation

    func testSnapshotTspScrolledConversation() throws {
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:scroll","mode":"inline","title":"Scrolled"}"#.utf8))

        var ops: [[Any]] = [
            ["add", "main", "s:scroll", NSNull(), ["id": "main", "k": "col"]],
        ]
        for i in 1...12 {
            ops.append([
                "add", "turn-\(i)", "main", NSNull(),
                [
                    "id": "turn-\(i)",
                    "k": "card",
                    "p": ["title": "Turn \(i)"],
                    "c": [
                        ["id": "turn-\(i)/m", "k": "md", "p": ["text": "Message \(i): Verifying vertical scroll viewport, audit clipping, and sticky scroll restoration."]]
                    ],
                ],
            ])
        }
        let frameObj: [String: Any] = ["sf": "s:scroll", "s": 1, "ops": ops]
        let frameData = try JSONSerialization.data(withJSONObject: frameObj, options: [])
        let frameStr = "f;" + String(decoding: frameData, as: UTF8.self)
        session.handleApcPayload(Data(frameStr.utf8))

        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        let window = makeOffscreenWindow(width: 760, height: 420, contentView: view)
        view.renderNow()

        let bottomY = (view.debugInspectionState["scroll_y"] as? Double) ?? 0
        XCTAssertGreaterThan(bottomY, 20, "Long conversation should start scrolled near bottom")

        view.scrollMain(toTop: true)
        XCTAssertEqual((view.debugInspectionState["scroll_y"] as? Double) ?? -1, 0, accuracy: 1.0)
        try renderAndAudit(name: "tsp_scrolled_top", view: view, window: window)
    }

    // MARK: - Recorded Dumps (`dump_tsp` control command)

    /// Clicks every selectable label in real `dump_tsp` documents (`CTERM_TSP_DUMPS`) and requires
    /// that no text moves: the clicked label's ink lines, and every label's frame across the view,
    /// both while selected and after deselecting.
    func testClickingLabelsInRecordedDumpsMovesNoText() throws {
        let env = ProcessInfo.processInfo.environment
        guard let list = env["CTERM_TSP_DUMPS"], !list.isEmpty else {
            throw XCTSkip("CTERM_TSP_DUMPS not set")
        }
        let width = CGFloat(Double(env["CTERM_TSP_DUMP_WIDTH"] ?? "") ?? 1000)
        var failures: [String] = []
        var clicked = 0
        for path in list.split(separator: ":").map(String.init) {
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            let payloads = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String])
            let session = TspSession(role: .authoritative) { _ in }
            session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8))
            for payload in payloads { session.handleApcPayload(Data(payload.utf8)) }
            let view = TspSurfaceView(session: session)
            view.isActivePaneProvider = { true }
            view.onOpenURL = { _ in }
            let window = makeOffscreenWindow(width: width, height: 900, contentView: view)
            view.renderNow()
            view.layoutSubtreeIfNeeded()
            let name = URL(fileURLWithPath: path).lastPathComponent
            let report = ClickShiftProbe.run(view: view, window: window, name: name)
            clicked += report.clicked
            failures += report.failures
        }
        print("[click-shift] clicked \(clicked) labels, \(failures.count) moved")
        for f in failures.prefix(80) { print("[click-shift] \(f)") }
        XCTAssertTrue(failures.isEmpty, "\(failures.count) of \(clicked) labels moved text on click:\n" + failures.prefix(30).joined(separator: "\n"))
    }

    /// Renders real documents captured with the `dump_tsp` control command, page by page, into
    /// `<snapshots>/dump-<name>/NNN.png`. Opt-in: set `CTERM_TSP_DUMPS` (colon-separated JSON paths;
    /// pass as `TEST_RUNNER_CTERM_TSP_DUMPS` through `xcodebuild`). Optional `CTERM_TSP_DUMP_WIDTH`.
    func testRenderRecordedTspDumps() throws {
        let env = ProcessInfo.processInfo.environment
        guard let list = env["CTERM_TSP_DUMPS"], !list.isEmpty else {
            throw XCTSkip("CTERM_TSP_DUMPS not set")
        }
        let width = CGFloat(Double(env["CTERM_TSP_DUMP_WIDTH"] ?? "") ?? 1000)
        let height: CGFloat = 900
        for path in list.split(separator: ":").map(String.init) {
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            let payloads = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String])
            let session = TspSession(role: .authoritative) { _ in }
            session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8))
            for payload in payloads { session.handleApcPayload(Data(payload.utf8)) }

            let view = TspSurfaceView(session: session)
            view.isActivePaneProvider = { true }
            view.workingDirectoryProvider = { "~/src/cterm" }
            let window = makeOffscreenWindow(width: width, height: height, contentView: view)
            _ = window
            view.renderNow()

            let name = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
            let dir = Self.snapshotDirectory.appendingPathComponent("dump-\(name)", isDirectory: true)
            try? FileManager.default.removeItem(at: dir)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            view.scrollMain(toTop: true)
            var page = 0
            while page < 400 {
                view.layoutSubtreeIfNeeded()
                let state = view.debugInspectionState
                let y = (state["scroll_y"] as? Double) ?? 0
                let docHeight = (state["document_height"] as? Double) ?? 0
                let viewport = (state["viewport_height"] as? Double) ?? Double(height)
                let audit = ViewLayoutAudit.audit(view)
                if !audit.clippedVisibleTexts.isEmpty || !audit.horizontalOverflows.isEmpty {
                    print("[dump \(name) page \(page)] clipped=\(audit.clippedVisibleTexts) overflow=\(audit.horizontalOverflows)")
                }
                let url = dir.appendingPathComponent(String(format: "%03d.png", page))
                _ = try ViewSnapshotter.renderView(view, to: url, scale: 2.0)
                page += 1
                if y + viewport >= docHeight - 1 { break }
                view.scrollMain(toY: CGFloat(y + viewport - 60))
            }
        }
    }

    // MARK: - Fixture 10b: Snapcompacted Session + Working Timer + Compact Dock Margins

    func testSnapshotTspSnapcompactedCompactDock() throws {
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:snap","mode":"inline","title":"omp · #1","font":"sans"}"#.utf8))

        let frame = #"""
        f;{"sf":"s:snap","s":1,"ops":[
          ["add","main","s:snap",null,{"id":"main","k":"col","c":[
            {"id":"w","k":"col","p":{"role":"omp.welcome"},"c":[
              {"id":"w/m","k":"text","p":{"role":"omp.welcome.wordmark","text":"omp"}},
              {"id":"w/v","k":"text","p":{"role":"omp.welcome.version","text":"v19.5.1"}},
              {"id":"w/t","k":"text","p":{"role":"omp.welcome.tip-text","text":"Type `/` at the start of your prompt to browse every command"}}
            ]},
            {"id":"c1","k":"section","p":{"role":"omp.compaction","head":[{"t":"Snapcompacted \u00B7 705K \u2192 83K tokens","s":"muted"}]}},
            {"id":"c2","k":"card","p":{"head":[{"t":"\uDB80\uDD26 Snapcompacted"}]}},
            {"id":"req","k":"row","p":{"role":"omp.marker.request"},"c":[
              {"id":"req/t","k":"text","p":{"text":"stream silent 1m55s"}}
            ]}
          ]}],
          ["add","dock","s:snap",null,{"id":"dock","k":"col","c":[
            {"id":"status","k":"col","c":[
              {"id":"wk","k":"row","p":{"role":"omp.working","align":"center","gap":"sm"},"c":[
                {"id":"wk/spin","k":"spinner","p":{"style":"starburst","tone":"accent"}},
                {"id":"wk/age","k":"elapsed","p":{"age":1526000,"format":"short"}},
                {"id":"wk/sep","k":"text","p":{"text":"·","role":"omp.working.sep"}},
                {"id":"wk/lbl","k":"shimmer","p":{"spans":[{"t":"Reading TspTests line 950-970 for composer chip width assertion"}],"role":"omp.working.label"}},
                {"id":"wk/fill","k":"row","p":{"grow":1}},
                {"id":"wk/stop","k":"row","p":{"role":"omp.working.stop","gap":"xs","align":"center"},"c":[
                  {"id":"wk/stop/k","k":"kbd","p":{"keys":["esc"]}},
                  {"id":"wk/stop/t","k":"text","p":{"text":"Stop"}}
                ]}
              ]}
            ]},
            {"id":"spWrap","k":"col","c":[{"id":"spWrap/sp","k":"spacer","p":{"size":"lg"}}]},
            {"id":"ed","k":"col","p":{"role":"omp.editor"},"c":[
              {"id":"line","k":"row","p":{"role":"omp.composer.line"},"c":[
                {"id":"input","k":"editor","p":{"text":"","cursor":0,"placeholder":"Ask"}}
              ]},
              {"id":"bar","k":"row","p":{"role":"omp.composer.bar"},"c":[
                {"id":"bar/m","k":"row","p":{"role":"omp.composer.model"},"c":[{"id":"bar/m/t","k":"text","p":{"spans":[{"t":"Gemini 4 Neon"}]}}]},
                {"id":"bar/e","k":"row","p":{"role":"omp.composer.effort"},"c":[{"id":"bar/e/t","k":"text","p":{"text":"high"}}]},
                {"id":"bar/ex","k":"row","p":{"role":"omp.composer.extras"},"c":[{"id":"bar/ex/g","k":"seg","p":{"icon":"branch","text":"feature/background-multiplexer"}},{"id":"bar/ex/c","k":"seg","p":{"icon":"collab","spans":[{"t":" collab:1 "}]}}]},
                {"id":"bar/u","k":"text","p":{"role":"omp.composer.usage","text":"$13.74 + \uEA70 0.70"}}
              ]}
            ]}
          ]}]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))

        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        view.workingDirectoryProvider = { "~/src/cterm" }
        view.sessionNameProvider = { "SLASH: Fix UI layout and alignment · #1" }
        let window = makeOffscreenWindow(width: 1040, height: 760, contentView: view)
        view.renderNow()

        try renderAndAudit(name: "tsp_snapcompacted_working_dock", view: view, window: window)
    }

    // MARK: - Fixture 10c: Background Job Lines Under The Working Row + Persistent Effort

    func testSnapshotTspJobTreeAndPersistentEffort() throws {
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:jobs","mode":"inline","title":"omp","font":"sans"}"#.utf8))

        let frame = #"""
        f;{"sf":"s:jobs","s":1,"ops":[
          ["add","main","s:jobs",null,{"id":"main","k":"col"}],
          ["add","dock","s:jobs",null,{"id":"dock","k":"col","c":[
            {"id":"act","k":"row","p":{"role":"omp.hud.activity","align":"center","gap":"sm"},"c":[
              {"id":"st","k":"col","p":{"role":"omp.hud.status"},"c":[
                {"id":"wk","k":"row","p":{"role":"omp.working","align":"center","gap":"sm"},"c":[
                  {"id":"wk/spin","k":"spinner","p":{"style":"starburst","tone":"accent"}},
                  {"id":"wk/age","k":"elapsed","p":{"age":42000,"format":"short"}},
                  {"id":"wk/sep","k":"text","p":{"text":"·","role":"omp.working.sep"}},
                  {"id":"wk/lbl","k":"shimmer","p":{"spans":[{"t":"Waiting on background jobs"}],"role":"omp.working.label"}}
                ]}
              ]}
            ]},
            {"id":"jobs","k":"col","p":{"role":"omp.hud.jobs"},"c":[
              {"id":"jobs/j1","k":"row","p":{"role":"omp.hud.job","status":"running","actions":{"click":"jobs.open=j1","menu":[{"id":"jobs.open=j1","label":"Show job details"},{"id":"jobs.cancel=j1","label":"Cancel job","danger":true}]}},"c":[
                {"id":"jobs/j1/hook","k":"text","p":{"role":"omp.hud.job.hook","spans":[]}},
                {"id":"jobs/j1/dot","k":"text","p":{"role":"omp.hud.job.dot","spans":[]}},
                {"id":"jobs/j1/name","k":"text","p":{"role":"omp.hud.job.name","text":"bun test packages/coding-agent","wrap":"none","truncate":"end","shrink":1}},
                {"id":"jobs/j1/tail","k":"text","p":{"role":"omp.hud.job.tail","spans":[{"t":"412 pass · 3 skip · running dock/jobs.test.ts","s":"dim"}],"wrap":"none","truncate":"end","grow":1,"shrink":1}},
                {"id":"jobs/j1/time","k":"elapsed","p":{"role":"omp.hud.job.time","age":95000,"format":"short"}}
              ]},
              {"id":"jobs/j2","k":"row","p":{"role":"omp.hud.job","status":"queued","actions":{"click":"jobs.open=j2"}},"c":[
                {"id":"jobs/j2/hook","k":"text","p":{"role":"omp.hud.job.hook","spans":[]}},
                {"id":"jobs/j2/dot","k":"text","p":{"role":"omp.hud.job.dot.queued","spans":[]}},
                {"id":"jobs/j2/name","k":"text","p":{"role":"omp.hud.job.name","text":"cargo clippy"}},
                {"id":"jobs/j2/tail","k":"text","p":{"role":"omp.hud.job.tail","spans":[{"t":"queued","s":"dim"}],"grow":1}},
                {"id":"jobs/j2/time","k":"elapsed","p":{"role":"omp.hud.job.time","age":3000,"format":"short"}}
              ]},
              {"id":"jobs/more","k":"row","p":{"role":"omp.hud.job.more","actions":{"click":"jobs.open"}},"c":[
                {"id":"jobs/more/hook","k":"text","p":{"role":"omp.hud.job.hook","spans":[]}},
                {"id":"jobs/more/t","k":"text","p":{"spans":[{"t":"+2 more","s":"dim"}]}}
              ]}
            ]},
            {"id":"ed","k":"col","p":{"role":"omp.editor"},"c":[
              {"id":"line","k":"row","p":{"role":"omp.composer.line"},"c":[
                {"id":"input","k":"editor","p":{"text":"","cursor":0,"placeholder":"Ask"}}
              ]},
              {"id":"bar","k":"row","p":{"role":"omp.composer.bar"},"c":[
                {"id":"bar/m","k":"row","p":{"role":"omp.composer.model"},"c":[{"id":"bar/m/t","k":"text","p":{"spans":[{"t":"Opus 5"}]}}]},
                {"id":"bar/e","k":"row","p":{"role":"omp.composer.effort","actions":{"click":"thinking.cycle"}},"c":[
                  {"id":"bar/e/g","k":"effort","p":{"level":"persistent","levels":["auto","low","high","max","persistent"]}}
                ]},
                {"id":"bar/u","k":"text","p":{"role":"omp.composer.usage","text":"$1.20"}}
              ]}
            ]}
          ]}]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))

        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        view.workingDirectoryProvider = { "~/src/cterm" }
        let window = makeOffscreenWindow(width: 720, height: 360, contentView: view)
        view.renderNow()

        try renderAndAudit(name: "tsp_job_tree_persistent_effort", view: view, window: window)
    }

    // MARK: - Markdown directives, chips, diff fences

    func testSnapshotTspMarkdownDirectivesChipsAndDiff() throws {
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:md","mode":"inline","title":"Markdown"}"#.utf8))
        let md = [
            "> [!warning] Breaking change",
            "> Acks now arrive after paint. See src/tsp/session.rs:42 and `cterm/Tsp/TspSession.swift:923`.",
            "",
            "The cache is warm [INFERENCE] after the first pass.",
            "",
            ":::insight Why it matters",
            "Fewer round trips per frame.",
            ":::",
            "",
            ":::details Show the trace",
            "hidden",
            ":::",
            "",
            "::::tabs",
            ":::tab macOS",
            "Run `make app`.",
            ":::",
            ":::tab Linux",
            "Run `make linux`.",
            ":::",
            "::::",
            "",
            ":::columns",
            ":::column Before",
            "Acks before paint.",
            ":::",
            ":::column After",
            "Acks after paint.",
            ":::",
            ":::",
            "",
            ":::steps",
            "- ✓ Parse directives",
            "- ✗ Render diagrams",
            "- ○ Ship it",
            ":::",
            "",
            ":::stats",
            "- 42 · tests",
            "- 120ms → 80ms · p95 latency",
            "- 3 → 6 · panes",
            ":::",
            "",
            ":::cards",
            ":::card Parser",
            "Directives and lists.",
            ":::",
            ":::card Renderer",
            "Native AppKit views.",
            ":::",
            ":::",
            "",
            ":::tree",
            "- cterm/",
            "  - Tsp/",
            "    - TspTextFormatter.swift",
            "  - AppDelegate.swift",
            "- README.md",
            ":::",
            "",
            "```diff",
            "diff --git a/src/a.rs b/src/a.rs",
            "--- a/src/a.rs",
            "+++ b/src/a.rs",
            "@@ -1,3 +1,3 @@",
            " fn main() {",
            "-    old();",
            "+    new();",
            " }",
            "```",
        ].joined(separator: "\n")
        let text = try XCTUnwrap(String(data: JSONSerialization.data(withJSONObject: md, options: [.fragmentsAllowed]), encoding: .utf8))
        let marks = ##"[{"t":"@scout","s":"statusLineSubagents strong","href":"agent://scout","status":"running","from":4,"to":10},{"t":"[Paste #1 +20 lines]","s":"accent strong","fg":"#ffb366","expansion":"x","from":15,"to":35}]"##
        let frame = #"""
        f;{"sf":"s:md","s":1,"ops":[
          ["add","main","s:md",null,{"id":"main","k":"col"}],
          ["add","u","main",null,{"id":"u","k":"md","p":{"text":"ask @scout and [Paste #1 +20 lines] about it","marks":\#(marks)}}],
          ["add","m","main",null,{"id":"m","k":"md","p":{"text":\#(text),"cwd":"/tmp/proj"}}]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))
        let view = TspSurfaceView(session: session)
        let window = makeOffscreenWindow(width: 820, height: 1900, contentView: view)
        view.renderNow()
        try renderAndAudit(name: "tsp_markdown_directives", view: view, window: window)

        // Narrow: columns stack, cards and tiles wrap, an opened fold and the second tab show.
        let narrow = TspSurfaceView(session: session)
        let narrowWindow = makeOffscreenWindow(width: 380, height: 2600, contentView: narrow)
        narrow.renderNow()
        func first<T: NSView>(_ type: T.Type, in root: NSView) -> T? {
            (root as? T) ?? root.subviews.lazy.compactMap { first(type, in: $0) }.first
        }
        first(TspMarkdownDetailsView.self, in: narrow)?.setOpen(true)
        first(TspMarkdownTabsView.self, in: narrow)?.select(1)
        try renderAndAudit(name: "tsp_markdown_directives_narrow", view: narrow, window: narrowWindow)
    }

    func testSnapshotTspToolsAndWebSearchAlignment() throws {
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp","role":"omp.session"}"#.utf8))
        let ops = #"""
        ["add","main","s:1",null,{"id":"main","k":"col"}],
        ["add","a1","main",null,{"id":"a1","k":"col","p":{"role":"omp.assistant"},"c":[
          {"id":"t.run","k":"tool","p":{"name":"bash","title":"Bash","target":"xcodebuild test","status":"done","took":2100,"exit":0,"collapsible":true,"collapsed":true,"preview":"children"},"c":[
            {"id":"t.run/box","k":"col","p":{"role":"omp.run","gap":"none"},"c":[
              {"id":"t.run/foot","k":"row","p":{"role":"omp.run.foot"},"c":[
                {"id":"t.run/state","k":"text","p":{"role":"omp.run.state","tone":"success","spans":[{"t":"Done"}]}},
                {"id":"t.run/time","k":"elapsed","p":{"role":"omp.run.time","age":2100,"stopped":2100}}
              ]}
            ]}
          ]},
          {"id":"t.r1","k":"tool","p":{"name":"read","title":"Read","target":"git://log?limit=10&grep=nerd","targetKind":"path","frame":"inline","status":"done","took":12}},
          {"id":"t.r2","k":"tool","p":{"name":"read","title":"Read","target":"git://commit/460bc4c","targetKind":"path","frame":"inline","status":"done","took":8}},
          {"id":"t.g1","k":"tool","p":{"name":"glob","title":"Glob","target":"cterm/GhosttyBridge/*","frame":"inline","status":"done","took":15},"c":[
            {"id":"t.g1/files","k":"col","p":{"role":"omp.tool.files"},"c":[
              {"id":"t.g1/f0","k":"row","p":{"role":"omp.tool.file","href":"file:///tmp/NSEvent+Ghostty.swift"},"c":[
                {"id":"t.g1/f0/i","k":"icon","p":{"name":"file"}},
                {"id":"t.g1/f0/p","k":"text","p":{"spans":[{"t":"cterm/GhosttyBridge/NSEvent+Ghostty.swift","s":"path"}]}}
              ]}
            ]}
          ]},
          {"id":"t.g2","k":"tool","p":{"name":"glob","title":"Glob","target":"cterm/Tsp/**/*","meta":["8 files in cterm/Tsp"],"frame":"inline","status":"done","took":18},"c":[
            {"id":"t.g2/files","k":"row","p":{"role":"omp.tool.files","wrap":true,"gap":"md"},"c":[
              {"id":"t.g2/f0","k":"row","p":{"role":"omp.tool.file","href":"file:///tmp/TspPalette.swift"},"c":[{"id":"t.g2/f0/i","k":"icon","p":{"name":"file"}},{"id":"t.g2/f0/p","k":"text","p":{"spans":[{"t":"TspPalette.swift","s":"path"}]}}]},
              {"id":"t.g2/f1","k":"row","p":{"role":"omp.tool.file","href":"file:///tmp/TspSurfaceView.swift"},"c":[{"id":"t.g2/f1/i","k":"icon","p":{"name":"file"}},{"id":"t.g2/f1/p","k":"text","p":{"spans":[{"t":"TspSurfaceView.swift","s":"path"}]}}]},
              {"id":"t.g2/f2","k":"row","p":{"role":"omp.tool.file","href":"file:///tmp/TspSurfaceView+Code.swift"},"c":[{"id":"t.g2/f2/i","k":"icon","p":{"name":"file"}},{"id":"t.g2/f2/p","k":"text","p":{"spans":[{"t":"TspSurfaceView+Code.swift","s":"path"}]}}]},
              {"id":"t.g2/f3","k":"row","p":{"role":"omp.tool.file","href":"file:///tmp/TspSurfaceView+Renderers.swift"},"c":[{"id":"t.g2/f3/i","k":"icon","p":{"name":"file"}},{"id":"t.g2/f3/p","k":"text","p":{"spans":[{"t":"TspSurfaceView+Renderers.swift","s":"path"}]}}]},
              {"id":"t.g2/f4","k":"row","p":{"role":"omp.tool.file","href":"file:///tmp/TspEditorTextView.swift"},"c":[{"id":"t.g2/f4/i","k":"icon","p":{"name":"file"}},{"id":"t.g2/f4/p","k":"text","p":{"spans":[{"t":"TspEditorTextView.swift","s":"path"}]}}]},
              {"id":"t.g2/f5","k":"row","p":{"role":"omp.tool.file","href":"file:///tmp/TspMermaidRenderer.swift"},"c":[{"id":"t.g2/f5/i","k":"icon","p":{"name":"file"}},{"id":"t.g2/f5/p","k":"text","p":{"spans":[{"t":"TspMermaidRenderer.swift","s":"path"}]}}]},
              {"id":"t.g2/f6","k":"row","p":{"role":"omp.tool.file","href":"file:///tmp/TspSyntaxHighlighter.swift"},"c":[{"id":"t.g2/f6/i","k":"icon","p":{"name":"file"}},{"id":"t.g2/f6/p","k":"text","p":{"spans":[{"t":"TspSyntaxHighlighter.swift","s":"path"}]}}]},
              {"id":"t.g2/f7","k":"row","p":{"role":"omp.tool.file","href":"file:///tmp/TspSurfaceView+Tools.swift"},"c":[{"id":"t.g2/f7/i","k":"icon","p":{"name":"file"}},{"id":"t.g2/f7/p","k":"text","p":{"spans":[{"t":"TspSurfaceView+Tools.swift","s":"path"}]}}]}
            ]}
          ]},
          {"id":"t.ws","k":"tool","p":{"name":"web_search","title":"Web search","target":"oMLX mac local llm","meta":["Parallel · 3 sources"],"frame":"inline","status":"done","took":840},"c":[
            {"id":"t.ws/srcs","k":"col","p":{"role":"omp.tool.sources"},"c":[
              {"id":"t.ws/s0","k":"row","p":{"role":"omp.tool.source","href":"https://vdf.ai/omlx"},"c":[
                {"id":"t.ws/s0/b","k":"badge","p":{"text":"V","tone":"muted"}},
                {"id":"t.ws/s0/t","k":"text","p":{"spans":[{"t":"oMLX: Install, Setup and oMLX vs LM Studio vs Ollama on Mac","s":"link","href":"https://vdf.ai/omlx"}]}},
                {"id":"t.ws/s0/h","k":"text","p":{"role":"omp.tool.stats","text":"vdf.ai · 1w"}}
              ]},
              {"id":"t.ws/s1","k":"row","p":{"role":"omp.tool.source","href":"https://github.com/jundot/omlx"},"c":[
                {"id":"t.ws/s1/b","k":"badge","p":{"text":"G","tone":"muted"}},
                {"id":"t.ws/s1/t","k":"text","p":{"spans":[{"t":"Release 0.8.7 · jundot/omlx","s":"link","href":"https://github.com/jundot/omlx"}]}},
                {"id":"t.ws/s1/h","k":"text","p":{"role":"omp.tool.stats","text":"github.com · 2d"}}
              ]},
              {"id":"t.ws/s2","k":"row","p":{"role":"omp.tool.source","href":"https://llamaperf.com/omlx"},"c":[
                {"id":"t.ws/s2/b","k":"badge","p":{"text":"L","tone":"muted"}},
                {"id":"t.ws/s2/t","k":"text","p":{"spans":[{"t":"oMLX performance: local LLM benchmarks | llamaperf","s":"link","href":"https://llamaperf.com/omlx"}]}},
                {"id":"t.ws/s2/h","k":"text","p":{"role":"omp.tool.stats","text":"llamaperf.com"}}
              ]}
            ]}
          ]}
        ]}]
        """#
        session.handleApcPayload(Data(#"f;{"sf":"s:1","s":1,"ops":[\#(ops)]}"#.utf8))

        let view = TspSurfaceView(session: session)
        let window = makeOffscreenWindow(width: 760, height: 620, contentView: view)
        view.renderNow()
        try renderAndAudit(name: "tsp_tools_websearch_alignment", view: view, window: window)

        func allLabels(in root: NSView) -> [NSTextField] {
            var out: [NSTextField] = []
            if let tf = root as? NSTextField { out.append(tf) }
            for sub in root.subviews { out.append(contentsOf: allLabels(in: sub)) }
            return out
        }
        let labels = allLabels(in: view)
        func rectInWindow(_ v: NSView) -> NSRect { v.convert(v.bounds, to: nil) }

        let pairs: [(badge: String, title: String, host: String)] = [
            ("V", "oMLX: Install, Setup and oMLX vs LM Studio vs Ollama on Mac", "vdf.ai · 1w"),
            ("G", "Release 0.8.7 · jundot/omlx", "github.com · 2d"),
            ("L", "oMLX performance: local LLM benchmarks | llamaperf", "llamaperf.com"),
        ]
        var titleXs: [CGFloat] = []
        var badgeWidths: [CGFloat] = []
        for pair in pairs {
            let badgeLabel = try XCTUnwrap(labels.first { $0.stringValue == pair.badge })
            let badgePill = try XCTUnwrap(badgeLabel.superview)
            let titleLabel = try XCTUnwrap(labels.first { $0.stringValue == pair.title })
            let hostLabel = try XCTUnwrap(labels.first { $0.stringValue == pair.host })

            let br = rectInWindow(badgePill)
            let tr = rectInWindow(titleLabel)
            let hr = rectInWindow(hostLabel)
            XCTAssertLessThanOrEqual(abs(br.midY - tr.midY), 2.0, "badge \(pair.badge) must center vertically with its title")
            XCTAssertLessThanOrEqual(abs(tr.minX - hr.minX), 1.0, "host line \(pair.host) must align with title leading edge")
            titleXs.append(tr.minX)
            badgeWidths.append(br.width)
        }
        XCTAssertLessThanOrEqual((titleXs.max() ?? 0) - (titleXs.min() ?? 0), 0.5, "all web search titles must share one leading column")
        XCTAssertLessThanOrEqual((badgeWidths.max() ?? 0) - (badgeWidths.min() ?? 0), 0.5, "single-letter source badges must have uniform square width")

        let globFiles = [
            "TspPalette.swift", "TspSurfaceView.swift", "TspSurfaceView+Code.swift",
            "TspSurfaceView+Renderers.swift", "TspEditorTextView.swift",
            "TspMermaidRenderer.swift", "TspSyntaxHighlighter.swift", "TspSurfaceView+Tools.swift",
        ]
        let globRects: [NSRect] = try globFiles.map { name in
            let lbl = try XCTUnwrap(labels.first { $0.stringValue == name }, "missing glob file \(name)")
            return rectInWindow(lbl)
        }
        for i in 0..<globRects.count {
            for j in (i + 1)..<globRects.count {
                XCTAssertFalse(globRects[i].intersects(globRects[j]), "glob files \(globFiles[i]) and \(globFiles[j]) must not overlap")
            }
        }
        let distinctRows = Set(globRects.map { Int($0.midY.rounded()) })
        XCTAssertGreaterThanOrEqual(distinctRows.count, 2, "8 glob files must wrap across multiple lines")
    }

    /// Regression: a `wrap: true` row (such as `Glob` file listings) containing plain `row`
    /// children built by `buildStack` must measure each child's natural width instead of collapsing
    /// them to 1pt and overlapping all icons and filenames on one line.
    func testSnapshotTspFlowWrappingPlainRows() throws {
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp","role":"omp.session"}"#.utf8))
        let files = [
            "ship.sh", "build-net.sh", "build-linux-mux.sh", "build-ghostty.sh",
            "cterm-ctl.sh", "cterm-e2e.sh", "generate-icon.swift",
        ]
        let childRows = files.enumerated().map { i, name in
            #"{"id":"g/f\#(i)","k":"row","p":{"gap":"xs"},"c":[{"id":"g/f\#(i)/i","k":"icon","p":{"name":"file"}},{"id":"g/f\#(i)/t","k":"text","p":{"text":"\#(name)"}}]}"#
        }.joined(separator: ",")
        let ops = #"""
        ["add","main","s:1",null,{"id":"main","k":"col"}],
        ["add","a1","main",null,{"id":"a1","k":"col","p":{"role":"omp.assistant"},"c":[
          {"id":"t.g","k":"tool","p":{"name":"glob","title":"Glob","target":"Scripts/*","frame":"inline","status":"done","took":12},"c":[
            {"id":"t.g/files","k":"row","p":{"wrap":true,"gap":"md"},"c":[\#(childRows)]}
          ]}
        ]}]
        """#
        session.handleApcPayload(Data(#"f;{"sf":"s:1","s":1,"ops":[\#(ops)]}"#.utf8))

        let view = TspSurfaceView(session: session)
        let window = makeOffscreenWindow(width: 460, height: 260, contentView: view)
        view.renderNow()
        try renderAndAudit(name: "tsp_glob_flow_plain_rows", view: view, window: window)

        func allLabels(in root: NSView) -> [NSTextField] {
            var out: [NSTextField] = []
            if let tf = root as? NSTextField { out.append(tf) }
            for sub in root.subviews { out.append(contentsOf: allLabels(in: sub)) }
            return out
        }
        let labels = allLabels(in: view)
        let rects: [NSRect] = try files.map { name in
            let lbl = try XCTUnwrap(labels.first { $0.stringValue == name }, "missing file \(name)")
            return lbl.convert(lbl.bounds, to: nil)
        }
        for i in 0..<rects.count {
            XCTAssertGreaterThan(rects[i].width, 30, "file \(files[i]) must not collapse to 1pt")
            for j in (i + 1)..<rects.count {
                XCTAssertFalse(rects[i].intersects(rects[j]), "files \(files[i]) and \(files[j]) must not overlap")
            }
        }
        let distinctRows = Set(rects.map { Int($0.midY.rounded()) })
        XCTAssertGreaterThanOrEqual(distinctRows.count, 2, "7 glob files at 460pt width must wrap across multiple lines")

        // Narrowing and widening again must restore natural item widths rather than locking to clamped width.
        window.setContentSize(NSSize(width: 140, height: 260))
        view.layoutSubtreeIfNeeded()
        window.setContentSize(NSSize(width: 460, height: 260))
        view.layoutSubtreeIfNeeded()
        let restored = try XCTUnwrap(labels.first { $0.stringValue == "generate-icon.swift" })
        let restoredWidth = restored.convert(restored.bounds, to: nil).width
        XCTAssertEqual(restoredWidth, rects[files.count - 1].width, accuracy: 1.0, "widening must restore natural width")
    }

    func testSnapshotTspThinkingAndToolsMarginsAndAlignment() throws {
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp","role":"omp.session"}"#.utf8))
        let ops = #"""
        ["add","main","s:1",null,{"id":"main","k":"col"}],
        ["add","a1","main",null,{"id":"a1","k":"col","p":{"role":"omp.assistant"},"c":[
          {"id":"th1","k":"section","p":{"role":"omp.thinking","head":"th1/h","collapsible":true,"collapsed":true},"c":[
            {"id":"th1/h","k":"text","p":{"text":"Thought for 3s"}},
            {"id":"th1/m","k":"md","p":{"text":"Inspecting git log and swarm."}}
          ]}
        ]}],
        ["add","t1","main",null,{"id":"t1","k":"tool","p":{"name":"read","title":"Read","target":"git://log?limit=5","targetKind":"path","frame":"inline","status":"done","took":12}}],
        ["add","t2","main",null,{"id":"t2","k":"tool","p":{"name":"read","title":"Read","target":"ctermNet/src/swarm.rs:510-580","targetKind":"path","frame":"inline","status":"done","took":9}}],
        ["add","a2","main",null,{"id":"a2","k":"col","p":{"role":"omp.assistant"},"c":[
          {"id":"th2","k":"section","p":{"role":"omp.thinking","head":"th2/h","collapsible":true,"collapsed":true},"c":[
            {"id":"th2/h","k":"text","p":{"text":"Thought for 1s"}},
            {"id":"th2/m","k":"md","p":{"text":"Checking main.rs."}}
          ]}
        ]}],
        ["add","t3","main",null,{"id":"t3","k":"tool","p":{"name":"read","title":"Read","target":"ctermNet/src/main.rs:140-260","targetKind":"path","frame":"inline","status":"done","took":11}}],
        ["add","a3","main",null,{"id":"a3","k":"col","p":{"role":"omp.assistant"},"c":[
          {"id":"th3","k":"section","p":{"role":"omp.thinking","head":"th3/h","collapsible":true,"collapsed":true},"c":[
            {"id":"th3/h","k":"text","p":{"text":"Thought for 2s"}},
            {"id":"th3/m","k":"md","p":{"text":"Running date."}}
          ]}
        ]}],
        ["add","t4","main",null,{"id":"t4","k":"tool","p":{"name":"bash","title":"Bash","target":"Checking current time and installed cTerm binary","status":"done","took":400,"exit":0,"collapsible":true,"collapsed":true,"preview":"children"},"c":[
          {"id":"t4/box","k":"col","p":{"role":"omp.run","gap":"none"},"c":[
            {"id":"t4/cmd","k":"code","p":{"text":"date","lang":"sh"}}
          ]}
        ]}]
        """#
        session.handleApcPayload(Data(#"f;{"sf":"s:1","s":1,"ops":[\#(ops)]}"#.utf8))

        let view = TspSurfaceView(session: session)
        let window = makeOffscreenWindow(width: 680, height: 340, contentView: view)
        view.renderNow()
        try renderAndAudit(name: "tsp_thinking_tools_alignment", view: view, window: window)

        func allLabels(in root: NSView) -> [NSTextField] {
            var out: [NSTextField] = []
            if let tf = root as? NSTextField { out.append(tf) }
            for sub in root.subviews { out.append(contentsOf: allLabels(in: sub)) }
            return out
        }
        func rectInWindow(_ v: NSView) -> NSRect { v.convert(v.bounds, to: nil) }
        let labels = allLabels(in: view)
        let th1 = try XCTUnwrap(labels.first { $0.stringValue == "Thought for 3s" })
        let th2 = try XCTUnwrap(labels.first { $0.stringValue == "Thought for 1s" })
        let reads = labels.filter { $0.stringValue == "Read" }
        XCTAssertEqual(reads.count, 3)

        // Gap above Thought 1s (below Read 2) and below Thought 1s (above Read 3) must be symmetric.
        // Note: window coords have y=0 at bottom, so higher items have larger minY/maxY.
        let r2 = rectInWindow(reads[1])
        let t2 = rectInWindow(th2)
        let r3 = rectInWindow(reads[2])
        let gapAboveTh2 = r2.minY - t2.maxY
        let gapBelowTh2 = t2.minY - r3.maxY
        XCTAssertLessThanOrEqual(abs(gapAboveTh2 - gapBelowTh2), 4.0, "thinking margins above (\(gapAboveTh2)) and below (\(gapBelowTh2)) must be symmetric")
        XCTAssertLessThanOrEqual(gapBelowTh2, 18.0, "thinking turn followed by tool must not carry 20pt follow-up padding")

        // Tool head labels must not be stretched taller than their intrinsic height (which pushes text up relative to the icon).
        for read in reads {
            XCTAssertLessThanOrEqual(read.frame.height, 19.0, "tool head title label must not stretch to 22pt row height")
        }
        _ = th1
    }

    func testSnapshotTspLegacyScrollerPreservesLeftMargin() throws {
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp","role":"omp.session"}"#.utf8))
        var msgOps: [String] = [#"["add","main","s:1",null,{"id":"main","k":"col"}]"#]
        for i in 1...8 {
            msgOps.append("""
            ["add","u\(i)","main",null,{"id":"u\(i)","k":"col","p":{"role":"omp.user"},"c":[{"id":"u\(i)/t","k":"text","p":{"text":"User turn \(i)"}}]}]
            """)
            msgOps.append("""
            ["add","a\(i)","main",null,{"id":"a\(i)","k":"col","p":{"role":"omp.assistant"},"c":[{"id":"a\(i)/m","k":"md","p":{"text":"Assistant response \(i) with enough text to keep the transcript taller than the viewport so the vertical scroller is always active."}}]}]
            """)
        }
        msgOps.append("""
        ["add","dock","s:1",null,{"id":"dock","k":"col","c":[
          {"id":"status","k":"row","p":{"role":"omp.status"},"c":[
            {"id":"st/t","k":"text","p":{"text":"1m 27s · Waiting for background job dfu-util-13"}}
          ]},
          {"id":"ed","k":"editor","p":{"role":"omp.editor","placeholder":"Ask anything..."}}
        ]}]
        """)
        session.handleApcPayload(Data(#"f;{"sf":"s:1","s":1,"ops":[\#(msgOps.joined(separator: ","))]}"#.utf8))

        let view = TspSurfaceView(session: session)
        let window = makeOffscreenWindow(width: 864, height: 420, contentView: view)
        view.renderNow()
        view.layoutSubtreeIfNeeded()

        let overlaySlot = try XCTUnwrap(view.mainStack.arrangedSubviews.last)
        let overlayLeft = overlaySlot.convert(overlaySlot.bounds, to: view).minX
        XCTAssertEqual(overlayLeft, 8.0, accuracy: 0.5, "baseline overlay left margin should be 8pt")

        // Simulate macOS legacy scrollbars ("Show scroll bars: Always" or external mouse).
        view.mainScrollView.scrollerStyle = .legacy
        view.mainScrollView.autohidesScrollers = false
        view.mainScrollView.tile()
        view.layoutSubtreeIfNeeded()

        let clipWidth = view.mainScrollView.contentView.bounds.width
        XCTAssertLessThan(clipWidth, view.bounds.width - 10, "legacy scroller must reserve width from clipView")
        XCTAssertGreaterThanOrEqual(view.mainStack.frame.minX, -0.5, "mainStack must not shift left past mainContentView")
        XCTAssertLessThanOrEqual(view.mainStack.frame.maxX, view.mainContentView.bounds.width + 0.5, "mainStack must not overflow mainContentView")

        let legacyLeft = overlaySlot.convert(overlaySlot.bounds, to: view).minX
        XCTAssertEqual(legacyLeft, overlayLeft, accuracy: 0.5, "legacy scroller must not shift main left margin from \(overlayLeft) to \(legacyLeft)")
        try renderAndAudit(name: "tsp_legacy_scroller_margin", view: view, window: window)

        // Switching back to overlay must keep the left margin identical.
        view.mainScrollView.scrollerStyle = .overlay
        view.mainScrollView.autohidesScrollers = true
        view.mainScrollView.tile()
        view.layoutSubtreeIfNeeded()
        let restoredLeft = overlaySlot.convert(overlaySlot.bounds, to: view).minX
        XCTAssertEqual(restoredLeft, overlayLeft, accuracy: 0.5, "restoring overlay scroller must keep left margin invariant")

        // Wide window (> contentMaxWidth): toggling legacy scroller must keep main left margin aligned with dock.
        window.setContentSize(NSSize(width: 1400, height: 420))
        view.setFrameSize(NSSize(width: 1400, height: 420))
        view.layoutSubtreeIfNeeded()
        let wideOverlayLeft = overlaySlot.convert(overlaySlot.bounds, to: view).minX
        XCTAssertEqual(wideOverlayLeft, 108.0, accuracy: 0.5, "wide overlay left margin should center contentMaxWidth")

        view.mainScrollView.scrollerStyle = .legacy
        view.mainScrollView.autohidesScrollers = false
        view.mainScrollView.tile()
        view.layoutSubtreeIfNeeded()
        let wideLegacyLeft = overlaySlot.convert(overlaySlot.bounds, to: view).minX
        XCTAssertEqual(wideLegacyLeft, wideOverlayLeft, accuracy: 0.5, "wide legacy scroller must not shift main left margin")
        XCTAssertLessThanOrEqual(view.mainStack.frame.maxX, view.mainContentView.bounds.width + 0.5)
    }

    // MARK: - Fixture 11: Non-TSP PaneTree Chrome (Splits, Dimming, SearchBar, ProgressBar, LinkPreview, MaximizedBadge)

    func testSnapshotPaneTreeChromeOverlays() throws {
        func makeFakeTerminalLeaf(label: String, tint: NSColor) -> NSView {
            let v = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
            v.wantsLayer = true
            v.layer?.backgroundColor = tint.cgColor
            let tf = NSTextField(labelWithString: label)
            tf.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
            tf.textColor = NSColor(white: 0.85, alpha: 1)
            tf.translatesAutoresizingMaskIntoConstraints = false
            v.addSubview(tf)
            NSLayoutConstraint.activate([
                tf.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 12),
                tf.topAnchor.constraint(equalTo: v.topAnchor, constant: 16),
            ])
            return v
        }

        let leaf1 = makeFakeTerminalLeaf(label: "pane 1 $ xcodebuild test", tint: NSColor(srgbRed: 0.04, green: 0.05, blue: 0.06, alpha: 1))
        let leaf2 = makeFakeTerminalLeaf(label: "pane 2 $ git status", tint: NSColor(srgbRed: 0.05, green: 0.04, blue: 0.06, alpha: 1))
        let leaf3 = makeFakeTerminalLeaf(label: "pane 3 $ tail -f mux.log", tint: NSColor(srgbRed: 0.04, green: 0.06, blue: 0.05, alpha: 1))

        let tree = PaneTree(root: leaf1)
        _ = tree.split(leaf1, with: leaf2, axis: .sideBySide)
        _ = tree.split(leaf2, with: leaf3, axis: .stacked)

        let host = NSView(frame: NSRect(x: 0, y: 0, width: 960, height: 600))
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.black.cgColor
        let window = makeOffscreenWindow(width: 960, height: 600, contentView: host)

        func mountRoot() throws {
            host.subviews.forEach { $0.removeFromSuperview() }
            let rv = try XCTUnwrap(tree.rootViewController?.view)
            rv.translatesAutoresizingMaskIntoConstraints = false
            host.addSubview(rv)
            NSLayoutConstraint.activate([
                rv.leadingAnchor.constraint(equalTo: host.leadingAnchor),
                rv.trailingAnchor.constraint(equalTo: host.trailingAnchor),
                rv.topAnchor.constraint(equalTo: host.topAnchor),
                rv.bottomAnchor.constraint(equalTo: host.bottomAnchor),
            ])
            host.layoutSubtreeIfNeeded()
        }

        try mountRoot()
        tree.equalizeAllPanes()
        tree.updateDimming(activeLeaf: leaf1, enabled: true)
        tree.setProgress(.set(68), for: leaf1)
        tree.setProgress(.error(42), for: leaf2)
        tree.setLinkPreview("https://github.com/cmlad/cterm/pull/42", for: leaf1)
        if let searchBar = tree.searchBar(for: leaf1) {
            searchBar.setQuery("CTERM")
            searchBar.setTotal(12)
            searchBar.setSelected(3)
            searchBar.isHidden = false
        }
        tree.scroller(for: leaf1)?.update(total: 400, offset: 120, len: 40)

        try renderAndAudit(name: "panetree_chrome_splits", view: host, window: window)

        _ = tree.setZoomed(leaf1)
        try mountRoot()
        try renderAndAudit(name: "panetree_chrome_zoomed", view: host, window: window)
    }

    func testSnapshotEditorGhostTextWithSkillAndImage() throws {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        stack.wantsLayer = true
        stack.layer?.backgroundColor = NSColor.black.cgColor

        let cases: [(text: String, decor: [TspEditorDecor], ghost: String)] = [
            (
                "\u{F0EB} feature i need to be able to have multiple clients a",
                [TspEditorDecor(from: 0, to: 9, styleTokens: ["customMessageLabel"], isAtom: true, richAtomType: "skill")],
                "nd"
            ),
            (
                "\u{F03E} #1 describe this screenshot a",
                [],
                "nd fix the alignment"
            ),
            (
                "plain text without inline icons a",
                [],
                "nd more"
            ),
            (
                "asd f \u{F03E} #1 it goes on\nasdfdasfasdf \u{F03E} #2 last line",
                [],
                ""
            ),
        ]

        for c in cases {
            let isMultiLine = c.text.contains("\n")
            let height: CGFloat = isMultiLine ? 62 : 38
            let editor = TspEditorTextView(frame: NSRect(x: 0, y: 0, width: 540, height: height))
            editor.translatesAutoresizingMaskIntoConstraints = false
            editor.drawsBackground = true
            editor.backgroundColor = TspPalette.cardBg
            editor.textContainerInset = NSSize(width: 8, height: 8)
            editor.syncFromProgram(
                surfaceId: "s:ghost",
                nodeId: "input",
                text: c.text,
                cursorUtf16: (c.text as NSString).length,
                decor: c.decor,
                ghost: c.ghost
            )
            NSLayoutConstraint.activate([
                editor.widthAnchor.constraint(equalToConstant: 540),
                editor.heightAnchor.constraint(equalToConstant: height),
            ])
            stack.addArrangedSubview(editor)
        }

        let window = makeOffscreenWindow(width: 564, height: 236, contentView: stack)
        try renderAndAudit(name: "editor-ghost-baseline", view: stack, window: window)
    }

    func testUsageDashboardOverlaySnapshot() throws {
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:usage","mode":"inline","title":"omp","role":"omp.session","font":"mono","chat":true}"#.utf8))
        let sparkValues = [40, 120, 80, 15, 220, 180, 95, 60, 310, 140, 90, 440, 1706, 278]
        let sparkSeries = sparkValues.enumerated().map { idx, v in
            #"{"value":\#(v),"title":"Day \#(idx + 1) · $\#(v)"}"#
        }.joined(separator: ",")
        let heatVals: [String] = (0..<24).map { i in
            if i % 5 == 0 { return "0" }
            let lvl = Double((i % 4) + 1) * 0.25
            return String(format: "%.2f", lvl)
        }
        let heatRow = "[" + heatVals.joined(separator: ",") + "]"
        let heatCells = "[" + Array(repeating: heatRow, count: 7).joined(separator: ",") + "]"
        let frame = """
        f;{"sf":"s:usage","s":1,"ops":[
          ["add","main","s:usage",null,{"id":"main","k":"col","c":[{"id":"m/0","k":"text","p":{"text":"Background transcript"}}]}],
          ["add","layer","s:usage",null,{"id":"layer","k":"col","c":[
            {"id":"layer/usage","k":"overlay","p":{"role":"omp.overlay.usage","modal":true,"anchor":"center","size":"lg","head":"Usage"},"c":[
              {"id":"u/col","k":"col","p":{"gap":"lg"},"c":[
                {"id":"u/head","k":"row","p":{"role":"omp.usage.head","gap":"md","align":"center"},"c":[
                  {"id":"u/tabs","k":"tabs","p":{"variant":"segmented","active":"overview","items":[{"id":"overview","label":"Overview"},{"id":"detail","label":"Details"}]}},
                  {"id":"u/sp","k":"spacer","p":{"grow":1}},
                  {"id":"u/upd","k":"text","p":{"spans":[{"t":"Updated 1m ago","s":"dim"}]}},
                  {"id":"u/ref","k":"button","p":{"role":"omp.btn","text":"Refresh"}}
                ]},
                {"id":"u/body","k":"col","p":{"role":"omp.usage.body","gap":"lg"},"c":[
                  {"id":"u/stats","k":"row","p":{"role":"omp.usage.stats","wrap":true},"c":[
                    {"id":"u/s1","k":"col","p":{"role":"omp.usage.stat","gap":"xs"},"c":[
                      {"id":"u/s1/l","k":"text","p":{"role":"omp.usage.stat.label","truncate":"end","spans":[{"t":"Tightest quota"}]}},
                      {"id":"u/s1/f","k":"row","p":{"align":"end","gap":"md"},"c":[
                        {"id":"u/s1/v","k":"text","p":{"role":"omp.usage.stat.value","truncate":"end","spans":[{"t":"72%","s":"mono"},{"t":" left","s":"dim"}]}}
                      ]},
                      {"id":"u/s1/sub","k":"text","p":{"role":"omp.usage.stat.sub","truncate":"end","spans":[{"t":"Spend cap (credits) · OpenAI Codex","s":"dim"}]}}
                    ]},
                    {"id":"u/s2","k":"col","p":{"role":"omp.usage.stat","gap":"xs"},"c":[
                      {"id":"u/s2/l","k":"text","p":{"role":"omp.usage.stat.label","truncate":"end","spans":[{"t":"Past year"}]}},
                      {"id":"u/s2/f","k":"row","p":{"align":"end","gap":"md"},"c":[
                        {"id":"u/s2/v","k":"text","p":{"role":"omp.usage.stat.value","truncate":"end","spans":[{"t":"$14,116"}]}}
                      ]},
                      {"id":"u/s2/sub","k":"text","p":{"role":"omp.usage.stat.sub","truncate":"end","spans":[{"t":"193.2K requests","s":"dim"}]}}
                    ]},
                    {"id":"u/s3","k":"col","p":{"role":"omp.usage.stat","gap":"xs"},"c":[
                      {"id":"u/s3/l","k":"text","p":{"role":"omp.usage.stat.label","truncate":"end","spans":[{"t":"Last 30 days"}]}},
                      {"id":"u/s3/f","k":"row","p":{"align":"end","gap":"md"},"c":[
                        {"id":"u/s3/v","k":"text","p":{"role":"omp.usage.stat.value","truncate":"end","spans":[{"t":"$6,384"}]}},
                        {"id":"u/s3/sp","k":"chart","p":{"kind":"spark","token":"accent","series":[\(sparkSeries)]}}
                      ]},
                      {"id":"u/s3/sub","k":"text","p":{"role":"omp.usage.stat.sub","truncate":"end","spans":[{"t":"92.7K requests","s":"dim"}]}}
                    ]},
                    {"id":"u/s4","k":"col","p":{"role":"omp.usage.stat","gap":"xs"},"c":[
                      {"id":"u/s4/l","k":"text","p":{"role":"omp.usage.stat.label","truncate":"end","spans":[{"t":"Busiest day"}]}},
                      {"id":"u/s4/f","k":"row","p":{"align":"end","gap":"md"},"c":[
                        {"id":"u/s4/v","k":"text","p":{"role":"omp.usage.stat.value","truncate":"end","spans":[{"t":"$1,706"}]}}
                      ]},
                      {"id":"u/s4/sub","k":"text","p":{"role":"omp.usage.stat.sub","truncate":"end","spans":[{"t":"Sat 19 Dec · 30.6K requests","s":"dim"}]}}
                    ]}
                  ]},
                  {"id":"u/q","k":"col","p":{"role":"omp.usage.quotas"},"c":[
                    {"id":"u/q/h","k":"row","p":{"role":"omp.usage.section","gap":"sm","align":"center"},"c":[
                      {"id":"u/q/h0","k":"text","p":{"role":"omp.usage.section.title","spans":[{"t":"Quotas"}]}},
                      {"id":"u/q/h1","k":"spacer","p":{"grow":1}},
                      {"id":"u/q/h2","k":"text","p":{"role":"omp.usage.section.meta","spans":[{"t":"2 providers","s":"dim"}]}}
                    ]},
                    {"id":"u/q/p1","k":"row","p":{"role":"omp.usage.provider","gap":"lg","align":"start"},"c":[
                      {"id":"u/q/p1/who","k":"col","p":{"role":"omp.usage.provider.head","gap":"xs"},"c":[
                        {"id":"u/q/p1/n","k":"row","p":{"gap":"sm","align":"center"},"c":[
                          {"id":"u/q/p1/d","k":"text","p":{"role":"omp.usage.dot","spans":[{"t":"●","s":"success"}]}},
                          {"id":"u/q/p1/t","k":"text","p":{"role":"omp.usage.provider.name","truncate":"end","spans":[{"t":"OpenAI Codex"}]}}
                        ]},
                        {"id":"u/q/p1/m1","k":"text","p":{"role":"omp.usage.provider.meta","truncate":"middle","spans":[{"t":"Daybreak · chris@fal.ai","s":"success"}]}}
                      ]},
                      {"id":"u/q/p1/ws","k":"col","p":{"role":"omp.usage.windows","grow":1},"c":[
                        {"id":"u/q/p1/w0","k":"row","p":{"role":"omp.usage.window","gap":"md","align":"center"},"c":[
                          {"id":"u/q/p1/w0/l","k":"text","p":{"role":"omp.usage.label","truncate":"end","spans":[{"t":"Spend cap (credits)"}]}},
                          {"id":"u/q/p1/w0/m","k":"meter","p":{"value":0.28,"style":"bar","tone":"accent"}},
                          {"id":"u/q/p1/w0/p","k":"text","p":{"role":"omp.usage.pct","spans":[{"t":"72%","s":"mono"},{"t":" left","s":"dim"}]}},
                          {"id":"u/q/p1/w0/r","k":"text","p":{"role":"omp.usage.reset","spans":[{"t":"resets in 9d17h","s":"dim"}]}}
                        ]}
                      ]}
                    ]},
                    {"id":"u/q/p2","k":"row","p":{"role":"omp.usage.provider","gap":"lg","align":"start"},"c":[
                      {"id":"u/q/p2/who","k":"col","p":{"role":"omp.usage.provider.head","gap":"xs"},"c":[
                        {"id":"u/q/p2/n","k":"row","p":{"gap":"sm","align":"center"},"c":[
                          {"id":"u/q/p2/d","k":"text","p":{"role":"omp.usage.dot","spans":[{"t":"●","s":"success"}]}},
                          {"id":"u/q/p2/t","k":"text","p":{"role":"omp.usage.provider.name","truncate":"end","spans":[{"t":"Anthropic"}]}}
                        ]}
                      ]},
                      {"id":"u/q/p2/ws","k":"col","p":{"role":"omp.usage.windows","grow":1},"c":[
                        {"id":"u/q/p2/w0","k":"row","p":{"role":"omp.usage.window","gap":"md","align":"center"},"c":[
                          {"id":"u/q/p2/w0/l","k":"text","p":{"role":"omp.usage.label","truncate":"end","spans":[{"t":"Claude Extra Usage"}]}},
                          {"id":"u/q/p2/w0/m","k":"meter","p":{"value":0.21,"style":"bar","tone":"accent"}},
                          {"id":"u/q/p2/w0/p","k":"text","p":{"role":"omp.usage.pct","spans":[{"t":"79%","s":"mono"},{"t":" left","s":"dim"}]}}
                        ]}
                      ]}
                    ]},
                    {"id":"u/q/fn","k":"row","p":{"role":"omp.usage.footnote","gap":"md","align":"center"},"c":[
                      {"id":"u/q/fn/l","k":"text","p":{"spans":[{"t":"Untouched","s":"dim"}]}},
                      {"id":"u/q/fn/v","k":"text","p":{"wrap":"word","spans":[{"t":"xAI Grok OAuth"}]}}
                    ]}
                  ]},
                  {"id":"u/act","k":"col","p":{"role":"omp.usage.activity"},"c":[
                    {"id":"u/act/h","k":"row","p":{"role":"omp.usage.section","gap":"sm","align":"center"},"c":[
                      {"id":"u/act/h0","k":"text","p":{"role":"omp.usage.section.title","spans":[{"t":"Activity"}]}},
                      {"id":"u/act/h1","k":"spacer","p":{"grow":1}},
                      {"id":"u/act/h2","k":"text","p":{"role":"omp.usage.section.meta","spans":[{"t":"22 Dec 2025 – 21 Dec 2026","s":"dim"}]}}
                    ]},
                    {"id":"u/act/map","k":"chart","p":{"kind":"heatmap","token":"accent","rows":["M","","W","","F","",""],"cols":[{"at":0,"label":"Jul"},{"at":8,"label":"Sep"},{"at":16,"label":"Nov"}],"cells":\(heatCells)}},
                    {"id":"u/act/f","k":"row","p":{"role":"omp.usage.activity.foot","gap":"md","align":"center"},"c":[
                      {"id":"u/act/f0","k":"text","p":{"truncate":"end","spans":[{"t":"132 active days · longest streak 43 days","s":"dim"}]}},
                      {"id":"u/act/f1","k":"spacer","p":{"grow":1}},
                      {"id":"u/act/leg","k":"row","p":{"role":"omp.usage.legend","gap":"sm","align":"center"},"c":[
                        {"id":"u/act/l0","k":"text","p":{"spans":[{"t":"Less","s":"dim"}]}},
                        {"id":"u/act/l1","k":"chart","p":{"kind":"heatmap","token":"accent","cells":[[0,0.25,0.5,0.75,1]]}},
                        {"id":"u/act/l2","k":"text","p":{"spans":[{"t":"More","s":"dim"}]}}
                      ]}
                    ]}
                  ]}
                ]},
                {"id":"u/actbar","k":"row","p":{"role":"omp.actions","gap":"sm","align":"center"},"c":[
                  {"id":"u/actbar/0","k":"spacer","p":{"grow":1}},
                  {"id":"u/actbar/c","k":"button","p":{"role":"omp.btn","text":"Close"}}
                ]}
              ]}
            ]}
          ]}]
        ]}
        """
        session.handleApcPayload(Data(frame.utf8))
        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        let window = makeOffscreenWindow(width: 960, height: 760, contentView: view)
        view.renderNow()
        try renderAndAudit(name: "tsp_usage_dashboard", view: view, window: window)

        func allDescendants(of root: NSView) -> [NSView] {
            root.subviews + root.subviews.flatMap(allDescendants(of:))
        }
        let descendants = allDescendants(of: view.layerHost)
        let statsGrid = try XCTUnwrap(descendants.first { $0 is TspUsageStatsGridView })
        XCTAssertEqual(statsGrid.subviews.count, 4, "4 stat cards rendered")
        for i in 1..<statsGrid.subviews.count {
            let prev = statsGrid.subviews[i - 1].frame
            let curr = statsGrid.subviews[i].frame
            XCTAssertEqual(prev.minY, curr.minY, accuracy: 0.5, "stat cards share one row at wide width")
            XCTAssertGreaterThanOrEqual(curr.minX, prev.maxX, "stat cards never overlap horizontally")
            XCTAssertEqual(prev.height, curr.height, accuracy: 0.5, "stat cards share uniform height")
        }
        XCTAssertTrue(descendants.contains { $0 is TspSparkChartView && $0.frame.width > 20 && $0.frame.height > 10 })
        let heatmaps = descendants.compactMap { $0 as? TspHeatmapChartView }
        XCTAssertEqual(heatmaps.count, 2, "full heatmap + inline legend heatmap")
        XCTAssertTrue(heatmaps.allSatisfy { $0.frame.width > 40 && $0.frame.height >= 10 })
        let fnVal = try XCTUnwrap(descendants.first { $0.identifier?.rawValue == "tsp:u/q/fn/v" })
        XCTAssertGreaterThan(fnVal.frame.width, 120, "wrapping footnote text must expand across remaining row width instead of stacking 1 glyph per line")
        XCTAssertLessThan(fnVal.frame.height, 30, "short untouched provider list must stay on a single line")
    }

    /// User prompt cards ending in a multiline markdown/text label must have optically balanced top
    /// and bottom ink padding (not inflated at the bottom by `TspSelectableLabel`'s 4pt buffer),
    /// while non-text tails (e.g. code blocks) retain full symmetric 6pt card insets.
    func testUserPromptBoxVerticalPaddingSymmetry() throws {
        func find(_ id: String, in root: NSView) -> NSView? {
            if root.identifier?.rawValue == "tsp:\(id)" { return root }
            for sub in root.subviews { if let hit = find(id, in: sub) { return hit } }
            return nil
        }

        func measureInkPadding(of card: NSView) throws -> (topPx: Int, bottomPx: Int) {
            let rep = try XCTUnwrap(card.bitmapImageRepForCachingDisplay(in: card.bounds))
            card.cacheDisplay(in: card.bounds, to: rep)
            let base = try XCTUnwrap(rep.bitmapData)
            let spp = rep.samplesPerPixel
            let bpr = rep.bytesPerRow
            let w = rep.pixelsWide
            let h = rep.pixelsHigh
            var firstInkRow: Int?
            var lastInkRow: Int?
            for y in 0..<h {
                let row = base + y * bpr
                var rowHit = false
                for x in 0..<w {
                    let p = row + x * spp
                    if Int(p[0]) + Int(p[1]) + Int(p[2]) > 268 {
                        rowHit = true
                        break
                    }
                }
                if rowHit {
                    if firstInkRow == nil { firstInkRow = y }
                    lastInkRow = y
                }
            }
            let topPx = try XCTUnwrap(firstInkRow, "expected text ink in prompt card")
            let bottomPx = h - 1 - (try XCTUnwrap(lastInkRow))
            return (topPx, bottomPx)
        }

        for font in ["sans", "mono"] {
            let session = TspSession(role: .authoritative) { _ in }
            session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8))
            session.handleApcPayload(Data(#"o;{"id":"s:pad","mode":"inline","title":"Prompt Padding","font":"\#(font)"}"#.utf8))
            let frame = #"""
            f;{"sf":"s:pad","s":1,"ops":[
              ["add","main","s:pad",null,{"id":"main","k":"col","c":[
                {"id":"u1","k":"card","p":{"role":"omp.user","tone":"user"},"c":[
                  {"id":"u1/m","k":"md","p":{"text":"GB200s i mean"}}
                ]},
                {"id":"u2","k":"card","p":{"role":"omp.user","tone":"user"},"c":[
                  {"id":"u2/m","k":"md","p":{"text":"first line without descenders\nsecond line with gyqpj descenders"}}
                ]},
                {"id":"u3","k":"card","p":{"role":"omp.user","tone":"user"},"c":[
                  {"id":"u3/m","k":"md","p":{"text":"trailing code block:\n```swift\nlet x = 1\n```"}}
                ]}
              ]}]
            ]}
            """#
            session.handleApcPayload(Data(frame.utf8))

            let view = TspSurfaceView(session: session)
            view.isActivePaneProvider = { true }
            let window = makeOffscreenWindow(width: 640, height: 320, contentView: view)
            view.renderNow()
            try renderAndAudit(name: "tsp_user_prompt_padding_\(font)", view: view, window: window)

            // 1. Single-line prompt without descenders: cap-top and baseline-bottom match within 1pt (2px @2x).
            let u1Card = try XCTUnwrap(find("u1/m", in: view)?.superview?.superview)
            let u1Pad = try measureInkPadding(of: u1Card)
            XCTAssertLessThanOrEqual(
                abs(u1Pad.bottomPx - u1Pad.topPx),
                2,
                "[\(font)] single-line prompt visual top (\(u1Pad.topPx)px) and bottom (\(u1Pad.bottomPx)px) should match within 1pt"
            )

            // 2. Multi-line prompt with descenders on the last line: descenders keep clear margin and bottom never balloons.
            let u2Card = try XCTUnwrap(find("u2/m", in: view)?.superview?.superview)
            let u2Pad = try measureInkPadding(of: u2Card)
            XCTAssertGreaterThanOrEqual(
                u2Pad.bottomPx,
                8,
                "[\(font)] multi-line prompt descenders clipped/cramped at bottom (\(u2Pad.bottomPx)px)"
            )
            XCTAssertLessThanOrEqual(
                u2Pad.bottomPx - u2Pad.topPx,
                2,
                "[\(font)] multi-line prompt bottom (\(u2Pad.bottomPx)px) exceeded top (\(u2Pad.topPx)px) by >1pt"
            )

            // 3. Prompt ending in a non-text block (code card): keeps full symmetric 6pt top & bottom stack insets.
            let u3Stack = try XCTUnwrap(find("u3/m", in: view)?.superview as? NSStackView)
            XCTAssertEqual(u3Stack.edgeInsets.top, 6, accuracy: 0.01, "[\(font)] code-tail prompt top inset")
            XCTAssertEqual(u3Stack.edgeInsets.bottom, 6, accuracy: 0.01, "[\(font)] code-tail prompt bottom inset")
        }
    }

    // MARK: - Agents Tray & Work Tape Snapshots

    func testSnapshotTspAgentsTrayWideAndNarrow() throws {
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","tray"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:tray","mode":"inline","title":"omp"}"#.utf8))

        let frame = #"""
        f;{"sf":"s:tray","s":1,"ops":[
          ["add","main","s:tray",null,{"id":"main","k":"col"}],
          ["add","a1","main",null,{"id":"a1","k":"card","p":{"title":"Assistant"},"c":[
            {"id":"a1/md","k":"md","p":{"text":"Spawned parallel subagents to audit the TSP dock layout, add unit tests, and verify Work Tape rendering."}}
          ]}],
          ["add","dock","s:tray",null,{"id":"dock","k":"col"}],
          ["add","hud","dock",null,{"id":"hud","k":"row","p":{"role":"omp.hud.activity"},"c":[
            {"id":"cap","k":"text","p":{"role":"omp.tray.caption","text":"3 agents active · 1 unread"}}
          ]}],
          ["add","tray","dock",null,{"id":"tray","k":"col","p":{"role":"omp.tray","hub":true,"batch":true,"main":"working"},"c":[
            {"id":"c1","k":"col","p":{"role":"omp.tray.card","item":"agent","ref":"a1","status":"running","tone":"accent","switchModel":true,"actions":{"menu":[{"id":"tray.model=a1","label":"Switch model"},{"id":"tray.stop=a1","label":"Stop turn"},{"id":"tray.kill=a1","label":"Kill","danger":true}]}},"c":[
              {"id":"c1.h","k":"row","p":{"role":"omp.tray.head"},"c":[
                {"id":"c1.n","k":"text","p":{"role":"omp.tray.name","text":"TrayRenderer"}},
                {"id":"c1.u","k":"text","p":{"role":"omp.tray.unread","text":"2"}},
                {"id":"c1.t","k":"elapsed","p":{"role":"omp.tray.time","stopped":42000}},
                {"id":"c1.tl","k":"text","p":{"role":"omp.tray.tools","text":"7t"}}
              ]},
              {"id":"c1.d","k":"text","p":{"role":"omp.tray.doing","text":"edit cterm/Tsp/TspTrayView.swift"}},
              {"id":"c1.m","k":"text","p":{"role":"omp.tray.meta","text":"gemini-4-neon · 14K tok · $0.03"}}
            ]},
            {"id":"c2","k":"col","p":{"role":"omp.tray.card","item":"agent","ref":"a2","status":"queued","tone":"accent","switchModel":true},"c":[
              {"id":"c2.h","k":"row","p":{"role":"omp.tray.head"},"c":[
                {"id":"c2.n","k":"text","p":{"role":"omp.tray.name","text":"SnapshotAudit"}},
                {"id":"c2.t","k":"elapsed","p":{"role":"omp.tray.time","stopped":4000}}
              ]},
              {"id":"c2.d","k":"text","p":{"role":"omp.tray.doing","text":"Queued for build lock"}},
              {"id":"c2.m","k":"text","p":{"role":"omp.tray.meta","text":"gpt-6.2-sol · queued"}}
            ]},
            {"id":"c3","k":"col","p":{"role":"omp.tray.card","item":"agent","ref":"a3","status":"failed","tone":"error","actions":{"menu":[{"id":"tray.retry=a3","label":"Retry"},{"id":"tray.dismiss=a3","label":"Dismiss"}]}},"c":[
              {"id":"c3.h","k":"row","p":{"role":"omp.tray.head"},"c":[
                {"id":"c3.n","k":"text","p":{"role":"omp.tray.name","text":"LintCheck"}},
                {"id":"c3.t","k":"elapsed","p":{"role":"omp.tray.time","stopped":18500}}
              ]},
              {"id":"c3.d","k":"text","p":{"role":"omp.tray.doing","text":"Exit 1: 2 unused variables"}},
              {"id":"c3.m","k":"text","p":{"role":"omp.tray.meta","text":"kimi-k3.1 · failed"}}
            ]},
            {"id":"c4","k":"col","p":{"role":"omp.tray.card","item":"done","ref":"done:rollup","status":"done","tone":"muted","count":4},"c":[
              {"id":"c4.h","k":"row","p":{"role":"omp.tray.head"},"c":[
                {"id":"c4.n","k":"text","p":{"role":"omp.tray.name","text":"4 completed"}}
              ]},
              {"id":"c4.d","k":"text","p":{"role":"omp.tray.doing","text":"Scout, Review, Docs +1"}}
            ]}
          ]}],
          ["add","to","dock",null,{"id":"to","k":"row","p":{"role":"omp.composer.to","ref":"a1","status":"running"},"c":[
            {"id":"to.n","k":"text","p":{"role":"omp.composer.to.name","text":"TrayRenderer"}},
            {"id":"to.d","k":"text","p":{"role":"omp.composer.to.doing","text":"Editing TspTrayView.swift"}}
          ]}],
          ["add","ed","dock",null,{"id":"ed","k":"col","p":{"role":"omp.editor"},"c":[
            {"id":"line","k":"row","p":{"role":"omp.composer.line"},"c":[
              {"id":"input","k":"editor","p":{"text":"Keep the peek drawer scrollable on short panes","cursor":46,"placeholder":"Ask"}}
            ]}
          ]}],
          ["focus","input"]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))

        for (label, width) in [("wide", CGFloat(960)), ("narrow", CGFloat(560))] {
            let view = TspSurfaceView(session: session)
            view.isActivePaneProvider = { true }
            let window = makeOffscreenWindow(width: width, height: 640, contentView: view)
            view.renderNow()
            try renderAndAudit(name: "tsp-agents-tray-\(label)", view: view, window: window)
        }
    }

    func testSnapshotTspAgentsTrayPeekAndBatchShortPane() throws {
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","tray"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:peek","mode":"inline","title":"omp"}"#.utf8))

        let frame = #"""
        f;{"sf":"s:peek","s":1,"ops":[
          ["add","main","s:peek",null,{"id":"main","k":"col"}],
          ["add","a1","main",null,{"id":"a1","k":"card","p":{"title":"Assistant"},"c":[
            {"id":"a1/md","k":"md","p":{"text":"Monitoring subagents in a compact split pane."}}
          ]}],
          ["add","dock","s:peek",null,{"id":"dock","k":"col"}],
          ["add","hud","dock",null,{"id":"hud","k":"row","p":{"role":"omp.hud.activity"},"c":[
            {"id":"st","k":"row","p":{"role":"omp.hud.status"},"c":[
              {"id":"sp","k":"spinner"},
              {"id":"st.t","k":"text","p":{"text":"Orchestrating 2 agents"}}
            ]}
          ]}],
          ["add","tray","dock",null,{"id":"tray","k":"col","p":{"role":"omp.tray","hub":true,"batch":true,"peek":"a1","focus":1},"c":[
            {"id":"c1","k":"col","p":{"role":"omp.tray.card","item":"agent","ref":"a1","status":"running","tone":"accent","switchModel":true,"actions":{"menu":[{"id":"tray.stop=a1","label":"Stop turn"},{"id":"tray.kill=a1","label":"Kill","danger":true}]}},"c":[
              {"id":"c1.h","k":"row","p":{"role":"omp.tray.head"},"c":[
                {"id":"c1.n","k":"text","p":{"role":"omp.tray.name","text":"TrayRenderer"}},
                {"id":"c1.t","k":"elapsed","p":{"role":"omp.tray.time","stopped":61000}}
              ]},
              {"id":"c1.d","k":"text","p":{"role":"omp.tray.doing","text":"Running UiSnapshotTests"}}
            ]},
            {"id":"c2","k":"col","p":{"role":"omp.tray.card","item":"agent","ref":"a2","status":"running","tone":"accent","switchModel":true},"c":[
              {"id":"c2.h","k":"row","p":{"role":"omp.tray.head"},"c":[
                {"id":"c2.n","k":"text","p":{"role":"omp.tray.name","text":"TapeCanvas"}},
                {"id":"c2.t","k":"elapsed","p":{"role":"omp.tray.time","stopped":28000}}
              ]},
              {"id":"c2.d","k":"text","p":{"role":"omp.tray.doing","text":"Drawing timeline ruler"}}
            ]},
            {"id":"pk","k":"col","p":{"role":"omp.tray.peek","ref":"a1"},"c":[
              {"id":"pk.h","k":"row","p":{"role":"omp.tray.peek.head","status":"running","tone":"accent"},"c":[
                {"id":"pk.n","k":"text","p":{"text":"TrayRenderer"}},
                {"id":"pk.m","k":"text","p":{"role":"omp.tray.peek.meta","text":"gemini-4-neon · 12 tools"}},
                {"id":"pk.t","k":"elapsed","p":{"role":"omp.tray.time","stopped":61000}},
                {"id":"pk.open","k":"button","p":{"label":"Open","act":"tray.open=a1","tone":"accent"}},
                {"id":"pk.close","k":"button","p":{"label":"Close","act":"tray.peek="}}
              ]},
              {"id":"pk.task","k":"text","p":{"role":"omp.tray.peek.task","text":"Implement docked Agents Tray, contextual batch bar, and height-yielding inline peek drawer with deterministic scroll preservation."}},
              {"id":"pk.tail","k":"col","p":{"role":"omp.tray.tail"},"c":[
                {"id":"ev1","k":"text","p":{"role":"omp.tray.ev","text":"[00:08] read cterm/Tsp/TspSurfaceView.swift"}},
                {"id":"ev2","k":"text","p":{"role":"omp.tray.ev","text":"[00:19] edit cterm/Tsp/TspTrayView.swift (+380 lines)"}},
                {"id":"ev3","k":"text","p":{"role":"omp.tray.ev","text":"[00:31] edit cterm/Tsp/TspTapeView.swift (+310 lines)"}},
                {"id":"ev4","k":"text","p":{"role":"omp.tray.ev","text":"[00:44] bash xcodebuild -scheme ctermTests test"}},
                {"id":"ev5","k":"text","p":{"role":"omp.tray.ev","tone":"success","text":"[00:52] Test Case TspAgentTests passed (18/18)"}},
                {"id":"ev6","k":"text","p":{"role":"omp.tray.ev","text":"[00:58] rendering 2x Retina snapshots in .build/snapshots-tray"}},
                {"id":"ev7","k":"text","p":{"role":"omp.tray.ev","text":"[01:01] auditing short-pane dock height compression"}}
              ]}
            ]}
          ]}],
          ["add","ed","dock",null,{"id":"ed","k":"col","p":{"role":"omp.editor"},"c":[
            {"id":"line","k":"row","p":{"role":"omp.composer.line"},"c":[
              {"id":"input","k":"editor","p":{"text":"","cursor":0,"placeholder":"Ask"}}
            ]}
          ]}],
          ["focus","input"]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))

        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        let window = makeOffscreenWindow(width: 640, height: 460, contentView: view)
        view.renderNow()
        view.agentUi.traySelectedRefs = ["a1", "a2"]
        view.invalidateDockForChromeUpdate()
        view.renderNow()
        view.layoutSubtreeIfNeeded()

        let peekScroll = try XCTUnwrap(view.agentUi.trayPeekScrollView)
        let peekDoc = try XCTUnwrap(peekScroll.documentView)
        XCTAssertGreaterThan(
            peekDoc.frame.height,
            peekScroll.contentView.bounds.height,
            "peek body must yield height and scroll on short 640x460 pane (doc=\(peekDoc.frame.height), clip=\(peekScroll.contentView.bounds.height))"
        )
        let editorFrameInView = view.nativeEditorBox.convert(view.nativeEditorBox.bounds, to: view)
        XCTAssertLessThanOrEqual(editorFrameInView.maxY, view.bounds.maxY + 1, "composer must remain unclipped inside pane bounds")
        try renderAndAudit(name: "tsp-agents-tray-peek-batch-short", view: view, window: window)
    }

    func testSnapshotTspAgentsTrayActionButtonsAndFailedCards() throws {
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","tray"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:tray-acts","mode":"inline","title":"omp"}"#.utf8))

        let frame = #"""
        f;{"sf":"s:tray-acts","s":1,"ops":[
          ["add","main","s:tray-acts",null,{"id":"main","k":"col"}],
          ["add","a1","main",null,{"id":"a1","k":"card","p":{"title":"Assistant"},"c":[
            {"id":"a1/md","k":"md","p":{"text":"Auditing completed and failed subagent task cards with action buttons."}}
          ]}],
          ["add","dock","s:tray-acts",null,{"id":"dock","k":"col"}],
          ["add","tray","dock",null,{"id":"tray","k":"col","p":{"role":"omp.tray","hub":true,"batch":true,"main":"idle"},"c":[
            {"id":"c1","k":"col","p":{"role":"omp.tray.card","item":"agent","ref":"a1","status":"done"},"c":[
              {"id":"c1.h","k":"row","p":{"role":"omp.tray.head"},"c":[
                {"id":"c1.n","k":"text","p":{"role":"omp.tray.name","text":"AuditNewerCommits"}},
                {"id":"c1.t","k":"elapsed","p":{"role":"omp.tray.time","stopped":421000}}
              ]},
              {"id":"c1.d","k":"text","p":{"role":"omp.tray.doing","text":"Complete assignment thoroughly: Inspect recent commits"}},
              {"id":"c1.m","k":"text","p":{"role":"omp.tray.meta","text":"kimi-k3.1-pro"}},
              {"id":"c1.acts","k":"row","p":{"role":"omp.tray.acts"},"c":[
                {"id":"c1.res","k":"button","p":{"label":"Result","act":"tray.result=a1"}}
              ]}
            ]},
            {"id":"c2","k":"col","p":{"role":"omp.tray.card","item":"agent","ref":"a2","status":"failed","tone":"error","actions":{"menu":[{"id":"tray.retry=a2","label":"Retry"},{"id":"tray.dismiss=a2","label":"Dismiss"}]}},"c":[
              {"id":"c2.h","k":"row","p":{"role":"omp.tray.head"},"c":[
                {"id":"c2.n","k":"text","p":{"role":"omp.tray.name","text":"AuditOlderCommits"}},
                {"id":"c2.t","k":"elapsed","p":{"role":"omp.tray.time","stopped":1400}}
              ]},
              {"id":"c2.d","k":"text","p":{"role":"omp.tray.doing","text":"Failed"}},
              {"id":"c2.m","k":"text","p":{"role":"omp.tray.meta","text":"kimi-k3.1-pro · low"}},
              {"id":"c2.acts","k":"row","p":{"role":"omp.tray.acts"},"c":[
                {"id":"c2.retry","k":"button","p":{"label":"Retry","act":"tray.retry=a2"}},
                {"id":"c2.log","k":"button","p":{"label":"Log","act":"tray.log=a2"}}
              ]}
            ]},
            {"id":"c3","k":"col","p":{"role":"omp.tray.card","item":"agent","ref":"a3","status":"failed","tone":"error","actions":{"menu":[{"id":"tray.retry=a3","label":"Retry"},{"id":"tray.dismiss=a3","label":"Dismiss"}]}},"c":[
              {"id":"c3.h","k":"row","p":{"role":"omp.tray.head"},"c":[
                {"id":"c3.n","k":"text","p":{"role":"omp.tray.name","text":"AuditOlderCommits2"}},
                {"id":"c3.t","k":"elapsed","p":{"role":"omp.tray.time","stopped":1800}}
              ]},
              {"id":"c3.d","k":"text","p":{"role":"omp.tray.doing","text":"Failed"}},
              {"id":"c3.m","k":"text","p":{"role":"omp.tray.meta","text":"gemini-4-neon · medium"}},
              {"id":"c3.acts","k":"row","p":{"role":"omp.tray.acts"},"c":[
                {"id":"c3.retry","k":"button","p":{"label":"Retry","act":"tray.retry=a3"}},
                {"id":"c3.log","k":"button","p":{"label":"Log","act":"tray.log=a3"}}
              ]}
            ]}
          ]}],
          ["add","ed","dock",null,{"id":"ed","k":"col","p":{"role":"omp.editor"},"c":[
            {"id":"line","k":"row","p":{"role":"omp.composer.line"},"c":[
              {"id":"input","k":"editor","p":{"text":"","cursor":0,"placeholder":"Ask"}}
            ]}
          ]}],
          ["focus","input"]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))

        for (label, width) in [("wide", CGFloat(960)), ("narrow", CGFloat(560))] {
            let view = TspSurfaceView(session: session)
            view.isActivePaneProvider = { true }
            let window = makeOffscreenWindow(width: width, height: 520, contentView: view)
            view.renderNow()
            try renderAndAudit(name: "tsp-agents-tray-actions-\(label)", view: view, window: window)
        }
    }

    func testPillLabelBoxCenteringAuditStandardization() throws {
        // 1. Verify every standardized `TspLabelAlignment.makePill` variant passes pixel-level centering.
        let root = FlippedView(frame: NSRect(x: 0, y: 0, width: 640, height: 80))
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor.black.cgColor
        let row = NSStackView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        root.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            row.centerYAnchor.constraint(equalTo: root.centerYAnchor),
        ])

        let samples: [(String, CGFloat, Bool, String?)] = [
            ("Result", 11, true, nil),
            ("Retry", 11, true, nil),
            ("Log", 11, true, nil),
            ("Clear done", 11, true, nil),
            ("Hub", 11, true, nil),
            ("Work Tape", 11, true, nil),
            ("main: idle", 11, false, nil),
            ("⋯", 11, true, "⋯"),
            ("esc", 11, false, nil),
            ("2", 10, false, nil),
        ]
        for (text, size, interactive, sample) in samples {
            let font = text == "esc"
                ? TspPalette.monoFont(size: size, weight: .medium)
                : TspPalette.bodyFont(sans: true, size: size, weight: .medium)
            let lbl = NSTextField(labelWithAttributedString: NSAttributedString(string: text, attributes: [
                .font: font,
                .foregroundColor: TspPalette.fg,
            ]))
            lbl.font = font
            lbl.translatesAutoresizingMaskIntoConstraints = false
            lbl.drawsBackground = false
            lbl.isBordered = false
            lbl.usesSingleLineMode = true
            lbl.cell?.wraps = false
            let pill = TspLabelAlignment.makePill(
                label: lbl,
                background: TspPalette.pillBg,
                border: TspPalette.border,
                cornerRadius: 5,
                horizontalPadding: 7,
                verticalPadding: 2.5,
                interactive: interactive,
                sample: sample
            )
            row.addArrangedSubview(pill)
        }

        let window = makeOffscreenWindow(width: 640, height: 80, contentView: root)
        _ = window
        root.layoutSubtreeIfNeeded()
        VisualInvariantAudit.audit(root, name: "standardized-pills")

        // 2. Negative test: prove the audit catches an intentionally un-centered pill.
        let badRoot = FlippedView(frame: NSRect(x: 0, y: 0, width: 200, height: 60))
        badRoot.wantsLayer = true
        badRoot.layer?.backgroundColor = NSColor.black.cgColor
        let badBox = FlippedView()
        badBox.translatesAutoresizingMaskIntoConstraints = false
        badBox.wantsLayer = true
        badBox.layer?.cornerRadius = 5
        badBox.layer?.backgroundColor = TspPalette.pillBg.cgColor
        badBox.layer?.borderColor = TspPalette.border.cgColor
        badBox.layer?.borderWidth = 1
        let badLbl = NSTextField(labelWithAttributedString: NSAttributedString(string: "Result", attributes: [
            .font: TspPalette.bodyFont(sans: true, size: 11, weight: .medium),
            .foregroundColor: TspPalette.fg,
        ]))
        badLbl.font = TspPalette.bodyFont(sans: true, size: 11, weight: .medium)
        badLbl.translatesAutoresizingMaskIntoConstraints = false
        badLbl.drawsBackground = false
        badLbl.isBordered = false
        badLbl.usesSingleLineMode = true
        badLbl.cell?.wraps = false
        badBox.addSubview(badLbl)
        badRoot.addSubview(badBox)
        NSLayoutConstraint.activate([
            badBox.leadingAnchor.constraint(equalTo: badRoot.leadingAnchor, constant: 12),
            badBox.centerYAnchor.constraint(equalTo: badRoot.centerYAnchor),
            badLbl.leadingAnchor.constraint(equalTo: badBox.leadingAnchor, constant: 7),
            badLbl.trailingAnchor.constraint(equalTo: badBox.trailingAnchor, constant: -7),
            badLbl.topAnchor.constraint(equalTo: badBox.topAnchor, constant: 6),
            badLbl.bottomAnchor.constraint(equalTo: badBox.bottomAnchor, constant: -1),
        ])
        let badWindow = makeOffscreenWindow(width: 200, height: 60, contentView: badRoot)
        _ = badWindow
        badRoot.layoutSubtreeIfNeeded()
        let badReport = VisualInvariantAudit.run(badRoot, scales: [2.0])
        XCTAssertFalse(
            badReport.pillLabelBoxMisalignments.isEmpty,
            "VisualInvariantAudit must catch a pill whose label sits low inside its box"
        )
    }

    func testSnapshotTspWorkTapeOverlayWideAndNarrow() throws {
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","tray"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:tape","mode":"inline","title":"omp"}"#.utf8))

        let frame = #"""
        f;{"sf":"s:tape","s":1,"ops":[
          ["add","main","s:tape",null,{"id":"main","k":"col"}],
          ["add","dock","s:tape",null,{"id":"dock","k":"col"}],
          ["add","layer","s:tape",null,{"id":"layer","k":"col"}],
          ["add","ov","layer",null,{"id":"ov","k":"overlay","p":{"role":"omp.overlay.tape","size":"full","modal":true},"c":[
            {"id":"tape","k":"col","p":{"role":"omp.tape","start":10000,"now":70000,"follow":true},"c":[
              {"id":"l1","k":"row","p":{"role":"omp.tape.lane","ref":"a1","name":"ImplAgent","kind":"agent","status":"running","meta":"gemini-4-neon · 14t"},"c":[
                {"id":"s1","k":"row","p":{"role":"omp.tape.span","t0":10000,"t1":24000,"state":"ok","label":"read plan.md","tool":"read"}},
                {"id":"s2","k":"row","p":{"role":"omp.tape.span","t0":25000,"t1":51000,"state":"ok","label":"edit TspTrayView.swift","tool":"edit"},"c":[
                  {"id":"c2a","k":"row","p":{"role":"omp.tape.cmd","t0":26000,"t1":36000,"state":"ok","label":"TspTrayView"}},
                  {"id":"c2b","k":"row","p":{"role":"omp.tape.cmd","t0":38000,"t1":49000,"state":"ok","label":"TspTapeView"}}
                ]},
                {"id":"s3","k":"row","p":{"role":"omp.tape.span","t0":52000,"state":"run","label":"xcodebuild test","tool":"bash"},"c":[
                  {"id":"c3a","k":"row","p":{"role":"omp.tape.cmd","t0":54000,"state":"run","label":"ctermTests"}}
                ]}
              ]},
              {"id":"l2","k":"row","p":{"role":"omp.tape.lane","ref":"a2","name":"ReviewNeon","kind":"agent","status":"done","meta":"gemini-4-neon · 5t"},"c":[
                {"id":"s4","k":"row","p":{"role":"omp.tape.span","t0":14000,"t1":42000,"state":"ok","label":"audit wire contract","tool":"find"}}
              ]},
              {"id":"l3","k":"row","p":{"role":"omp.tape.lane","ref":"j1","name":"swiftlint","kind":"job","status":"failed","meta":"exit 1 · 18.2s"},"c":[
                {"id":"s5","k":"row","p":{"role":"omp.tape.span","t0":22000,"t1":40200,"state":"err","label":"swiftlint --strict"}}
              ]},
              {"id":"l4","k":"row","p":{"role":"omp.tape.lane","ref":"j2","name":"snapshot-diff","kind":"job","status":"running","meta":"running"},"c":[
                {"id":"s6","k":"row","p":{"role":"omp.tape.span","t0":56000,"state":"run","label":"magick compare"}}
              ]}
            ]}
          ]}]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))

        for (label, width, height) in [("wide", CGFloat(960), CGFloat(640)), ("narrow", CGFloat(560), CGFloat(480))] {
            let view = TspSurfaceView(session: session)
            view.isActivePaneProvider = { true }
            let window = makeOffscreenWindow(width: width, height: height, contentView: view)
            view.renderNow()
            try renderAndAudit(name: "tsp-work-tape-\(label)", view: view, window: window)
        }
    }

    func testSnapshotTspFleetReceiptsAndSent() throws {
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","tray"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:fleet","mode":"inline","title":"omp","role":"omp.session"}"#.utf8))

        let frame = #"""
        f;{"sf":"s:fleet","s":1,"ops":[
          ["add","main","s:fleet",null,{"id":"main","k":"col"}],
          ["add","dock","s:fleet",null,{"id":"dock","k":"col"}],
          ["add","layer","s:fleet",null,{"id":"layer","k":"col"}],
          ["add","u1","main",null,{"id":"u1","k":"card","p":{"role":"omp.user","tone":"user"},"c":[
            {"id":"u1t","k":"text","p":{"text":"what is the best current tool to talk to my mac?"}}
          ]}],
          ["add","r1","main",null,{"id":"r1","k":"col","p":{"role":"omp.fleet.receipt","propRef":"a1","status":"done","gap":"xs"},"c":[
            {"id":"r1.h","k":"row","p":{"role":"omp.fleet.receipt.head","gap":"xs","align":"baseline"},"c":[
              {"id":"r1.g","k":"text","p":{"role":"omp.fleet.receipt.glyph","text":"✓"}},
              {"id":"r1.n","k":"text","p":{"role":"omp.fleet.receipt.name","text":"cterm-voice-check"}},
              {"id":"r1.v","k":"text","p":{"role":"omp.fleet.receipt.verb","text":"finished"}},
              {"id":"r1.m","k":"text","p":{"role":"omp.fleet.receipt.meta","spans":[{"s":"dim","t":"31.0s · $0.168"}]}}
            ]},
            {"id":"r1.l","k":"text","p":{"role":"omp.fleet.receipt.line","text":"This is functionality of the native cTerm.app, not a separate speech capability..."}},
            {"id":"r1.a","k":"row","p":{"role":"omp.fleet.receipt.acts","gap":"xs","align":"center"},"c":[
              {"id":"r1.show","k":"button","p":{"text":"Show","size":"sm","actions":{"click":"tray.open=a1"}}}
            ]}
          ]}],
          ["add","r2","main",null,{"id":"r2","k":"col","p":{"role":"omp.fleet.receipt","propRef":"a1","status":"stopped","gap":"xs"},"c":[
            {"id":"r2.h","k":"row","p":{"role":"omp.fleet.receipt.head","gap":"xs","align":"baseline"},"c":[
              {"id":"r2.g","k":"text","p":{"role":"omp.fleet.receipt.glyph","text":"▪"}},
              {"id":"r2.n","k":"text","p":{"role":"omp.fleet.receipt.name","text":"cterm-voice-check"}},
              {"id":"r2.v","k":"text","p":{"role":"omp.fleet.receipt.verb","text":"stopped"}}
            ]},
            {"id":"r2.l","k":"text","p":{"role":"omp.fleet.receipt.line","text":"The recognizer’s nemo_transducer configuration and these encoder/decoder/joiner..."}},
            {"id":"r2.a","k":"row","p":{"role":"omp.fleet.receipt.acts","gap":"xs","align":"center"},"c":[
              {"id":"r2.show","k":"button","p":{"text":"Show","size":"sm","actions":{"click":"tray.open=a1"}}}
            ]}
          ]}],
          ["add","r3","main",null,{"id":"r3","k":"col","p":{"role":"omp.fleet.receipt","propRef":"a2","status":"done","gap":"xs"},"c":[
            {"id":"r3.h","k":"row","p":{"role":"omp.fleet.receipt.head","gap":"xs","align":"baseline"},"c":[
              {"id":"r3.g","k":"text","p":{"role":"omp.fleet.receipt.glyph","text":"✓"}},
              {"id":"r3.n","k":"text","p":{"role":"omp.fleet.receipt.name","text":"mac-dictation-research"}},
              {"id":"r3.v","k":"text","p":{"role":"omp.fleet.receipt.verb","text":"finished"}},
              {"id":"r3.m","k":"text","p":{"role":"omp.fleet.receipt.meta","spans":[{"s":"dim","t":"3m46s · $0.441"}]}}
            ]},
            {"id":"r3.a","k":"row","p":{"role":"omp.fleet.receipt.acts","gap":"xs","align":"center"},"c":[
              {"id":"r3.show","k":"button","p":{"text":"Show","size":"sm","actions":{"click":"tray.open=a2"}}}
            ]}
          ]}],
          ["add","r4","main",null,{"id":"r4","k":"col","p":{"role":"omp.fleet.receipt","propRef":"j1","status":"failed","gap":"xs"},"c":[
            {"id":"r4.h","k":"row","p":{"role":"omp.fleet.receipt.head","gap":"xs","align":"baseline"},"c":[
              {"id":"r4.g","k":"text","p":{"role":"omp.fleet.receipt.glyph","text":"✗"}},
              {"id":"r4.n","k":"text","p":{"role":"omp.fleet.receipt.name","text":"swiftlint-check"}},
              {"id":"r4.v","k":"text","p":{"role":"omp.fleet.receipt.verb","text":"failed"}},
              {"id":"r4.m","k":"text","p":{"role":"omp.fleet.receipt.meta","spans":[{"s":"dim","t":"14.2s · exit 1 · $0.082"}]}}
            ]},
            {"id":"r4.l","k":"text","p":{"role":"omp.fleet.receipt.line","text":"2 violations in TspSurfaceView+Agent.swift"}},
            {"id":"r4.a","k":"row","p":{"role":"omp.fleet.receipt.acts","gap":"xs","align":"center"},"c":[
              {"id":"r4.show","k":"button","p":{"text":"Show","size":"sm","actions":{"click":"tray.thread=j1"}}},
              {"id":"r4.retry","k":"button","p":{"text":"Retry","size":"sm","variant":"primary","actions":{"click":"tray.retry=j1"}}}
            ]}
          ]}],
          ["add","s1","main",null,{"id":"s1","k":"row","p":{"role":"omp.fleet.sent","propRef":"a1","gap":"xs","align":"baseline"},"c":[
            {"id":"s1.to","k":"text","p":{"role":"omp.fleet.sent.to","spans":[{"s":"dim","t":"You → cterm-voice-check:"}]}},
            {"id":"s1.t","k":"text","p":{"text":"Check whether macOS dictation supports custom vocabularies."}}
          ]}],
          ["add","a1","main",null,{"id":"a1","k":"col","p":{"role":"omp.assistant"},"c":[
            {"id":"a1.md","k":"md","p":{"text":"Best for recordings and exports: MacWhisper, rather than built-in dictation."}}
          ]}],
          ["add","ed","dock",null,{"id":"ed","k":"col","p":{"role":"omp.editor"},"c":[
            {"id":"input","k":"editor","p":{"text":"","cursor":0}}
          ]}]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))

        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        let window = makeOffscreenWindow(width: 720, height: 520, contentView: view)
        view.renderNow()
        try renderAndAudit(name: "tsp-fleet-receipts", view: view, window: window)
    }

    func testSnapshotTspDocMenuAndTree() throws {
        var sentPayloads: [Data] = []
        let session = TspSession(role: .authoritative) { sentPayloads.append($0) }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","tray"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:plan","mode":"screen","title":"Plan review","role":"omp.planReview","listen":true}"#.utf8))

        let frame = #"""
        f;{"sf":"s:plan","s":1,"ops":[
          ["add","main","s:plan",null,{"id":"main","k":"col","p":{"gap":"md"}}],
          ["add","dock","s:plan",null,{"id":"dock","k":"col"}],
          ["add","layer","s:plan",null,{"id":"layer","k":"col"}],
          ["add","doc1","main",null,{"id":"doc1","k":"doc","p":{
            "role":"omp.plan.doc",
            "text":"# Native TSP Kinds Plan\n\nImplement `doc`, `menu`, and `tree` across macOS and iOS.\n\n## Steps\n- Render `doc` markdown with inline comments and edit mode\n- Render `menu` trigger + native option popover\n- Render `tree` collapsible hierarchy",
            "edit":true,
            "comment":true,
            "comments":[
              {"id":"c1","quote":"Render doc markdown with inline comments","at":82,"note":"Keep quote bars subtle and align action pills."},
              {"id":"c2","quote":"Render menu trigger + native option popover","at":130,"note":"Support radio items and disabled states."}
            ]
          }}],
          ["add","tree1","main",null,{"id":"tree1","k":"tree","p":{
            "nodes":[
              {"id":"p0","label":[{"t":"Phase 1 · Wire","s":"strong"}],"open":true,"children":[
                {"id":"p0.0","label":"Advertise doc, menu, tree in hello"},
                {"id":"p0.1","label":"Emit comment, uncomment, editing, toggle.open"}
              ]},
              {"id":"p1","label":"Phase 2 · Renderers","open":false,"children":[
                {"id":"p1.0","label":"Hidden until expanded"}
              ]}
            ]
          }}],
          ["add","foot","dock",null,{"id":"foot","k":"row","p":{"gap":"sm","align":"center"},"c":[
            {"id":"approve","k":"row","p":{"role":"omp.plan.approve","gap":"xs","align":"center"},"c":[
              {"id":"approve.btn","k":"button","p":{"text":"Approve","variant":"primary","actions":{"click":"approve"}}},
              {"id":"approve.more","k":"menu","p":{
                "trigger":"primary",
                "icon":"chev",
                "title":"Approve options",
                "align":"start",
                "items":[
                  {"id":"approve","label":"Approve and execute","detail":"Start implementation right away"},
                  {"id":"compact","label":"Compact then execute","detail":"Summarize context before running"},
                  "-",
                  {"id":"reject","label":"Reject plan","danger":true}
                ]
              }}
            ]},
            {"id":"model.menu","k":"menu","p":{
              "role":"omp.plan.model",
              "text":"Claude Opus · High",
              "caret":true,
              "title":"Model that executes the plan",
              "items":[
                {"header":"Execution tier"},
                {"id":"tier:0","label":"Fast","detail":"Quick edits","radio":"tier","checked":false},
                {"id":"tier:1","label":"Claude Opus · High","detail":"Deep reasoning","radio":"tier","checked":true},
                {"id":"tier:2","label":"Unavailable","disabled":true}
              ]
            }},
            {"id":"sp","k":"spacer","p":{"grow":1}},
            {"id":"cancel","k":"button","p":{"text":"Cancel","actions":{"click":"cancel"}}}
          ]}]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))

        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        let window = makeOffscreenWindow(width: 780, height: 640, contentView: view)
        view.renderNow()
        try renderAndAudit(name: "tsp-doc-menu-tree", view: view, window: window)

        // Verify clicking the model menu opens the popover and confirming emits `action` with `checked: true`.
        sentPayloads.removeAll()
        func findIdentified(_ id: String, in root: NSView) -> NSView? {
            if root.identifier?.rawValue == id { return root }
            for sub in root.subviews {
                if let hit = findIdentified(id, in: sub) { return hit }
            }
            return nil
        }
        let menuView = try XCTUnwrap(findIdentified("tsp:model.menu", in: view) as? TspInteractiveBox)
        menuView.onClick?(NSEvent())
        XCTAssertNotNil(view.activeOptionMenu, "Clicking a `menu` node must open TspOptionMenuPopover")
        view.layoutSubtreeIfNeeded()
        try renderAndAudit(name: "tsp-doc-menu-tree-popover", view: view, window: window)

        view.activeOptionMenu?.moveSelection(delta: -1)
        view.activeOptionMenu?.confirmSelection()
        XCTAssertNil(view.activeOptionMenu, "Selecting a menu item must dismiss the popover")

        let actionEvent = try sentPayloads.compactMap { raw -> [String: TspValue]? in
            let inner = Data(raw.dropFirst(6).dropLast(2))
            guard let msg = TspWire.split(inner), msg.verb == "e" else { return nil }
            return try TspValue.parseJSON(msg.body).objectValue
        }.first(where: { $0["ev"]?.stringValue == "action" })
        let ev = try XCTUnwrap(actionEvent, "Confirming a menu radio item must emit ev=action")
        XCTAssertEqual(ev["id"]?.stringValue, "model.menu")
        XCTAssertEqual(ev["act"]?.stringValue, "tier:0")
        XCTAssertEqual(ev["checked"]?.boolValue, true)
    }
}

/// Clicks selectable labels the way a user does and measures whether any text moves.
@MainActor
enum ClickShiftProbe {
    struct Report {
        var clicked = 0
        var failures: [String] = []
    }

    static func labels(in root: NSView) -> [TspSelectableLabel] {
        guard !root.isHidden else { return [] }
        if let label = root as? TspSelectableLabel { return label.isSelectable ? [label] : [] }
        return root.subviews.flatMap(labels(in:))
    }

    /// Vertical midpoints (pixels, top-down) of each run of rows holding glyph ink.
    static func inkLines(_ view: NSView) -> [Double] {
        guard view.bounds.width >= 1, view.bounds.height >= 1,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return [] }
        view.cacheDisplay(in: view.bounds, to: rep)
        guard rep.bitsPerSample == 8, let base = rep.bitmapData else { return [] }
        let spp = rep.samplesPerPixel, bpr = rep.bytesPerRow, w = rep.pixelsWide, h = rep.pixelsHigh
        var mids: [Double] = []
        var runStart: Int?
        for y in 0...h {
            var inked = false
            if y < h {
                let row = base + y * bpr
                for x in 0..<w {
                    let p = row + x * spp
                    if max(p[0], p[1], p[2]) > 77 { inked = true; break }
                }
            }
            if inked, runStart == nil { runStart = y }
            if !inked, let s = runStart {
                mids.append(Double(s + y - 1) / 2)
                runStart = nil
            }
        }
        return mids
    }

    /// Runs scheduled renders and layout passes the way the live run loop would.
    static func settle(_ view: TspSurfaceView) {
        RunLoop.current.run(until: Date().addingTimeInterval(0.004))
        if view.isRenderScheduled {
            view.renderNow()
        }
        view.layoutSubtreeIfNeeded()
    }

    static func describe(_ label: TspSelectableLabel) -> String {
        var ids: [String] = []
        var v: NSView? = label
        while let cur = v, ids.count < 3 {
            if let id = cur.identifier?.rawValue, id.hasPrefix("tsp:") { ids.append(String(id.dropFirst(4))) }
            v = cur.superview
        }
        let text = label.stringValue.prefix(50).replacingOccurrences(of: "\n", with: "⏎")
        return "[\(ids.joined(separator: "<"))] \"\(text)\""
    }

    static func run(view: TspSurfaceView, window: NSWindow, name: String) -> Report {
        var report = Report()
        let limit = Int(ProcessInfo.processInfo.environment["CTERM_CLICK_LIMIT"] ?? "") ?? 100_000
        let entries = view.mainStack.arrangedSubviews + (view.dockContainer.subviews)
        let clip = view.mainScrollView.contentView
        for entry in entries {
            let entryLabels = labels(in: entry)
            for label in entryLabels {
                guard report.clicked < limit else { return report }
                guard label.bounds.width > 4, label.bounds.height > 4 else { continue }
                // The user was typing in the composer, then clicks text in the conversation.
                window.makeFirstResponder(view.nativeEditorView)
                settle(view)
                // Bring the label into view like a user would before clicking it.
                label.scrollToVisible(label.bounds)
                settle(view)
                let scrollBefore = clip.bounds.origin
                let entryFrames = entries.map { $0.convert($0.bounds, to: nil) }
                let siblingFrames = entryLabels.map { $0.convert($0.bounds, to: nil) }
                let linesBefore = inkLines(label)
                guard !linesBefore.isEmpty else { continue }

                let local = NSPoint(x: min(30, label.bounds.width / 2), y: label.isFlipped ? 6 : label.bounds.height - 6)
                let pt = label.convert(local, to: nil)
                func ev(_ type: NSEvent.EventType) -> NSEvent {
                    NSEvent.mouseEvent(with: type, location: pt, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                       windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
                }
                report.clicked += 1
                var pressLines: [Double]?
                var pressScroll = scrollBefore
                // Measure while the button is held: AppKit's tracking loop runs in `.eventTracking`.
                let timer = Timer(timeInterval: 0.005, repeats: false) { _ in
                    MainActor.assumeIsolated {
                        pressLines = inkLines(label)
                        pressScroll = clip.bounds.origin
                        NSApp.postEvent(ev(.leftMouseUp), atStart: false)
                    }
                }
                RunLoop.current.add(timer, forMode: .common)
                label.mouseDown(with: ev(.leftMouseDown))
                timer.invalidate()
                if pressLines == nil {
                    // `mouseDown` returned without tracking (no field editor); nothing was pressed.
                    pressLines = linesBefore
                }
                settle(view)
                if let lines = pressLines {
                    var problems: [String] = []
                    if abs(pressScroll.y - scrollBefore.y) > 0.5 { problems.append("scroll \(scrollBefore.y)→\(pressScroll.y)") }
                    if lines.count != linesBefore.count {
                        problems.append("lines \(linesBefore.count)→\(lines.count)")
                    } else if let worst = zip(linesBefore, lines).map({ $1 - $0 }).max(by: { abs($0) < abs($1) }), abs(worst) > 0.75 {
                        problems.append("ink moved \(worst)px")
                    }
                    if !problems.isEmpty {
                        report.failures.append("\(name) press \(describe(label)): " + problems.joined(separator: "; "))
                    }
                }

                func check(_ phase: String) {
                    var problems: [String] = []
                    if abs(clip.bounds.origin.y - scrollBefore.y) > 0.5 {
                        problems.append("scroll \(scrollBefore.y)→\(clip.bounds.origin.y)")
                    }
                    let lines = inkLines(label)
                    if lines.count != linesBefore.count {
                        problems.append("lines \(linesBefore.count)→\(lines.count)")
                    } else {
                        let deltas = zip(linesBefore, lines).map { $1 - $0 }
                        if let worst = deltas.max(by: { abs($0) < abs($1) }), abs(worst) > 0.75 {
                            let first = deltas.firstIndex { abs($0) > 0.75 } ?? 0
                            problems.append("ink line \(first) of \(lines.count) moved \(worst)px")
                        }
                    }
                    for (i, e) in entries.enumerated() where i < entryFrames.count {
                        let f = e.convert(e.bounds, to: nil)
                        if abs(f.minY - entryFrames[i].minY) > 0.5 || abs(f.height - entryFrames[i].height) > 0.5 {
                            problems.append("entry \(i) frame \(entryFrames[i])→\(f)")
                            break
                        }
                    }
                    for (i, l) in entryLabels.enumerated() {
                        let f = l.convert(l.bounds, to: nil)
                        if abs(f.minY - siblingFrames[i].minY) > 0.5 || abs(f.height - siblingFrames[i].height) > 0.5 {
                            problems.append("label \(describe(l)) frame \(siblingFrames[i])→\(f)")
                            break
                        }
                    }
                    if !problems.isEmpty {
                        report.failures.append("\(name) \(phase) \(describe(label)): " + problems.joined(separator: "; "))
                    }
                }
                check("click")
                window.makeFirstResponder(view.nativeEditorView)
                settle(view)
                check("refocus composer")
            }
        }
        return report
    }
}
