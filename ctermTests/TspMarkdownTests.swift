import AppKit
import XCTest

@MainActor
final class TspMarkdownTests: XCTestCase {
    private func makeSession() -> TspSession {
        _ = NSApplication.shared
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp","role":"omp.session"}"#.utf8))
        return session
    }

    private func send(_ session: TspSession, seq: Int, ops: String) {
        session.handleApcPayload(Data(#"f;{"sf":"s:1","s":\#(seq),"ops":[\#(ops)]}"#.utf8))
    }

    private func roots() -> String {
        #"["add","main","s:1",null,{"id":"main","k":"col"}],["add","dock","s:1",null,{"id":"dock","k":"col"}]"#
    }

    private func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let match = view as? T { return match }
        for sub in view.subviews {
            if let match = find(type, in: sub) { return match }
        }
        return nil
    }

    private func labels(in view: NSView) -> [NSTextField] {
        var out: [NSTextField] = []
        if let tf = view as? NSTextField, !tf.isHidden { out.append(tf) }
        for sub in view.subviews { out += labels(in: sub) }
        return out
    }

    private func spin(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    // MARK: Icons

    /// Every icon name omp sends (SpecFindMisc §6.1/§6.2 plus tool-head names) must resolve to an
    /// SF Symbol that exists on this macOS, or the icon renders as an invisible 0×0 spacer.
    func testEveryOmpIconNameResolvesToAnExistingSymbol() {
        let names = """
        action activity advisor agent agents appearance back bash box brain branch broadcast bug cart check chev \
        chev-r chev-up clipboard clock cmd.computer cmd.gear cmd.globe cmd.history cmd.prompt cmd.restart cmd.shield \
        cmd.stethoscope commit compass compress computer context context.compaction context.speculation copy \
        corner-down-right cpu doc edit eraser expand export extension fast file file-plus files folder folderMinus \
        folderMove folderPlus forward gauge gear git-branch globe goal hammer handoff history home host icon.agents \
        icon.extensionTool icon.file icon.folder icon.git icon.output icon.package icon.pin icon.search icon.time image \
        inbox ink interaction job jobs key-round keyboard lightbulb link list loop mcp memory message model news \
        octagon-alert omp open package pause pen pencil pin plan play plugins plus power pr prewalk prompt providers \
        question redo refresh restart rewind rocket rule scratch-folder send session settings share shell shield \
        shield-alert signIn signOut skill sparkles stats stethoscope stop swap tasks terminal thinking time todo \
        tool.bash tool.edit tool.todo tool.write tools trash tree type user users vibrate voice wand warn warning wave \
        wrench x x-circle code python sparkle search list-checks braces plug slash-circle
        """.split(whereSeparator: \.isWhitespace).map(String.init)
        for name in names {
            guard let symbol = TspPalette.symbolName(forIcon: name) else {
                XCTFail("icon \(name) has no SF Symbol")
                continue
            }
            XCTAssertNotEqual(symbol, "command", "icon \(name) still uses the ⌘ placeholder")
            XCTAssertNotNil(NSImage(systemSymbolName: symbol, accessibilityDescription: nil), "icon \(name) → missing symbol \(symbol)")
        }
        for symbol in Set(TspTextFormatter.nerdSymbolNames.values) {
            XCTAssertNotNil(NSImage(systemSymbolName: symbol, accessibilityDescription: nil), "nerd glyph symbol \(symbol) missing")
        }
    }

    func testRewindAndKeyNerdGlyphsBecomeSymbolAttachments() {
        let spans: [TspValue] = [
            .object(["t": .string("\u{F0E2}"), "s": .string("accent icon")]),
            .object(["t": .string("Rewind \u{F126} 1/2 \u{F0311}")]),
        ]
        let attr = TspTextFormatter.attributedString(forSpans: spans, sans: true)
        let pua = attr.string.unicodeScalars.filter { (0xE000...0xF8FF).contains($0.value) || $0.value >= 0xF0000 }
        XCTAssertTrue(pua.isEmpty, "Nerd Font glyphs must not reach the text (tofu): \(attr.string)")
        var attachments = 0
        attr.enumerateAttribute(.attachment, in: NSRange(location: 0, length: attr.length)) { value, _, _ in
            if value != nil { attachments += 1 }
        }
        XCTAssertEqual(attachments, 3)
        XCTAssertTrue(attr.string.contains("Rewind"))
    }

    // MARK: Capabilities

    func testHelloAdvertisesPace() {
        XCTAssertTrue(TspCapabilities.supportedFeatures.contains("pace"))
    }

    // MARK: Callouts & footnotes

    func testGfmCalloutParsesKindAndBody() {
        let blocks = TspTextFormatter.parseMarkdownBlocks("> Plain quote.\n\n> [!warning]\n> Acks arrive after paint.\n> Second line.")
        XCTAssertEqual(blocks.count, 2)
        guard case let .blockquote(quote, _) = blocks[0] else { return XCTFail("expected blockquote") }
        XCTAssertEqual(quote, "Plain quote.")
        guard case let .callout(kind, body, _) = blocks[1] else { return XCTFail("expected callout") }
        XCTAssertEqual(kind, "warning")
        XCTAssertEqual(body, "Acks arrive after paint.\nSecond line.")
        if case .callout = TspTextFormatter.parseMarkdownBlocks("> [!FOO]\n> x")[0] {
            XCTFail("unknown marker must stay a blockquote")
        }
    }

    func testCalloutRendersTitleAndBodyWithoutMarker() {
        let session = makeSession()
        let md = #"> [!NOTE]\n> Acks arrive after paint, not after parse."#
        send(session, seq: 1, ops: roots() + #",["add","m","main",null,{"id":"m","k":"md","p":{"text":"\#(md)"}}]"#)
        let view = TspSurfaceView(session: session)
        view.frame = NSRect(x: 0, y: 0, width: 700, height: 500)
        view.renderNow()
        let texts = labels(in: view).map(\.stringValue)
        XCTAssertTrue(texts.contains { $0.contains("Note") }, "callout title line: \(texts)")
        XCTAssertTrue(texts.contains { $0.contains("Acks arrive after paint") })
        XCTAssertFalse(texts.contains { $0.contains("[!NOTE]") }, "marker must not render literally")
    }

    func testFootnoteRefsBecomePillsAndDefinitionsAList() {
        let prose = TspTextFormatter.inlineMarkdown(
            "Rust 1.90.0 shipped.[^1][^3] Next is 1.91.[^4] Keep [a](b) links.",
            sans: true, size: 13, weight: .regular, color: .white
        )
        XCTAssertFalse(prose.string.contains("[^"), "footnote refs must not render literally: \(prose.string)")
        var attachments = 0
        prose.enumerateAttribute(.attachment, in: NSRange(location: 0, length: prose.length)) { value, _, _ in
            if value != nil { attachments += 1 }
        }
        XCTAssertEqual(attachments, 3)
        XCTAssertTrue(prose.string.contains("Keep a links."))

        let blocks = TspTextFormatter.parseMarkdownBlocks("Body text.[^1]\n\n[^1]: First source\n[^2]: Second\n  continued")
        XCTAssertEqual(blocks.count, 2)
        guard case let .footnotes(items, _) = blocks[1] else { return XCTFail("expected footnotes") }
        XCTAssertEqual(items.map(\.label), ["1", "2"])
        XCTAssertEqual(items.map(\.text), ["First source", "Second continued"])
    }

    // MARK: Tables

    func testOmpTableRendersKeyedCellsAndHeaders() {
        let session = makeSession()
        let table = #"{"id":"t","k":"table","p":{"role":"omp.tool.eval.table","cols":[{"id":"c0","head":"tool"},{"id":"c1","head":"calls","align":"end"}],"rows":[{"id":"r0","cells":{"c0":"bash","c1":"12"}},{"id":"r1","cells":{"c0":[{"t":"edit","s":"mono"}],"c1":{"text":"9","tone":"success"}}}]}}"#
        send(session, seq: 1, ops: roots() + #",["add","t","main",null,\#(table)]"#)
        let view = TspSurfaceView(session: session)
        view.frame = NSRect(x: 0, y: 0, width: 700, height: 500)
        view.renderNow()
        let grid = find(TspGridTableView.self, in: view)
        XCTAssertNotNil(grid, "omp table must render as a grid, not an empty box")
        let texts = labels(in: grid ?? view).map(\.stringValue)
        for expected in ["tool", "calls", "bash", "12", "edit", "9"] {
            XCTAssertTrue(texts.contains(expected), "missing cell \(expected) in \(texts)")
        }
        let container = find(TspTableContainerView.self, in: view)
        XCTAssertEqual(container?.tableMarkdown, "| tool | calls |\n| --- | ---: |\n| bash | 12 |\n| edit | 9 |")
    }

    func testDataTableHidesLowestPriorityColumnsWhenNarrow() {
        let natural: [CGFloat] = [150, 140, 60, 90]
        let priority: [Double] = [4, 1, 3, 2]
        let wide = TspGridTableView.fitColumns(
            mode: .data, natural: natural, priority: priority, grow: [1, 0, 0, 0],
            available: 1000, gap: 14, floor: 168
        )
        XCTAssertEqual(wide.visible, [0, 1, 2, 3])
        XCTAssertEqual(wide.widths[0], 1000 - 42 - 290, accuracy: 0.5, "spare width goes to the grow column")
        let narrow = TspGridTableView.fitColumns(
            mode: .data, natural: natural, priority: priority, grow: [1, 0, 0, 0],
            available: 260, gap: 14, floor: 168
        )
        XCTAssertEqual(narrow.visible, [0, 2], "priority 1 then 2 hide first")
        XCTAssertLessThanOrEqual(narrow.widths.reduce(0, +) + 14, 260.5)
    }

    func testWideMarkdownTableKeepsColumnFloorsAndOverflows() {
        let fit = TspGridTableView.fitColumns(
            mode: .prose, natural: [400, 500, 60], priority: [0, 0, 0], grow: [0, 0, 0],
            available: 300, gap: 16, floor: 135
        )
        XCTAssertEqual(fit.widths, [135, 135, 60], "columns stop at the floor instead of crushing")
        XCTAssertGreaterThan(fit.widths.reduce(0, +) + 32, 300, "the table overflows and scrolls")

        let shrink = TspGridTableView.fitColumns(
            mode: .prose, natural: [400, 100, 60], priority: [0, 0, 0], grow: [0, 0, 0],
            available: 400, gap: 16, floor: 180
        )
        XCTAssertEqual(shrink.widths[1], 100)
        XCTAssertEqual(shrink.widths[2], 60)
        XCTAssertEqual(shrink.widths[0], 400 - 32 - 160, accuracy: 0.5, "the widest prose column wraps first")
    }

    // MARK: Streaming

    func testTypingStepsAtCadenceAndSettlesLinksAndTableRows() {
        let source = String(repeating: "word ", count: 80)
        var typing = TspMarkdownTyping(shown: 0)
        XCTAssertTrue(typing.step(source, nowMs: 1000))
        let first = typing.shown
        XCTAssertGreaterThanOrEqual(first, 3)
        XCTAssertFalse(typing.step(source, nowMs: 1010), "steps no faster than 30 Hz")
        XCTAssertTrue(typing.step(source, nowMs: 1000 + TspMarkdownTyping.stepMs))
        XCTAssertGreaterThan(typing.shown, first)
        XCTAssertLessThan(typing.shown, source.utf8.count)

        let link = "See [the docs](https://example.com/a/b) now"
        let inDest = link.index(link.startIndex, offsetBy: 20)
        let settled = TspMarkdownTyping.settle(link, inDest)
        XCTAssertEqual(String(link[..<settled]), "See [the docs](https://example.com/a/b)")
        let partial = "See [the docs](https://exa"
        XCTAssertEqual(TspMarkdownTyping.settle(partial, partial.index(partial.startIndex, offsetBy: 20)),
                       partial.index(partial.startIndex, offsetBy: 20), "an unfinished link waits")

        let table = "| a | b |\n| --- | --- |\n| 1 | 2 |\n| 3"
        let inHeader = table.index(table.startIndex, offsetBy: 3)
        XCTAssertEqual(String(table[..<TspMarkdownTyping.settle(table, inHeader)]), "| a | b |\n| --- | --- |\n| 1 | 2 |\n",
                       "header jumps with its delimiter, complete rows reveal whole")

        var rewrite = TspMarkdownTyping(shown: 0)
        rewrite.revealAll("hello world")
        rewrite.sourceChanged(from: "hello world", to: "hello there")
        XCTAssertEqual(rewrite.shown, 6, "a replace clamps the reveal to the common prefix")
    }

    func testStreamingMarkdownRevealsLiveTextThenShowsWholeWhenStreamEnds() throws {
        let session = makeSession()
        send(session, seq: 1, ops: roots() + #",["add","u","main",null,{"id":"u","k":"md","p":{"text":"hi"}}]"#)
        let view = TspSurfaceView(session: session)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = view
        view.renderNow()
        spin(0.02)

        let full = "## Plan\n\ncterm renders omp natively: frames carry ops, acks flow back.\n\nSecond paragraph keeps going for a while longer."
        let escaped = full.replacingOccurrences(of: "\n", with: "\\n")
        send(session, seq: 2, ops: #"["add","a","main",null,{"id":"a","k":"md","p":{"text":"\#(escaped)","stream":true}}]"#)
        view.renderNow()
        let streaming = try XCTUnwrap(find(TspStreamingMarkdownView.self, in: view))
        XCTAssertLessThan(streaming.displayedText.count, 10, "a live stream starts from its first glyphs")

        spin(0.6)
        XCTAssertGreaterThan(streaming.displayedText.count, 10, "the reveal advances on its own clock")
        spin(1.5)
        XCTAssertEqual(streaming.displayedText, full)
        func hosts(_ v: NSView) -> [TspCaretHostView] {
            (v as? TspCaretHostView).map { [$0] } ?? v.subviews.flatMap(hosts)
        }
        XCTAssertEqual(hosts(streaming).filter { !$0.caret.isHidden }.count, 1,
                       "one pulsing caret follows the last glyph while streaming")
        XCTAssertFalse(hosts(streaming).last?.caret.isHidden ?? true)

        send(session, seq: 3, ops: #"["set","a",{"stream":null}]"#)
        view.renderNow()
        XCTAssertNil(find(TspStreamingMarkdownView.self, in: view), "ended streams render as plain markdown")
        XCTAssertTrue(labels(in: view).contains { $0.stringValue.contains("Second paragraph keeps going") })
        _ = window
    }

    func testStreamPresentOnFirstMountShowsWholeWithCaret() throws {
        let session = makeSession()
        send(session, seq: 1, ops: roots() + #",["add","a","main",null,{"id":"a","k":"md","p":{"text":"Already **streaming** text","stream":true}}]"#)
        let view = TspSurfaceView(session: session)
        view.frame = NSRect(x: 0, y: 0, width: 700, height: 500)
        view.renderNow()
        let streaming = try XCTUnwrap(find(TspStreamingMarkdownView.self, in: view))
        XCTAssertEqual(streaming.displayedText, "Already **streaming** text")
        view.layoutSubtreeIfNeeded()
        let host = try XCTUnwrap(find(TspCaretHostView.self, in: streaming))
        XCTAssertFalse(host.caret.isHidden)
        XCTAssertGreaterThan(host.caret.frame.minX, 40, "caret sits after the last glyph")
    }
}
