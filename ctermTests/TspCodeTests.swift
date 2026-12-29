import AppKit
import XCTest

@MainActor
final class TspCodeTests: XCTestCase {
    // MARK: Helpers

    private func render(_ nodes: [String], width: CGFloat = 900) -> TspSurfaceView {
        _ = NSApplication.shared
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp"}"#.utf8))
        var ops = [#"["add","main","s:1",null,{"id":"main","k":"col"}]"#]
        ops.append(contentsOf: nodes)
        let frame = "f;{\"sf\":\"s:1\",\"s\":1,\"ops\":[" + ops.joined(separator: ",") + "]}"
        session.handleApcPayload(Data(frame.utf8))
        let view = TspSurfaceView(session: session)
        view.frame = NSRect(x: 0, y: 0, width: width, height: 800)
        view.renderNow()
        view.layoutSubtreeIfNeeded()
        return view
    }

    private func all<T: NSView>(_ type: T.Type, in root: NSView) -> [T] {
        var out: [T] = []
        if let v = root as? T { out.append(v) }
        for sub in root.subviews { out.append(contentsOf: all(type, in: sub)) }
        return out
    }

    // MARK: Paste preview

    func testPastePreviewShowsItsLinesUnwrapped() {
        let long = String(repeating: "x", count: 400)
        let view = render([
            ##"["add","chip","main",null,{"id":"chip","k":"card","p":{"role":"omp.composer.chip","head":[{"t":"#1","s":"strong"}]},"c":[{"id":"chip/p","k":"text","p":{"spans":[{"t":"https://\##(long)\r\n\r\nHi, Fal.\r\n9 replies","s":"muted"}],"wrap":"none","lines":4}},{"id":"chip/n","k":"text","p":{"spans":[{"t":"+18 lines","s":"dim"}],"wrap":"none"}}]}]"##,
        ], width: 600)
        guard let preview = all(NSTextField.self, in: view).first(where: { $0.stringValue.hasPrefix("https://") }) else {
            return XCTFail("paste preview label missing")
        }
        XCTAssertEqual(preview.stringValue, "https://\(long)\n\nHi, Fal.\n9 replies")
        XCTAssertFalse(preview.usesSingleLineMode, "a single-line field draws only the first line")
        let lineHeight = NSLayoutManager().defaultLineHeight(for: preview.font ?? .systemFont(ofSize: 13))
        XCTAssertGreaterThanOrEqual(preview.frame.height, lineHeight * 4 - 1, "all four lines get room")
        XCTAssertLessThan(preview.frame.height, lineHeight * 6, "the long first line truncates instead of wrapping")
    }

    func testEditablePasteChipWithExpansionRendersMultilinePreviewWithoutDuplicateIcon() {
        let view = render([
            ##"["add","chip","main",null,{"id":"chip","k":"card","p":{"role":"omp.composer.chip","kind":"paste","head":[{"t":"\uF15C #1","s":"strong"}],"expansion":"line one\nline two\nline three"},"c":[{"id":"chip/p","k":"text","p":{"spans":[{"t":"line one\nline two\nline three","s":"muted"}],"wrap":"none","lines":4}}]}]"##,
        ], width: 600)
        guard let chip = all(NSView.self, in: view).first(where: { $0.identifier?.rawValue == "tsp:chip" }) else {
            return XCTFail("paste chip missing")
        }
        XCTAssertTrue(chip is TspInteractiveBox, "editable paste chip remains clickable")
        XCTAssertTrue(all(NSImageView.self, in: chip).isEmpty, "must not add a second NSImageView icon beside headSpans' inline doc icon")
        guard let preview = all(NSTextField.self, in: chip).first(where: { $0.stringValue.hasPrefix("line one") }) else {
            return XCTFail("paste preview label missing")
        }
        XCTAssertFalse(preview.usesSingleLineMode, "multiline paste preview must not use single-line mode")
        XCTAssertEqual(preview.stringValue, "line one\nline two\nline three")
    }

    func testPastePreviewChipTakesHalfTheChipsRow() {
        let view = render([
            ##"["add","chips","main",null,{"id":"chips","k":"row","p":{"role":"omp.composer.chips"},"c":[{"id":"chip","k":"card","p":{"role":"omp.composer.chip","head":[{"t":"#1","s":"strong"}]},"c":[{"id":"chip/p","k":"text","p":{"spans":[{"t":"P1 only one line\r\nP2 another","s":"muted"}],"wrap":"none","lines":4}},{"id":"chip/n","k":"text","p":{"spans":[{"t":"+8 lines","s":"dim"}],"wrap":"none"}}]}]}]"##,
        ], width: 600)
        guard let card = all(NSView.self, in: view).first(where: { $0.identifier?.rawValue == "tsp:chip" }) else {
            return XCTFail("paste chip missing")
        }
        XCTAssertGreaterThanOrEqual(card.frame.width, 250, "paste preview chip must not collapse to a sliver")
    }

    func testWrappingComposerPasteChipsTakeHalfRowSideBySideAndResize() {
        _ = NSApplication.shared
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp"}"#.utf8))
        let frame = #"""
        f;{"sf":"s:1","s":1,"ops":[
          ["add","main","s:1",null,{"id":"main","k":"col"}],
          ["add","dock","s:1",null,{"id":"dock","k":"col","c":[
            {"id":"ed","k":"col","p":{"role":"omp.editor"},"c":[
              {"id":"chips","k":"row","p":{"role":"omp.composer.chips","gap":"sm","wrap":true},"c":[
                {"id":"chip1","k":"card","p":{"role":"omp.composer.chip","head":[{"t":"#1","s":"strong"}]},"c":[
                  {"id":"chip1/p","k":"text","p":{"spans":[{"t":"#11434567890 alert details\nAlerts: 12 active on cluster\n\nSummary of incident root cause","s":"muted"}],"wrap":"none","lines":4}},
                  {"id":"chip1/n","k":"text","p":{"spans":[{"t":"+12 lines","s":"dim"}],"wrap":"none"}}
                ]},
                {"id":"chip2","k":"card","p":{"role":"omp.composer.chip","head":[{"t":"#2","s":"strong"}]},"c":[
                  {"id":"chip2/p","k":"text","p":{"spans":[{"t":"Short two-line paste\nwithout footer count","s":"muted"}],"wrap":"none","lines":4}}
                ]},
                {"id":"chip3","k":"card","p":{"role":"omp.composer.chip","head":[{"t":"#3","s":"strong"}]},"c":[
                  {"id":"chip3/p","k":"text","p":{"spans":[{"t":"Third paste chip wraps to row 2\nline two","s":"muted"}],"wrap":"none","lines":4}},
                  {"id":"chip3/n","k":"text","p":{"spans":[{"t":"+4 lines","s":"dim"}],"wrap":"none"}}
                ]}
              ]},
              {"id":"line","k":"row","p":{"role":"omp.composer.line"},"c":[
                {"id":"input","k":"editor","p":{"text":"#1","cursor":2}}
              ]}
            ]}
          ]}]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))

        let view = TspSurfaceView(session: session)
        view.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        view.renderNow()
        view.layoutSubtreeIfNeeded()

        guard let flow = all(TspFlowView.self, in: view).first,
              let chip1 = all(NSView.self, in: view).first(where: { $0.identifier?.rawValue == "tsp:chip1" }),
              let chip2 = all(NSView.self, in: view).first(where: { $0.identifier?.rawValue == "tsp:chip2" }),
              let chip3 = all(NSView.self, in: view).first(where: { $0.identifier?.rawValue == "tsp:chip3" }) else {
            return XCTFail("wrapping paste chips missing")
        }

        let expectedHalf = floor((flow.bounds.width - flow.hSpacing) * 0.5)
        XCTAssertGreaterThanOrEqual(flow.bounds.width, 700)
        XCTAssertEqual(chip1.frame.width, expectedHalf, accuracy: 1, "chip1 must take half the wrapping chips row")
        XCTAssertEqual(chip2.frame.width, expectedHalf, accuracy: 1, "chip2 without +N lines footer must also take half the row")
        XCTAssertEqual(chip3.frame.width, expectedHalf, accuracy: 1, "chip3 must take half the row")
        XCTAssertLessThan(chip2.frame.minY, chip1.frame.maxY, "two paste chips share the first row")
        XCTAssertLessThanOrEqual(chip2.frame.maxY, chip1.frame.maxY + 0.5, "shorter chip stays inside the first row")
        XCTAssertGreaterThanOrEqual(chip2.frame.minX, chip1.frame.maxX, "side-by-side paste chips must not overlap")
        XCTAssertLessThanOrEqual(chip2.frame.maxX, flow.bounds.width + 0.5, "second chip must stay within row width")
        XCTAssertGreaterThanOrEqual(chip3.frame.minY, chip1.frame.maxY, "third paste chip wraps to the second row")

        // Resizing the surface must resize the chips proportionally rather than freezing initial width.
        view.frame = NSRect(x: 0, y: 0, width: 500, height: 600)
        view.layoutSubtreeIfNeeded()
        let resizedHalf = floor((flow.bounds.width - flow.hSpacing) * 0.5)
        XCTAssertLessThan(resizedHalf, expectedHalf - 100)
        XCTAssertEqual(chip1.frame.width, resizedHalf, accuracy: 1, "chip1 must track resized row width")
        XCTAssertLessThanOrEqual(chip2.frame.maxX, flow.bounds.width + 0.5)
    }

    // MARK: JSON

    func testJsonRowsFoldPastOpenAndKeepShortContainersWhole() {
        let value: TspValue = .object([
            "name": .string("highlight_batch"),
            "args": .object(["stream": .number(0), "lines": .number(70)]),
            "events": .array((0..<30).map { .object(["ts": .number(Double($0)), "tag": .string("long-tag-\($0)")]) }),
            "note": .string("a\nb"),
        ])
        let folded = TspJsonView.rows(value, open: 0, overrides: [:])
        XCTAssertEqual(folded.map(\.text), [
            "args: {lines: 70, stream: 0}",
            "events: (30) [{…}, {…}, {…}, {…}, {…}, {…}, {…}, {…}, {…}, {…}, {…}, …]",
            "name: \"highlight_batch\"",
            "note: \"a\" … (2 lines)",
        ])
        XCTAssertEqual(folded.map(\.toggle), [nil, "/events", nil, "/note"])

        let opened = TspJsonView.rows(value, open: 0, overrides: ["/events": true])
        XCTAssertEqual(opened.count, 4 + 30)
        XCTAssertEqual(opened[2].text, " 0  {tag: \"long-tag-0\", ts: 0}")
        XCTAssertEqual(opened[2].depth, 1)
        XCTAssertEqual(TspJsonView.rows(value, open: 1, overrides: [:]).count, 4 + 30 + 2, "open: 1 expands top-level containers")
        XCTAssertEqual(TspJsonView.rows(.number(3.5), open: 0, overrides: [:]).map(\.text), ["3.5"])
        XCTAssertEqual(TspJsonView.rows(.array([]), open: 0, overrides: [:]).map(\.text), ["[]"])
    }

    func testJsonNodeIsAcceptedSoOlderBlocksInsertedBeforeItLand() {
        // omp resumes newest-first, inserting each older block before the next; a rejected
        // `json` block used to drop every block older than it.
        let view = render([
            #"["add","main/2","main",null,{"id":"main/2","k":"col","c":[{"id":"main/2/args","k":"json","p":{"value":{"query":"x","limit":5}}}]}]"#,
            #"["add","main/1","main","main/2",{"id":"main/1","k":"text","p":{"text":"older block"}}]"#,
        ])
        let doc = try! XCTUnwrap(view.session.inlineSurface?.document)
        XCTAssertEqual(doc.mainNode?.children, ["main/1", "main/2"])
        XCTAssertNotNil(all(TspJsonView.self, in: view).first)
        XCTAssertTrue(TspCapabilities.supportedKinds.contains("json"))
    }

    // MARK: Diff parsing

    func testUnifiedTextParsesHunksNumbersAndFunctionContext() {
        let text = "diff --git a/x.rs b/x.rs\nindex 1..2\n--- a/x.rs\n+++ b/x.rs\n@@ -38,3 +38,4 @@ fn head_spans(props: &ToolProps)\n     let a = 1;\n-    old();\n+    new();\n+    more();\n     a\n@@ -96,2 +97,2 @@ fn frame(&self)\n-    x\n+    y\n     z\n"
        let model = TspDiffModel.parse(text)
        XCTAssertEqual(model.hunks.count, 2)
        let h0 = model.hunks[0]
        XCTAssertEqual(h0.head, "fn head_spans(props: &ToolProps)")
        XCTAssertEqual(h0.lines.map(\.kind), [.ctx, .del, .add, .add, .ctx])
        XCTAssertEqual(h0.lines[1].old, 39)
        XCTAssertEqual(h0.lines[2].new, 39)
        XCTAssertEqual(h0.lines[4].new, 41)
        XCTAssertEqual(h0.oldEnd, 41)
        XCTAssertEqual(model.hunks[1].oldStart - h0.oldEnd, 55, "fold row counts the unchanged lines between hunks")
        XCTAssertEqual(TspSurfaceView.foldLabel(gap: 55, head: "fn frame(&self)").string, "⋯ 55 unchanged lines  fn frame(&self)")
        XCTAssertEqual(TspSurfaceView.foldLabel(gap: 1, head: "").string, "⋯ 1 unchanged line")
        XCTAssertEqual(TspSurfaceView.foldLabel(gap: 0, head: "").string, "⋯")
    }

    func testCountedHunkKeepsDashDashContentAndDropsNextFileHeader() {
        let text = "@@ -1,2 +1,1 @@\n--- not a header\n ctx\ndiff --git a/b b/b\n--- a/b\n+++ b/b\n@@ -5 +5 @@\n-q\n+r"
        let model = TspDiffModel.parse(text)
        XCTAssertEqual(model.hunks.count, 2)
        XCTAssertEqual(model.hunks[0].lines.map(\.text), ["-- not a header", "ctx"])
        XCTAssertEqual(model.hunks[1].lines.map(\.kind), [.del, .add])
    }

    func testBareTextStripsGitHeadersAndStartsAtOne() {
        let model = TspDiffModel.parse("--- a/f\n+++ b/f\n a\n-b\n+c")
        XCTAssertEqual(model.hunks.count, 1)
        XCTAssertEqual(model.hunks[0].lines.map(\.text), ["a", "b", "c"])
        XCTAssertEqual(model.hunks[0].lines[2].new, 2)
    }

    func testHunksPropWinsOverTextAndSkipsNoNewlineMarker() {
        let props: [String: TspValue] = [
            "text": .string("@@ -1 +1 @@\n-zzz\n+yyy"),
            "hunks": .array([.object([
                "oldStart": .number(12), "newStart": .number(13),
                "lines": .array([.string(" def f():"), .string("-    a"), .string("\\ No newline at end of file"), .string("+    b")]),
            ])]),
        ]
        let model = TspDiffModel(props: props)
        XCTAssertEqual(model.hunks.count, 1)
        XCTAssertEqual(model.hunks[0].lines.map(\.text), ["def f():", "    a", "    b"])
        XCTAssertEqual(model.hunks[0].lines[1].old, 13)
        XCTAssertEqual(model.hunks[0].lines[2].new, 14)
    }

    // MARK: Word emphasis

    func testWordDiffMarksOnlyChangedWords() throws {
        let old = #"    print("hi")"#
        let new = #"    print("hello, world")"#
        let (a, b) = try XCTUnwrap(TspWordDiff.changes(old: old, new: new))
        let ns = new as NSString
        XCTAssertEqual(a.map { (old as NSString).substring(with: $0) }, ["hi"])
        XCTAssertEqual(b.map { ns.substring(with: $0) }, ["hello, world"], "word runs separated by whitespace/punct coalesce")
    }

    func testWordDiffSuppressedWhenBothSidesMostlyChanged() {
        XCTAssertNil(TspWordDiff.changes(old: "alpha beta", new: "gamma delta"))
        XCTAssertNil(TspWordDiff.changes(old: "   ", new: "x"))
    }

    // MARK: Highlighter

    func testLanguageResolutionPrefersLangThenPath() {
        XCTAssertEqual(TspSyntaxHighlighter.language(lang: "TSX", path: "a.py"), .javascript)
        XCTAssertEqual(TspSyntaxHighlighter.language(lang: nil, path: "crates/surface/src/kinds/diff.rs"), .rust)
        XCTAssertEqual(TspSyntaxHighlighter.language(lang: nil, path: "Dockerfile"), .bash)
        XCTAssertNil(TspSyntaxHighlighter.language(lang: "text", path: "a.rs"))
    }

    func testRustTokensClassified() {
        let text = "fn main() {\n    let s = \"hi\"; // note\n    println!(\"{}\", 42);\n}"
        let spans = TspSyntaxHighlighter.spans(for: text, language: .rust)
        let ns = text as NSString
        func kind(of token: String) -> TspSyntaxKind? {
            let r = ns.range(of: token)
            return spans.first { $0.location == r.location && $0.length == r.length }?.kind
        }
        XCTAssertEqual(kind(of: "fn"), .keyword)
        XCTAssertEqual(kind(of: "main"), .function)
        XCTAssertEqual(kind(of: "\"hi\""), .string)
        XCTAssertEqual(kind(of: "// note"), .comment)
        XCTAssertEqual(kind(of: "println!"), .macro)
        XCTAssertEqual(kind(of: "42"), .number)
    }

    func testPythonTripleQuotedStringSpansLines() {
        let text = "x = \"\"\"a\n# not comment\n\"\"\"\n# real"
        let spans = TspSyntaxHighlighter.spans(for: text, language: .python)
        let ns = text as NSString
        XCTAssertTrue(spans.contains { $0.kind == .string && $0.location == ns.range(of: "\"\"\"a").location && $0.length > 10 })
        XCTAssertTrue(spans.contains { $0.kind == .comment && $0.location == ns.range(of: "# real").location })
    }

    func testJsonKeysAreProperties() {
        let text = #"{"name": "x", "n": 1, "ok": true}"#
        let spans = TspSyntaxHighlighter.spans(for: text, language: .json)
        XCTAssertEqual(spans.filter { $0.kind == .property }.count, 3)
        XCTAssertEqual(spans.filter { $0.kind == .string }.count, 1)
    }

    // MARK: code rows

    func testNumsInsertEllipsisGapExceptBetweenAccentHits() {
        let view = TspSurfaceView(session: TspSession(role: .authoritative) { _ in })
        let plain = TspNode(id: "c", kind: "code", props: [
            "numbers": .bool(true),
            "nums": .array([.number(58), .number(59), .number(173)]),
        ], parentId: nil, version: 0, nowMs: 0)
        let (rows, digits, _) = view.codeRows(plain, lines: ["a", "b", "c"])
        XCTAssertEqual(rows.map(\.gutter), ["58", "59", "173"])
        XCTAssertEqual(digits, 3)
        XCTAssertNil(rows[1].gapBefore)
        guard case .ellipsis = rows[2].gapBefore else { return XCTFail("non-consecutive nums draw a … gap row") }

        var markedProps = plain.props
        markedProps["marks"] = .array([58, 59, 173].map { .object(["line": .number(Double($0)), "tone": .string("accent")]) })
        let marked = TspNode(id: "c", kind: "code", props: markedProps, parentId: nil, version: 0, nowMs: 0)
        let (hits, _, _) = view.codeRows(marked, lines: ["a", "b", "c"])
        XCTAssertNil(hits[2].gapBefore, "adjacent search hits do not show … between them")

        var badProps = plain.props
        badProps["nums"] = .array([.number(5), .number(4), .number(6)])
        badProps["start"] = .number(211)
        let bad = TspNode(id: "c", kind: "code", props: badProps, parentId: nil, version: 0, nowMs: 0)
        XCTAssertEqual(view.codeRows(bad, lines: ["a", "b", "c"]).rows.map(\.gutter), ["211", "212", "213"], "non-ascending nums fall back to start")
    }

    func testAccentMarksDimUnmarkedLinesAndToneMarksTint() throws {
        let view = TspSurfaceView(session: TspSession(role: .authoritative) { _ in })
        let node = TspNode(id: "c", kind: "code", props: [
            "marks": .array([
                .object(["line": .number(1)]),
                .object(["line": .number(3), "tone": .string("error")]),
            ]),
        ], parentId: nil, version: 0, nowMs: 0)
        let (rows, _, numbered) = view.codeRows(node, lines: ["hit", "other", "bad"])
        XCTAssertFalse(numbered)
        XCTAssertNotNil(rows[0].bar)
        XCTAssertNil(rows[0].tint, "accent marks draw a bar, not a tint")
        let dimmed = try XCTUnwrap(rows[1].text.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor)
        XCTAssertEqual(dimmed.alphaComponent, 0.5, accuracy: 0.01)
        XCTAssertNotNil(rows[2].tint)
    }

    // MARK: Rendering

    func testUnifiedDiffSelectableTextHoldsOnlyCode() throws {
        let view = render([#"["add","d","main",null,{"id":"d","k":"diff","p":{"mode":"unified","text":"@@ -1,2 +1,2 @@\n keep\n-old\n+new"}}]"#])
        let lines = try XCTUnwrap(all(TspCodeLinesView.self, in: view).first)
        XCTAssertEqual(lines.label.stringValue, "keep\nold\nnew", "gutters and +/− markers are drawn, not selectable text")
        XCTAssertEqual(lines.rows.map(\.marker), [" ", "\u{2212}", "+"])
        XCTAssertEqual(lines.rows.map(\.gutter), ["1", "2", "2"])
    }

    func testSplitOnlyWhenAskedAutoStaysUnified() throws {
        let split = render([#"["add","d","main",null,{"id":"d","k":"diff","p":{"mode":"split","text":"@@ -1 +1 @@\n-a\n+b"}}]"#], width: 500)
        XCTAssertTrue(try XCTUnwrap(all(TspDiffContainerView.self, in: split).first).isShowingSplit)
        let split2 = try XCTUnwrap(all(TspSplitDiffView.self, in: split).first)
        XCTAssertEqual(split2.left.label.stringValue, "a")
        XCTAssertEqual(split2.right.label.stringValue, "b")

        let wide = render([#"["add","d","main",null,{"id":"d","k":"diff","p":{"mode":"auto","text":"@@ -1 +1 @@\n-a\n+b"}}]"#], width: 1600)
        XCTAssertFalse(try XCTUnwrap(all(TspDiffContainerView.self, in: wide).first).isShowingSplit, "auto stays unified")
    }

    func testEmptyDiffSaysNoChanges() {
        let view = render([#"["add","d","main",null,{"id":"d","k":"diff","p":{"text":""}}]"#])
        XCTAssertTrue(all(NSTextField.self, in: view).contains { $0.stringValue == "No changes" })
    }

    func testCodeInToolBodyIsFlushWhileStandaloneKeepsHeaderAndCopy() {
        let standalone = render([#"["add","c","main",null,{"id":"c","k":"code","p":{"lang":"rust","text":"fn a() {}"}}]"#])
        XCTAssertEqual(all(TspCodeCopyButton.self, in: standalone).count, 1)
        XCTAssertTrue(all(NSTextField.self, in: standalone).contains { $0.stringValue == "rust" })

        let inTool = render([#"["add","t","main",null,{"id":"t","k":"tool","p":{"name":"read","title":"Read","status":"done"},"c":[{"id":"t.c","k":"code","p":{"lang":"rust","numbers":true,"text":"fn a() {}"}}]}]"#])
        XCTAssertEqual(all(TspCodeCopyButton.self, in: inTool).count, 0)
        XCTAssertFalse(all(NSTextField.self, in: inTool).contains { $0.stringValue == "rust" })
        XCTAssertEqual(all(TspCodeLinesView.self, in: inTool).first?.label.stringValue, "fn a() {}")
    }

    func testFencedCodeIsHighlightedWithTextFallbackHeader() throws {
        let view = render([#"["add","m","main",null,{"id":"m","k":"md","p":{"text":"```rust\nlet x = 1;\n```\n\n```\nplain\n```"}}]"#])
        let lines = all(TspCodeLinesView.self, in: view)
        XCTAssertEqual(lines.count, 2)
        let attr = lines[0].label.attributedStringValue
        let keyword = try XCTUnwrap(attr.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor)
        XCTAssertEqual(keyword, TspSyntaxHighlighter.keywordColor)
        XCTAssertTrue(all(NSTextField.self, in: view).contains { $0.stringValue == "text" })
    }
}
