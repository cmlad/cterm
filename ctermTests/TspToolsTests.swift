import AppKit
import XCTest

@MainActor
final class TspToolsTests: XCTestCase {
    private var emitted: [String] = []
    /// The view renders on `systemUptime`; anchoring ages on the same clock keeps live times exact.
    private var now: Double = ProcessInfo.processInfo.systemUptime * 1000

    private func makeSession() -> TspSession {
        _ = NSApplication.shared
        now = ProcessInfo.processInfo.systemUptime * 1000
        let session = TspSession(role: .authoritative, nowMsProvider: { [unowned self] in self.now }) { [unowned self] data in
            self.emitted.append(String(decoding: data, as: UTF8.self))
        }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp"}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp","role":"omp.session"}"#.utf8))
        return session
    }

    private func frame(_ session: TspSession, seq: Int, _ ops: String) {
        session.handleApcPayload(Data(#"f;{"sf":"s:1","s":\#(seq),"ops":[\#(ops)]}"#.utf8))
    }

    private func render(_ session: TspSession) -> TspSurfaceView {
        let view = TspSurfaceView(session: session)
        view.frame = NSRect(x: 0, y: 0, width: 800, height: 900)
        view.renderNow()
        view.layoutSubtreeIfNeeded()
        return view
    }

    private func labels(_ v: NSView) -> [TspSelectableLabel] {
        var out: [TspSelectableLabel] = []
        if let l = v as? TspSelectableLabel { out.append(l) }
        for sub in v.subviews { out.append(contentsOf: labels(sub)) }
        return out
    }

    private func texts(_ v: NSView) -> [String] { labels(v).map(\.stringValue) }

    private func click(_ label: TspSelectableLabel) throws {
        var cursor: NSView? = label
        while let v = cursor, !(v is TspInteractiveBox && (v as! TspInteractiveBox).onClick != nil) {
            cursor = v.superview
        }
        let box = try XCTUnwrap(cursor as? TspInteractiveBox, "no clickable box around \(label.stringValue)")
        let event = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
        box.mouseDown(with: event)
    }

    private static let mainOps = #"["add","main","s:1",null,{"id":"main","k":"col"}],["add","dock","s:1",null,{"id":"dock","k":"col"}]"#

    // MARK: - Duration text

    func testFormatDurationShortAndClockFormats() {
        XCTAssertEqual(TspTextFormatter.formatDuration(0), "0.0s")
        XCTAssertEqual(TspTextFormatter.formatDuration(40), "0.0s")
        XCTAssertEqual(TspTextFormatter.formatDuration(210), "0.2s")
        XCTAssertEqual(TspTextFormatter.formatDuration(12_345), "12.3s")
        XCTAssertEqual(TspTextFormatter.formatDuration(59_999), "59.9s")
        XCTAssertEqual(TspTextFormatter.formatDuration(60_000), "1m 00s")
        XCTAssertEqual(TspTextFormatter.formatDuration(245_000), "4m 05s")
        XCTAssertEqual(TspTextFormatter.formatDuration(7_800_000), "2h 10m")
        XCTAssertEqual(TspTextFormatter.formatDuration(-5), "0.0s")
        XCTAssertEqual(TspTextFormatter.formatDuration(267_000, clock: true), "4:27")
        XCTAssertEqual(TspTextFormatter.formatDuration(12_000, clock: true), "0:12")
        XCTAssertEqual(TspTextFormatter.formatDuration(3_723_000, clock: true), "1:02:03")
    }

    // MARK: - Age anchoring

    func testNegativeAgeCountsDownAndStopsAtZero() {
        let node = TspNode(id: "t", kind: "elapsed", props: ["age": .number(-90_000)], parentId: nil, version: 1, nowMs: 0)
        XCTAssertEqual(node.displayedAgeMs(nowMs: 0), 90_000)
        XCTAssertEqual(node.displayedAgeMs(nowMs: 30_000), 60_000)
        XCTAssertEqual(node.displayedAgeMs(nowMs: 90_000), 0)
        XCTAssertEqual(node.displayedAgeMs(nowMs: 200_000), 0, "a finished countdown must not count up")
        // Re-sending the same age (typing in the hook input) restarts the countdown.
        node.updateAgeStarts(from: ["age": .number(-90_000)], nowMs: 100_000)
        XCTAssertEqual(node.displayedAgeMs(nowMs: 100_000), 90_000)
    }

    func testNestedAgeReanchorsOnlyWhenValueChanges() {
        let node = TspNode(id: "a", kind: "agent", props: ["stats": .object(["age": .number(1_000), "tools": .number(1)])],
                           parentId: nil, version: 1, nowMs: 0)
        node.updateAgeStarts(from: ["stats": .object(["age": .number(1_000), "tools": .number(2)])], nowMs: 5_000)
        XCTAssertEqual(node.displayedAgeMs(key: "stats.age", nowMs: 5_000), 6_000, "unchanged nested age keeps running")
        node.updateAgeStarts(from: ["stats": .object(["age": .number(2_000)])], nowMs: 5_000)
        XCTAssertEqual(node.displayedAgeMs(key: "stats.age", nowMs: 5_000), 2_000)
    }

    // MARK: - Elapsed

    func testStoppedElapsedShowsFrozenTimeAndIsNotLive() {
        let session = makeSession()
        frame(session, seq: 1, Self.mainOps + #","# + #"["add","e","main",null,{"id":"e","k":"elapsed","p":{"role":"omp.run.time","age":8300,"stopped":8300,"format":"short"}}]"#)
        let view = render(session)
        XCTAssertTrue(texts(view).contains("8.3s"))
        let doc = try! XCTUnwrap(session.activeSurface?.document)
        XCTAssertFalse(view.subtreeHasLiveClock(doc.node("e")!, in: doc))
        now += 5_000
        view.renderNow()
        XCTAssertTrue(texts(view).contains("8.3s"))
    }

    func testClockFormatElapsed() {
        let session = makeSession()
        frame(session, seq: 1, Self.mainOps + #","# + #"["add","e","main",null,{"id":"e","k":"elapsed","p":{"age":267000,"format":"clock"}}]"#)
        XCTAssertTrue(texts(render(session)).contains("4:27"))
    }

    // MARK: - Fold & preview

    func testNonCollapsibleToolShowsBodyAndCollapsedToolWithoutPreviewHidesIt() {
        let session = makeSession()
        frame(session, seq: 1, Self.mainOps + #","# + #"""
        ["add","r","main",null,{"id":"r","k":"tool","p":{"name":"read","title":"Read","target":"3 files","frame":"inline","status":"done","took":31},"c":[
          {"id":"r.f0","k":"row","p":{"role":"omp.tool.file"},"c":[{"id":"r.f0.p","k":"text","p":{"spans":[{"t":"src/kinds/tool.rs","s":"path"}]}}]}
        ]}],
        ["add","g","main",null,{"id":"g","k":"tool","p":{"name":"grep","title":"Grep","status":"done","collapsible":true,"collapsed":true},"c":[
          {"id":"g.x","k":"text","p":{"text":"hidden body"}}
        ]}]
        """#)
        let all = texts(render(session))
        XCTAssertTrue(all.contains("src/kinds/tool.rs"), "non-collapsible tool must never fold")
        XCTAssertFalse(all.contains("hidden body"), "folded tool without preview hides its body")
    }

    func testProgramCollapsedChangeClearsUserToggle() throws {
        let session = makeSession()
        frame(session, seq: 1, Self.mainOps + #","# + #"""
        ["add","g","main",null,{"id":"g","k":"tool","p":{"name":"grep","title":"Grep","status":"done","collapsible":true,"collapsed":true},"c":[
          {"id":"g.x","k":"text","p":{"text":"body text"}}
        ]}]
        """#)
        var view = render(session)
        try click(XCTUnwrap(labels(view).first { $0.stringValue.hasPrefix("Grep") }))
        XCTAssertTrue(emitted.contains { $0.contains(#""ev":"toggle""#) && $0.contains(#""collapsed":false"#) })
        view = render(session)
        XCTAssertTrue(texts(view).contains("body text"), "user toggle opens the tool")
        // Program folds it again (e.g. Ctrl+O): its new prop wins over the local toggle.
        frame(session, seq: 2, #"["set","g",{"collapsed":false}]"#)
        _ = render(session)
        frame(session, seq: 3, #"["set","g",{"collapsed":true}]"#)
        XCTAssertFalse(texts(render(session)).contains("body text"))
    }

    func testFoldedChildrenPreviewClampsOutputTailAndButtonOpensTool() throws {
        let session = makeSession()
        let output = (1...20).map { "line \($0)" }.joined(separator: "\\n")
        frame(session, seq: 1, Self.mainOps + #","# + #"""
        ["add","run-b","main",null,{"id":"run-b","k":"tool","p":{"name":"bash","title":"Bash","target":"Running tests","status":"done","took":8300,"exit":0,"collapsible":true,"collapsed":true,"preview":"children","command":"cargo test"},"c":[
          {"id":"run-b/run","k":"col","p":{"role":"omp.run","gap":"none"},"c":[
            {"id":"run-b/run/output","k":"ansi","p":{"role":"omp.tool.bash.output","follow":true,"preview":{"lines":10},"text":"\#(output)"}},
            {"id":"run-b/run/foot","k":"row","p":{"role":"omp.run.foot"},"c":[
              {"id":"run-b/run/foot/state","k":"text","p":{"role":"omp.run.state","tone":"success","spans":[{"t":"Done"}]}},
              {"id":"run-b/run/foot/time","k":"elapsed","p":{"role":"omp.run.time","age":8300,"stopped":8300}}
            ]}
          ]}
        ]}]
        """#)
        let view = render(session)
        let all = texts(view)
        let outputLabel = try XCTUnwrap(labels(view).first { $0.stringValue.contains("line 20") })
        XCTAssertTrue(outputLabel.stringValue.hasPrefix("line 11"), "tail shows the last 10 lines: \(outputLabel.stringValue)")
        XCTAssertFalse(outputLabel.stringValue.contains("line 10\n"))
        XCTAssertTrue(all.contains("10 earlier lines"))
        XCTAssertTrue(all.contains("✓ Done"))
        XCTAssertEqual(all.filter { $0 == "8.3s" }.count, 1, "head hides its time when the foot shows it")

        emitted.removeAll()
        try click(XCTUnwrap(labels(view).first { $0.stringValue == "10 earlier lines" }))
        XCTAssertTrue(emitted.contains { $0.contains(#""ev":"toggle""#) && $0.contains(#""id":"run-b""#) && $0.contains(#""collapsed":false"#) })
        let opened = render(session)
        let full = try XCTUnwrap(labels(opened).first { $0.stringValue.contains("line 20") })
        XCTAssertTrue(full.stringValue.hasPrefix("line 1\n"), "an open tool shows the whole output")
        XCTAssertFalse(texts(opened).contains("10 earlier lines"))
    }

    func testFoldedLinesPreviewShowsMoreLinesButton() throws {
        let session = makeSession()
        let text = (1...14).map { "row \($0)" }.joined(separator: "\\n")
        frame(session, seq: 1, Self.mainOps + #","# + #"""
        ["add","w","main",null,{"id":"w","k":"tool","p":{"name":"write","title":"Write","status":"done","collapsible":true,"collapsed":true,"preview":{"lines":8}},"c":[
          {"id":"w.c","k":"ansi","p":{"text":"\#(text)"}}
        ]}]
        """#)
        let view = render(session)
        emitted.removeAll()
        try click(XCTUnwrap(labels(view).first { $0.stringValue == "6 more lines · Show all" }))
        XCTAssertTrue(emitted.contains { $0.contains(#""ev":"toggle""#) && $0.contains(#""id":"w""#) && $0.contains(#""collapsed":false"#) })
    }

    func testStandaloneAnsiPreviewExpandsLocally() throws {
        let session = makeSession()
        frame(session, seq: 1, Self.mainOps + #","# + #"["add","o","main",null,{"id":"o","k":"ansi","p":{"preview":{"lines":3},"text":"a\nb\nc\nd\ne"}}]"#)
        var view = render(session)
        XCTAssertTrue(labels(view).contains { $0.stringValue == "a\nb\nc" })
        emitted.removeAll()
        try click(XCTUnwrap(labels(view).first { $0.stringValue == "2 more lines" }))
        XCTAssertFalse(emitted.contains { $0.contains(#""ev":"toggle""#) }, "local expansion sends nothing")
        view = render(session)
        XCTAssertTrue(labels(view).contains { $0.stringValue == "a\nb\nc\nd\ne" })
        XCTAssertTrue(texts(view).contains("Show less"))
    }

    // MARK: - Head

    func testToolsButtonSendsActionOnToolAndDoneHasNoCheckmark() throws {
        let session = makeSession()
        frame(session, seq: 1, Self.mainOps + #","# + #"""
        ["add","run-b","main",null,{"id":"run-b","k":"tool","p":{"name":"bash","title":"Bash","status":"cancelled","took":7400,"note":"cancelled","tools":[{"id":"retry","label":"Retry","key":"F5"}]}}],
        ["add","ok","main",null,{"id":"ok","k":"tool","p":{"name":"read","title":"Read","status":"done","took":1200}}]
        """#)
        let view = render(session)
        let all = texts(view)
        XCTAssertTrue(all.contains("⊘"))
        XCTAssertTrue(all.contains("F5"))
        XCTAssertFalse(all.contains("✓"), "done tools draw no status glyph")
        emitted.removeAll()
        try click(XCTUnwrap(labels(view).first { $0.stringValue == "Retry" }))
        XCTAssertTrue(emitted.contains { $0.contains(#""act":"retry""#) && $0.contains(#""id":"run-b""#) }, "\(emitted)")
    }

    func testTargetAndMetaFormatting() {
        let path = TspSurfaceView.toolTargetAttributed("crates/surface/tool.rs:90-140", kind: "path", sans: true)
        XCTAssertEqual(path.string, "crates/surface/tool.rs:90-140")
        let dirColor = path.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        let nameColor = path.attribute(.foregroundColor, at: ("crates/surface/" as NSString).length, effectiveRange: nil) as? NSColor
        XCTAssertEqual(dirColor, TspPalette.dim)
        XCTAssertEqual(nameColor, TspPalette.fg)
        XCTAssertEqual(TspSurfaceView.toolTargetAttributed("foo|bar", kind: "pattern", sans: true).string, "\u{201C}foo|bar\u{201D}")

        let meta = TspSurfaceView.toolMetaAttributed("+12 \u{2212}3 lines", sans: true)
        XCTAssertEqual(meta.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, TspPalette.success)
        XCTAssertEqual(meta.attribute(.foregroundColor, at: 4, effectiveRange: nil) as? NSColor, TspPalette.error)
        XCTAssertEqual(meta.attribute(.foregroundColor, at: 7, effectiveRange: nil) as? NSColor, TspPalette.dim)
    }
}
