import AppKit
import XCTest

final class TspFindTests: XCTestCase {
    private var events: [String] = []

    /// Main: `u` md (1 hit), collapsed tool `t` (target 1 hit) holding ansi `t/out` (2 hits), a hidden
    /// text (no hits) and md `a` (1 hit) — five "hello" matches in document order.
    @MainActor
    private func makeView() throws -> (TspSurfaceView, TspSession) {
        _ = NSApplication.shared
        let session = TspSession(role: .authoritative) { [weak self] data in
            self?.events.append(String(decoding: data, as: UTF8.self))
        }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","undo","send"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp","role":"omp.session"}"#.utf8))
        let frame = #"""
        f;{"sf":"s:1","s":1,"ops":[["add","main","s:1",null,{"id":"main","k":"col"}],["add","dock","s:1",null,{"id":"dock","k":"col"}],["add","u","main",null,{"id":"u","k":"md","p":{"text":"Say hello to the parser"}}],["add","t","main",null,{"id":"t","k":"tool","p":{"role":"omp.tool.bash","name":"bash","title":"Bash","target":"hello.sh","status":"done","collapsible":true,"collapsed":true},"c":[{"id":"t/out","k":"ansi","p":{"text":"hello one\nHELLO two"}}]}],["add","h","main",null,{"id":"h","k":"text","p":{"text":"hello hidden","hidden":true}}],["add","a","main",null,{"id":"a","k":"md","p":{"text":"final hello"}}]]}
        """#
        session.handleApcPayload(Data(frame.utf8))
        let view = TspSurfaceView(session: session)
        view.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        view.renderNow()
        return (view, session)
    }

    @MainActor
    private func label(containing text: String, in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.stringValue.contains(text) { return field }
        for sub in view.subviews {
            if let found = label(containing: text, in: sub) { return found }
        }
        return nil
    }

    @MainActor
    private func background(of needle: String, inLabelContaining text: String, in view: NSView) throws -> NSColor? {
        let field = try XCTUnwrap(label(containing: text, in: view), "no label shows \(text)")
        let attributed = field.attributedStringValue
        let range = (attributed.string as NSString).range(of: needle, options: .caseInsensitive)
        XCTAssertNotEqual(range.location, NSNotFound)
        return attributed.attribute(.backgroundColor, at: range.location, effectiveRange: nil) as? NSColor
    }

    @MainActor
    func testCountsHitsInsideCollapsedToolsAndSkipsHiddenNodes() throws {
        let (view, _) = try makeView()
        var reported: (Int?, Int?) = (nil, nil)
        view.onFindResultsChanged = { reported = ($0, $1) }
        view.runFind(query: "HeLLo")
        XCTAssertEqual(view.findState.hits, [
            TspFindHit(nodeId: "u", nth: 0),
            TspFindHit(nodeId: "t", nth: 0),
            TspFindHit(nodeId: "t/out", nth: 0),
            TspFindHit(nodeId: "t/out", nth: 1),
            TspFindHit(nodeId: "a", nth: 0),
        ])
        XCTAssertEqual(reported.0, 5)
        XCTAssertEqual(reported.1, 4, "find starts at the newest match")

        view.runFind(query: "")
        XCTAssertNil(reported.0, "an empty query clears the count")
    }

    @MainActor
    func testStepsOlderAndNewerWithWrapAround() throws {
        let (view, _) = try makeView()
        view.runFind(query: "hello")
        var order: [Int?] = []
        for _ in 0..<5 {
            view.stepFind(back: true)
            order.append(view.findSelectedIndex)
        }
        XCTAssertEqual(order, [3, 2, 1, 0, 4])
        view.stepFind(back: false)
        XCTAssertEqual(view.findSelectedIndex, 0, "newer from the newest wraps to the oldest")
    }

    @MainActor
    func testCurrentHitInsideCollapsedToolUnfoldsItWithoutToggleEvent() throws {
        let (view, session) = try makeView()
        let doc = try XCTUnwrap(session.activeSurface?.document)
        let tool = try XCTUnwrap(doc.node("t"))
        XCTAssertTrue(view.isFoldCollapsed(tool))
        XCTAssertNil(label(containing: "HELLO two", in: view), "folded tool hides its output")
        events.removeAll()

        view.runFind(query: "hello")
        view.stepFind(back: true) // t/out#1
        XCTAssertFalse(view.isFoldCollapsed(tool), "find opens the fold holding the current match")
        XCTAssertFalse(events.contains { $0.contains(#""ev":"toggle""#) }, "find reveals are host-local")

        view.stepFind(back: true) // t/out#0
        view.stepFind(back: true) // t (head target)
        XCTAssertFalse(view.isFoldCollapsed(tool), "the fold stays open while searching")
        view.endFind()
        XCTAssertFalse(view.isFoldCollapsed(tool), "closing find keeps what it opened")
    }

    /// Visual check: `CTERM_TSP_FIND_DUMP=<dump.json> CTERM_TSP_FIND_QUERY=<q> CTERM_SNAPSHOT_DIR=<dir>`
    /// renders the dump with find applied, then once per `stepFind(back:)` (up to 3) to `find-NN.png`.
    @MainActor
    func testRenderRecordedDumpWithFind() throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["CTERM_TSP_FIND_DUMP"], !path.isEmpty,
              let dirPath = env["CTERM_SNAPSHOT_DIR"], !dirPath.isEmpty else {
            throw XCTSkip("CTERM_TSP_FIND_DUMP / CTERM_SNAPSHOT_DIR not set")
        }
        _ = NSApplication.shared
        let payloads = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as? [String])
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8))
        for payload in payloads { session.handleApcPayload(Data(payload.utf8)) }
        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = view
        view.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
        view.layoutSubtreeIfNeeded()
        view.renderNow()
        view.runFind(query: env["CTERM_TSP_FIND_QUERY"] ?? "hello")
        let dir = URL(fileURLWithPath: dirPath, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for step in 0..<4 {
            view.layoutSubtreeIfNeeded()
            print("[find] step \(step): \(view.findSelectedIndex.map { $0 + 1 } ?? 0)/\(view.findHitCount)")
            _ = try ViewSnapshotter.renderView(view, to: dir.appendingPathComponent(String(format: "find-%02d.png", step)), scale: 2.0)
            view.stepFind(back: true)
        }
    }

    @MainActor
    func testMarksCurrentAndOtherMatchesAndClearsThemOnClose() throws {
        let (view, _) = try makeView()
        view.runFind(query: "hello")
        XCTAssertEqual(try background(of: "hello", inLabelContaining: "final hello", in: view), TspFindStyle.current)
        XCTAssertEqual(try background(of: "hello", inLabelContaining: "Say hello", in: view), TspFindStyle.other)

        view.stepFind(back: true)
        XCTAssertEqual(try background(of: "hello", inLabelContaining: "final hello", in: view), TspFindStyle.other)

        // Marks survive a re-render of rebuilt items while find is open.
        let session = view.session
        session.handleApcPayload(Data(#"f;{"sf":"s:1","s":2,"ops":[["text","a","replace","final hello again"]]}"#.utf8))
        view.renderNow()
        XCTAssertNotNil(try background(of: "hello", inLabelContaining: "final hello again", in: view))

        view.endFind()
        XCTAssertNil(try background(of: "hello", inLabelContaining: "final hello again", in: view))
        XCTAssertNil(try background(of: "hello", inLabelContaining: "Say hello", in: view))
    }
}
