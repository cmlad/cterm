import AppKit
import XCTest

/// A screen surface opened with `inline:true` in place of the live inline surface (feature `inline`).
final class TspInlineCoverTests: XCTestCase {
    private var events: [String] = []

    private func makeSession() -> TspSession {
        let session = TspSession(role: .authoritative) { [weak self] data in
            self?.events.append(String(decoding: data, as: UTF8.self))
        }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","undo","inline"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp","role":"omp.session"}"#.utf8))
        session.handleApcPayload(transcriptFrame(sf: "s:1", seq: 1, prefix: "main", rows: 60))
        return session
    }

    /// `main` holding `rows` text rows (taller than the 600pt view) and an empty `dock`.
    private func transcriptFrame(sf: String, seq: Int, prefix: String, rows: Int) -> Data {
        var ops = [
            #"["add","main","\#(sf)",null,{"id":"main","k":"col"}]"#,
            #"["add","dock","\#(sf)",null,{"id":"dock","k":"col"}]"#,
        ]
        for i in 0..<rows {
            ops.append(#"["add","\#(prefix)-\#(i)","main",null,{"id":"\#(prefix)-\#(i)","k":"text","p":{"text":"\#(prefix) row \#(i)"}}]"#)
        }
        return Data(#"f;{"sf":"\#(sf)","s":\#(seq),"ops":[\#(ops.joined(separator: ","))]}"#.utf8)
    }

    @MainActor
    private func makeView(_ session: TspSession) -> TspSurfaceView {
        _ = NSApplication.shared
        let view = TspSurfaceView(session: session)
        view.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        view.renderNow()
        return view
    }

    @MainActor
    private func drawnSurfaceID(_ view: TspSurfaceView) -> String? {
        view.renderNow()
        return view.debugInspectionState["surface_id"] as? String
    }

    @MainActor
    private func isScrolledToEnd(_ view: TspSurfaceView) -> Bool {
        let state = view.debugInspectionState
        let y = state["scroll_y"] as? Double ?? -1
        let viewport = state["viewport_height"] as? Double ?? 0
        let height = state["document_height"] as? Double ?? 0
        return height > viewport && abs(y - (height - viewport)) < 1
    }

    @MainActor
    func testScreenSurfaceStandsInForInlineOnceItsFirstNodeLandsAndHandsBackOnClose() throws {
        let session = makeSession()
        let view = makeView(session)
        let inline = try XCTUnwrap(session.inlineSurface)
        view.scrollMain(toTop: true)

        session.handleApcPayload(Data(#"o;{"id":"pg","mode":"screen","inline":true,"role":"omp.session"}"#.utf8))
        let page = try XCTUnwrap(session.screenSurface)
        XCTAssertTrue(page.inPlaceOfInline)
        XCTAssertTrue(page.drawsInline)
        XCTAssertTrue(session.inputSurface === page, "input goes to the screen surface at once")
        XCTAssertTrue(session.activeSurface === inline, "the inline surface stays drawn until the first frame")
        XCTAssertEqual(drawnSurfaceID(view), "s:1")
        events.removeAll()
        session.updateGeometry(cols: 101, cellW: 8, cellH: 16)
        XCTAssertTrue(events.contains { $0.contains(#""ev":"resize""#) && $0.contains(#""sf":"pg""#) })

        session.handleApcPayload(transcriptFrame(sf: "pg", seq: 1, prefix: "sub", rows: 60))
        XCTAssertTrue(session.activeSurface === page)
        XCTAssertEqual(drawnSurfaceID(view), "pg")
        XCTAssertTrue(isScrolledToEnd(view), "drawn as a chat: the pane goes to its end")

        // Frames to the covered inline surface still apply, unseen.
        session.handleApcPayload(Data(#"f;{"sf":"s:1","s":2,"ops":[["set","main-0",{"text":"main row 0 edited"}]]}"#.utf8))
        XCTAssertEqual(drawnSurfaceID(view), "pg")
        view.scrollMain(toTop: true)

        events.removeAll()
        session.handleApcPayload(Data(#"x;{"id":"pg"}"#.utf8))
        XCTAssertNil(session.screenSurface)
        XCTAssertTrue(session.activeSurface === inline)
        XCTAssertEqual(drawnSurfaceID(view), "s:1")
        XCTAssertTrue(isScrolledToEnd(view), "the pane goes to the end of the inline chat again")
        XCTAssertEqual(inline.document.node("main-59")?.props["text"]?.stringValue, "main row 59")
        XCTAssertEqual(inline.document.node("main-0")?.props["text"]?.stringValue, "main row 0 edited")
        XCTAssertNil(inline.document.node("sub-0"))
    }

    /// Scrolling up a few points from the end releases the pin: frames that grow the transcript keep
    /// the viewport where the user left it, and returning to the end pins it again.
    @MainActor
    func testSmallScrollUpFromEndIsNotSnappedBackByRenders() throws {
        let session = makeSession()
        let view = makeView(session)
        XCTAssertTrue(isScrolledToEnd(view))

        view.scrollMain(dy: -8)
        let heldY = try XCTUnwrap(view.debugInspectionState["scroll_y"] as? Double)
        for seq in 2...4 {
            session.handleApcPayload(Data(#"f;{"sf":"s:1","s":\#(seq),"ops":[["add","grow-\#(seq)","main",null,{"id":"grow-\#(seq)","k":"text","p":{"text":"row \#(seq)"}}]]}"#.utf8))
            view.renderNow()
            XCTAssertEqual(view.debugInspectionState["scroll_y"] as? Double, heldY, "frame \(seq) must not snap to the end")
        }

        view.scrollMain(toBottom: true)
        session.handleApcPayload(Data(#"f;{"sf":"s:1","s":5,"ops":[["add","grow-5","main",null,{"id":"grow-5","k":"text","p":{"text":"row 5"}}]]}"#.utf8))
        view.renderNow()
        XCTAssertTrue(isScrolledToEnd(view), "at the end, new content keeps the transcript pinned")
    }

    @MainActor
    func testPlainScreenSurfaceCoversInlineAtOnceAndStartsAtTop() throws {
        let session = makeSession()
        let view = makeView(session)

        session.handleApcPayload(Data(#"o;{"id":"app","mode":"screen","title":"Deploys"}"#.utf8))
        let screen = try XCTUnwrap(session.screenSurface)
        XCTAssertFalse(screen.drawsInline)
        XCTAssertTrue(session.activeSurface === screen, "a plain screen surface covers the pane before any frame")
        XCTAssertEqual(drawnSurfaceID(view), "app")

        session.handleApcPayload(transcriptFrame(sf: "app", seq: 1, prefix: "app", rows: 60))
        view.renderNow()
        XCTAssertEqual(view.debugInspectionState["scroll_y"] as? Double, 0, "screen surfaces start at the top")
    }

    func testWithoutLiveInlineSurfaceTheScreenSurfaceCoversThePane() throws {
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"o;{"id":"pg","mode":"screen","inline":true}"#.utf8))
        let alone = try XCTUnwrap(session.screenSurface)
        XCTAssertFalse(alone.drawsInline)
        XCTAssertTrue(session.activeSurface === alone)

        let covered = makeSession()
        covered.handleApcPayload(Data(#"o;{"id":"pg","mode":"screen","inline":true}"#.utf8))
        let page = try XCTUnwrap(covered.screenSurface)
        covered.handleApcPayload(Data(#"x;{"id":"s:1","keep":true}"#.utf8))
        XCTAssertFalse(page.drawsInline, "once the inline surface beneath closes, it is an ordinary screen surface")
        XCTAssertTrue(covered.activeSurface === page)
    }

    func testMirrorRestoresInPlaceSurface() throws {
        let authority = makeSession()
        authority.handleApcPayload(Data(#"o;{"id":"pg","mode":"screen","inline":true}"#.utf8))
        authority.handleApcPayload(transcriptFrame(sf: "pg", seq: 1, prefix: "sub", rows: 2))

        let mirror = TspSession(role: .mirror) { _ in }
        for update in authority.canonicalRestoreUpdates() {
            mirror.handleAppliedPayload(update)
        }
        let page = try XCTUnwrap(mirror.screenSurface)
        XCTAssertTrue(page.inPlaceOfInline)
        XCTAssertTrue(mirror.activeSurface === page)
        XCTAssertNotNil(mirror.inlineSurface?.document.node("main-59"))
    }
}
