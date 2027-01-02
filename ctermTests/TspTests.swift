import CryptoKit
import AppKit
import XCTest

final class TspTests: XCTestCase {
    // MARK: - Wire Splitting & Chunking (§2.2, §2.4)

    func testSplitTspStopsAtJsonBodyContainingEqualsAndSemicolon() {
        let raw = Data(#"f;{"a":"x=1;y"}"#.utf8)
        let msg = TspWire.split(raw)
        XCTAssertEqual(msg?.verb, "f")
        XCTAssertTrue(msg?.params.isEmpty == true)
        XCTAssertEqual(String(data: msg?.body ?? Data(), encoding: .utf8), #"{"a":"x=1;y"}"#)
    }

    func testSplitTspExtractsValidParamsAndPreservesBody() {
        let raw = Data(#"f;c=chunk-1;m=1;{"sf":"s:1"}"#.utf8)
        let msg = TspWire.split(raw)
        XCTAssertEqual(msg?.verb, "f")
        XCTAssertEqual(msg?.param("c"), "chunk-1")
        XCTAssertEqual(msg?.param("m"), "1")
        XCTAssertEqual(String(data: msg?.body ?? Data(), encoding: .utf8), #"{"sf":"s:1"}"#)
    }

    func testReassemblerHandlesSplitUtf8MultibyteAndInterruptions() {
        let reassembler = TspReassembler()
        // "Ü—😀" split right inside UTF-8 multibyte bytes (including 0x9C in Ü = C3 9C).
        let full = Data(#"{"text":"Ü—😀"}"#.utf8)
        let mid = full.count / 2
        let part1 = TspMessage(verb: "f", params: [("c", "1"), ("m", "1")], body: Data(full[..<mid]))
        let part2 = TspMessage(verb: "f", params: [("c", "1")], body: Data(full[mid...]))

        let out1 = reassembler.feed(part1)
        XCTAssertNil(out1.errorMessage)
        XCTAssertNil(out1.completeMessage)

        let out2 = reassembler.feed(part2)
        XCTAssertNil(out2.errorMessage)
        XCTAssertEqual(out2.completeMessage?.verb, "f")
        XCTAssertEqual(out2.completeMessage?.body, full)

        // Interruption drops pending chunk and emits error while still processing interrupter.
        _ = reassembler.feed(TspMessage(verb: "f", params: [("c", "2"), ("m", "1")], body: Data("abc".utf8)))
        let interrupted = reassembler.feed(TspMessage(verb: "o", params: [], body: Data("{}".utf8)))
        XCTAssertEqual(interrupted.errorMessage, "chunked f message c=2 dropped: interrupted")
        XCTAssertEqual(interrupted.completeMessage?.verb, "o")
    }

    // MARK: - Document Ops & UTF-16 Splice (§5.2)

    func testUtf16SpliceHandlesEmojiAndRejectsSplitSurrogatePair() {
        let doc = TspDocument(surfaceId: "s:1", nowMs: 1000)
        let addErrors = doc.applyFrame(ops: [
            .array([.string("add"), .string("ed"), .string("s:1"), .null, .object([
                "id": .string("ed"),
                "k": .string("editor"),
                "p": .object(["text": .string("a😀b")]),
            ])]),
        ], nowMs: 1000)
        XCTAssertTrue(addErrors.isEmpty)
        XCTAssertEqual(doc.node("ed")?.props["text"]?.stringValue, "a😀b")

        // "a" (1) + "😀" (2 UTF-16 units: indices 1,2) + "b" (1: index 3) => total 4 UTF-16 units.
        // Splitting inside the surrogate pair at offset 2 MUST fail without mutating text.
        let badStart = doc.applyFrame(ops: [
            .array([.string("splice"), .string("ed"), .number(2), .number(1), .string("X")]),
        ], nowMs: 1001)
        XCTAssertEqual(badStart.count, 1)
        XCTAssertEqual(doc.node("ed")?.props["text"]?.stringValue, "a😀b")

        // Replacing the whole emoji at UTF-16 range 1..<3 succeeds.
        let good = doc.applyFrame(ops: [
            .array([.string("splice"), .string("ed"), .number(1), .number(2), .string("OK")]),
        ], nowMs: 1002)
        XCTAssertTrue(good.isEmpty)
        XCTAssertEqual(doc.node("ed")?.props["text"]?.stringValue, "aOKb")
    }

    /// omp ≥19.5 puts a `shell` node in every bash run box; rejecting it dropped the tool and,
    /// through `before` anchors on it, the next user prompt.
    @MainActor
    func testShellKindAcceptedAndDrawnAsCommandText() throws {
        let doc = TspDocument(surfaceId: "s:1", nowMs: 1000)
        func seg(_ text: String, _ extra: [String: TspValue] = [:]) -> TspValue {
            .object(extra.merging(["text": .string(text)]) { $1 })
        }
        let rows: [TspValue] = [
            .object(["id": .string("r0"), "depth": .number(0), "segments": .array([seg("for "), seg("i"), seg(" in [1, 2]:")])]),
            .object(["id": .string("r1"), "depth": .number(1), "state": .string("fail"), "segments": .array([
                seg("print("), seg("i", ["state": .string("fail"), "node": .string("n1")]), seg(")\n"),
            ])]),
        ]
        let shell: TspValue = .object([
            "id": .string("run/input"), "k": .string("shell"),
            "p": .object(["role": .string("omp.tool.bash.command"), "lang": .string("bash"), "presentation": .object([
                "preferences": .object(["view": .string("pseudo")]), "rows": .array(rows),
            ])]),
        ])
        let errs = doc.applyFrame(ops: [
            .array([.string("add"), .string("main"), .string("s:1"), .null, .object(["id": .string("main"), "k": .string("col")])]),
            .array([.string("add"), .string("t"), .string("main"), .null, .object([
                "id": .string("t"), "k": .string("tool"),
                "c": .array([.object(["id": .string("run"), "k": .string("col"), "c": .array([shell])])]),
            ])]),
            .array([.string("add"), .string("u"), .string("main"), .string("t"), .object(["id": .string("u"), "k": .string("card")])]),
        ], nowMs: 1000)
        XCTAssertTrue(errs.isEmpty)
        XCTAssertEqual(doc.node("main")?.children, ["u", "t"])
        let node = try XCTUnwrap(doc.node("run/input"))
        let drawn = TspSurfaceView.shellCommandText(node)
        XCTAssertFalse(drawn.raw)
        XCTAssertEqual(drawn.text, "for i in [1, 2]:\n  print(× i)")
        XCTAssertEqual(TspSurfaceView.shellCodeNode(node).props["lang"]?.stringValue, "python")
    }

    func testAtomicAddValidationAndDirtySubtreeStamps() {
        let doc = TspDocument(surfaceId: "s:1", nowMs: 1000)

        // Subtree contains an invalid child kind (empty) → entire `add` must be rejected atomically.
        let errs = doc.applyFrame(ops: [
            .array([.string("add"), .string("box"), .string("s:1"), .null, .object([
                "id": .string("box"),
                "k": .string("col"),
                "c": .array([
                    .object(["id": .string("bad"), "k": .string("")]),
                ]),
            ])]),
        ], nowMs: 1000)
        XCTAssertEqual(errs.count, 1)
        XCTAssertNil(doc.node("box"))
        XCTAssertNil(doc.node("bad"))

        // Valid add + text append updates ancestor subtreeVersion.
        let ok = doc.applyFrame(ops: [
            .array([.string("add"), .string("main"), .string("s:1"), .null, .object(["id": .string("main"), "k": .string("col")])]),
            .array([.string("add"), .string("m1"), .string("main"), .null, .object(["id": .string("m1"), "k": .string("md"), "p": .object(["text": .string("hi")])])]),
        ], nowMs: 1000)
        XCTAssertTrue(ok.isEmpty)
        let beforeRootSubtree = doc.root.subtreeVersion

        _ = doc.applyFrame(ops: [
            .array([.string("text"), .string("m1"), .string("append"), .string(" there")]),
        ], nowMs: 1005)
        XCTAssertEqual(doc.node("m1")?.props["text"]?.stringValue, "hi there")
        XCTAssertGreaterThan(doc.root.subtreeVersion, beforeRootSubtree)
    }

    // MARK: - Handshake, Credit Backpressure & No-Leak Exit (§3.2, §4.4, §6.1)


    @MainActor
    func testCreditBackpressureCoalesces100FramesIntoSingleAckAndZeroLeakOnExit() throws {
        var sent: [String] = []
        let session = TspSession(role: .authoritative) { data in
            sent.append(String(decoding: data, as: UTF8.self))
        }

        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp"}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp","role":"omp.session"}"#.utf8))
        session.handleApcPayload(Data(##"t;{"sf":"s:1","dark":{"accent":"#00b4ff"}}"##.utf8)) // legacy theme ignored
        session.handleApcPayload(Data(#"f;{"sf":"s:1","s":1,"ops":[["add","main","s:1",null,{"id":"main","k":"col"}],["add","m","main",null,{"id":"m","k":"md","p":{"text":"start"}}]]}"#.utf8))

        // Flood 99 more frames without drawing.
        for s in 2...100 {
            session.handleApcPayload(Data(#"f;{"sf":"s:1","s":\#(s),"ops":[["text","m","append","."]]}"#.utf8))
        }
        // Only the hello reply should have been sent so far (zero acks before paint).
        XCTAssertEqual(sent.count, 1)

        // Single paint emits resize + exactly ONE ack covering s=100.
        session.didDrawFrame(cols: 120, cellW: 8, cellH: 16)
        let acks = sent.filter { $0.contains(#""ev":"ack""#) }
        XCTAssertEqual(acks.count, 1)
        XCTAssertTrue(acks[0].contains(#""s":100"#))

        // Clean exit (`x` + `OSC 133;A`) must emit ZERO stray bytes on subsequent events.
        let countBeforeExit = sent.count
        session.handleApcPayload(Data(#"x;{"id":"s:1","keep":true}"#.utf8))
        session.handlePromptStart()
        session.didDrawFrame(cols: 120, cellW: 8, cellH: 16)
        session.sendAction(surfaceId: "s:1", nodeId: "m", rawAction: "click")
        session.setDarkMode(false)
        XCTAssertEqual(sent.count, countBeforeExit)
        XCTAssertNil(session.activeSurface)
    }

    // MARK: - Real `omp` Recording Replay (§10)

    /// Recorded omp sessions live outside the repo; point `CTERM_OMP_FIXTURES` at their directory.
    static func ompFixturePath(_ name: String) throws -> String {
        guard let dir = ProcessInfo.processInfo.environment["CTERM_OMP_FIXTURES"] else {
            throw XCTSkip("CTERM_OMP_FIXTURES not set")
        }
        let path = (dir as NSString).appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: path) else {
            throw XCTSkip("omp fixture \(name) not present")
        }
        return path
    }

    @MainActor
    func testReplayRealOmpFixturesIntoSessionAndAppKitSurfaceView() throws {
        let existing = try ["omp-composer-idle.jsonl", "omp-chat.jsonl"].map(Self.ompFixturePath)

        _ = NSApplication.shared
        for path in existing {
            let content = try String(contentsOfFile: path, encoding: .utf8)
            var sentErrors: [String] = []
            let session = TspSession(role: .authoritative) { data in
                let s = String(decoding: data, as: UTF8.self)
                if s.contains(#""ev":"error""#) { sentErrors.append(s) }
            }
            let view = TspSurfaceView(session: session)
            view.frame = NSRect(x: 0, y: 0, width: 960, height: 640)

            var replayedFrames = 0
            for rawLine in content.split(separator: "\n") {
                guard let lineData = rawLine.data(using: .utf8),
                      let obj = try? TspValue.parseJSON(lineData),
                      obj["dir"]?.stringValue == "out",
                      let verb = obj["verb"]?.stringValue,
                      let bodyVal = obj["body"],
                      let bodyData = try? bodyVal.toJSONData() else { continue }
                var apc = Data("\(verb);".utf8)
                apc.append(bodyData)
                session.handleApcPayload(apc)
                if verb == "f" {
                    replayedFrames += 1
                    view.renderNow()
                }
            }
            XCTAssertGreaterThan(replayedFrames, 0, "Expected frames in \(path)")
            XCTAssertTrue(sentErrors.isEmpty, "Unexpected TSP errors replaying \(path): \(sentErrors)")
        }
    }

    @MainActor
    func testProportionalNonBoldAndCopyOnSelect() throws {
        _ = NSApplication.shared
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp"}"#.utf8))
        session.handleApcPayload(Data(##"f;{"sf":"s:1","s":1,"ops":[["add","main","s:1",null,{"id":"main","k":"col"}],["add","m","main",null,{"id":"m","k":"md","p":{"text":"# Heading\n\nSome **strong** copyable text"}}]]}"##.utf8))

        let view = TspSurfaceView(session: session)
        view.frame = NSRect(x: 0, y: 0, width: 800, height: 400)
        view.renderNow()

        func findSelectableLabels(in root: NSView) -> [TspSelectableLabel] {
            var out: [TspSelectableLabel] = []
            if let lbl = root as? TspSelectableLabel, lbl.isSelectable { out.append(lbl) }
            for sub in root.subviews { out.append(contentsOf: findSelectableLabels(in: sub)) }
            return out
        }

        let labels = findSelectableLabels(in: view)
        let mdLabel = try XCTUnwrap(labels.first { $0.stringValue.contains("copyable text") })

        // Verify Markdown headings are bold while body text stays non-bold, all proportional.
        let attr = mdLabel.attributedStringValue
        let fullText = attr.string as NSString
        let headingRange = fullText.range(of: "Heading")
        let bodyRange = fullText.range(of: "copyable text")
        let headingFont = try XCTUnwrap(attr.attribute(.font, at: headingRange.location, effectiveRange: nil) as? NSFont)
        let bodyFont = try XCTUnwrap(attr.attribute(.font, at: bodyRange.location, effectiveRange: nil) as? NSFont)
        XCTAssertTrue(headingFont.fontDescriptor.symbolicTraits.contains(.bold), "Expected bold heading font: \(headingFont)")
        XCTAssertFalse(bodyFont.fontDescriptor.symbolicTraits.contains(.bold), "Unexpected bold body font: \(bodyFont)")
        XCTAssertFalse(headingFont.isFixedPitch)
        XCTAssertFalse(bodyFont.isFixedPitch)
        // Verify copy-on-select writes selection to general pasteboard.
        let pb = NSPasteboard.general
        let prev = pb.string(forType: .string)
        defer {
            pb.clearContents()
            if let prev { pb.setString(prev, forType: .string) }
        }
        pb.clearContents()

        let editor = NSTextView()
        editor.string = mdLabel.stringValue
        editor.delegate = mdLabel
        let range = (mdLabel.stringValue as NSString).range(of: "copyable text")
        editor.setSelectedRange(range)
        view.handleFieldEditorSelectionChanged(editor)
        XCTAssertEqual(pb.string(forType: .string), "copyable text")
    }

    @MainActor
    func testTspOverlayDoesNotBlockSplitOrEqualizeAndNativeEditEmitsProtocolEvent() throws {
        _ = NSApplication.shared
        var events: [String] = []
        let session = TspSession(role: .authoritative) { data in
            events.append(String(decoding: data, as: UTF8.self))
        }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","undo","send"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"Fix split","role":"omp.session"}"#.utf8))
        session.handleApcPayload(Data(#"f;{"sf":"s:1","s":1,"ops":[["add","main","s:1",null,{"id":"main","k":"col"}],["add","dock","s:1",null,{"id":"dock","k":"col"}],["add","ed","dock",null,{"id":"ed","k":"col","p":{"role":"omp.editor"},"c":[{"id":"ctx","k":"meter","p":{"role":"omp.composer.context","label":"12%","total":"1M","value":0.12}},{"id":"line","k":"row","p":{"role":"omp.composer.line"},"c":[{"id":"input","k":"editor","p":{"text":"hello world","cursor":11}}]},{"id":"bar","k":"row","p":{"role":"omp.composer.bar"},"c":[{"id":"m","k":"row","p":{"role":"omp.composer.model"},"c":[{"id":"mn","k":"text","p":{"text":"Gemini 4 Neon"}}]},{"id":"ef","k":"row","p":{"role":"omp.composer.effort"},"c":[{"id":"et","k":"text","p":{"text":"high"}}]},{"id":"ex","k":"status","p":{"role":"omp.composer.extras","grow":1}},{"id":"us","k":"text","p":{"role":"omp.composer.usage","text":"$0.24"}},{"id":"sn","k":"kbd","p":{"role":"omp.composer.send","keys":["enter"]}}]}]}],["focus","input"]]}"#.utf8))

        let overlay = TspSurfaceView(session: session)
        overlay.workingDirectoryProvider = { "~/src/cterm" }
        overlay.sessionNameProvider = { "Fix split" }
        overlay.renderNow()

        // Verify PaneTree splits & equalizes cleanly with live TspSurfaceView installed.
        let left = NSView()
        let right = NSView()
        let tree = PaneTree(root: left)
        tree.installTspOverlay(overlay, for: left)
        _ = tree.split(left, with: right, axis: .sideBySide)
        let rootView = try XCTUnwrap(tree.rootViewController?.view)
        rootView.frame = NSRect(x: 0, y: 0, width: 601, height: 500)
        rootView.layoutSubtreeIfNeeded()
        tree.equalizeAllPanes()
        rootView.layoutSubtreeIfNeeded()
        XCTAssertEqual(left.frame.width, 300, accuracy: 2)
        XCTAssertEqual(right.frame.width, 300, accuracy: 2)

        // Verify native NSTextView editor emits TSP `edit` on Cmd+Backspace style deletion.
        func findEditor(_ v: NSView) -> TspEditorTextView? {
            if let tv = v as? TspEditorTextView { return tv }
            for sub in v.subviews { if let f = findEditor(sub) { return f } }
            return nil
        }
        let editor = try XCTUnwrap(findEditor(overlay))
        XCTAssertEqual(editor.string, "hello world")
        events.removeAll()
        XCTAssertTrue(editor.shouldChangeText(in: NSRange(location: 0, length: 11), replacementString: ""))
        XCTAssertTrue(events.contains { $0.contains(#""ev":"edit""#) && $0.contains(#""from":0"#) && $0.contains(#""to":11"#) && $0.contains(#""len":11"#) })
    }

    @MainActor
    func testFocusLifecycleOnStartupRebuildAndExitAndFullScreenPickerStartsAtTop() throws {
        _ = NSApplication.shared
        let session = TspSession(role: .authoritative) { _ in }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        let fakeTerminal = NSView(frame: host.bounds)
        let overlay = TspSurfaceView(session: session)
        overlay.frame = host.bounds
        host.addSubview(fakeTerminal)
        host.addSubview(overlay)
        window.contentView = host

        var terminalFocusCount = 0
        overlay.isActivePaneProvider = { true }
        overlay.onRequestTerminalFirstResponder = {
            terminalFocusCount += 1
            window.makeFirstResponder(fakeTerminal)
        }
        window.makeFirstResponder(fakeTerminal)

        // 1. Startup inline omp: frame 1 focuses native editor, frame 2 dock rebuild keeps focus on native editor.
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","undo","send"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp","role":"omp.session"}"#.utf8))
        session.handleApcPayload(Data(#"f;{"sf":"s:1","s":1,"ops":[["add","main","s:1",null,{"id":"main","k":"col"}],["add","dock","s:1",null,{"id":"dock","k":"col"}],["add","input","dock",null,{"id":"input","k":"editor","p":{"text":"","cursor":0}}],["focus","input"]]}"#.utf8))
        overlay.renderNow()
        XCTAssertTrue(window.firstResponder is TspEditorTextView, "Native editor must be focused on startup")

        // Frame 2 triggers rebuildDock — focus must NOT drop to NSWindow.
        session.handleApcPayload(Data(#"f;{"sf":"s:1","s":2,"ops":[["set","input",{"maxLines":18}]]}"#.utf8))
        overlay.renderNow()
        XCTAssertTrue(window.firstResponder is TspEditorTextView, "Dock rebuild must preserve native editor focus")

        // 2. Opening full-screen picker (`omp -r`, mode: "screen") returns focus to terminal and starts at top (y=0).
        session.handleApcPayload(Data(#"o;{"id":"s:2","mode":"screen","title":"omp","role":"omp.session"}"#.utf8))
        var itemsJson: [String] = []
        for i in 0..<40 {
            itemsJson.append(#"{"id":"sess-\#(i)","label":"Session \#(i)","detail":"Preview detail \#(i)"}"#)
        }
        let pickerFrame = #"f;{"sf":"s:2","s":1,"ops":[["add","main","s:2",null,{"id":"main","k":"col"}],["add","dock","s:2",null,{"id":"dock","k":"col"}],["add","layer","s:2",null,{"id":"layer","k":"col"}],["add","0","main",null,{"id":"0","k":"picker","p":{"title":"Resume session","size":"screen","items":[\#(itemsJson.joined(separator: ","))],"selected":"sess-0"}}]]}"#
        session.handleApcPayload(Data(pickerFrame.utf8))
        overlay.renderNow()
        XCTAssertFalse(window.firstResponder is TspEditorTextView, "Screen picker must hand focus to terminal PTY")
        XCTAssertGreaterThan(terminalFocusCount, 0)

        // Verify outer main scroll view stayed at top (y=0) and virtualized picker fills full vertical height (not capped at ~52%).
        func findFirstScroll(_ v: NSView) -> NSScrollView? {
            if let s = v as? NSScrollView { return s }
            for sub in v.subviews { if let f = findFirstScroll(sub) { return f } }
            return nil
        }
        func findPicker(_ v: NSView) -> TspPickerView? {
            if let p = v as? TspPickerView { return p }
            for sub in v.subviews { if let f = findPicker(sub) { return f } }
            return nil
        }
        let mainScroll = try XCTUnwrap(findFirstScroll(overlay))
        XCTAssertEqual(mainScroll.contentView.bounds.origin.y, 0, accuracy: 0.5)
        let pickerView = try XCTUnwrap(findPicker(overlay), "Expected virtualized TspPickerView")
        XCTAssertEqual(pickerView.frame.height, 600, accuracy: 2.0, "Full-screen picker must fill 100% of vertical pane height")

        // Verify 300-session picker reuses the exact same TspPickerView in-place across selection updates with O(1) speed.
        var manyItems: [String] = []
        for i in 0..<300 {
            manyItems.append(#"{"id":"s-\#(i)","label":"Session \#(i)","facts":{"when":"2m","size":"1.2MB","model":"gemini-4-neon"}}"#)
        }
        let bigFrame = #"f;{"sf":"s:2","s":2,"ops":[["set","0",{"items":[\#(manyItems.joined(separator: ","))],"total":300,"noun":"sessions","selected":"s-0"}]]}"#
        session.handleApcPayload(Data(bigFrame.utf8))
        overlay.renderNow()
        XCTAssertTrue(findPicker(overlay) === pickerView, "Picker view must be reused in-place without teardown")
        XCTAssertEqual(pickerView.entries.count, 300, "Virtualized picker must expose all 300 sessions without truncation")
        XCTAssertEqual(pickerView.tableView.numberOfRows, 300)
        XCTAssertEqual(pickerView.frame.height, 600, accuracy: 2.0)

        // 30 consecutive arrow-down selection updates must reuse the picker in-place cleanly.
        for i in 1...30 {
            session.handleApcPayload(Data(#"f;{"sf":"s:2","s":\#(2 + i),"ops":[["set","0",{"selected":"s-\#(i)"}]]}"#.utf8))
            overlay.renderNow()
        }
        XCTAssertTrue(findPicker(overlay) === pickerView)
        XCTAssertEqual(pickerView.frame.height, 600, accuracy: 2.0)

        // 3. Closing both surfaces restores focus to terminal view.
        terminalFocusCount = 0
        session.handleApcPayload(Data(#"x;{"id":"s:2","keep":false}"#.utf8))
        overlay.renderNow()
        XCTAssertTrue(window.firstResponder is TspEditorTextView, "Returning to inline surface restores editor focus")

        session.handleApcPayload(Data(#"x;{"id":"s:1","keep":false}"#.utf8))
        overlay.renderNow()
        XCTAssertTrue(overlay.isHidden)
        XCTAssertGreaterThan(terminalFocusCount, 0, "Exiting TSP must restore terminal first responder")
    }

    @MainActor
    func testEditorAnchoredLineAndDocumentSelectionReversesBackToCursor() throws {
        _ = NSApplication.shared
        let tv = TspEditorTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 80))
        tv.string = "hello world"

        // From end (11): select-to-start -> 0..11, then select-to-end -> collapses back to 11..11.
        tv.setSelectedRange(NSRange(location: 11, length: 0))
        tv.moveToBeginningOfLineAndModifySelection(nil)
        XCTAssertEqual(tv.selectedRange(), NSRange(location: 0, length: 11))
        tv.moveToEndOfLineAndModifySelection(nil)
        XCTAssertEqual(tv.selectedRange(), NSRange(location: 11, length: 0))

        // From start (0): select-to-end -> 0..11, then select-to-start -> collapses back to 0..0.
        tv.setSelectedRange(NSRange(location: 0, length: 0))
        tv.moveToEndOfDocumentAndModifySelection(nil)
        XCTAssertEqual(tv.selectedRange(), NSRange(location: 0, length: 11))
        tv.moveToBeginningOfDocumentAndModifySelection(nil)
        XCTAssertEqual(tv.selectedRange(), NSRange(location: 0, length: 0))

        // From middle (6): select-to-start -> 0..6, then select-to-end -> pivots around anchor to 6..11.
        tv.setSelectedRange(NSRange(location: 6, length: 0))
        tv.moveToBeginningOfLineAndModifySelection(nil)
        XCTAssertEqual(tv.selectedRange(), NSRange(location: 0, length: 6))
        tv.moveToEndOfLineAndModifySelection(nil)
        XCTAssertEqual(tv.selectedRange(), NSRange(location: 6, length: 5))

        // Cmd+Shift+Left/Right key events must select to line start/end in a real window
        // without being stolen by Pane focus menu items (which use Cmd+Option+Arrow).
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 120),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView?.addSubview(tv)
        window.makeFirstResponder(tv)
        tv.setSelectedRange(NSRange(location: 6, length: 0))

        let leftChar = String(UnicodeScalar(NSLeftArrowFunctionKey)!)
        let rightChar = String(UnicodeScalar(NSRightArrowFunctionKey)!)
        let cmdShiftLeft = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command, .shift, .numericPad, .function],
            timestamp: 100.0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: leftChar,
            charactersIgnoringModifiers: leftChar,
            isARepeat: false,
            keyCode: 0x7B
        ))
        tv.keyDown(with: cmdShiftLeft)
        XCTAssertEqual(tv.selectedRange(), NSRange(location: 0, length: 6))

        let cmdShiftRight = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command, .shift, .numericPad, .function],
            timestamp: 101.0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: rightChar,
            charactersIgnoringModifiers: rightChar,
            isARepeat: false,
            keyCode: 0x7C
        ))
        tv.keyDown(with: cmdShiftRight)
        XCTAssertEqual(tv.selectedRange(), NSRange(location: 6, length: 5))
    }

    @MainActor
    func testMarkdownListsAndNativeTablesAndSmoothDuration() throws {
        _ = NSApplication.shared
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","undo","send"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp","role":"omp.session"}"#.utf8))
        let md = "Intro:\n\n- Bullet A\n  - Nested B\n\n1. First\n2. Second\n\n| Name | Value |\n| :--- | ---: |\n| alpha | 42 |\n| beta | 99 |"
        let payload = TspValue.object([
            "sf": .string("s:1"),
            "s": .number(1),
            "ops": .array([
                .array([.string("add"), .string("main"), .string("s:1"), .null, .object(["id": .string("main"), "k": .string("col")])]),
                .array([.string("add"), .string("dock"), .string("s:1"), .null, .object(["id": .string("dock"), "k": .string("col")])]),
                .array([.string("add"), .string("m1"), .string("main"), .null, .object(["id": .string("m1"), "k": .string("md"), "p": .object(["text": .string(md)])])]),
            ]),
        ])
        let json = try String(decoding: payload.toJSONData(), as: UTF8.self)
        session.handleApcPayload(Data("f;\(json)".utf8))

        let view = TspSurfaceView(session: session)
        view.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        view.renderNow()

        func findTable(_ v: NSView) -> TspTableContainerView? {
            if let t = v as? TspTableContainerView { return t }
            for sub in v.subviews { if let f = findTable(sub) { return f } }
            return nil
        }
        let table = try XCTUnwrap(findTable(view), "Markdown pipe table must render as TspTableContainerView")
        XCTAssertEqual(table.rowCount, 3)
        XCTAssertEqual(table.columnCount, 2)
        XCTAssertEqual(
            table.tableMarkdown,
            "| Name | Value |\n| --- | ---: |\n| alpha | 42 |\n| beta | 99 |"
        )
        let menu = table.makeCopyTableMenu()
        XCTAssertEqual(menu.items.first?.title, "Copy table")

        // Headings (including `**...**` bold wrappers) and table headers must parse inline `code` backticks.
        let mdHeading = TspTextFormatter.attributedString(forMarkdown: "## Update `TspSurfaceView` and **`PaneTree`**", sans: true)
        XCTAssertFalse(mdHeading.string.contains("`"), "Markdown headings must strip backticks and format inline code")
        XCTAssertTrue(mdHeading.string.contains("TspSurfaceView"))
        XCTAssertTrue(mdHeading.string.contains("PaneTree"))
        let paneRange = (mdHeading.string as NSString).range(of: "PaneTree")
        XCTAssertNotEqual(paneRange.location, NSNotFound)
        XCTAssertEqual(mdHeading.attribute(.foregroundColor, at: paneRange.location, effectiveRange: nil) as? NSColor, TspPalette.code, "Inline code inside bold heading must get code styling")
        let tblHeader = TspTextFormatter.inlineMarkdown("Column `foo_bar`", sans: true, size: 12.5, weight: .semibold, color: .white)
        XCTAssertFalse(tblHeader.string.contains("`"), "Table headers must format inline code backticks")
        let colRange = (tblHeader.string as NSString).range(of: "foo_bar")
        XCTAssertNotEqual(colRange.location, NSNotFound)
        XCTAssertEqual(tblHeader.attribute(.foregroundColor, at: colRange.location, effectiveRange: nil) as? NSColor, TspPalette.code, "Table header inline code must get code styling")
    }

    @MainActor
    func testModelClickHitTestEmitsStatusModelAndBlurKeepsNativeEditorStable() throws {
        _ = NSApplication.shared
        var emitted: [String] = []
        let session = TspSession(role: .authoritative) { data in
            emitted.append(String(decoding: data, as: UTF8.self))
        }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","undo","send"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp","role":"omp.session"}"#.utf8))
        let frame = #"""
        f;{"sf":"s:1","s":1,"ops":[
          ["add","main","s:1",null,{"id":"main","k":"col"}],
          ["add","dock","s:1",null,{"id":"dock","k":"col"}],
          ["add","layer","s:1",null,{"id":"layer","k":"col"}],
          ["add","ed","dock",null,{"id":"ed","k":"editor","p":{"text":"Hello world","cursor":11,"placeholder":"Ask"}}],
          ["add","bar","dock",null,{"id":"bar","k":"row","p":{"role":"omp.composer.bar"},"c":[
            {"id":"bar/model","k":"row","p":{"role":"omp.composer.model","title":"Switch model","actions":{"click":"status.model"}},"c":[
              {"id":"bar/model/name","k":"text","p":{"spans":[{"t":"Gemini 4 Neon"}]}}
            ]}
          ]}],
          ["focus","ed"]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))

        let view = TspSurfaceView(session: session)
        view.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        view.renderNow()

        func findEditor(_ v: NSView) -> TspEditorTextView? {
            if let e = v as? TspEditorTextView { return e }
            for sub in v.subviews { if let f = findEditor(sub) { return f } }
            return nil
        }
        func findModelLabel(_ v: NSView) -> TspSelectableLabel? {
            if let l = v as? TspSelectableLabel, l.stringValue == "Gemini 4 Neon" { return l }
            for sub in v.subviews { if let f = findModelLabel(sub) { return f } }
            return nil
        }

        // 1. Non-selectable model label must pass hitTest through to its enclosing interactive box.
        let modelLabel = try XCTUnwrap(findModelLabel(view))
        XCTAssertNil(modelLabel.hitTest(NSPoint(x: 4, y: 4)))
        var cursor: NSView? = modelLabel.superview
        while let v = cursor, !(v is TspInteractiveBox) { cursor = v.superview }
        let interactiveParent = try XCTUnwrap(cursor as? TspInteractiveBox)
        let hit = view.hitTest(view.convert(NSPoint(x: interactiveParent.bounds.midX, y: interactiveParent.bounds.midY), from: interactiveParent))
        XCTAssertTrue(hit === interactiveParent)
        emitted.removeAll()
        let click = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ))
        interactiveParent.mouseDown(with: click)
        XCTAssertTrue(emitted.contains { $0.contains(#""act":"status.model""#) && $0.contains(#""id":"bar/model""#) }, "Expected status.model action event, got: \(emitted)")

        // 2. Blurring editor (focus -> null) keeps nativeEditorBox mounted with identical 3-line height (no fallback swap/jump).
        let editorBefore = try XCTUnwrap(findEditor(view))
        let boxBefore = try XCTUnwrap(editorBefore.enclosingScrollView?.superview)
        let heightBefore = boxBefore.frame.height
        XCTAssertEqual(heightBefore, view.nativeEditorMinHeight, accuracy: 0.5)

        session.handleApcPayload(Data(#"f;{"sf":"s:1","s":2,"ops":[["focus",null]]}"#.utf8))
        view.renderNow()

        let editorAfter = try XCTUnwrap(findEditor(view))
        let boxAfter = try XCTUnwrap(editorAfter.enclosingScrollView?.superview)
        XCTAssertTrue(editorAfter === editorBefore, "Dock editor should keep nativeEditorView mounted on blur")
        XCTAssertEqual(boxAfter.frame.height, heightBefore, accuracy: 0.5)
    }

    @MainActor
    func testComposerEditorFitsThreeLinesAutoGrowsToFiveAndScrollsPastFive() throws {
        _ = NSApplication.shared
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","undo","send"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp","role":"omp.session"}"#.utf8))
        let frame = #"""
        f;{"sf":"s:1","s":1,"ops":[
          ["add","main","s:1",null,{"id":"main","k":"col"}],
          ["add","dock","s:1",null,{"id":"dock","k":"col"}],
          ["add","layer","s:1",null,{"id":"layer","k":"col"}],
          ["add","ed","dock",null,{"id":"ed","k":"editor","p":{"text":"","cursor":0,"placeholder":"Ask"}}],
          ["focus","ed"]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))

        let view = TspSurfaceView(session: session)
        view.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        view.renderNow()
        view.layoutSubtreeIfNeeded()

        var seq = 1
        func setEditorText(_ text: String) {
            seq += 1
            let encoded = try! String(data: JSONSerialization.data(withJSONObject: text, options: .fragmentsAllowed), encoding: .utf8)!
            let payload = #"f;{"sf":"s:1","s":\#(seq),"ops":[["set","ed",{"text":\#(encoded),"cursor":\#(text.utf16.count)}]]}"#
            session.handleApcPayload(Data(payload.utf8))
            view.renderNow()
            view.layoutSubtreeIfNeeded()
        }

        func usedContentHeight() -> CGFloat {
            guard let lm = view.nativeEditorView.layoutManager,
                  let tc = view.nativeEditorView.textContainer else { return 0 }
            lm.ensureLayout(for: tc)
            return lm.usedRect(for: tc).height + view.nativeEditorView.textContainerInset.height * 2
        }

        let h0 = view.nativeEditorBox.frame.height

        setEditorText("line 1")
        let h1 = view.nativeEditorBox.frame.height
        XCTAssertEqual(h1, h0, accuracy: 0.5, "1 line should keep default 3-line height")
        XCTAssertLessThanOrEqual(usedContentHeight(), h1 + 0.5)

        setEditorText("line 1\nline 2")
        let h2 = view.nativeEditorBox.frame.height
        XCTAssertEqual(h2, h0, accuracy: 0.5, "2 lines should keep default 3-line height")
        XCTAssertLessThanOrEqual(usedContentHeight(), h2 + 0.5)

        setEditorText("line 1\nline 2\nline 3")
        let h3 = view.nativeEditorBox.frame.height
        let used3 = usedContentHeight()
        XCTAssertEqual(h3, h0, accuracy: 0.5, "3 lines must fit inside the default 3-line height without growing (h0=\(h0), h3=\(h3), used3=\(used3))")
        XCTAssertLessThanOrEqual(used3, h3 + 0.5, "3 lines must fit without scrolling (used3=\(used3), h3=\(h3))")
        XCTAssertEqual(view.nativeEditorScroll.contentView.bounds.origin.y, 0, accuracy: 0.5)

        // Trailing newline creating an empty 3rd line must also fit without growing or scrolling.
        setEditorText("line 1\nline 2\n")
        XCTAssertEqual(view.nativeEditorBox.frame.height, h0, accuracy: 0.5)
        XCTAssertLessThanOrEqual(usedContentHeight(), view.nativeEditorBox.frame.height + 0.5)

        setEditorText("line 1\nline 2\nline 3\nline 4")
        let h4 = view.nativeEditorBox.frame.height
        let used4 = usedContentHeight()
        XCTAssertGreaterThan(h4, h3 + 10, "4 lines should auto-grow above 3-line height (h3=\(h3), h4=\(h4))")
        XCTAssertLessThanOrEqual(used4, h4 + 0.5, "4 lines must fit without scrolling (used4=\(used4), h4=\(h4))")
        XCTAssertEqual(view.nativeEditorScroll.contentView.bounds.origin.y, 0, accuracy: 0.5)

        setEditorText("line 1\nline 2\nline 3\nline 4\nline 5")
        let h5 = view.nativeEditorBox.frame.height
        let used5 = usedContentHeight()
        XCTAssertGreaterThan(h5, h4 + 10, "5 lines should auto-grow above 4-line height (h4=\(h4), h5=\(h5))")
        XCTAssertLessThanOrEqual(used5, h5 + 0.5, "5 lines must fit without scrolling (used5=\(used5), h5=\(h5))")
        XCTAssertEqual(view.nativeEditorScroll.contentView.bounds.origin.y, 0, accuracy: 0.5)

        setEditorText("line 1\nline 2\nline 3\nline 4\nline 5\nline 6")
        let h6 = view.nativeEditorBox.frame.height
        let used6 = usedContentHeight()
        XCTAssertEqual(h6, h5, accuracy: 0.5, "6 lines must stay capped at 5-line height (h5=\(h5), h6=\(h6), used6=\(used6))")
        XCTAssertGreaterThan(used6, h6 + 1, "6 lines must exceed 5-line viewport and scroll (used6=\(used6), h6=\(h6))")

        // Shrinking back to 3 lines returns to default height with scroll reset to top.
        setEditorText("line 1\nline 2\nline 3")
        XCTAssertEqual(view.nativeEditorBox.frame.height, h0, accuracy: 0.5)
        XCTAssertEqual(view.nativeEditorScroll.contentView.bounds.origin.y, 0, accuracy: 0.5)
        XCTAssertLessThanOrEqual(view.nativeEditorView.frame.height, view.nativeEditorScroll.contentSize.height + 0.5)

        // Local typing via didChangeText() follows the exact same 3 -> 5 -> scroll rules.
        setEditorText("")
        view.nativeEditorView.insertText("a\nb\nc", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(view.nativeEditorBox.frame.height, h0, accuracy: 0.5)
        XCTAssertEqual(view.nativeEditorScroll.contentView.bounds.origin.y, 0, accuracy: 0.5)

        view.nativeEditorView.insertText("\nd", replacementRange: NSRange(location: (view.nativeEditorView.string as NSString).length, length: 0))
        XCTAssertEqual(view.nativeEditorBox.frame.height, h4, accuracy: 0.5)
        XCTAssertEqual(view.nativeEditorScroll.contentView.bounds.origin.y, 0, accuracy: 0.5)

        view.nativeEditorView.insertText("\ne", replacementRange: NSRange(location: (view.nativeEditorView.string as NSString).length, length: 0))
        XCTAssertEqual(view.nativeEditorBox.frame.height, h5, accuracy: 0.5)
        XCTAssertEqual(view.nativeEditorScroll.contentView.bounds.origin.y, 0, accuracy: 0.5)

        view.nativeEditorView.insertText("\nf", replacementRange: NSRange(location: (view.nativeEditorView.string as NSString).length, length: 0))
        XCTAssertEqual(view.nativeEditorBox.frame.height, h5, accuracy: 0.5)
        XCTAssertGreaterThan(view.nativeEditorView.frame.height, view.nativeEditorScroll.contentSize.height + 1)
    }

    @MainActor
    func testComposerFooterStacksTitleOnNarrowWidthAndExposesTooltips() throws {
        _ = NSApplication.shared
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","undo","send"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp","role":"omp.session"}"#.utf8))
        let frame = #"""
        f;{"sf":"s:1","s":1,"ops":[
          ["add","main","s:1",null,{"id":"main","k":"col"}],
          ["add","dock","s:1",null,{"id":"dock","k":"col"}],
          ["add","layer","s:1",null,{"id":"layer","k":"col"}],
          ["add","line","dock",null,{"id":"line","k":"row","p":{"role":"omp.composer.line"},"c":[
            {"id":"line/mode","k":"row","p":{"role":"omp.composer.mode","title":"Shake to <64k on send","actions":{"click":"compaction.cancel"}},"c":[
              {"id":"line/mode/lbl","k":"text","p":{"spans":[{"s":"accent strong","t":"Shake <64k"}]}}
            ]},
            {"id":"line/input","k":"editor","p":{"text":"","cursor":0,"placeholder":"Ask"}}
          ]}],
          ["add","ctx","dock",null,{"id":"ctx","k":"meter","p":{"role":"omp.composer.context","label":"42%","total":"200K","value":0.42}}],
          ["add","bar","dock",null,{"id":"bar","k":"row","p":{"role":"omp.composer.bar"},"c":[
            {"id":"bar/model","k":"row","p":{"role":"omp.composer.model"},"c":[
              {"id":"bar/model/name","k":"text","p":{"spans":[{"t":"Gemini 4 Neon"}]}}
            ]},
            {"id":"bar/effort","k":"row","p":{"role":"omp.composer.effort"},"c":[
              {"id":"bar/effort/level","k":"text","p":{"text":"high"}}
            ]},
            {"id":"bar/extras","k":"status","p":{"role":"omp.composer.extras"},"c":[
              {"id":"bar/extras/git","k":"seg","p":{"icon":"branch","spans":[{"t":"feature/very-long-branch-name"}]}}
            ]},
            {"id":"bar/usage","k":"text","p":{"role":"omp.composer.usage","text":"$1.23"}}
          ]}]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))

        let view = TspSurfaceView(session: session)
        view.workingDirectoryProvider = { "~/src/very/deep/nested/project/directory" }
        view.sessionNameProvider = { "A very long session title that would crowd the footer" }
        view.frame = NSRect(x: 0, y: 0, width: 1000, height: 600)
        view.renderNow()
        view.layoutSubtreeIfNeeded()

        func findLabel(_ text: String, in root: NSView) -> TspSelectableLabel? {
            if let l = root as? TspSelectableLabel, l.stringValue == text { return l }
            for sub in root.subviews { if let f = findLabel(text, in: sub) { return f } }
            return nil
        }
        func findEditor(_ root: NSView) -> TspEditorTextView? {
            if let e = root as? TspEditorTextView { return e }
            for sub in root.subviews { if let f = findEditor(sub) { return f } }
            return nil
        }

        let titleLbl = try XCTUnwrap(findLabel("A very long session title that would crowd the footer", in: view))
        let shakeLbl = try XCTUnwrap(findLabel("Shake <64k", in: view))
        let dirLbl = try XCTUnwrap(findLabel("~/src/very/deep/nested/project/directory", in: view))
        let branchLbl = try XCTUnwrap(findLabel("feature/very-long-branch-name", in: view))
        let editor = try XCTUnwrap(findEditor(view))

        let titleRect = view.convert(titleLbl.bounds, from: titleLbl)
        let shakeRect = view.convert(shakeLbl.bounds, from: shakeLbl)
        let editorRect = view.convert(editor.bounds, from: editor)
        let dirRect = view.convert(dirLbl.bounds, from: dirLbl)

        XCTAssertGreaterThan(titleRect.minY, editorRect.maxY - 1, "Expected session title above text box")
        XCTAssertEqual(titleRect.midY, shakeRect.midY, accuracy: 4, "Expected Shake badge on same line as session title")
        XCTAssertGreaterThan(shakeRect.minX, titleRect.maxX, "Expected Shake badge right of session title")
        XCTAssertGreaterThan(shakeRect.maxX, editorRect.maxX - 30, "Expected Shake badge aligned to far right")
        XCTAssertGreaterThan(editorRect.minY, dirRect.maxY - 1, "Expected footer dir row below text box")
        XCTAssertGreaterThan(editorRect.width, 900)
        XCTAssertEqual(titleLbl.toolTip, "A very long session title that would crowd the footer")
        XCTAssertEqual(dirLbl.toolTip, "~/src/very/deep/nested/project/directory (click to copy)")
        XCTAssertEqual(branchLbl.toolTip, "feature/very-long-branch-name (click to copy)")
        XCTAssertEqual(dirLbl.lineBreakMode, .byTruncatingMiddle)
        func findBarRow(_ root: NSView) -> TspComposerBarRow? {
            if let r = root as? TspComposerBarRow { return r }
            for sub in root.subviews { if let f = findBarRow(sub) { return f } }
            return nil
        }
        let wideModel = try XCTUnwrap(findLabel("Gemini 4 Neon", in: view))
        let wideEffort = try XCTUnwrap(findLabel("high", in: view))
        let wideCtx = try XCTUnwrap(findLabel("42% / 200K", in: view))
        let wideBar = try XCTUnwrap(findBarRow(view))
        let wideModelRect = view.convert(wideModel.bounds, from: wideModel)
        let wideEffortRect = view.convert(wideEffort.bounds, from: wideEffort)
        // Effort sits right after model name (5pt alignment-rect gap, no dot separator).
        XCTAssertEqual(wideBar.customSpacing(after: try XCTUnwrap(wideBar.modelView)), 5, accuracy: 0.5)
        XCTAssertLessThan(wideEffortRect.minX - wideModelRect.maxX, 8)
        XCTAssertEqual(wideBar.spacing, 5, accuracy: 0.5)
        XCTAssertFalse(wideCtx.isHidden)
        XCTAssertEqual(branchLbl.lineBreakMode, .byTruncatingTail)

        // On tight widths: spacing tightens (5 -> 4), context hides completely, and directory + branch shrink together equally.
        view.frame = NSRect(x: 0, y: 0, width: 380, height: 400)
        view.renderNow()
        view.layoutSubtreeIfNeeded()
        let tightDir = try XCTUnwrap(findLabel("~/src/very/deep/nested/project/directory", in: view))
        let tightBranch = try XCTUnwrap(findLabel("feature/very-long-branch-name", in: view))
        let tightBar = try XCTUnwrap(findBarRow(view))
        XCTAssertEqual(tightBar.spacing, 4, accuracy: 0.5, "Expected tight spacing when bar is constrained")
        XCTAssertEqual(tightBar.contextView?.isHidden, true, "Expected context to hide completely when not enough space")
        XCTAssertGreaterThan(tightDir.frame.width, 40, "Directory must not collapse to near-zero while branch stays wide")
        XCTAssertEqual(tightDir.frame.width, tightBranch.frame.width, accuracy: 2.0, "Directory and branch should shrink together equally when constrained")
    }

    @MainActor
    func testBmpPrivateUseIconsFallBackToBundledOrInstalledNerdFont() throws {
        func resolved(_ s: String, _ font: NSFont) -> String {
            CTFontCopyPostScriptName(CTFontCreateForString(font as CTFont, s as CFString, CFRange(location: 0, length: (s as NSString).length))) as String
        }
        // Trigger bundled font registration (Geist + SymbolsNerdFontMono).
        let light = TspPalette.bodyFont(size: 12, weight: .light)
        let medium = TspPalette.bodyFont(size: 12, weight: .medium)
        let heading = TspPalette.headingFont(size: 14)
        let mono = TspPalette.monoFont(size: 12)

        XCTAssertEqual(light.fontName, "Geist-Light", "bundled Geist-Light should be active")
        XCTAssertEqual(medium.fontName, "Geist-Medium", "bundled Geist-Medium should be active")
        XCTAssertEqual(heading.fontName, "Geist-SemiBold", "bundled Geist-SemiBold should be active")

        let nerd = resolved("\u{F062C}", medium)
        XCTAssertNotEqual(nerd, "LastResort", "Plane-15 Nerd Font icon must resolve via bundled or installed Nerd Font")
        XCTAssertEqual(resolved("\u{F418}", NSFont.systemFont(ofSize: 13)), "LastResort", "premise: BMP PUA skips user fonts")
        XCTAssertEqual(resolved("\u{F418}", medium), nerd, "omp's U+F418 branch glyph must not draw tofu")
        XCTAssertEqual(resolved("\u{F418}", heading), nerd, "headingFont must cascade to Nerd Font")
        XCTAssertEqual(resolved("\u{F418}", mono), nerd, "monoFont must cascade to Nerd Font")
        XCTAssertEqual(resolved("\u{F418}", TspPalette.withNerdFallback(NSFont.systemFont(ofSize: 12, weight: .medium))), nerd)
        XCTAssertNotEqual(
            TspPalette.withNerdFallback(NSFont.systemFont(ofSize: 12, weight: .regular)).fontDescriptor,
            TspPalette.withNerdFallback(NSFont.systemFont(ofSize: 12, weight: .medium)).fontDescriptor,
            "cache must keep weights apart"
        )
    }

    @MainActor
    func testGitStatusCountsRenderAsInertIconsBesideBranchChip() throws {
        _ = NSApplication.shared
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","undo","send"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp","role":"omp.session"}"#.utf8))
        let frame = #"""
        f;{"sf":"s:1","s":1,"ops":[
          ["add","main","s:1",null,{"id":"main","k":"col"}],
          ["add","dock","s:1",null,{"id":"dock","k":"col"}],
          ["add","line","dock",null,{"id":"line","k":"row","p":{"role":"omp.composer.line"},"c":[
            {"id":"line/input","k":"editor","p":{"text":"","cursor":0,"placeholder":"Ask"}}
          ]}],
          ["add","bar","dock",null,{"id":"bar","k":"row","p":{"role":"omp.composer.bar"},"c":[
            {"id":"bar/extras","k":"status","p":{"role":"omp.composer.extras"},"c":[
              {"id":"bar/extras/git","k":"seg","p":{"icon":"branch","actions":{"click":"status.git"},"spans":[
                {"s":"statusLineGitDirty","t":"main"},{"s":"statusLineDirty","t":" *2"},{"s":"statusLineUntracked","t":" ?12"}
              ]}}
            ]}
          ]}]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))

        let view = TspSurfaceView(session: session)
        view.workingDirectoryProvider = { "~/src/cterm" }
        view.frame = NSRect(x: 0, y: 0, width: 1000, height: 600)
        view.renderNow()
        view.layoutSubtreeIfNeeded()

        func labels(in root: NSView) -> [TspSelectableLabel] {
            if let label = root as? TspSelectableLabel { return [label] }
            return root.subviews.flatMap(labels(in:))
        }
        func enclosingBox(_ v: NSView) -> TspInteractiveBox? {
            var cur: NSView? = v
            while let c = cur, c !== view {
                if let box = c as? TspInteractiveBox { return box }
                cur = c.superview
            }
            return nil
        }
        func hit(_ v: NSView) -> NSView? {
            view.hitTest(view.convert(NSPoint(x: v.bounds.midX, y: v.bounds.midY), from: v))
        }

        let all = labels(in: view)
        let branch = try XCTUnwrap(all.first { $0.stringValue == "main" })
        XCTAssertEqual(branch.toolTip, "main (click to copy)")
        let branchHit = try XCTUnwrap(hit(branch))
        XCTAssertNotNil(enclosingBox(branchHit)?.onClick, "Branch name must be the copy target")

        let modified = try XCTUnwrap(all.first { $0.stringValue == "*2" })
        let untracked = try XCTUnwrap(all.first { $0.stringValue == "?12" })
        XCTAssertEqual(modified.superview?.toolTip, "2 modified, 12 untracked")
        for count in [modified, untracked] {
            XCTAssertGreaterThan(view.convert(count.bounds, from: count).minX, view.convert(branch.bounds, from: branch).maxX)
            let color = (count.attributedStringValue.length > 0
                ? count.attributedStringValue.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
                : nil) ?? count.textColor
            XCTAssertEqual(color, TspPalette.footerFg, "Git count '\(count.stringValue)' must use footerFg")
            let countHit = try XCTUnwrap(hit(count))
            XCTAssertNil(enclosingBox(countHit), "Git counts must not be clickable (no copy, no status.git action)")
        }
    }

    @MainActor
    func testPullRequestLinkParsingResolutionAndClickableFooterChip() throws {
        _ = NSApplication.shared

        let parsed1 = TspGitPrHelper.parseSessionAndPr(from: "Fix auth · #1245")
        XCTAssertEqual(parsed1.sessionName, "Fix auth")
        XCTAssertEqual(parsed1.prNumber, 1245)

        let parsed2 = TspGitPrHelper.parseSessionAndPr(from: "π · #42")
        XCTAssertEqual(parsed2.sessionName, "")
        XCTAssertEqual(parsed2.prNumber, 42)

        let parsed3 = TspGitPrHelper.parseSessionAndPr(from: "· #99")
        XCTAssertEqual(parsed3.sessionName, "")
        XCTAssertEqual(parsed3.prNumber, 99)

        let parsedOmp = TspGitPrHelper.parseSessionAndPr(from: "omp · #1245")
        XCTAssertEqual(parsedOmp.sessionName, "")
        XCTAssertEqual(parsedOmp.prNumber, 1245)

        let parsedBare = TspGitPrHelper.parseSessionAndPr(from: "#1245")
        XCTAssertEqual(parsedBare.sessionName, "")
        XCTAssertEqual(parsedBare.prNumber, 1245)

        let parsedNone = TspGitPrHelper.parseSessionAndPr(from: "Fix #1245 regression")
        XCTAssertEqual(parsedNone.sessionName, "Fix #1245 regression")
        XCTAssertNil(parsedNone.prNumber)

        XCTAssertEqual(
            TspGitPrHelper.pullRequestURL(prNumber: 1245, remoteURL: "git@github.com:cmlad/cterm.git")?.absoluteString,
            "https://github.com/cmlad/cterm/pull/1245"
        )
        XCTAssertEqual(
            TspGitPrHelper.pullRequestURL(prNumber: 1245, remoteURL: "https://github.com/cmlad/cterm.git")?.absoluteString,
            "https://github.com/cmlad/cterm/pull/1245"
        )
        XCTAssertEqual(
            TspGitPrHelper.pullRequestURL(prNumber: 77, remoteURL: "git@gitlab.com:team/sub/repo.git")?.absoluteString,
            "https://gitlab.com/team/sub/repo/-/merge_requests/77"
        )
        XCTAssertEqual(
            TspGitPrHelper.pullRequestURL(prNumber: 12, remoteURL: "https://bitbucket.org/team/repo.git")?.absoluteString,
            "https://bitbucket.org/team/repo/pull-requests/12"
        )

        let tmpRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }
        let repoDotGit = tmpRoot.appendingPathComponent("repo/.git", isDirectory: true)
        let nestedSubdir = tmpRoot.appendingPathComponent("repo/a/b", isDirectory: true)
        let wtGitDir = repoDotGit.appendingPathComponent("worktrees/wt1", isDirectory: true)
        let wtDir = tmpRoot.appendingPathComponent("wt1/sub", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedSubdir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: wtGitDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: wtDir, withIntermediateDirectories: true)
        try "[remote \"origin\"]\n\turl = git@github.com:cmlad/cterm.git\n".write(
            to: repoDotGit.appendingPathComponent("config"),
            atomically: true,
            encoding: .utf8
        )
        try "../..\n".write(to: wtGitDir.appendingPathComponent("commondir"), atomically: true, encoding: .utf8)
        try "gitdir: \(wtGitDir.path)\n".write(
            to: tmpRoot.appendingPathComponent("wt1/.git"),
            atomically: true,
            encoding: .utf8
        )
        XCTAssertEqual(
            TspGitPrHelper.resolvePullRequestURL(prNumber: 1245, workingDirectory: nestedSubdir.path)?.absoluteString,
            "https://github.com/cmlad/cterm/pull/1245"
        )
        XCTAssertEqual(
            TspGitPrHelper.resolvePullRequestURL(prNumber: 1245, workingDirectory: wtDir.path)?.absoluteString,
            "https://github.com/cmlad/cterm/pull/1245"
        )

        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","undo","send"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp","role":"omp.session"}"#.utf8))
        let frame = #"""
        f;{"sf":"s:1","s":1,"ops":[
          ["add","main","s:1",null,{"id":"main","k":"col"}],
          ["add","dock","s:1",null,{"id":"dock","k":"col"}],
          ["add","layer","s:1",null,{"id":"layer","k":"col"}],
          ["add","line","dock",null,{"id":"line","k":"row","p":{"role":"omp.composer.line"},"c":[
            {"id":"ed","k":"editor","p":{"text":"","cursor":0}}
          ]}],
          ["add","bar","dock",null,{"id":"bar","k":"row","p":{"role":"omp.composer.bar"},"c":[
            {"id":"bar/extras","k":"status","p":{"role":"omp.composer.extras"},"c":[
              {"id":"bar/extras/git","k":"seg","p":{"icon":"branch","spans":[{"t":"feature/pr-link"}]}}
            ]}
          ]}]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))
        let view = TspSurfaceView(session: session)
        view.workingDirectoryProvider = { "~/src/cterm" }
        view.rawWorkingDirectoryProvider = { nestedSubdir.path }
        view.sessionNameProvider = { "Polish PR footer · #1245" }
        var openedURLs: [URL] = []
        view.onOpenURL = { openedURLs.append($0) }
        view.frame = NSRect(x: 0, y: 0, width: 1000, height: 600)
        view.renderNow()
        view.layoutSubtreeIfNeeded()

        func findLabel(_ text: String, in root: NSView) -> TspSelectableLabel? {
            if let l = root as? TspSelectableLabel, l.stringValue == text { return l }
            for sub in root.subviews { if let f = findLabel(text, in: sub) { return f } }
            return nil
        }
        let titleLbl = try XCTUnwrap(findLabel("Polish PR footer", in: view))
        XCTAssertNil(findLabel("Polish PR footer · #1245", in: view))
        let prLbl = try XCTUnwrap(findLabel("PR #1245", in: view))
        XCTAssertEqual(prLbl.toolTip, "https://github.com/cmlad/cterm/pull/1245")
        XCTAssertEqual(titleLbl.toolTip, "Polish PR footer")

        let prBox = try XCTUnwrap(prLbl.superview)
        let click = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ))
        prBox.mouseDown(with: click)
        XCTAssertEqual(openedURLs.map(\.absoluteString), ["https://github.com/cmlad/cterm/pull/1245"])
    }

    @MainActor
    func testInlineSvgRenderingHorizontalRuleAndIntrawordUnderscore() throws {
        _ = NSApplication.shared
        let svg = #"""
        <svg xmlns="http://www.w3.org/2000/svg" width="720" height="164" viewBox="0 0 720 164">
          <line x1="221.2" y1="0" x2="221.2" y2="120" stroke="var(--border)" stroke-width="1"/>
          <rect x="221.2" y="6" width="317.4" height="18" rx="3" fill="var(--c1)"/>
          <text x="12" y="19.6" fill="var(--fg)">job_utilization_10m.sql</text>
        </svg>
        """#
        let md = "Audited `margin_transparency` and every margin_transparency_reprice incremental.\n\n---\n\n```svg\n\(svg)\n```"
        let blocks = TspTextFormatter.parseMarkdownBlocks(md)
        XCTAssertEqual(blocks.count, 3)
        if case .rule = blocks[1] {} else { XCTFail("Expected .rule block for ---, got \(blocks)") }

        // Intraword underscores must not italicize `margin_transparency_reprice`.
        let proseAttr = TspTextFormatter.attributedString(forMarkdown: "every margin_transparency_reprice incremental", sans: true)
        XCTAssertEqual(proseAttr.string, "every margin_transparency_reprice incremental")

        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp"}"#.utf8))
        let payload = TspValue.object([
            "sf": .string("s:1"),
            "s": .number(1),
            "ops": .array([
                .array([.string("add"), .string("main"), .string("s:1"), .null, .object(["id": .string("main"), "k": .string("col")])]),
                .array([.string("add"), .string("sp1"), .string("main"), .null, .object(["id": .string("sp1"), "k": .string("spacer"), "p": .object(["size": .string("lg")])])]),
                .array([.string("add"), .string("m1"), .string("main"), .null, .object(["id": .string("m1"), "k": .string("md"), "p": .object(["text": .string(md)])])]),
            ]),
        ])
        let json = try String(decoding: payload.toJSONData(), as: UTF8.self)
        session.handleApcPayload(Data("f;\(json)".utf8))

        let view = TspSurfaceView(session: session)
        view.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        view.renderNow()

        func findSvg(_ v: NSView) -> TspSvgContainerView? {
            if let s = v as? TspSvgContainerView { return s }
            for sub in v.subviews { if let f = findSvg(sub) { return f } }
            return nil
        }
        let svgView = try XCTUnwrap(findSvg(view), "```svg block must render natively as TspSvgContainerView")
        XCTAssertEqual(svgView.intrinsicSvgSize.width, 720, accuracy: 0.5)
        XCTAssertEqual(svgView.intrinsicSvgSize.height, 164, accuracy: 0.5)
        let menuTitles = svgView.makeCopySvgMenu().items.map(\.title)
        XCTAssertEqual(menuTitles, ["Copy", "Copy SVG"])

        // Right-clicking directly over the child imageView must hit TspSvgContainerView so menu(for:) triggers.
        view.layoutSubtreeIfNeeded()
        let hitTarget = svgView.hitTest(NSPoint(x: svgView.frame.midX, y: svgView.frame.midY))
        XCTAssertTrue(hitTarget === svgView, "Hit test over SVG image must return TspSvgContainerView")

        // Copying to pasteboard must produce valid PNG and TIFF image data pasteable into other apps.
        let testPb = NSPasteboard.withUniqueName()
        defer { testPb.releaseGlobally() }
        XCTAssertTrue(svgView.copyImage(to: testPb))
        let pngData = try XCTUnwrap(testPb.data(forType: .png))
        XCTAssertEqual(Array(pngData.prefix(4)), [0x89, 0x50, 0x4E, 0x47], "Copied image must be valid PNG")
        let tiffData = try XCTUnwrap(testPb.data(forType: .tiff))
        let decoded = try XCTUnwrap(NSImage(data: tiffData))
        XCTAssertTrue(decoded.isValid)
        XCTAssertGreaterThan(decoded.size.width, 720)
        XCTAssertGreaterThan(decoded.size.height, 164)
    }

    /// A transcript whose prompt carries a 640x300 PNG blob image (`omp.user.images`) and whose
    /// composer holds the same image as an `omp.composer.chip` thumbnail.
    @MainActor
    static func makeImageAttachmentSession() throws -> TspSession {
        let size = NSSize(width: 640, height: 300)
        let image = NSImage(size: size, flipped: false) { rect in
            NSColor.systemTeal.setFill()
            rect.fill()
            NSColor.systemOrange.setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 220, dy: 60)).fill()
            return true
        }
        let tiff = try XCTUnwrap(image.tiffRepresentation)
        let png = try XCTUnwrap(NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]))
        let blobID = SHA256.hash(data: png).map { String(format: "%02x", $0) }.joined()
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","blobs"]}"#.utf8))
        session.handleApcPayload(Data("b;mime=image/png;\(png.base64EncodedString())".utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:img","mode":"inline","title":"Images"}"#.utf8))
        session.handleApcPayload(Data(#"""
        f;{"sf":"s:img","s":1,"ops":[
          ["add","main","s:img",null,{"id":"main","k":"col","c":[
            {"id":"u1","k":"card","p":{"role":"omp.user","tone":"user"},"c":[
              {"id":"u1/imgs","k":"row","p":{"role":"omp.user.images"},"c":[
                {"id":"u1/img","k":"image","p":{"blob":"\#(blobID)","w":640,"h":300,"alt":"#1"}}
              ]},
              {"id":"u1/m","k":"md","p":{"text":"What is in this picture?"}}
            ]}
          ]}],
          ["add","dock","s:img",null,{"id":"dock","k":"col","c":[
            {"id":"ed","k":"col","p":{"role":"omp.editor"},"c":[
              {"id":"chips","k":"row","p":{"role":"omp.composer.chips","gap":"sm"},"c":[
                {"id":"chip1","k":"card","p":{"role":"omp.composer.chip","head":[{"t":"#1","s":"strong"}]},"c":[
                  {"id":"chip1/img","k":"image","p":{"blob":"\#(blobID)","w":640,"h":300,"alt":"#1"}},
                  {"id":"chip1/dim","k":"text","p":{"text":"640x300"}}
                ]}
              ]},
              {"id":"line","k":"row","p":{"role":"omp.composer.line"},"c":[
                {"id":"input","k":"editor","p":{"text":"","cursor":0}}
              ]}
            ]}
          ]}],
          ["focus","input"]
        ]}
        """#.utf8))
        return session
    }

    /// Clicking the prompt image or the composer chip thumbnail (on the picture itself) opens the
    /// image enlarged over the surface; a click closes it again.
    @MainActor
    func testClickingPromptImageAndComposerThumbnailOpensLightbox() throws {
        _ = NSApplication.shared
        let session = try Self.makeImageAttachmentSession()
        let view = TspSurfaceView(session: session)
        view.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        view.renderNow()
        view.layoutSubtreeIfNeeded()

        func descendants(_ root: NSView) -> [NSView] {
            root.subviews + root.subviews.flatMap(descendants)
        }
        let boxes = descendants(view).compactMap { $0 as? TspInteractiveBox }
            .filter { box in descendants(box).contains { ($0 as? NSImageView)?.image?.isValid == true } && box.onClick != nil }
        XCTAssertEqual(boxes.count, 2, "Expected the prompt image and the composer chip thumbnail to be clickable")
        let click = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
        for box in boxes {
            let picture = try XCTUnwrap(descendants(box).compactMap { $0 as? NSImageView }.first)
            let center = box.convert(NSPoint(x: box.bounds.midX, y: box.bounds.midY), to: box.superview)
            XCTAssertTrue(box.hitTest(center) === box, "A click on the picture must reach its box")

            box.mouseDown(with: click)
            let viewer = try XCTUnwrap(view.imageViewer, "Click did not open the lightbox")
            XCTAssertTrue(viewer.superview === view)
            XCTAssertTrue(viewer.image === picture.image)
            view.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(viewer.imageFrame.width, box.bounds.width, "Lightbox must show the image larger")

            viewer.mouseDown(with: click)
            XCTAssertNil(view.imageViewer)
            XCTAssertNil(viewer.superview)
        }
    }

    @MainActor
    func testBlobUploadQueryComposerChipAndInlinePromptImage() throws {
        _ = NSApplication.shared
        var replies: [String] = []
        let session = TspSession(role: .authoritative) { data in
            replies.append(String(decoding: data, as: UTF8.self))
        }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","undo","send"]}"#.utf8))

        // Replay real omp-composer-attachments.jsonl fixture (contains verb `b` PNG blob, `omp.composer.chip`, and `omp.user.images`).
        let fixturePath = try Self.ompFixturePath("omp-composer-attachments.jsonl")
        let fixture = try String(contentsOfFile: fixturePath, encoding: .utf8)
        let blobId = "340eed7b8c53cdee8d582a887fab10a8eacbf1f27f892e1392451df99ffd1c65"
        for line in fixture.split(separator: "\n") {
            guard let raw = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
                  (obj["dir"] as? String) == "out",
                  let verb = obj["verb"] as? String else { continue }
            if verb == "b", let b64 = obj["body"] as? String {
                session.handleApcPayload(Data("b;mime=image/png;\(b64)".utf8))
            } else if let bodyObj = obj["body"],
                      let bodyData = try? JSONSerialization.data(withJSONObject: bodyObj) {
                let bodyStr = String(decoding: bodyData, as: UTF8.self)
                session.handleApcPayload(Data("\(verb);\(bodyStr)".utf8))
            }
        }

        XCTAssertNotNil(session.blobData(for: blobId), "Blob must be stored and indexed by SHA-256")

        // Verify `q;blobs` presence query replies with `have`.
        replies.removeAll()
        session.handleApcPayload(Data(#"q;{"q":"blobs","ids":["\#(blobId)","0000000000000000000000000000000000000000000000000000000000000000"]}"#.utf8))
        XCTAssertTrue(
            replies.contains { $0.contains(#""r":"blobs""#) && $0.contains(blobId) && !$0.contains("0000000000000000") },
            "Expected blobs query reply with only present hash, got: \(replies)"
        )

        let view = TspSurfaceView(session: session)
        view.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        view.renderNow()

        func findImageViews(_ root: NSView) -> [NSImageView] {
            var out: [NSImageView] = []
            if let iv = root as? NSImageView, iv.image?.isValid == true { out.append(iv) }
            for sub in root.subviews { out.append(contentsOf: findImageViews(sub)) }
            return out
        }
        func findLabels(_ root: NSView) -> [TspSelectableLabel] {
            var out: [TspSelectableLabel] = []
            if let l = root as? TspSelectableLabel { out.append(l) }
            for sub in root.subviews { out.append(contentsOf: findLabels(sub)) }
            return out
        }

        // Both the prompt inline image and the composer chip thumbnail must render as real NSImageViews.
        let images = findImageViews(view)
        XCTAssertGreaterThanOrEqual(images.count, 2, "Expected both prompt inline image and composer chip thumbnail")

        // Neither prompt nor composer chip should contain raw Nerd Font tofu `\u{F03E}`.
        let labels = findLabels(view)
        XCTAssertFalse(labels.contains { $0.stringValue.contains("\u{F03E}") }, "Expected PUA image glyph replaced with SF Symbol attachment")
        // Composer chip should show dimensions `400x119` and NOT duplicate `#1` twice.
        XCTAssertTrue(labels.contains { $0.stringValue == "400x119" })
        // Chip `#1` header must NOT have an underline, and chip container must keep fixed compact width (176pt).
        if let chipHeader = labels.first(where: { $0.stringValue.contains("#1") && $0.attributedStringValue.length > 0 }) {
            let hasUnderline = chipHeader.attributedStringValue.attribute(.underlineStyle, at: chipHeader.attributedStringValue.length - 1, effectiveRange: nil) != nil
            XCTAssertFalse(hasUnderline, "Composer chip `#1` label must not be underlined")
        }
        view.layoutSubtreeIfNeeded()
        if let dimsLbl = labels.first(where: { $0.stringValue == "400x119" }),
           let chipCard = dimsLbl.superview?.superview {
            XCTAssertEqual(chipCard.bounds.width, 176, accuracy: 1.0, "Composer image chip must have fixed compact width")
        } else {
            XCTFail("Expected composer chip card around 400x119 label")
        }
        // Native editor must mask `\u{F03E}` tofu glyph with `.clear` and tint `#1` with accent color via temporary attributes.
        func findEditor(_ root: NSView) -> TspEditorTextView? {
            if let ed = root as? TspEditorTextView { return ed }
            for sub in root.subviews { if let found = findEditor(sub) { return found } }
            return nil
        }
        if let editor = findEditor(view), let lm = editor.layoutManager {
            let glyphColor = lm.temporaryAttribute(.foregroundColor, atCharacterIndex: 0, effectiveRange: nil) as? NSColor
            XCTAssertEqual(glyphColor, NSColor.clear, "Editor must hide raw PUA image glyph so SF Symbol draws cleanly in place")
            let hashColor = lm.temporaryAttribute(.foregroundColor, atCharacterIndex: 2, effectiveRange: nil) as? NSColor
            XCTAssertNotNil(hashColor)
            XCTAssertNotEqual(hashColor, NSColor.clear)
        }
    }

    @MainActor
    func testTspOverlayDoesNotResizeSplitPane() throws {
        _ = NSApplication.shared
        final class DummyLeaf: NSView {}

        let first = DummyLeaf()
        let second = DummyLeaf()
        let tree = PaneTree<DummyLeaf>(root: first)
        _ = tree.split(first, with: second, axis: .sideBySide)

        // Wide 2400pt window so each 50/50 split pane is 1200pt (> contentMaxWidth = 1000pt),
        // catching any constraint that would shrink panes down to 1000pt or lock NSSplitView dividers.
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 2400, height: 800),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = tree.rootViewController
        window.setContentSize(NSSize(width: 2400, height: 800))
        window.layoutIfNeeded()
        tree.equalizeAllPanes()
        window.layoutIfNeeded()

        let widthBeforeFirst = first.bounds.width
        let widthBeforeSecond = second.bounds.width
        XCTAssertGreaterThan(widthBeforeFirst, 1100)
        XCTAssertEqual(widthBeforeFirst, widthBeforeSecond, accuracy: 2.0)

        // Install hidden TSP overlays on BOTH panes (just like live terminal panes) and verify
        // divider dragging works freely across the full width before and after omp starts.
        let session = TspSession(writePty: { _ in })
        let siblingSession = TspSession(writePty: { _ in })
        let overlay = TspSurfaceView(session: session)
        let siblingOverlay = TspSurfaceView(session: siblingSession)
        tree.installTspOverlay(overlay, for: first)
        tree.installTspOverlay(siblingOverlay, for: second)
        window.layoutIfNeeded()

        let splitVC = try XCTUnwrap(tree.rootViewController as? NSSplitViewController)
        // 1. Two regular terminal panes (hidden overlays): divider must drag freely.
        splitVC.splitView.setPosition(1600, ofDividerAt: 0)
        window.layoutIfNeeded()
        XCTAssertEqual(first.bounds.width, 1600, accuracy: 2.0, "Divider between regular panes must move freely")
        tree.equalizeAllPanes()
        window.layoutIfNeeded()
        let equalWidthFirst = first.bounds.width
        let equalWidthSecond = second.bounds.width

        // 2. Start omp in the 1200pt left pane: pane width must NOT shrink to 1000pt.
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp"}"#.utf8))
        session.handleApcPayload(Data(#"f;{"s":"s:1","root":"n:1","ops":[{"op":"add","node":{"id":"n:1","k":"col","ch":["n:d"]}},{"op":"add","node":{"id":"n:d","k":"dock","ch":["n:bar"]}},{"op":"add","node":{"id":"n:bar","k":"row","role":"omp.composer.bar","ch":["n:m","n:e","n:s","n:x","n:c","n:u"]}},{"op":"add","node":{"id":"n:m","k":"text","role":"omp.composer.model","text":"google-vertex/gemini-4-neon-super-long-model-name"}},{"op":"add","node":{"id":"n:e","k":"text","role":"omp.composer.effort","text":"high"}},{"op":"add","node":{"id":"n:s","k":"text","role":"omp.composer.session","text":"A very long session title that would try to push the split pane wider"}},{"op":"add","node":{"id":"n:x","k":"row","role":"omp.composer.extras","ch":["n:cwd","n:br"]}},{"op":"add","node":{"id":"n:cwd","k":"text","text":"~/src/very/deep/nested/project/directory/name"}},{"op":"add","node":{"id":"n:br","k":"text","text":"feature/very-long-git-branch-name-that-exceeds-400pt"}},{"op":"add","node":{"id":"n:c","k":"meter","role":"omp.composer.context","val":42,"max":100,"label":"42% / 200k"}},{"op":"add","node":{"id":"n:u","k":"text","role":"omp.composer.usage","text":"$1.23"}}]}"#.utf8))
        overlay.renderNow()
        window.layoutIfNeeded()

        XCTAssertEqual(first.bounds.width, equalWidthFirst, accuracy: 0.5, "Starting TSP in a >1000pt split pane must not shrink it")
        XCTAssertEqual(second.bounds.width, equalWidthSecond, accuracy: 0.5, "Starting TSP must not resize sibling panes")
        XCTAssertEqual(overlay.bounds.width, first.bounds.width, accuracy: 0.5)

        // 3. Divider between omp UI pane and terminal pane must drag freely both <1000pt and >1000pt.
        splitVC.splitView.setPosition(600, ofDividerAt: 0)
        window.layoutIfNeeded()
        XCTAssertEqual(first.bounds.width, 600, accuracy: 2.0, "Divider must shrink omp pane below 1000pt")
        splitVC.splitView.setPosition(1500, ofDividerAt: 0)
        window.layoutIfNeeded()
        XCTAssertEqual(first.bounds.width, 1500, accuracy: 2.0, "Divider must widen omp pane past 1000pt")

        // Inactive dimming must composite above the TSP overlay so the omp UI dims like regular panes.
        tree.updateDimming(activeLeaf: second, enabled: true)
        XCTAssertTrue(tree.isDimmed(first))
        if let container = overlay.superview,
           let dimView = container.subviews.first(where: { $0 is PaneTree<DummyLeaf>.DimmingView }) {
            dimView.displayIfNeeded()
            let tspIdx = container.subviews.firstIndex(of: overlay) ?? Int.max
            let dimIdx = container.subviews.firstIndex(of: dimView) ?? -1
            XCTAssertLessThan(tspIdx, dimIdx, "TSP overlay must be below DimmingView in subview order")
            XCTAssertLessThan(
                overlay.layer?.zPosition ?? 0,
                dimView.layer?.zPosition ?? 0,
                "TSP overlay zPosition must be below DimmingView zPosition"
            )
        } else {
            XCTFail("Expected DimmingView sibling of TSP overlay")
        }
    }

    // MARK: - @ / @~ Mention Picker, / Skills Autocomplete & Skill Token Rendering

    @MainActor
    func testSkillDecorStylingAndLightbulbReplacementInEditorAndFormatter() throws {
        // 1. Parse exact skill decor emitted by omp on Enter (`do \u{F0EB} feature for Xid`).
        let decorVal = try TspValue.parseJSON(Data(#"[{"from":3,"to":12,"s":"customMessageLabel strong","atom":true,"richAtom":{"type":"skill","name":"feature","path":"/tmp/SKILL.md"},"plain":"/skill:feature"}]"#.utf8))
        let parsed = TspEditorDecor.parse(decorVal)
        XCTAssertEqual(parsed.count, 1)
        XCTAssertEqual(parsed[0].from, 3)
        XCTAssertEqual(parsed[0].to, 12)
        XCTAssertTrue(parsed[0].isAtom)
        XCTAssertTrue(parsed[0].isStrong)
        XCTAssertEqual(parsed[0].richAtomType, "skill")
        XCTAssertNotNil(parsed[0].resolvedForegroundColor)

        // Local edits before the range shift it; edits after preserve it; overlapping edits drop it.
        let shifted = TspEditorDecor.adjusted(parsed, replacingFrom: 0, to: 0, insertedLen: 2)
        XCTAssertEqual(shifted.first?.from, 5)
        XCTAssertEqual(shifted.first?.to, 14)
        let after = TspEditorDecor.adjusted(parsed, replacingFrom: 13, to: 13, insertedLen: 4)
        XCTAssertEqual(after.first?.from, 3)
        XCTAssertEqual(after.first?.to, 12)
        let overlap = TspEditorDecor.adjusted(parsed, replacingFrom: 11, to: 12, insertedLen: 0)
        XCTAssertTrue(overlap.isEmpty)

        // 2. Native editor applies distinct color & semibold font to the skill range and hides \u{F0EB} for SF Symbol drawing.
        let editor = TspEditorTextView(frame: NSRect(x: 0, y: 0, width: 500, height: 80))
        let text = "do \u{F0EB} feature for Xid"
        editor.syncFromProgram(surfaceId: "s:1", nodeId: "input", text: text, cursorUtf16: 19, decor: parsed, ghost: "s")
        XCTAssertEqual(editor.string, text)
        XCTAssertEqual(editor.ghostText, "s")

        let storage = try XCTUnwrap(editor.textStorage)
        let plainColor = storage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        let skillColor = storage.attribute(.foregroundColor, at: 5, effectiveRange: nil) as? NSColor
        let trailingColor = storage.attribute(.foregroundColor, at: 15, effectiveRange: nil) as? NSColor
        XCTAssertNotNil(plainColor)
        XCTAssertNotNil(skillColor)
        XCTAssertNotEqual(plainColor, skillColor, "Skill token must render in a distinct color from normal editor text")
        XCTAssertEqual(plainColor, trailingColor, "Text after skill token must return to normal editor color")

        let plainFont = try XCTUnwrap(storage.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
        let skillFont = try XCTUnwrap(storage.attribute(.font, at: 5, effectiveRange: nil) as? NSFont)
        XCTAssertNotEqual(plainFont.fontName, skillFont.fontName, "Skill token must use strong/semibold font weight")

        let glyphTempColor = editor.layoutManager?.temporaryAttribute(.foregroundColor, atCharacterIndex: 3, effectiveRange: nil) as? NSColor
        XCTAssertEqual(glyphTempColor, NSColor.clear, "Nerd Font lightbulb PUA codepoint must be hidden for crisp SF Symbol drawing")
        XCTAssertEqual(TspTextFormatter.inlineSymbolName(forUtf16: 0xF0EB), "lightbulb")

        // Decor-only update (same text & cursor) must still restyle immediately.
        editor.syncFromProgram(surfaceId: "s:1", nodeId: "input", text: text, cursorUtf16: 19, decor: [], ghost: "")
        let clearedColor = storage.attribute(.foregroundColor, at: 5, effectiveRange: nil) as? NSColor
        XCTAssertEqual(clearedColor, plainColor)

        // 3. TspTextFormatter replaces \u{F0EB} with an NSTextAttachment lightbulb and colors skill text.
        let formatted = TspTextFormatter.attributedStringReplacingAttachmentGlyphs(
            "do \u{F0EB} feature for Xid",
            attributes: [.font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.white],
            font: NSFont.systemFont(ofSize: 14)
        )
        var foundAttachment = false
        formatted.enumerateAttribute(.attachment, in: NSRange(location: 0, length: formatted.length)) { val, _, _ in
            if val is NSTextAttachment { foundAttachment = true }
        }
        XCTAssertTrue(foundAttachment, "Lightbulb glyph must become an inline SF Symbol NSTextAttachment")
        XCTAssertFalse(formatted.string.contains("\u{F0EB}"))
    }

    @MainActor
    func testAtAndAtTildeMentionPickerRendersWithConcreteWidthAndHomeDirItems() throws {
        let session = TspSession(role: .authoritative, writePty: { _ in })
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","undo","send"],"ver":"19.5.1"}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp","role":"omp.session"}"#.utf8))
        session.handleApcPayload(Data(#"f;{"sf":"s:1","s":1,"ops":[["add","main","s:1",null,{"id":"main","k":"col"}],["add","dock","s:1",null,{"id":"dock","k":"col"}],["add","layer","s:1",null,{"id":"layer","k":"col"}],["add","ed","dock",null,{"id":"ed","k":"editor","p":{"text":"@","cursor":1}}],["focus","ed"],["add","complete","layer",null,{"id":"complete","k":"picker","p":{"role":"omp.mention-picker","modal":false,"size":"md","density":"snug","layout":"rows","search":"bar","flow":"up","query":"","scopes":[{"id":"files","label":"Files","icon":"file","count":2},{"id":"models","label":"Models","icon":"cpu"}],"preview":"none","anchor":{"caret":"ed"},"columns":[{"id":"right","format":"text"}],"items":[{"id":"file:cterm/","label":"cterm/","icon":"folder","mono":true,"facts":{"right":"dir"}},{"id":"file:README.md","label":"README.md","icon":"file","mono":true}],"order":["file:cterm/","file:README.md"],"selected":"file:cterm/"}}]]}"#.utf8))

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        let surfaceView = TspSurfaceView(session: session)
        surfaceView.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        window.contentView = surfaceView
        surfaceView.renderNow()
        window.layoutIfNeeded()

        XCTAssertTrue(session.hasCaretAnchoredOverlay)
        XCTAssertFalse(session.hasModalLayerOverlay)

        func findPicker(in view: NSView) -> TspPickerView? {
            if let p = view as? TspPickerView { return p }
            for sub in view.subviews {
                if let p = findPicker(in: sub) { return p }
            }
            return nil
        }

        let picker = try XCTUnwrap(findPicker(in: surfaceView))
        XCTAssertGreaterThanOrEqual(picker.bounds.width, 280, "Caret-anchored @ mention picker must not collapse horizontally")
        XCTAssertGreaterThan(picker.bounds.height, 40)
        XCTAssertEqual(picker.entries.count, 2)
        XCTAssertEqual(picker.tableView.style, .plain, "TspPickerView must use .plain style to avoid macOS 16pt .inset left padding")

        // Typing `~` (`@~`) updates items in-place to home directory entries without tearing down picker.
        session.handleApcPayload(Data(#"f;{"sf":"s:1","s":2,"ops":[["text","ed","append","~"],["set","ed",{"cursor":2}],["set","complete",{"query":"~","items":[{"id":"file:~/.config/","label":".config/","detail":"~","icon":"folder","mono":true,"facts":{"right":"dir"}},{"id":"file:~/src/","label":"src/","detail":"~","icon":"folder","mono":true,"facts":{"right":"dir"}},{"id":"file:~/.zshrc","label":".zshrc","detail":"~","icon":"file","mono":true}],"order":["file:~/.config/","file:~/src/","file:~/.zshrc"],"selected":"file:~/.config/"}]]}"#.utf8))
        surfaceView.renderNow()
        window.layoutIfNeeded()

        let updatedPicker = try XCTUnwrap(findPicker(in: surfaceView))
        XCTAssertTrue(picker === updatedPicker, "Mention picker must update in-place across @ -> @~")
        XCTAssertEqual(updatedPicker.entries.count, 3)
        XCTAssertGreaterThanOrEqual(updatedPicker.bounds.width, 280)
    }

    @MainActor
    func testSlashSkillsAutocompleteDropdownUsesScrollableTspListViewWithSelection() throws {
        let session = TspSession(role: .authoritative, writePty: { _ in })
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","undo","send"],"ver":"19.5.1"}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp","role":"omp.session"}"#.utf8))

        // Build 15 skill items with max.lines = 10 to verify scrolling & capped height.
        let itemsJson = (0..<15).map { idx -> String in
            let name = idx == 0 ? "feature" : "skill-\(idx)"
            return #"{"id":"list/skill:\#(name)","k":"item","p":{"icon":"skill","label":[{"t":"skill:\#(name)"}],"detail":[{"s":"muted","t":"Skill description \#(idx)"}]}}"#
        }.joined(separator: ",")
        let frameJson = #"f;{"sf":"s:1","s":1,"ops":[["add","main","s:1",null,{"id":"main","k":"col"}],["add","dock","s:1",null,{"id":"dock","k":"col"}],["add","layer","s:1",null,{"id":"layer","k":"col"}],["add","ed","dock",null,{"id":"ed","k":"editor","p":{"text":"do /","cursor":4}}],["focus","ed"],["add","complete","layer",null,{"id":"complete","k":"overlay","p":{"role":"omp.autocomplete","anchor":{"caret":"ed"}},"c":[{"id":"sel","k":"col","p":{"role":"omp.select"},"c":[{"id":"list","k":"list","p":{"empty":"No items","max":{"lines":10},"selected":"list/skill:feature"},"c":[\#(itemsJson)]}]}]}]]}"#
        session.handleApcPayload(Data(frameJson.utf8))

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        let surfaceView = TspSurfaceView(session: session)
        surfaceView.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        window.contentView = surfaceView
        surfaceView.renderNow()
        window.layoutIfNeeded()

        func findList(in view: NSView) -> TspListView? {
            if let l = view as? TspListView { return l }
            for sub in view.subviews {
                if let l = findList(in: sub) { return l }
            }
            return nil
        }

        let listView = try XCTUnwrap(findList(in: surfaceView))
        XCTAssertEqual(listView.rows.count, 15)
        XCTAssertEqual(listView.tableView.style, .plain, "TspListView must use .plain style to avoid macOS 16pt .inset left padding")
        XCTAssertEqual(listView.rows[0].icon, "skill")
        XCTAssertGreaterThanOrEqual(listView.bounds.width, 260, "Slash skills dropdown must have concrete width")
        XCTAssertGreaterThanOrEqual(listView.bounds.height, 260, "Slash skills dropdown must size cleanly to visible rows without vertical clipping")
        XCTAssertLessThanOrEqual(listView.bounds.height, 320, "Slash skills dropdown must cap height to max.lines")

        let overlayCard = try XCTUnwrap(listView.superview?.superview?.superview)
        let initialMinX = overlayCard.frame.minX

        // Typing another character rebuilds the dock AND updates the list in-place —
        // the popup must stay anchored at the exact same x-coordinate (never jump to the right).
        session.handleApcPayload(Data(#"f;{"sf":"s:1","s":2,"ops":[["text","ed","append","f"],["set","ed",{"cursor":5}],["set","list",{"selected":"list/skill:skill-12"}]]}"#.utf8))
        surfaceView.renderNow()
        window.layoutIfNeeded()
        let updatedList = try XCTUnwrap(findList(in: surfaceView))
        XCTAssertTrue(listView === updatedList, "Arrow navigation / typing in / skills overlay must reuse TspListView in-place")
        let updatedCard = try XCTUnwrap(updatedList.superview?.superview?.superview)
        XCTAssertEqual(updatedCard.frame.minX, initialMinX, accuracy: 1.0, "Skills popup must stay left-aligned across dock rebuilds")
    }

    @MainActor
    func testEnterOnSelectedSkillActivatesInlineInsteadOfSubmittingAndChunkedFramePreservesEquals() throws {
        // 1. Continuation chunk whose body begins with `k=v;` must not have JSON body stripped.
        let chunk2 = TspWire.split(Data(#"f;c=0;sort=desc;rest":"ok"}"#.utf8))
        XCTAssertEqual(chunk2?.param("c"), "0")
        XCTAssertEqual(String(data: chunk2?.body ?? Data(), encoding: .utf8), #"sort=desc;rest":"ok"}"#)

        // 2. Enter while caret-anchored `omp.autocomplete` overlay is open sends Tab (\t) for every
        //    selectable item (skills, `skill:` dir/prefix, and regular slash commands like `/mo` -> `model`)
        //    so `omp` completes inline or dives deeper without ever auto-submitting halfway text.
        var sentPayloads: [String] = []
        var mirrorInteractions: [Data] = []
        let session = TspSession(role: .mirror, writePty: { data in
            sentPayloads.append(String(decoding: data, as: UTF8.self))
        })
        session.onMirrorInteraction = { _, _, payload in
            mirrorInteractions.append(payload)
        }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","undo","send"],"ver":"19.5.1"}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp","role":"omp.session"}"#.utf8))
        session.handleApcPayload(Data(#"f;{"sf":"s:1","s":1,"ops":[["add","main","s:1",null,{"id":"main","k":"col"}],["add","dock","s:1",null,{"id":"dock","k":"col"}],["add","layer","s:1",null,{"id":"layer","k":"col"}],["add","ed","dock",null,{"id":"ed","k":"editor","p":{"text":"/feat","cursor":5}}],["focus","ed"],["add","complete","layer",null,{"id":"complete","k":"overlay","p":{"role":"omp.autocomplete","anchor":{"caret":"ed"}},"c":[{"id":"sel","k":"col","p":{"role":"omp.select"},"c":[{"id":"list","k":"list","p":{"selected":"list/skill:feature"},"c":[{"id":"list/skill:","k":"item","p":{"icon":"skill","label":[{"t":"skill:"}]}},{"id":"list/skill:feature","k":"item","p":{"icon":"skill","label":[{"t":"skill:feature"}]}},{"id":"list/model","k":"item","p":{"icon":"model","label":[{"t":"model"}]}}]}]}]}]]}"#.utf8))

        // Mirror session must NEVER write protocol replies (`r;hello`, `e;ack`) via writePty,
        // while `sendRawPty` (overlay arrows / Tab) MUST write directly to PTY.
        XCTAssertTrue(sentPayloads.isEmpty, "Mirror session must not write protocol replies to writePty")

        XCTAssertTrue(session.acceptSelectedAutocomplete(), "Concrete skill selection must autocomplete via Tab on Enter")
        XCTAssertEqual(sentPayloads, ["\t"])

        // `skill:` dir/prefix must send Tab on Enter (expands `/skill:` and dives deeper).
        sentPayloads.removeAll()
        session.handleApcPayload(Data(#"f;{"sf":"s:1","s":2,"ops":[["set","list",{"selected":"list/skill:"}]]}"#.utf8))
        XCTAssertTrue(session.acceptSelectedAutocomplete(), "`skill:` dir must expand via Tab on Enter to dive deeper")
        XCTAssertEqual(sentPayloads, ["\t"])

        // Regular slash command (`model` while editor has `/mo`) must ALSO send Tab on Enter
        // so `omp` completes `/model ` inline instead of submitting `/mo` or auto-submitting.
        sentPayloads.removeAll()
        session.handleApcPayload(Data(#"f;{"sf":"s:1","s":3,"ops":[["set","ed",{"text":"/mo","cursor":3}],["set","list",{"selected":"list/model"}]]}"#.utf8))
        XCTAssertTrue(session.acceptSelectedAutocomplete(), "Slash command selection must complete via Tab on Enter without submitting")
        XCTAssertEqual(sentPayloads, ["\t"])

        // Pressing Return in TspEditorTextView while `/` autocomplete is open must NOT forward Return.
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 500),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let surfaceView = TspSurfaceView(session: session)
        surfaceView.frame = NSRect(x: 0, y: 0, width: 800, height: 500)
        window.contentView = surfaceView
        var forwardedKeys: [UInt16] = []
        surfaceView.onForwardKeyToTerminal = { event in forwardedKeys.append(event.keyCode) }
        surfaceView.renderNow()
        func findEditor(in view: NSView) -> TspEditorTextView? {
            if let ed = view as? TspEditorTextView { return ed }
            for sub in view.subviews {
                if let hit = findEditor(in: sub) { return hit }
            }
            return nil
        }
        let editor = try XCTUnwrap(findEditor(in: surfaceView))
        let returnEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
            isARepeat: false, keyCode: 0x24
        ))
        sentPayloads.removeAll()
        editor.keyDown(with: returnEvent)
        XCTAssertEqual(sentPayloads, ["\t"], "Return on /mo with model highlighted must send Tab to complete inline")
        XCTAssertTrue(forwardedKeys.isEmpty, "Return while / autocomplete is open must never forward Return to submit")

        // Clicking `list/skill:` in TspListView emits `ev:activate` for `list/skill:` (not raw Tab).
        func findListView(in view: NSView) -> TspListView? {
            if let lv = view as? TspListView { return lv }
            for sub in view.subviews {
                if let hit = findListView(in: sub) { return hit }
            }
            return nil
        }
        let listView = try XCTUnwrap(findListView(in: surfaceView))
        sentPayloads.removeAll()
        mirrorInteractions.removeAll()
        listView.onActivate?(.string("list/skill:"))
        XCTAssertTrue(sentPayloads.isEmpty)
        XCTAssertEqual(mirrorInteractions.count, 1)
        let activateText = String(decoding: mirrorInteractions[0], as: UTF8.self)
        XCTAssertTrue(activateText.contains(#""ev":"activate""#) && activateText.contains(#""item":"list/skill:""#))

        // Empty `omp.autocomplete` list must NOT swallow Enter.
        sentPayloads.removeAll()
        session.handleApcPayload(Data(#"f;{"sf":"s:1","s":4,"ops":[["del","list/skill:"],["del","list/skill:feature"],["del","list/model"],["set","list",{"selected":null}]]}"#.utf8))
        XCTAssertFalse(session.acceptSelectedAutocomplete())
        XCTAssertTrue(sentPayloads.isEmpty)

        // Caret-anchored `@` mention picker (`kind == "picker"`) completes inline via `ev:activate`
        // (without sending raw Tab to the PTY, since Tab cycles mention scopes in omp).
        mirrorInteractions.removeAll()
        session.handleApcPayload(Data(#"f;{"sf":"s:1","s":5,"ops":[["del","complete"],["add","mention","layer",null,{"id":"mention","k":"picker","p":{"role":"omp.mention-picker","modal":false,"anchor":{"caret":"ed"},"selected":"file:cterm/","items":[{"id":"file:cterm/","label":"cterm/","icon":"folder"}]}}]]}"#.utf8))
        XCTAssertTrue(session.acceptSelectedAutocomplete())
        XCTAssertTrue(sentPayloads.isEmpty)
        XCTAssertEqual(mirrorInteractions.count, 1)
        let mentionActivate = String(decoding: mirrorInteractions[0], as: UTF8.self)
        XCTAssertTrue(mentionActivate.contains(#""ev":"activate""#) && mentionActivate.contains(#""item":"file:cterm/""#))

        // Once the overlay closes, Return forwards normally to submit.
        session.handleApcPayload(Data(#"f;{"sf":"s:1","s":6,"ops":[["del","mention"]]}"#.utf8))
        editor.keyDown(with: returnEvent)
        XCTAssertEqual(forwardedKeys, [0x24], "Return with no overlay open must forward normally to submit")

        // Unified option popover (effort dropdown) uses plain NSTableView style and keyboard navigation.
        let effortMenu = TspOptionMenuPopover(options: [
            .init(id: "low", label: "low", detail: nil, isCurrent: false),
            .init(id: "high", label: "high", detail: nil, isCurrent: true),
        ], sans: true)
        XCTAssertEqual(effortMenu.tableView.style, .plain)
        XCTAssertEqual(effortMenu.highlightedIndex, 1)
        effortMenu.moveSelection(delta: -1)
        XCTAssertEqual(effortMenu.highlightedIndex, 0)
        var pickedEffort: String?
        effortMenu.onSelect = { pickedEffort = $0 }
        effortMenu.confirmSelection()
        XCTAssertEqual(pickedEffort, "low")
    }

    @MainActor
    func testContextSummaryIsNonClickableAndDoesNotEmitStatusContext() throws {
        var sentPayloads: [String] = []
        let session = TspSession(role: .authoritative, writePty: { data in
            sentPayloads.append(String(decoding: data, as: UTF8.self))
        })
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","undo","send"],"ver":"19.5.1"}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp","role":"omp.session"}"#.utf8))
        session.handleApcPayload(Data(#"f;{"sf":"s:1","s":1,"ops":[["add","main","s:1",null,{"id":"main","k":"col"}],["add","dock","s:1",null,{"id":"dock","k":"col"}],["add","ed","dock",null,{"id":"ed","k":"col","p":{"role":"omp.editor"},"c":[{"id":"ctx","k":"meter","p":{"role":"omp.composer.context","label":"12%","total":"1M","value":0.12,"title":"Context 12% used","actions":{"click":"status.context"}}},{"id":"line","k":"row","p":{"role":"omp.composer.line"},"c":[{"id":"input","k":"editor","p":{"text":"","cursor":0}}]},{"id":"bar","k":"row","p":{"role":"omp.composer.bar"},"c":[{"id":"mod","k":"row","p":{"role":"omp.composer.model"},"c":[{"id":"mn","k":"text","p":{"text":"Gemini"}}]}]}]}],["focus","input"]]}"#.utf8))

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        let surfaceView = TspSurfaceView(session: session)
        surfaceView.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        window.contentView = surfaceView
        surfaceView.renderNow()
        window.layoutIfNeeded()

        func findLabel(in view: NSView, matching text: String) -> TspSelectableLabel? {
            if let lbl = view as? TspSelectableLabel, lbl.stringValue == text { return lbl }
            for sub in view.subviews {
                if let found = findLabel(in: sub, matching: text) { return found }
            }
            return nil
        }

        let ctxLabel = try XCTUnwrap(findLabel(in: surfaceView, matching: "12% / 1M"))
        XCTAssertTrue(ctxLabel.superview is NSStackView, "Context summary must sit directly in the footer stack, not wrapped in a clickable box")
        let clickPt = ctxLabel.convert(NSPoint(x: ctxLabel.bounds.midX, y: ctxLabel.bounds.midY), to: nil)
        let mouseUp = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp, location: clickPt, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
        ))
        ctxLabel.mouseUp(with: mouseUp)
        XCTAssertFalse(sentPayloads.contains { $0.contains("status.context") })
    }

    @MainActor
    func testAltPSendsMetaPToOpenSessionModelPicker() throws {
        let editor = TspEditorTextView(frame: NSRect(x: 0, y: 0, width: 500, height: 80))
        var forwardedKeyCodes: [UInt16] = []
        var rawWrites: [Data] = []
        editor.onForwardKey = { event in forwardedKeyCodes.append(event.keyCode) }
        editor.onSendRawPty = { rawWrites.append($0) }
        editor.syncFromProgram(surfaceId: "s:1", nodeId: "input", text: "", cursorUtf16: 0, decor: [], ghost: "")

        // Option+P types `π`; omp's Alt+P binding needs the meta encoding (ESC p).
        let altP = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.option], timestamp: 0,
            windowNumber: 0, context: nil, characters: "π", charactersIgnoringModifiers: "p",
            isARepeat: false, keyCode: 0x23
        ))
        editor.keyDown(with: altP)
        XCTAssertEqual(rawWrites, [Data([0x1B, 0x70])])
        XCTAssertTrue(forwardedKeyCodes.isEmpty)
        XCTAssertEqual(editor.string, "")
    }

    @MainActor
    func testAltASendsMetaAWithoutInsertingAringAndCtrlSForwards() throws {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 80),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let editor = TspEditorTextView(frame: NSRect(x: 0, y: 0, width: 500, height: 80))
        window.contentView = editor
        window.makeFirstResponder(editor)
        var forwardedKeyCodes: [UInt16] = []
        var rawWrites: [Data] = []
        var liveOmp = true
        editor.isLiveOmpInput = { liveOmp }
        editor.onForwardKey = { event in forwardedKeyCodes.append(event.keyCode) }
        editor.onSendRawPty = { rawWrites.append($0) }
        editor.syncFromProgram(surfaceId: "s:1", nodeId: "input", text: "hello world", cursorUtf16: 11, decor: [], ghost: "")

        // Option+A types `å` natively; omp's Alt+A binding needs ESC a (0x1B 0x61) and no `å`.
        let altA = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.option], timestamp: 0,
            windowNumber: 0, context: nil, characters: "å", charactersIgnoringModifiers: "a",
            isARepeat: false, keyCode: 0x00
        ))
        editor.keyDown(with: altA)
        XCTAssertEqual(rawWrites, [Data([0x1B, 0x61])])
        XCTAssertTrue(forwardedKeyCodes.isEmpty)
        XCTAssertEqual(editor.string, "hello world")

        // Ctrl+S opens omp's Agent Hub via forwardKey.
        let ctrlS = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.control], timestamp: 0,
            windowNumber: 0, context: nil, characters: "\u{13}", charactersIgnoringModifiers: "s",
            isARepeat: false, keyCode: 0x01
        ))
        editor.keyDown(with: ctrlS)
        XCTAssertEqual(forwardedKeyCodes, [0x01])
        XCTAssertEqual(editor.string, "hello world")

        // Native Cocoa/Emacs Ctrl+A / Ctrl+E / Ctrl+K and Option+Left remain native and unforwarded.
        forwardedKeyCodes.removeAll()
        rawWrites.removeAll()
        let ctrlA = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.control], timestamp: 0,
            windowNumber: 0, context: nil, characters: "\u{01}", charactersIgnoringModifiers: "a",
            isARepeat: false, keyCode: 0x00
        ))
        editor.keyDown(with: ctrlA)
        XCTAssertTrue(forwardedKeyCodes.isEmpty)
        XCTAssertTrue(rawWrites.isEmpty)
        XCTAssertEqual(editor.selectedRange().location, 0)

        let ctrlE = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.control], timestamp: 0,
            windowNumber: 0, context: nil, characters: "\u{05}", charactersIgnoringModifiers: "e",
            isARepeat: false, keyCode: 0x0E
        ))
        editor.keyDown(with: ctrlE)
        XCTAssertTrue(forwardedKeyCodes.isEmpty)
        XCTAssertEqual(editor.selectedRange().location, 11)

        let optLeft = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.option], timestamp: 0,
            windowNumber: 0, context: nil, characters: "\u{F702}", charactersIgnoringModifiers: "\u{F702}",
            isARepeat: false, keyCode: 0x7B
        ))
        editor.keyDown(with: optLeft)
        XCTAssertTrue(forwardedKeyCodes.isEmpty)
        XCTAssertTrue(rawWrites.isEmpty)
        XCTAssertLessThan(editor.selectedRange().location, 11)

        // In a non-omp TSP session, Option+A inserts `å` natively and Ctrl+S is not forwarded.
        liveOmp = false
        forwardedKeyCodes.removeAll()
        rawWrites.removeAll()
        editor.syncFromProgram(surfaceId: "s:1", nodeId: "input", text: "", cursorUtf16: 0, decor: [], ghost: "")
        editor.keyDown(with: altA)
        XCTAssertTrue(rawWrites.isEmpty, "non-omp app must not intercept Option+A")
        XCTAssertEqual(editor.string, "å", "non-omp app must keep native Option+A character entry")
        editor.keyDown(with: ctrlS)
        XCTAssertTrue(forwardedKeyCodes.isEmpty, "non-omp app must not forward Ctrl+S")
    }

    @MainActor
    func testPredictiveGhostTextPrefixStrippingAndRightArrowCtrlFAcceptance() throws {
        let editor = TspEditorTextView(frame: NSRect(x: 0, y: 0, width: 500, height: 80))
        var forwardedKeyCodes: [UInt16] = []
        editor.onForwardKey = { event in forwardedKeyCodes.append(event.keyCode) }
        editor.onEdit = { _, _, _, _, _, _, _ in }

        editor.syncFromProgram(surfaceId: "s:1", nodeId: "input", text: "do", cursorUtf16: 2, decor: [], ghost: "n't")
        XCTAssertEqual(editor.ghostText, "n't")
        XCTAssertTrue(editor.isCaretAtEndOfLine)

        // Pressing Right Arrow (0x7C) with active ghost at end of line forwards to PTY to accept prediction.
        let rightEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "\u{F703}", charactersIgnoringModifiers: "\u{F703}",
            isARepeat: false, keyCode: 0x7C
        ))
        editor.keyDown(with: rightEvent)
        XCTAssertEqual(forwardedKeyCodes, [0x7C])

        // Pressing Ctrl+F with active ghost at end of line also forwards to PTY to accept prediction.
        let ctrlFEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.control], timestamp: 0,
            windowNumber: 0, context: nil, characters: "\u{06}", charactersIgnoringModifiers: "f",
            isARepeat: false, keyCode: 0x03
        ))
        editor.keyDown(with: ctrlFEvent)
        XCTAssertEqual(forwardedKeyCodes, [0x7C, 0x03])

        // Typing matching prefix 'n' strips prefix from ghostText without blanking the remainder.
        XCTAssertTrue(editor.shouldChangeText(in: NSRange(location: 2, length: 0), replacementString: "n"))
        XCTAssertEqual(editor.ghostText, "'t")

        // Moving caret mid-line disables Right Arrow ghost forwarding.
        editor.setSelectedRange(NSRange(location: 1, length: 0))
        XCTAssertFalse(editor.isCaretAtEndOfLine)
        editor.keyDown(with: rightEvent)
        XCTAssertEqual(forwardedKeyCodes, [0x7C, 0x03], "Right Arrow mid-line must move caret locally, not forward ghost accept")
    }

    @MainActor
    func testPredictiveGhostTextBaselineAlignsWithSkillAndImageTokens() throws {
        let editor = TspEditorTextView(frame: NSRect(x: 0, y: 0, width: 600, height: 80))
        editor.textContainerInset = NSSize(width: 8, height: 8)
        let ghostFont = TspPalette.unscaledBodyFont(size: 14)

        let cases: [(label: String, text: String, decor: [TspEditorDecor])] = [
            ("plain", "clients a", []),
            (
                "skill",
                "\u{F0EB} feature i need multiple clients a",
                [TspEditorDecor(from: 0, to: 9, styleTokens: ["customMessageLabel"], isAtom: true, richAtomType: "skill")]
            ),
            (
                "image",
                "\u{F03E} #1 describe this screenshot a",
                []
            ),
        ]

        for c in cases {
            let len = (c.text as NSString).length
            editor.syncFromProgram(surfaceId: "s:1", nodeId: "input", text: c.text, cursorUtf16: len, decor: c.decor, ghost: "nd")
            let lm = try XCTUnwrap(editor.layoutManager)
            let drawRect = try XCTUnwrap(editor.ghostTextDrawRect(), "Missing ghost drawRect for \(c.label)")
            let prevGlyph = lm.glyphIndexForCharacter(at: len - 1)
            let lineRect = lm.lineFragmentRect(forGlyphAt: prevGlyph, effectiveRange: nil)
            let expectedBaseline = editor.textContainerOrigin.y + lineRect.minY + lm.location(forGlyphAt: prevGlyph).y
            let actualGhostBaseline = drawRect.minY + lm.defaultBaselineOffset(for: ghostFont)
            XCTAssertEqual(
                actualGhostBaseline,
                expectedBaseline,
                accuracy: 0.01,
                "Ghost text baseline must match text baseline for \(c.label) (lineRect.minY=\(lineRect.minY), drawRect.minY=\(drawRect.minY))"
            )
        }
    }

    @MainActor
    func testInlineSymbolVerticalAlignmentInvariantAcrossLineSpacing() throws {
        let editor = TspEditorTextView(frame: NSRect(x: 0, y: 0, width: 220, height: 120))
        editor.textContainerInset = NSSize(width: 8, height: 8)
        let baseFont = TspPalette.unscaledBodyFont(size: 14)

        func baselineOffsetFromCenter(for text: String, iconIndex: Int) throws -> CGFloat {
            editor.syncFromProgram(
                surfaceId: "s:chip",
                nodeId: "input",
                text: text,
                cursorUtf16: (text as NSString).length,
                decor: [],
                ghost: ""
            )
            let lm = try XCTUnwrap(editor.layoutManager)
            let drawRect = try XCTUnwrap(editor.inlineSymbolDrawRect(forCharacterAt: iconIndex))
            let glyphIdx = lm.glyphIndexForCharacter(at: iconIndex)
            let lineRect = lm.lineFragmentRect(forGlyphAt: glyphIdx, effectiveRange: nil)
            let baseline = editor.textContainerOrigin.y + lineRect.minY + lm.location(forGlyphAt: glyphIdx).y
            return baseline - drawRect.midY
        }

        // Single-line (last line, no lineSpacing)
        let singleOffset = try baselineOffsetFromCenter(for: "dfad \u{F03E} #1 it go", iconIndex: 5)
        // Hard newline below (non-last line includes lineSpacing = 4)
        let multiLineTopOffset = try baselineOffsetFromCenter(for: "asd f \u{F03E} #1 it go\nasdfdasfasdf", iconIndex: 6)
        // Soft-wrapped line (first line includes lineSpacing = 4, second line does not)
        let wrappedText = "asd f \u{F03E} #1 it goes long enough to wrap onto the next line \u{F03E} #2"
        let firstIdx = (wrappedText as NSString).range(of: "\u{F03E}").location
        let lastIdx = (wrappedText as NSString).range(of: "\u{F03E}", options: .backwards).location
        let wrappedFirstOffset = try baselineOffsetFromCenter(for: wrappedText, iconIndex: firstIdx)
        let wrappedLastOffset = try baselineOffsetFromCenter(for: wrappedText, iconIndex: lastIdx)
        // Skill icon on a non-last line
        let skillOffset = try baselineOffsetFromCenter(for: "\u{F0EB} feature\nsecond line", iconIndex: 0)

        let expected = baseFont.capHeight / 2
        XCTAssertEqual(singleOffset, expected, accuracy: 0.01)
        XCTAssertEqual(multiLineTopOffset, singleOffset, accuracy: 0.01, "Non-last line chip must not shift down due to lineSpacing")
        XCTAssertEqual(wrappedFirstOffset, wrappedLastOffset, accuracy: 0.01, "Wrapped first-line chip must align identically to last-line chip")
        XCTAssertEqual(skillOffset, expected, accuracy: 0.01)
    }

    @MainActor
    func testBareExitCommandRewritesToSlashExitOnEnter() throws {
        let editor = TspEditorTextView(frame: NSRect(x: 0, y: 0, width: 500, height: 80))
        editor.allowBareExitCommand = true
        var overlayOpen = false
        editor.hasCaretAnchoredOverlay = { overlayOpen }

        var events: [String] = []
        editor.onEdit = { _, _, from, to, text, cursor, len in
            events.append("edit:\(from)-\(to):\(text):c\(cursor):l\(len)")
        }
        editor.onForwardKey = { event in
            events.append("key:\(event.keyCode)")
        }

        let returnEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
            isARepeat: false, keyCode: 0x24
        ))

        // 1. Bare "exit" + Return rewrites to "/exit" then forwards Return.
        editor.syncFromProgram(surfaceId: "s:1", nodeId: "input", text: "exit", cursorUtf16: 4, decor: [], ghost: "")
        editor.keyDown(with: returnEvent)
        XCTAssertEqual(events, ["edit:0-4:/exit:c5:l4", "key:36"])

        // 2. Normal prompt containing "exit" does NOT rewrite.
        events.removeAll()
        editor.syncFromProgram(surfaceId: "s:1", nodeId: "input", text: "exit 0", cursorUtf16: 6, decor: [], ghost: "")
        editor.keyDown(with: returnEvent)
        XCTAssertEqual(events, ["key:36"])

        // 3. Bare "exit" while autocomplete overlay is open does NOT rewrite.
        events.removeAll()
        overlayOpen = true
        editor.syncFromProgram(surfaceId: "s:1", nodeId: "input", text: "exit", cursorUtf16: 4, decor: [], ghost: "")
        editor.keyDown(with: returnEvent)
        XCTAssertEqual(events, ["key:36"])
    }

    @MainActor
    func testRapidBackspaceIgnoresStaleGhostUpdateAndAtomDeletesInOnePressAndOverlayArrowsWriteAnsi() throws {
        var sentRaw: [Data] = []
        let session = TspSession(role: .authoritative, writePty: { data in
            sentRaw.append(data)
        })
        let hello = #"q;{"q":"hello","v":[1],"app":"omp","ver":"19.5.1","features":["edit","undo","send"]}"#
        session.handleApcPayload(Data(hello.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","role":"omp.session"}"#.utf8))
        session.handleApcPayload(Data(#"f;{"sf":"s:1","s":1,"ops":[["add","main","s:1",null,{"id":"main","k":"col"}],["add","dock","s:1",null,{"id":"dock","k":"col"}],["add","layer","s:1",null,{"id":"layer","k":"col"}],["add","dock/composer","dock",null,{"id":"dock/composer","k":"col","c":[{"id":"dock/composer/0/line/input","k":"editor","p":{"text":"hello","cursor":5}}]}],["focus","dock/composer/0/line/input"]]}"#.utf8))

        let surfaceView = TspSurfaceView(session: session)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 640),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView = surfaceView
        surfaceView.frame = NSRect(x: 0, y: 0, width: 960, height: 640)
        surfaceView.renderNow()

        func findEditor(in view: NSView) -> TspEditorTextView? {
            if let ed = view as? TspEditorTextView { return ed }
            for sub in view.subviews {
                if let hit = findEditor(in: sub) { return hit }
            }
            return nil
        }
        func findListView(in view: NSView) -> TspListView? {
            if let lv = view as? TspListView { return lv }
            for sub in view.subviews {
                if let hit = findListView(in: sub) { return hit }
            }
            return nil
        }

        let editor = try XCTUnwrap(findEditor(in: surfaceView))
        XCTAssertEqual(editor.string, "hello")

        // Rapidly delete 3 characters locally: "hello" -> "hell" -> "hel" -> "he".
        for _ in 0..<3 {
            editor.deleteBackward(nil)
        }
        XCTAssertEqual(editor.string, "he")

        // Server echoes first delete ("hell"), then immediately sends an async ghost frame for "hell".
        // Neither must revert the user's newer local edits ("he").
        editor.syncFromProgram(surfaceId: "s:1", nodeId: "dock/composer/0/line/input", text: "hell", cursorUtf16: 4, decor: [], ghost: "")
        XCTAssertEqual(editor.string, "he")
        editor.syncFromProgram(surfaceId: "s:1", nodeId: "dock/composer/0/line/input", text: "hell", cursorUtf16: 4, decor: [], ghost: "o")
        XCTAssertEqual(editor.string, "he")

        // Skill atom deletion: one deleteBackward at end of `💡 feature` deletes the entire atom (0..<9).
        let skillDecor = TspEditorDecor.parse(.array([
            .object([
                "from": .number(0),
                "to": .number(9),
                "s": .string("customMessageLabel strong"),
                "atom": .bool(true),
                "richAtom": .object(["type": .string("skill"), "name": .string("feature")]),
            ]),
        ]))
        editor.syncFromProgram(surfaceId: "s:1", nodeId: "dock/composer/0/line/input", text: "\u{F0EB} feature", cursorUtf16: 9, decor: skillDecor, ghost: "")
        XCTAssertEqual(editor.string, "\u{F0EB} feature")
        editor.deleteBackward(nil)
        XCTAssertEqual(editor.string, "", "Single Backspace at end of skill atom must remove entire atom")

        // Up/Down arrow keys while `/` autocomplete overlay is open write raw \x1b[B / \x1b[A directly to PTY.
        let completeFrame = #"f;{"sf":"s:1","s":2,"ops":[["add","dock/composer/0/^complete","layer",null,{"id":"dock/composer/0/^complete","k":"overlay","p":{"role":"omp.autocomplete","anchor":{"caret":"dock/composer/0/line/input"}},"c":[{"id":"dock/composer/0/^complete/0","k":"col","c":[{"id":"dock/composer/0/^complete/0/list","k":"list","p":{"selected":"dock/composer/0/^complete/0/list/skill:"},"c":[{"id":"dock/composer/0/^complete/0/list/skill:","k":"item","p":{"icon":"skill","label":[{"t":"skill:"}]}},{"id":"dock/composer/0/^complete/0/list/model","k":"item","p":{"icon":"model","label":[{"t":"model"}]}}]}]}]}]]}"#
        session.handleApcPayload(Data(completeFrame.utf8))
        surfaceView.renderNow()

        sentRaw.removeAll()
        let downEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.numericPad, .function],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "\u{F701}",
            charactersIgnoringModifiers: "\u{F701}",
            isARepeat: false,
            keyCode: 0x7D
        ))
        let upEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.numericPad, .function],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "\u{F700}",
            charactersIgnoringModifiers: "\u{F700}",
            isARepeat: false,
            keyCode: 0x7E
        ))
        editor.keyDown(with: downEvent)
        editor.keyDown(with: upEvent)
        XCTAssertTrue(sentRaw.contains(Data([0x1B, 0x5B, 0x42])), "Down arrow with / overlay must write ESC[B to PTY")
        XCTAssertTrue(sentRaw.contains(Data([0x1B, 0x5B, 0x41])), "Up arrow with / overlay must write ESC[A to PTY")

        // Server moves selected row to `model`; TspListView reloads both rows cleanly.
        session.handleApcPayload(Data(#"f;{"sf":"s:1","s":3,"ops":[["set","dock/composer/0/^complete/0/list",{"selected":"dock/composer/0/^complete/0/list/model"}]]}"#.utf8))
        surfaceView.renderNow()
        let listView = try XCTUnwrap(findListView(in: surfaceView))
        XCTAssertEqual(listView.rows.count, 2)
    }

    func testCanonicalRestorePreservesBlobAgesSettledSuspendedAndFocus() throws {
        var now = 1_000.0
        let authority = TspSession(role: .authoritative, nowMsProvider: { now }) { _ in }
        authority.handleApcPayload(Data(
            #"q;{"q":"hello","v":[1],"app":"omp","features":["blobs"]}"#.utf8
        ))
        let blob = Data("canonical-image".utf8)
        let blobID = SHA256.hash(data: blob).map { String(format: "%02x", $0) }.joined()
        authority.handleApcPayload(Data(
            "b;mime=image/png;\(blob.base64EncodedString())".utf8
        ))
        authority.handleApcPayload(Data(
            #"o;{"id":"s:restore","mode":"inline","title":"Restore","listen":true}"#.utf8
        ))
        authority.handleApcPayload(Data(#"""
        f;{"sf":"s:restore","s":1,"ops":[
          ["add","main","s:restore",null,{"id":"main","k":"col"}],
          ["add","agent","main",null,{"id":"agent","k":"tool","p":{"age":100,"stats":{"age":40},"image":"\#(blobID)"}}],
          ["settle","agent"],
          ["focus","agent"],
          ["suspend"]
        ]}
        """#.utf8))
        now = 4_000

        let mirror = TspSession(role: .mirror, nowMsProvider: { now }) { _ in }
        for update in authority.canonicalRestoreUpdates() {
            mirror.handleAppliedPayload(update)
        }
        let surface = try XCTUnwrap(mirror.inlineSurface)
        let node = try XCTUnwrap(surface.document.node("agent"))
        XCTAssertTrue(node.settled)
        XCTAssertTrue(surface.document.suspended)
        XCTAssertEqual(surface.document.focusedId, "agent")
        XCTAssertEqual(node.props["age"]?.numberValue ?? -1, 3_100, accuracy: 0.1)
        XCTAssertEqual(
            node.props["stats"]?.objectValue?["age"]?.numberValue ?? -1,
            3_040,
            accuracy: 0.1
        )
        XCTAssertEqual(mirror.blobData(for: blobID), blob)
    }

    func testCanonicalRestoreChunksRetainedSubtreeLargerThanSingleMessage() throws {
        let document = TspDocument(surfaceId: "s:large", nowMs: 0)
        _ = document.applyFrame(
            ops: [.array([
                .string("add"), .string("main"), .string("s:large"), .null,
                .object(["id": .string("main"), "k": .string("col")]),
            ])],
            nowMs: 0
        )
        let text = String(repeating: "x", count: 1_000_000)
        for index in 0..<26 {
            let id = "node-\(index)"
            let result = document.applyFrame(
                ops: [.array([
                    .string("add"), .string(id), .string("main"), .null,
                    .object([
                        "id": .string(id), "k": .string("md"),
                        "p": .object(["text": .string(text)]),
                    ]),
                ])],
                nowMs: 0
            )
            XCTAssertTrue(result.errors.isEmpty)
        }

        let groups = document.canonicalRestoreOps(nowMs: 0)
        XCTAssertGreaterThan(groups.count, 1)
        let mirror = TspDocument(surfaceId: "s:large", nowMs: 0)
        for (index, group) in groups.enumerated() {
            let encoded = try TspValue.object([
                "sf": .string("s:large"), "s": .number(Double(index + 1)),
                "ops": .array(group),
            ]).toJSONData()
            XCTAssertLessThan(encoded.count, TspWire.maxMessageReassembledBytes)
            let result = mirror.applyFrame(
                ops: group,
                nowMs: 0
            )
            XCTAssertTrue(result.errors.isEmpty)
        }
        XCTAssertEqual(mirror.node("node-25")?.props["text"]?.stringValue?.count, text.count)
    }

    func testPromptResetPublishesCanonicalCloseToAttachedMirror() throws {
        var updates: [TspAppliedUpdate] = []
        let authority = TspSession(role: .authoritative) { _ in }
        authority.onAppliedUpdate = { updates.append($0) }
        authority.handleApcPayload(Data(#"o;{"id":"s:reset","mode":"inline"}"#.utf8))
        let mirror = TspSession(role: .mirror) { _ in }
        for update in updates { mirror.handleAppliedPayload(update) }
        XCTAssertNotNil(mirror.inlineSurface)

        updates.removeAll()
        authority.handlePromptStart()
        XCTAssertEqual(updates.count, 2)
        XCTAssertTrue(String(decoding: updates[0].payload, as: UTF8.self).hasPrefix("x;"))
        XCTAssertTrue(updates[1].reset)
        for update in updates { mirror.handleAppliedPayload(update) }
        XCTAssertNil(mirror.inlineSurface)
        updates.removeAll()
        authority.handlePromptStart()
        XCTAssertTrue(updates.isEmpty, "Resetting empty authority must not emit another reset")

    }


    func testRejectedGrowthIsAtomicAndLaterOperationsContinue() {
        let document = TspDocument(surfaceId: "s:pool", nowMs: 0)
        let initialBytes = document.totalEstimatedBytes
        let result = document.applyFrame(
            ops: [
                .array([
                    .string("add"), .string("main"), .string("s:pool"), .null,
                    .object(["id": .string("main"), "k": .string("col")]),
                ]),
                .array([.string("focus"), .string("s:pool")]),
            ],
            nowMs: 0,
            producerSequence: 1,
            requestRetainedCapacity: { _, _ in false }
        )
        XCTAssertEqual(result.errors.count, 1)
        XCTAssertNil(document.node("main"))
        XCTAssertEqual(document.focusedId, "s:pool")
        XCTAssertEqual(document.totalEstimatedBytes, initialBytes)
        XCTAssertEqual(result.canonicalOperations.count, 1)
    }

    func testFailedGrowthKeepsPublishedReclamationConvergedWithMirror() throws {
        var updates: [TspAppliedUpdate] = []
        let authority = TspSession(role: .authoritative) { _ in }
        authority.onAppliedUpdate = { updates.append($0) }
        authority.handleApcPayload(Data(
            #"o;{"id":"s:admission","mode":"inline","listen":true}"#.utf8
        ))
        authority.setVisible(false)
        authority.handleApcPayload(Data(#"""
        f;{"sf":"s:admission","s":1,"ops":[
          ["add","main","s:admission",null,{"id":"main","k":"col"}],
          ["add","settled","main",null,{"id":"settled","k":"text","p":{"text":"reclaim me"}}],
          ["settle","settled"],
          ["add","target","main",null,{"id":"target","k":"text","p":{"text":"before"}}]
        ]}
        """#.utf8))

        let mirror = TspSession(role: .mirror) { _ in }
        for update in authority.canonicalRestoreUpdates() {
            mirror.handleAppliedPayload(update)
        }
        updates.removeAll()
        authority.requestRetainedCapacity = { _, protection in
            _ = authority.reclaimRetainedState(toward: 0, protection: protection)
            return false
        }
        authority.handleApcPayload(Data(
            #"f;{"sf":"s:admission","s":2,"ops":[["set","target",{"text":"rejected growth that is deliberately longer"}]]}"#.utf8
        ))
        for update in updates { mirror.handleAppliedPayload(update) }

        let authoritativeDocument = try XCTUnwrap(authority.inlineSurface?.document)
        let mirrorDocument = try XCTUnwrap(mirror.inlineSurface?.document)
        XCTAssertNil(authoritativeDocument.node("settled"))
        XCTAssertNil(mirrorDocument.node("settled"))
        XCTAssertEqual(
            authoritativeDocument.node("target")?.props["text"]?.stringValue,
            "before"
        )
        XCTAssertEqual(
            mirrorDocument.node("target")?.props["text"]?.stringValue,
            "before"
        )
    }

    func testSurfaceIncarnationRejectsStaleRenderWatermark() throws {
        var writes: [String] = []
        var updates: [TspAppliedUpdate] = []
        let session = TspSession(role: .authoritative) {
            writes.append(String(decoding: $0, as: UTF8.self))
        }
        session.onAppliedUpdate = { updates.append($0) }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp"}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:same","mode":"inline"}"#.utf8))
        let first = try XCTUnwrap(session.inlineSurface?.incarnation)
        session.handleApcPayload(Data(#"x;{"id":"s:same"}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:same","mode":"inline"}"#.utf8))
        let second = try XCTUnwrap(session.inlineSurface?.incarnation)
        XCTAssertGreaterThan(second, first)
        session.handleApcPayload(Data(
            #"f;{"sf":"s:same","s":7,"ops":[["add","main","s:same",null,{"id":"main","k":"col"}]]}"#.utf8
        ))
        let frame = try XCTUnwrap(updates.last(where: { $0.producerSequence == 7 }))
        writes.removeAll()
        session.applyRenderedWatermark(
            surfaceID: "s:same", incarnation: first,
            updateSequence: frame.updateSequence, consumedTransients: false
        )
        XCTAssertFalse(writes.contains(where: { $0.contains(#""ev":"ack""#) }))
        session.applyRenderedWatermark(
            surfaceID: "s:same", incarnation: second,
            updateSequence: frame.updateSequence, consumedTransients: false
        )
        XCTAssertTrue(writes.contains(where: { $0.contains(#""ev":"ack""#) }))
    }

    func testTransientOperationsAreNotRestoredAndConsumeOnce() throws {
        var updates: [TspAppliedUpdate] = []
        let session = TspSession(role: .authoritative) { _ in }
        session.onAppliedUpdate = { updates.append($0) }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp"}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:transient","mode":"inline"}"#.utf8))
        session.handleApcPayload(Data(
            #"f;{"sf":"s:transient","s":1,"ops":[["add","main","s:transient",null,{"id":"main","k":"col"}],["reveal","main","nearest"]]}"#.utf8
        ))
        let transient = try XCTUnwrap(updates.last(where: \.transient))
        XCTAssertNotNil(session.inlineSurface?.document.pendingReveal)
        let restoredNames = session.inlineSurface?.document
            .canonicalRestoreOps()
            .flatMap { $0 }
            .compactMap { $0.arrayValue?.first?.stringValue } ?? []
        XCTAssertFalse(restoredNames.contains("reveal"))
        session.applyRenderedWatermark(
            surfaceID: "s:transient",
            incarnation: try XCTUnwrap(session.inlineSurface?.incarnation),
            updateSequence: transient.updateSequence,
            consumedTransients: true
        )
        XCTAssertNil(session.inlineSurface?.document.pendingReveal)
    }
    func testDetachedAuthorityAcknowledgesAndMirrorInteractionUsesIncarnation() throws {
        var authorityWrites: [Data] = []
        let authority = TspSession(role: .authoritative) { authorityWrites.append($0) }
        authority.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp"}"#.utf8))
        authority.handleApcPayload(Data(#"o;{"id":"s:edit","mode":"inline","listen":true}"#.utf8))
        authority.handleApcPayload(Data(#"x;{"id":"s:edit"}"#.utf8))
        authority.handleApcPayload(Data(#"o;{"id":"s:edit","mode":"inline","listen":true}"#.utf8))
        let restoredIncarnation = try XCTUnwrap(authority.inlineSurface?.incarnation)
        XCTAssertEqual(restoredIncarnation, 2)
        authority.setVisible(false)
        authorityWrites.removeAll()
        authority.handleApcPayload(Data(
            #"f;{"sf":"s:edit","s":9,"ops":[["add","main","s:edit",null,{"id":"main","k":"col"}],["add","editor","main",null,{"id":"editor","k":"editor","p":{"text":"","cursor":0}}]]}"#.utf8
        ))
        XCTAssertTrue(authorityWrites.map { String(decoding: $0, as: UTF8.self) }.contains {
            $0.contains(#""ev":"ack""#) && $0.contains(#""s":9"#)
        })

        let mirror = TspSession(role: .mirror) { _ in }
        let restoreUpdates = authority.canonicalRestoreUpdates()
        XCTAssertTrue(restoreUpdates.allSatisfy { $0.producerSequence == nil })
        for update in restoreUpdates {
            mirror.handleAppliedPayload(update)
        }
        var interaction: (String, UInt64, Data)?
        mirror.onMirrorInteraction = { interaction = ($0, $1, $2) }
        mirror.sendEdit(
            surfaceId: "s:edit",
            nodeId: "editor",
            from: 0,
            to: 0,
            text: "x",
            cursor: 1,
            len: 1
        )
        let forwarded = try XCTUnwrap(interaction)
        XCTAssertEqual(forwarded.0, "s:edit")
        XCTAssertEqual(forwarded.1, restoredIncarnation)
        var rendered: (String, UInt64, UInt64)?
        mirror.onRendered = { id, incarnation, sequence, _ in
            rendered = (id, incarnation, sequence)
        }
        mirror.didDrawFrame()
        XCTAssertEqual(rendered?.0, "s:edit")
        XCTAssertEqual(rendered?.1, restoredIncarnation)

        authorityWrites.removeAll()
        authority.forwardClientInteraction(
            surfaceID: forwarded.0,
            incarnation: forwarded.1 &+ 1,
            payload: forwarded.2
        )
        XCTAssertTrue(authorityWrites.isEmpty)
        authority.forwardClientInteraction(
            surfaceID: forwarded.0,
            incarnation: forwarded.1,
            payload: forwarded.2
        )
        XCTAssertEqual(authorityWrites, [forwarded.2])
    }

    func testUnrepresentableIntegerIsRejectedWithoutKillingSession() {
        XCTAssertNil(TspValue.number(Double(Int.max)).intValue)

        var writes: [Data] = []
        let session = TspSession(role: .authoritative) { writes.append($0) }
        session.handleApcPayload(Data(#"o;{"id":"s:int","mode":"inline"}"#.utf8))
        session.handleApcPayload(Data(
            #"f;{"sf":"s:int","s":9223372036854775808,"ops":[]}"#.utf8
        ))
        session.handleApcPayload(Data(
            #"f;{"sf":"s:int","s":1,"ops":[["add","main","s:int",null,{"id":"main","k":"col"}]]}"#.utf8
        ))
        XCTAssertNotNil(session.inlineSurface?.document.node("main"))
        XCTAssertTrue(writes.map { String(decoding: $0, as: UTF8.self) }.contains {
            $0.contains("frame sequence must be an integer")
        })
    }

    func testCanonicalBlobEvictionAndResetConvergeMirror() throws {
        var applied: [TspAppliedUpdate] = []
        let authority = TspSession(role: .authoritative) { _ in }
        authority.onAppliedUpdate = { applied.append($0) }
        authority.requestRetainedCapacity = { _, _ in true }
        let blob = Data("evict-me".utf8)
        let blobID = SHA256.hash(data: blob).map { String(format: "%02x", $0) }.joined()
        authority.handleApcPayload(Data("b;mime=image/png;\(blob.base64EncodedString())".utf8))

        let mirror = TspSession(role: .mirror) { _ in }
        for update in authority.canonicalRestoreUpdates() { mirror.handleAppliedPayload(update) }
        XCTAssertEqual(mirror.blobData(for: blobID), blob)

        applied.removeAll()
        _ = authority.reclaimRetainedState(toward: 0, protection: TspReclaimProtection())
        for update in applied { mirror.handleAppliedPayload(update) }
        XCTAssertNil(mirror.blobData(for: blobID))

        authority.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp"}"#.utf8))
        authority.handleApcPayload(Data(#"o;{"id":"s:reset","mode":"inline"}"#.utf8))
        for update in authority.canonicalRestoreUpdates() { mirror.handleAppliedPayload(update) }
        XCTAssertNotNil(mirror.inlineSurface)
        applied.removeAll()
        authority.handleFullReset()
        for update in applied { mirror.handleAppliedPayload(update) }
        XCTAssertNil(mirror.inlineSurface)
        XCTAssertEqual(mirror.programState, .none)
    }

    @MainActor
    func testTypingSpaceInLongConversationUpdatesEditorInPlaceWithoutScrollJump() throws {
        _ = NSApplication.shared
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","undo"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp"}"#.utf8))

        var ops: [TspValue] = [
            .array([.string("add"), .string("main"), .string("s:1"), .null, .object(["id": .string("main"), "k": .string("col")])]),
            .array([.string("add"), .string("dock"), .string("s:1"), .null, .object(["id": .string("dock"), "k": .string("col")])]),
            .array([.string("add"), .string("ed"), .string("dock"), .null, .object([
                "id": .string("ed"), "k": .string("col"), "p": .object(["role": .string("omp.editor")]),
                "c": .array([
                    .object([
                        "id": .string("line"), "k": .string("row"), "p": .object(["role": .string("omp.composer.line")]),
                        "c": .array([
                            .object(["id": .string("input"), "k": .string("editor"), "p": .object(["text": .string("hello"), "cursor": .number(5)])]),
                        ]),
                    ]),
                ]),
            ])]),
            .array([.string("focus"), .string("input")]),
        ]
        for i in 0..<35 {
            let id = "turn/\(i)"
            let body = "Turn \(i): " + String(repeating: "Long conversation text for scrolling stability test. ", count: 6)
            ops.append(.array([.string("add"), .string(id), .string("main"), .null, .object([
                "id": .string(id), "k": .string("md"), "p": .object(["text": .string(body)]),
            ])]))
        }
        let f1 = try String(decoding: TspValue.object(["sf": .string("s:1"), "s": .number(1), "ops": .array(ops)]).toJSONData(), as: UTF8.self)
        session.handleApcPayload(Data("f;\(f1)".utf8))

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        let view = TspSurfaceView(session: session)
        view.frame = NSRect(x: 0, y: 0, width: 900, height: 500)
        view.isActivePaneProvider = { true }
        window.contentView = view
        view.renderNow()

        func findScrollView(_ root: NSView) -> NSScrollView? {
            if let sv = root as? NSScrollView { return sv }
            for sub in root.subviews { if let f = findScrollView(sub) { return f } }
            return nil
        }
        func findEditor(_ root: NSView) -> TspEditorTextView? {
            if let ed = root as? TspEditorTextView { return ed }
            for sub in root.subviews { if let f = findEditor(sub) { return f } }
            return nil
        }

        let scrollView = try XCTUnwrap(findScrollView(view))
        let editor = try XCTUnwrap(findEditor(view))
        let dockStackBefore = try XCTUnwrap(editor.enclosingScrollView?.superview?.superview?.superview)
        XCTAssertTrue(window.firstResponder === editor)

        // Scroll to mid-conversation so any spurious scroll reset/jump is immediately observable.
        let clip = scrollView.contentView
        let docH = scrollView.documentView?.frame.height ?? 0
        XCTAssertGreaterThan(docH, clip.bounds.height + 300, "Long conversation must overflow scroll view")
        let targetY: CGFloat = 420
        clip.scroll(to: NSPoint(x: 0, y: targetY))
        scrollView.reflectScrolledClipView(clip)

        // Simulate typing a space + omp echoing back updated text, cursor, typo decor, and ghost text.
        XCTAssertTrue(editor.shouldChangeText(in: NSRange(location: 5, length: 0), replacementString: " "))
        editor.textStorage?.replaceCharacters(in: NSRange(location: 5, length: 0), with: " ")
        editor.setSelectedRange(NSRange(location: 6, length: 0))
        editor.didChangeText()

        session.handleApcPayload(Data(#"f;{"sf":"s:1","s":2,"ops":[["set","input",{"text":"hello ","cursor":6,"decor":[{"from":0,"to":5,"s":"typo"}],"ghost":"world"}]]}"#.utf8))
        view.renderNow()

        let dockStackAfter = try XCTUnwrap(editor.enclosingScrollView?.superview?.superview?.superview)
        XCTAssertTrue(dockStackAfter === dockStackBefore, "Editor text/space/decor/ghost updates must update dock in-place without rebuilding dockContainer")
        XCTAssertTrue(window.firstResponder === editor, "Native editor must retain first responder across in-place updates")
        XCTAssertEqual(clip.bounds.origin.y, targetY, accuracy: 0.5, "Long conversation scroll position must not jump when entering space")
    }

    @MainActor
    func testWorkingTimerRowHasCompactHeightWithoutVerticalBloat() throws {
        _ = NSApplication.shared
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp"}"#.utf8))
        let frame = #"""
        f;{"sf":"s:1","s":1,"ops":[
          ["add","main","s:1",null,{"id":"main","k":"col"}],
          ["add","m1","main",null,{"id":"m1","k":"md","p":{"text":"Working on task..."}}],
          ["add","dock","s:1",null,{"id":"dock","k":"col"}],
          ["add","working","dock",null,{"id":"working","k":"row","p":{"role":"omp.working","align":"center","gap":"sm"},"c":[
            {"id":"w/spin","k":"spinner","p":{"style":"starburst","tone":"accent"}},
            {"id":"w/elapsed","k":"elapsed","p":{"age":178000,"format":"short"}},
            {"id":"w/sep","k":"text","p":{"text":"·","role":"omp.working.sep"}},
            {"id":"w/label","k":"shimmer","p":{"spans":[],"role":"omp.working.label"}},
            {"id":"w/fill","k":"row","p":{"grow":1}},
            {"id":"w/stop","k":"row","p":{"role":"omp.working.stop","gap":"xs","align":"center"},"c":[
              {"id":"w/stop/k","k":"kbd","p":{"keys":["esc"]}},
              {"id":"w/stop/t","k":"text","p":{"text":"Stop"}}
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
        view.frame = NSRect(x: 0, y: 0, width: 1000, height: 900)
        view.renderNow()

        func allLabels(in root: NSView) -> [NSTextField] {
            var out: [NSTextField] = []
            if let tf = root as? NSTextField { out.append(tf) }
            for sub in root.subviews { out.append(contentsOf: allLabels(in: sub)) }
            return out
        }

        let labels = allLabels(in: view)
        let stopLabel = try XCTUnwrap(labels.first { $0.stringValue == "Stop" })
        // Walk up to the horizontal omp.working stack (parent of omp.working.stop row).
        let workingRow = try XCTUnwrap(stopLabel.superview?.superview)
        XCTAssertLessThanOrEqual(workingRow.frame.height, 32, "omp.working timer row must be compact single-line, got \(workingRow.frame.height)pt")
        // Orphaned `·` separator must be suppressed when omp.working.label is empty.
        XCTAssertFalse(labels.contains { $0.stringValue == "·" }, "Orphaned working separator must be hidden when label is empty")
        // Dock container (working row + composer box) must stay compact, not expand into 48% of window height.
        let dockStack = try XCTUnwrap(workingRow.superview)
        XCTAssertLessThanOrEqual(dockStack.frame.height, 160, "Dock with working row and empty composer must stay compact, got \(dockStack.frame.height)pt")
    }

    @MainActor
    func testMarkdownHeadingsHaveBalancedTopAndBottomMargins() throws {
        _ = NSApplication.shared
        let md = "Intro paragraph.\n\n## Phase 1: Port `cterm-mux`\n\nAn audit of `ctermMux/` shows zero AppKit dependencies."
        let attr = TspTextFormatter.attributedString(forMarkdown: md, sans: true)
        XCTAssertFalse(attr.string.contains("\n\n"), "Blank lines directly before/after headings must collapse into deterministic paragraph spacing")

        let ns = attr.string as NSString
        let headingRange = ns.range(of: "Phase 1:")
        XCTAssertNotEqual(headingRange.location, NSNotFound)
        let style = try XCTUnwrap(attr.attribute(.paragraphStyle, at: headingRange.location, effectiveRange: nil) as? NSParagraphStyle)
        XCTAssertGreaterThanOrEqual(style.paragraphSpacingBefore, 11, "Heading must have clear top margin above it")
        XCTAssertLessThanOrEqual(style.paragraphSpacing, 6, "Heading must have tight bottom margin to its body")
        XCTAssertGreaterThan(style.paragraphSpacingBefore, style.paragraphSpacing * 2)

        // Rule followed by heading in separate markdown blocks must give heading top spacing above it.
        let ruleMd = "```swift\nlet x = 1\n```\n\n---\n\n## Phase 1: Port `cterm-mux`\n\nAn audit of `ctermMux/`."
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp"}"#.utf8))
        let payload = try String(decoding: TspValue.object([
            "sf": .string("s:1"),
            "s": .number(1),
            "ops": .array([
                .array([.string("add"), .string("main"), .string("s:1"), .null, .object(["id": .string("main"), "k": .string("col")])]),
                .array([.string("add"), .string("m1"), .string("main"), .null, .object(["id": .string("m1"), "k": .string("md"), "p": .object(["text": .string(ruleMd)])])]),
            ]),
        ]).toJSONData(), as: UTF8.self)
        session.handleApcPayload(Data("f;\(payload)".utf8))

        let view = TspSurfaceView(session: session)
        view.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        view.renderNow()

        func findMdStack(_ root: NSView) -> NSStackView? {
            if let sv = root as? NSStackView, sv.arrangedSubviews.count == 3 {
                return sv
            }
            for sub in root.subviews {
                if let f = findMdStack(sub) { return f }
            }
            return nil
        }
        let mdStack = try XCTUnwrap(findMdStack(view))
        let ruleView = mdStack.arrangedSubviews[1]
        let headingView = mdStack.arrangedSubviews[2]
        // Rule wrapper has 7pt height (3pt top + 1pt line + 3pt bottom) plus custom spacing >= 11pt before heading.
        XCTAssertGreaterThanOrEqual(ruleView.frame.height, 7)
        // NSStackView uses bottom-up coordinates when non-flipped; measure visual vertical gap cleanly either way.
        let ruleCenterY = ruleView.frame.midY
        let visualGap = mdStack.isFlipped
            ? (headingView.frame.minY - ruleCenterY)
            : (ruleCenterY - headingView.frame.maxY)
        XCTAssertGreaterThanOrEqual(visualGap, 14, "Heading after horizontal rule must have clear separation from rule line")
    }

    @MainActor
    func testImageDragAndDropOnTspBodyAndEditorForwardsEscapedPathToTerminal() throws {
        final class MockDraggingInfo: NSObject, NSDraggingInfo {
            let pb: NSPasteboard
            init(pasteboard: NSPasteboard) { self.pb = pasteboard }
            var draggingDestinationWindow: NSWindow? { nil }
            var draggingSourceOperationMask: NSDragOperation { .copy }
            var draggingLocation: NSPoint { .zero }
            var draggedImageLocation: NSPoint { .zero }
            var draggedImage: NSImage? { nil }
            var draggingPasteboard: NSPasteboard { pb }
            var draggingSource: Any? { nil }
            var draggingSequenceNumber: Int { 0 }
            func slideDraggedImage(to screenPoint: NSPoint) {}
            var draggingFormation: NSDraggingFormation { get { .default } set {} }
            var animatesToDestination: Bool { get { false } set {} }
            var numberOfValidItemsForDrop: Int { get { 1 } set {} }
            func enumerateDraggingItems(
                options enumOpts: NSDraggingItemEnumerationOptions,
                for view: NSView?,
                classes classArray: [AnyClass],
                searchOptions: [NSPasteboard.ReadingOptionKey: Any],
                using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
            ) {}
            var springLoadingHighlight: NSSpringLoadingHighlight { .none }
            func resetSpringLoading() {}
        }

        _ = NSApplication.shared
        var emittedEdits: [String] = []
        let session = TspSession(role: .authoritative) { data in
            emittedEdits.append(String(decoding: data, as: UTF8.self))
        }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp"}"#.utf8))
        session.handleApcPayload(Data(#"f;{"sf":"s:1","s":1,"ops":[["add","main","s:1",null,{"id":"main","k":"col"}],["add","dock","s:1",null,{"id":"dock","k":"col"}],["add","input","dock",null,{"id":"input","k":"editor","p":{"text":"","cursor":0}}],["focus","input"]]}"#.utf8))

        let view = TspSurfaceView(session: session)
        view.frame = NSRect(x: 0, y: 0, width: 800, height: 500)
        var pastedToTerminal: [String] = []
        view.onPasteTextToTerminal = { pastedToTerminal.append($0) }
        view.renderNow()

        func findEditor(_ root: NSView) -> TspEditorTextView? {
            if let ed = root as? TspEditorTextView { return ed }
            for sub in root.subviews { if let f = findEditor(sub) { return f } }
            return nil
        }
        let editor = try XCTUnwrap(findEditor(view))
        emittedEdits.removeAll()

        let imgURL = URL(fileURLWithPath: "/Users/chris/Desktop/Screenshot 2026-12-12 at 15.32.25.png")
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        pb.clearContents()
        pb.writeObjects([imgURL as NSURL])
        let dragInfo = MockDraggingInfo(pasteboard: pb)

        // 1. Dropping onto the omp UI body (TspSurfaceView) must accept and forward shell-escaped path to terminal paste.
        XCTAssertEqual(view.draggingEntered(dragInfo), .copy)
        XCTAssertTrue(view.prepareForDragOperation(dragInfo))
        XCTAssertTrue(view.performDragOperation(dragInfo))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(pastedToTerminal, [ShellEscape.escape(imgURL.path)])

        // 2. Dropping onto the text box (TspEditorTextView) must NOT paste raw path text into editor;
        //    it must forward to terminal bracketed paste so omp attaches the image.
        pastedToTerminal.removeAll()
        XCTAssertEqual(editor.draggingEntered(dragInfo), .copy)
        XCTAssertTrue(editor.prepareForDragOperation(dragInfo))
        XCTAssertTrue(editor.performDragOperation(dragInfo))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(pastedToTerminal, [ShellEscape.escape(imgURL.path)])
        XCTAssertEqual(editor.string, "", "Dropping image file onto editor must not insert raw path text")
        XCTAssertFalse(emittedEdits.contains { $0.contains("\"ev\":\"edit\"") }, "Dropping image file onto editor must not emit TSP edit event")
    }

    @MainActor
    func testMermaidCodeBlockRendersDiagramAndSupportsCopy() throws {
        _ = NSApplication.shared
        let mermaid = #"""
        flowchart LR
            GUI["macOS cterm.app\n(GhosttyKit + AppKit + MuxClient)"]
            SSH["OpenSSH / Tailscale SSH\n(-L unix forward OR stdio proxy)"]
            MUX["Linux cterm-mux\n(Swift 6 + static libghostty-vt.a\n+ POSIX/procfs shim)"]
            SH["Linux PTYs / shells / omp\n(survives GUI quit & SSH drop)"]

            GUI <--> SSH <--> MUX <--> SH
        """#
        let md = "### Architecture\n\n```mermaid\n\(mermaid)\n```"

        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp"}"#.utf8))
        let payload = try String(decoding: TspValue.object([
            "sf": .string("s:1"),
            "s": .number(1),
            "ops": .array([
                .array([.string("add"), .string("main"), .string("s:1"), .null, .object(["id": .string("main"), "k": .string("col")])]),
                .array([.string("add"), .string("m1"), .string("main"), .null, .object(["id": .string("m1"), "k": .string("md"), "p": .object(["text": .string(md)])])]),
            ]),
        ]).toJSONData(), as: UTF8.self)
        session.handleApcPayload(Data("f;\(payload)".utf8))

        let view = TspSurfaceView(session: session)
        view.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        view.renderNow()

        func findMermaid(_ root: NSView) -> TspMermaidContainerView? {
            if let m = root as? TspMermaidContainerView { return m }
            for sub in root.subviews { if let f = findMermaid(sub) { return f } }
            return nil
        }
        let mermaidView = try XCTUnwrap(findMermaid(view), "```mermaid block must mount TspMermaidContainerView")

        let deadline = Date().addingTimeInterval(15.0)
        while !mermaidView.isRendered && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertTrue(mermaidView.isRendered, "Mermaid chart must finish rendering to an image (err=\(TspMermaidRenderer.shared.lastRenderError ?? "none"))")
        let svg = try XCTUnwrap(mermaidView.renderedSvg)
        XCTAssertTrue(svg.contains("<svg"))
        XCTAssertTrue(svg.contains("macOS cterm.app"))
        XCTAssertFalse(svg.contains(#"\n"#), "Escaped \\n in Mermaid labels must render as line breaks, not literal \\n")
        let size = try XCTUnwrap(mermaidView.intrinsicDiagramSize)
        XCTAssertGreaterThan(size.width, 200)
        XCTAssertGreaterThan(size.height, 40)
        XCTAssertEqual(mermaidView.makeCopyMermaidMenu().items.map(\.title), ["Copy", "Copy SVG", "Copy Mermaid"])

        let testPb = NSPasteboard.withUniqueName()
        defer { testPb.releaseGlobally() }
        XCTAssertTrue(mermaidView.copyImage(to: testPb))
        let pngData = try XCTUnwrap(testPb.data(forType: .png))
        XCTAssertEqual(Array(pngData.prefix(4)), [0x89, 0x50, 0x4E, 0x47], "Copied Mermaid diagram must be valid PNG")

        // Unquoted flowchart node labels containing parentheses (common LLM output) must auto-repair and render.
        let unquotedParensDiagram = #"""
        flowchart LR
          A[Merge PR to main<br/>touching db/**] --> B[Staging Cloud Build<br/>db-migrations runs auto]
          A --> C[Dispatch 'Run DB migrations (production)'<br/>on main: dry-run or apply]
          C --> D[release-alpha env gate<br/>team-platform reviewer ≠ you]
          D --> E[Fast-forward merge main → release-alpha<br/>& push via RELEASE_ALPHA_DEPLOY_KEY]
          E --> F[Prod Cloud Build<br/>db-migrations runs db/cloudbuild.yml]
        """#
        let repaired = TspMermaidRenderer.repairFlowchartLabels(unquotedParensDiagram)
        XCTAssertTrue(repaired.contains(#"C["Dispatch 'Run DB migrations (production)'<br/>on main: dry-run or apply"]"#))
        XCTAssertEqual(
            TspMermaidRenderer.repairFlowchartLabels("sequenceDiagram\n  A->>B: call(1)"),
            "sequenceDiagram\n  A->>B: call(1)",
            "Non-flowchart diagrams must not be modified"
        )
        let parenView = TspMermaidContainerView(mermaidSource: unquotedParensDiagram, fallbackView: NSView())
        let parenDeadline = Date().addingTimeInterval(15.0)
        while !parenView.isRendered && Date() < parenDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertTrue(
            parenView.isRendered,
            "Flowchart with unquoted parens in node labels must repair and render (err=\(TspMermaidRenderer.shared.lastRenderError ?? "none"))"
        )
        XCTAssertTrue(parenView.renderedSvg?.contains("production") == true)

        // Invalid / partial streaming mermaid syntax must keep the readable code fallback cleanly.
        let badFallback = NSView()
        let badView = TspMermaidContainerView(mermaidSource: "flowchart LR\n  A -->", fallbackView: badFallback)
        RunLoop.main.run(until: Date().addingTimeInterval(0.35))
        XCTAssertFalse(badView.isRendered, "Invalid mermaid syntax must remain on fallback code block")
        XCTAssertEqual(badView.makeCopyMermaidMenu().items.map(\.title), ["Copy Mermaid"])
    }

    @MainActor
    func testComposerRateSitsLeftOfContextAndUpdatesInPlace() throws {
        _ = NSApplication.shared
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","undo","send"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp","role":"omp.session"}"#.utf8))
        session.handleApcPayload(Data(#"""
        f;{"sf":"s:1","s":1,"ops":[
          ["add","main","s:1",null,{"id":"main","k":"col"}],
          ["add","dock","s:1",null,{"id":"dock","k":"col","c":[
            {"id":"ed","k":"col","p":{"role":"omp.editor"},"c":[
              {"id":"line","k":"row","p":{"role":"omp.composer.line"},"c":[
                {"id":"input","k":"editor","p":{"text":"","cursor":0,"placeholder":"Ask"}}
              ]},
              {"id":"bar","k":"row","p":{"role":"omp.composer.bar"},"c":[
                {"id":"bar/model","k":"row","p":{"role":"omp.composer.model"},"c":[
                  {"id":"bar/model/name","k":"text","p":{"text":"Opus"}}
                ]},
                {"id":"bar/effort","k":"row","p":{"role":"omp.composer.effort"},"c":[
                  {"id":"bar/effort/level","k":"text","p":{"text":"high"}}
                ]},
                {"id":"bar/rate","k":"rate","p":{"role":"omp.composer.rate","value":42.5,"unit":"tok/s","title":"Generation rate"}},
                {"id":"bar/extras","k":"status","p":{"role":"omp.composer.extras"},"c":[
                  {"id":"bar/extras/git","k":"seg","p":{"icon":"branch","spans":[{"t":"main"}]}}
                ]},
                {"id":"bar/usage","k":"text","p":{"role":"omp.composer.usage","text":"$0.12"}}
              ]},
              {"id":"ctx","k":"bar","p":{"role":"omp.composer.context","pct":42,"label":"42%"}}
            ]}
          ]}],
          ["add","layer","s:1",null,{"id":"layer","k":"col"}],
          ["focus","input"]
        ]}
        """#.utf8))

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        view.frame = window.contentView!.bounds
        window.contentView?.addSubview(view)
        view.renderNow()
        view.layoutSubtreeIfNeeded()

        func findBarRow(_ root: NSView) -> TspComposerBarRow? {
            if let r = root as? TspComposerBarRow { return r }
            for sub in root.subviews { if let f = findBarRow(sub) { return f } }
            return nil
        }
        func findLabel(containing text: String, in root: NSView) -> NSTextField? {
            if let l = root as? NSTextField, l.stringValue.contains(text) { return l }
            for sub in root.subviews { if let f = findLabel(containing: text, in: sub) { return f } }
            return nil
        }

        let bar = try XCTUnwrap(findBarRow(view))
        let rate = try XCTUnwrap(findLabel(containing: "42.5 tok/s", in: bar), "Composer rate must render in the bar")
        let spacerIndex = try XCTUnwrap(bar.arrangedSubviews.firstIndex { $0 === bar.flexSpacer })
        let contextIndex = try XCTUnwrap(bar.arrangedSubviews.firstIndex { $0 === bar.contextView })
        XCTAssertTrue(bar.arrangedSubviews[spacerIndex + 1] === rate, "Rate must sit on the right side after the flexible spacer")
        let sepLabel = bar.arrangedSubviews[spacerIndex + 2] as? NSTextField
        XCTAssertEqual(sepLabel?.stringValue, "·", "Rate and context must be separated by a centered dot")
        XCTAssertEqual(contextIndex, spacerIndex + 3, "Rate must sit left of context with a single dot separator between them")
        XCTAssertEqual(rate.toolTip, "Generation rate")

        session.handleApcPayload(Data(#"f;{"sf":"s:1","s":2,"ops":[["set","bar/rate",{"value":128.4}]]}"#.utf8))
        view.renderNow()
        view.layoutSubtreeIfNeeded()

        XCTAssertTrue(findBarRow(view) === bar, "A new rate reading must not rebuild the dock")
        XCTAssertEqual(rate.stringValue, "128 tok/s")
    }

    @MainActor
    func testComposerBarAndWorkingDockHaveUnambiguousStableHeightAcrossRebuilds() throws {
        _ = NSApplication.shared
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","undo","send"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp","role":"omp.session"}"#.utf8))

        let lines = (0..<40).map { "Line \($0) of conversation history" }.joined(separator: "\n\n")
        func makeFrame(seq: Int, usageText: String) -> String {
            #"""
            f;{"sf":"s:1","s":\#(seq),"ops":[
              ["add","main","s:1",null,{"id":"main","k":"col","c":[
                {"id":"m1","k":"md","p":{"text":"\#(lines.replacingOccurrences(of: "\n", with: "\\n"))"}}
              ]}],
              ["add","dock","s:1",null,{"id":"dock","k":"col","c":[
                {"id":"working","k":"row","p":{"role":"omp.working","align":"center","gap":"sm"},"c":[
                  {"id":"working/spin","k":"spinner","p":{"style":"starburst","tone":"accent"}},
                  {"id":"working/age","k":"elapsed","p":{"age":30300,"format":"short"}},
                  {"id":"working/sep","k":"text","p":{"text":"·","role":"omp.working.sep"}},
                  {"id":"working/label","k":"shimmer","p":{"spans":[],"role":"omp.working.label"}},
                  {"id":"working/fill","k":"row","p":{"grow":1}},
                  {"id":"working/stop","k":"row","p":{"role":"omp.working.stop","gap":"xs","align":"center"},"c":[
                    {"id":"working/stop/k","k":"kbd","p":{"keys":["esc"]}},
                    {"id":"working/stop/t","k":"text","p":{"text":"Stop"}}
                  ]}
                ]},
                {"id":"ed","k":"col","p":{"role":"omp.editor"},"c":[
                  {"id":"ctx","k":"meter","p":{"role":"omp.composer.context","label":"13%","total":"1M","value":0.13}},
                  {"id":"line","k":"row","p":{"role":"omp.composer.line"},"c":[
                    {"id":"input","k":"editor","p":{"text":"","cursor":0,"placeholder":"Ask"}}
                  ]},
                  {"id":"bar","k":"row","p":{"role":"omp.composer.bar"},"c":[
                    {"id":"bar/model","k":"row","p":{"role":"omp.composer.model"},"c":[
                      {"id":"bar/model/name","k":"text","p":{"spans":[{"t":"Gemini 4 Neon"}]}}
                    ]},
                    {"id":"bar/effort","k":"row","p":{"role":"omp.composer.effort"},"c":[
                      {"id":"bar/effort/level","k":"text","p":{"text":"high"}}
                    ]},
                    {"id":"bar/extras","k":"status","p":{"role":"omp.composer.extras"},"c":[
                      {"id":"bar/extras/git","k":"seg","p":{"icon":"branch","spans":[{"t":"feature/background-multiplexer"}]}}
                    ]},
                    {"id":"bar/usage","k":"text","p":{"role":"omp.composer.usage","text":"\#(usageText)"}},
                    {"id":"bar/stop","k":"text","p":{"role":"omp.composer.stop","text":"Stop"}}
                  ]}
                ]}
              ]}],
              ["add","layer","s:1",null,{"id":"layer","k":"col"}],
              ["focus","input"]
            ]}
            """#
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 860, height: 600),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let view = TspSurfaceView(session: session)
        view.workingDirectoryProvider = { "~/src/cterm" }
        view.sessionNameProvider = { "MUX: Add background multiplexer to cterm · #1" }
        view.frame = window.contentView!.bounds
        view.autoresizingMask = [.width, .height]
        window.contentView?.addSubview(view)

        func findBarRow(_ root: NSView) -> TspComposerBarRow? {
            if let r = root as? TspComposerBarRow { return r }
            for sub in root.subviews { if let f = findBarRow(sub) { return f } }
            return nil
        }
        func findLabel(_ text: String, in root: NSView) -> NSTextField? {
            if let l = root as? NSTextField, l.stringValue == text { return l }
            for sub in root.subviews { if let f = findLabel(text, in: sub) { return f } }
            return nil
        }
        func findScrollView(_ root: NSView) -> NSScrollView? {
            if let s = root as? NSScrollView { return s }
            for sub in root.subviews { if let f = findScrollView(sub) { return f } }
            return nil
        }
        func firstAmbiguousView(in root: NSView) -> NSView? {
            if root.hasAmbiguousLayout { return root }
            for sub in root.subviews {
                if let found = firstAmbiguousView(in: sub) { return found }
            }
            return nil
        }

        session.handleApcPayload(Data(makeFrame(seq: 1, usageText: "$0.44").utf8))
        view.renderNow()
        view.layoutSubtreeIfNeeded()

        let bar0 = try XCTUnwrap(findBarRow(view))
        XCTAssertFalse(bar0.hasAmbiguousLayout, "Composer bar must not have ambiguous vertical layout")
        XCTAssertFalse(bar0.flexSpacer?.hasAmbiguousLayout ?? true, "Composer bar flexSpacer must not have ambiguous vertical layout")
        if let dockRoot = bar0.superview?.superview?.superview {
            XCTAssertNil(firstAmbiguousView(in: dockRoot), "No view inside dock should have ambiguous layout")
        }

        let baselineBarHeight = bar0.frame.height
        let stop0 = try XCTUnwrap(findLabel("Stop", in: view))
        let baselineStopY = view.convert(stop0.bounds, from: stop0).minY
        let scrollView = try XCTUnwrap(findScrollView(view))
        let baselineScrollY = scrollView.contentView.bounds.origin.y

        // Exercise ambiguity and trigger repeated dock rebuilds (e.g. cost/usage updates while thinking).
        for step in 2...12 {
            let usage = String(format: "$0.%02d", 44 + step)
            session.handleApcPayload(Data(makeFrame(seq: step, usageText: usage).utf8))
            view.renderNow()
            view.layoutSubtreeIfNeeded()
            let bar = try XCTUnwrap(findBarRow(view))
            XCTAssertFalse(bar.hasAmbiguousLayout, "Composer bar became ambiguous on rebuild \(step)")
            bar.exerciseAmbiguityInLayout()
            view.layoutSubtreeIfNeeded()
            XCTAssertEqual(bar.frame.height, baselineBarHeight, accuracy: 0.1, "Composer bar height jumped on rebuild \(step)")
            let stopLbl = try XCTUnwrap(findLabel("Stop", in: view))
            let stopY = view.convert(stopLbl.bounds, from: stopLbl).minY
            XCTAssertEqual(stopY, baselineStopY, accuracy: 0.1, "Working row jumped vertically on rebuild \(step)")
            XCTAssertEqual(scrollView.contentView.bounds.origin.y, baselineScrollY, accuracy: 0.5, "Transcript scroll jumped on rebuild \(step)")
        }
    }

    @MainActor
    func testEmptySectionHiddenCompactionUsesRecapStyleAndRequestMarkerLeftAlignedWithBang() throws {
        _ = NSApplication.shared
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp"}"#.utf8))
        let frame = #"""
        f;{"sf":"s:1","s":1,"ops":[
          ["add","main","s:1",null,{"id":"main","k":"col","c":[
            {"id":"emptySec","k":"section","p":{"collapsible":true,"collapsed":false}},
            {"id":"headOnlySec","k":"section","p":{"collapsible":true,"head":[{"t":"Thought for 2s","s":"muted"}]}},
            {"id":"shake","k":"card","p":{"role":"omp.compaction","head":[{"t":"\uF0F3 Shaken \u2744","s":"muted"}]}},
            {"id":"req","k":"row","p":{"role":"omp.marker.request"},"c":[
              {"id":"req/icon","k":"icon","p":{"name":"warn"}},
              {"id":"req/text","k":"text","p":{"text":"stream silent 1m1s"}}
            ]},
            {"id":"recap","k":"row","p":{"role":"omp.recap"},"c":[
              {"id":"recap/text","k":"text","p":{"text":"Done"}}
            ]}
          ]}]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))

        let view = TspSurfaceView(session: session)
        view.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        view.renderNow()
        view.layoutSubtreeIfNeeded()

        func allLabels(in root: NSView) -> [NSTextField] {
            var out: [NSTextField] = []
            if let tf = root as? NSTextField { out.append(tf) }
            for sub in root.subviews { out.append(contentsOf: allLabels(in: sub)) }
            return out
        }

        let labels = allLabels(in: view)
        // 1. Empty section and bodyless section must never display an empty toggle chevron.
        XCTAssertFalse(labels.contains { $0.stringValue == "▾" || $0.stringValue == "▸" }, "Empty/bodyless sections must not show toggle chevrons")

        // Lazy collapsible section (e.g. omp.skill.prompt: collapsible=true, collapsed=true, children=[])
        // MUST show a toggle chevron and emit a toggle event when clicked so omp can mount its body.
        var emittedEvents: [String] = []
        let skillSession = TspSession(role: .authoritative) { data in
            emittedEvents.append(String(decoding: data, as: UTF8.self))
        }
        skillSession.handleApcPayload(Data(#"o;{"id":"s:skill","mode":"inline","title":"omp","listen":true}"#.utf8))
        let skillFrame = #"""
        f;{"sf":"s:skill","s":1,"ops":[
          ["add","main","s:skill",null,{"id":"main","k":"col","c":[
            {"id":"sk","k":"card","p":{"role":"omp.skill","tone":"user","head":[{"t":"\uF0EB ","s":"customMessageLabel"},{"t":"requirements-review","s":"customMessageLabel strong"},{"t":"  86 lines","s":"muted"}]},"c":[
              {"id":"sk/draft","k":"md","p":{"text":"use @docs/requirements.md"}},
              {"id":"sk/prompt","k":"section","p":{"role":"omp.skill.prompt","head":[{"t":"prompt","s":"muted"}],"collapsible":true,"collapsed":true}}
            ]}
          ]}]
        ]}
        """#
        skillSession.handleApcPayload(Data(skillFrame.utf8))
        let skillView = TspSurfaceView(session: skillSession)
        skillView.frame = NSRect(x: 0, y: 0, width: 600, height: 300)
        skillView.renderNow()
        skillView.layoutSubtreeIfNeeded()
        let skillLabels = allLabels(in: skillView)
        XCTAssertTrue(skillLabels.contains { $0.stringValue == "▸" }, "Lazy collapsed omp.skill.prompt must display a collapsed disclosure chevron")
        let promptLbl = try XCTUnwrap(skillLabels.first { $0.stringValue == "prompt" })
        var clickTarget: NSView? = promptLbl
        while let cur = clickTarget, !(cur is TspInteractiveBox) { clickTarget = cur.superview }
        let box = try XCTUnwrap(clickTarget as? TspInteractiveBox, "Lazy collapsed omp.skill.prompt header must be clickable")
        let clickEvent = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ))
        box.onClick?(clickEvent)
        XCTAssertTrue(
            emittedEvents.contains { $0.contains("\"ev\":\"toggle\"") && $0.contains("\"id\":\"sk/prompt\"") && $0.contains("\"collapsed\":false") },
            "Clicking lazy collapsed omp.skill.prompt must emit toggle event to omp, got \(emittedEvents)"
        )

        XCTAssertTrue(labels.contains { $0.stringValue.contains("Thought for 2s") }, "Section with span-array head must display its header text")

        // 2. omp.compaction (Shaken) must render borderless like Recap with decorative glyphs stripped.
        let shakenLabel = try XCTUnwrap(labels.first { $0.stringValue == "Shaken" }, "Expected cleaned 'Shaken' label without PUA/snowflake glyphs, got \(labels.map(\.stringValue))")
        let recapLabel = try XCTUnwrap(labels.first { $0.stringValue == "Recap: Done" })
        XCTAssertEqual(shakenLabel.superview?.layer?.borderWidth ?? 0, 0, "Shaken compaction must not render inside a bordered card")
        XCTAssertEqual(
            view.convert(shakenLabel.bounds, from: shakenLabel).minX,
            view.convert(recapLabel.bounds, from: recapLabel).minX,
            accuracy: 0.5,
            "Shaken compaction must align identically to Recap"
        )

        // 3. omp.marker.request must be left-aligned identically to Recap and prefixed with `! `.
        let silentLabel = try XCTUnwrap(labels.first { $0.stringValue == "! stream silent 1m1s" }, "Expected '! stream silent 1m1s', got \(labels.map(\.stringValue))")
        XCTAssertEqual(
            view.convert(silentLabel.bounds, from: silentLabel).minX,
            view.convert(recapLabel.bounds, from: recapLabel).minX,
            accuracy: 0.5,
            "Request marker must be left-aligned identically to Recap"
        )
    }

    @MainActor
    func testThinkingStreamReplacesOnlyActiveTurnAndUpdatesLiveClocksInPlace() throws {
        _ = NSApplication.shared
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp"}"#.utf8))
        let f1 = #"""
        f;{"sf":"s:1","s":1,"ops":[
          ["add","main","s:1",null,{"id":"main","k":"col","c":[
            {"id":"u1","k":"card","p":{"role":"omp.user","tone":"user"},"c":[{"id":"u1/t","k":"text","p":{"text":"Turn 1"}}]},
            {"id":"a1","k":"col","p":{"role":"omp.assistant"},"c":[{"id":"a1/m","k":"md","p":{"text":"Reply 1"}}]},
            {"id":"a2","k":"col","p":{"role":"omp.assistant"},"c":[
              {"id":"a2/think","k":"section","p":{"role":"omp.thinking.live","collapsible":true,"collapsed":false,"head":[{"t":"Thinking","s":"muted"}]},"c":[
                {"id":"a2/think/row","k":"row","c":[
                  {"id":"a2/spin","k":"spinner","p":{"tone":"accent"}},
                  {"id":"a2/age","k":"elapsed","p":{"age":1200}}
                ]},
                {"id":"a2/think/txt","k":"md","p":{"text":"Step 1"}}
              ]}
            ]}
          ]}],
          ["add","dock","s:1",null,{"id":"dock","k":"col","c":[
            {"id":"ed","k":"editor","p":{"text":"","cursor":0}}
          ]}],
          ["focus","ed"]
        ]}
        """#
        session.handleApcPayload(Data(f1.utf8))

        let view = TspSurfaceView(session: session)
        view.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        view.renderNow()

        func findMainStack(_ root: NSView) -> NSStackView? {
            if let sv = root as? NSStackView, sv.orientation == .vertical, sv.arrangedSubviews.count == 3 {
                return sv
            }
            for sub in root.subviews { if let f = findMainStack(sub) { return f } }
            return nil
        }

        let mainStack = try XCTUnwrap(findMainStack(view))
        let u1Before = mainStack.arrangedSubviews[0]
        let a1Before = mainStack.arrangedSubviews[1]
        let a2Before = mainStack.arrangedSubviews[2]

        // Streaming update to a2 only must keep u1 and a1 view instances untouched (no full mainStack teardown).
        session.handleApcPayload(Data(#"f;{"sf":"s:1","s":2,"ops":[["set","a2/think/txt",{"text":"Step 1\nStep 2"}]]}"#.utf8))
        view.renderNow()

        XCTAssertTrue(mainStack.arrangedSubviews[0] === u1Before, "Unchanged turn u1 must not be torn down during thinking stream")
        XCTAssertTrue(mainStack.arrangedSubviews[1] === a1Before, "Unchanged turn a1 must not be torn down during thinking stream")
        XCTAssertFalse(mainStack.arrangedSubviews[2] === a2Before, "Mutated active thinking turn a2 must update")
        let a2AfterStream = mainStack.arrangedSubviews[2]

        // A render with no main subtreeVersion change (e.g. live clock present in a2) must NOT rebuild a2.
        view.renderNow()
        XCTAssertTrue(mainStack.arrangedSubviews[2] === a2AfterStream, "Live clock nodes inside main must update in-place without rebuilding turn views")
    }

    @MainActor
    func testCodeBlockHasTopRightCopyButtonAndFaintBackground() throws {
        _ = NSApplication.shared
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp"}"#.utf8))
        session.handleApcPayload(Data(#"f;{"sf":"s:1","s":1,"ops":[["add","main","s:1",null,{"id":"main","k":"col"}],["add","m","main",null,{"id":"m","k":"md","p":{"text":"```swift\nlet x = 1\n```\n\n```\nplain block\n```"}}]]}"#.utf8))

        let view = TspSurfaceView(session: session)
        view.frame = NSRect(x: 0, y: 0, width: 700, height: 500)
        view.renderNow()
        view.layoutSubtreeIfNeeded()

        func findCopyButtons(_ v: NSView) -> [TspCodeCopyButton] {
            var out: [TspCodeCopyButton] = []
            if let btn = v as? TspCodeCopyButton { out.append(btn) }
            for sub in v.subviews { out.append(contentsOf: findCopyButtons(sub)) }
            return out
        }
        let buttons = findCopyButtons(view)
        XCTAssertEqual(buttons.count, 2, "Both fenced code blocks should expose a copy button")
        XCTAssertEqual(buttons[0].codeText, "let x = 1")
        XCTAssertEqual(buttons[1].codeText, "plain block")

        for btn in buttons {
            let rectInView = btn.convert(btn.bounds, to: view)
            XCTAssertGreaterThan(rectInView.minX, view.bounds.midX, "Copy button must sit on the right side of the code block")
        }

        let testPb = NSPasteboard.withUniqueName()
        defer { testPb.releaseGlobally() }
        buttons[0].copyCode(to: testPb)
        XCTAssertEqual(testPb.string(forType: .string), "let x = 1")
    }

    @MainActor
    func testModalOverlayAndAgentsPickerDoNotResizeOrLockSplitPane() throws {
        _ = NSApplication.shared
        let leftLeaf = NSView()
        let rightLeaf = NSView()
        let tree = PaneTree<NSView>(root: leftLeaf)
        _ = tree.split(leftLeaf, with: rightLeaf, axis: .sideBySide)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1200, height: 700),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = tree.rootViewController
        window.setContentSize(NSSize(width: 1200, height: 700))
        window.layoutIfNeeded()

        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp"}"#.utf8))
        session.handleApcPayload(Data(#"f;{"sf":"s:1","s":1,"ops":[["add","main","s:1",null,{"id":"main","k":"col"}],["add","m","main",null,{"id":"m","k":"md","p":{"text":"Hello"}}]]}"#.utf8))
        let tspView = TspSurfaceView(session: session)
        tree.installTspOverlay(tspView, for: leftLeaf)
        tspView.renderNow()
        window.layoutIfNeeded()

        let initialLeftW = leftLeaf.bounds.width
        let initialRightW = rightLeaf.bounds.width
        XCTAssertEqual(initialLeftW, 600, accuracy: 8)
        XCTAssertEqual(initialRightW, 600, accuracy: 8)

        // Open Agents picker with side preview (exact shape emitted when clicking "No agents running").
        session.handleApcPayload(Data(#"f;{"sf":"s:1","s":2,"ops":[["add","layer","s:1",null,{"id":"layer","k":"col"}],["add","agents","layer",null,{"id":"agents","k":"picker","p":{"title":"Agents","size":"lg","layout":"rows","preview":"side","modal":true,"items":[{"id":"a1","label":"scout","detail":"Fast scout"}],"selected":"a1"}}]]}"#.utf8))
        tspView.renderNow()
        window.layoutIfNeeded()

        XCTAssertEqual(leftLeaf.bounds.width, initialLeftW, accuracy: 4, "Opening Agents picker must not shrink or resize the split pane")
        XCTAssertEqual(rightLeaf.bounds.width, initialRightW, accuracy: 4, "Opening Agents picker must not resize sibling split pane")

        // Verify the split divider can still be resized freely in both directions while the overlay is open.
        func findSplitView(_ v: NSView) -> NSSplitView? {
            if let sv = v as? NSSplitView { return sv }
            for sub in v.subviews { if let f = findSplitView(sub) { return f } }
            return nil
        }
        let rootView = try XCTUnwrap(tree.rootViewController?.view)
        let splitView = try XCTUnwrap(findSplitView(rootView))
        splitView.setPosition(850, ofDividerAt: 0)
        window.layoutIfNeeded()
        XCTAssertEqual(leftLeaf.bounds.width, 850, accuracy: 8, "Split pane must remain resizable wider while modal picker is open")

        splitView.setPosition(420, ofDividerAt: 0)
        window.layoutIfNeeded()
        XCTAssertEqual(leftLeaf.bounds.width, 420, accuracy: 8, "Split pane must remain resizable narrower while modal picker is open")

        // Switch overlay to centered modal card (`omp.hub.agents`) with very wide unbreakable content.
        let wideLine = String(repeating: "agent-name-", count: 120)
        session.handleApcPayload(Data(#"f;{"sf":"s:1","s":3,"ops":[["rm","agents"],["add","hub","layer",null,{"id":"hub","k":"card","p":{"role":"omp.hub.agents","head":"Agents","modal":true},"c":[{"id":"hub/t","k":"text","p":{"text":"\#(wideLine)","wrap":"none"}}]}]]}"#.utf8))
        tspView.renderNow()
        window.layoutIfNeeded()

        XCTAssertEqual(leftLeaf.bounds.width, 420, accuracy: 8, "Opening wide centered modal card must not resize the split pane")
        splitView.setPosition(700, ofDividerAt: 0)
        window.layoutIfNeeded()
        XCTAssertEqual(leftLeaf.bounds.width, 700, accuracy: 8, "Split pane must remain resizable while centered modal card is open")
    }

    @MainActor
    func testClickingTextAndSwitchingPanesDoesNotJumpScrollOrReflowLabel() throws {
        _ = NSApplication.shared
        let leftLeaf = NSView()
        let rightLeaf = NSView()
        let tree = PaneTree<NSView>(root: leftLeaf)
        _ = tree.split(leftLeaf, with: rightLeaf, axis: .sideBySide)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1200, height: 600),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = tree.rootViewController
        window.setContentSize(NSSize(width: 1200, height: 600))
        window.layoutIfNeeded()

        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"h;{"v":1,"app":"omp","features":["edit","undo"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp"}"#.utf8))
        var ops: [Any] = [
            ["add", "main", "s:1", NSNull(), ["id": "main", "k": "col"]],
            ["add", "dock", "s:1", NSNull(), ["id": "dock", "k": "col"]],
            ["add", "ed", "dock", NSNull(), ["id": "ed", "k": "editor", "p": ["role": "omp.editor", "text": "", "cursor": 0]]],
        ]
        for i in 0..<24 {
            let body = "Turn \(i) intro paragraph with `inline_code_symbol` and enough words to wrap cleanly across the pane width.\n\n## Section A\n\n" + String(repeating: "This is a multi-line paragraph with `some_func()` and enough words to wrap cleanly across the pane width. ", count: 3) + "\n\n### Subsection B\n\n- First item with **bold** and `code` text\n- Second item"
            ops.append(["add", "m\(i)", "main", NSNull(), ["id": "m\(i)", "k": "md", "p": ["text": body]]])
        }
        let frame = try JSONSerialization.data(withJSONObject: ["sf": "s:1", "s": 1, "ops": ops])
        session.handleApcPayload(Data("f;".utf8) + frame)

        let tspView = TspSurfaceView(session: session)
        tree.installTspOverlay(tspView, for: leftLeaf)
        tspView.renderNow()
        window.layoutIfNeeded()

        func findScrollView(_ v: NSView) -> NSScrollView? {
            if let sv = v as? NSScrollView, (sv.documentView?.bounds.height ?? 0) > 800 { return sv }
            for sub in v.subviews { if let f = findScrollView(sub) { return f } }
            return nil
        }
        func findLabels(_ v: NSView) -> [TspSelectableLabel] {
            var out: [TspSelectableLabel] = []
            if let l = v as? TspSelectableLabel { out.append(l) }
            for sub in v.subviews { out.append(contentsOf: findLabels(sub)) }
            return out
        }

        func labelsOrFirstRect(in doc: NSView, clip: NSClipView) -> Bool {
            doc.scrollToVisible(NSRect(x: 0, y: 0, width: 100, height: 100))
        }

        let scrollView = try XCTUnwrap(findScrollView(tspView))
        let clip = scrollView.contentView
        let docView = try XCTUnwrap(scrollView.documentView)
        let maxY = max(0, docView.frame.height - clip.bounds.height)
        XCTAssertGreaterThan(maxY, 500, "Conversation should be tall enough to scroll")

        // Scroll to the middle of the conversation.
        let targetY = floor(maxY * 0.5)
        clip.scroll(to: NSPoint(x: 0, y: targetY))
        scrollView.reflectScrolledClipView(clip)
        XCTAssertEqual(clip.bounds.origin.y, targetY, accuracy: 1)

        // 1. Trigger a layout pass + pane dimming (moving to another pane).
        tree.updateDimming(activeLeaf: rightLeaf, enabled: true)
        window.makeFirstResponder(rightLeaf)
        docView.needsLayout = true
        tspView.needsLayout = true
        window.layoutIfNeeded()
        XCTAssertEqual(docView.frame.origin.y, 0, accuracy: 0.5, "documentView.frame.origin.y must stay 0 after switching panes (found \(docView.frame.origin.y))")
        XCTAssertEqual(clip.bounds.origin.y, targetY, accuracy: 1, "Scroll position must not jump when switching panes (was \(targetY), now \(clip.bounds.origin.y))")

        // Implicit scrollToVisible (as triggered by AppKit on field-editor click/focus) must be ignored.
        _ = labelsOrFirstRect(in: docView, clip: clip)
        XCTAssertEqual(clip.bounds.origin.y, targetY, accuracy: 1, "Implicit scrollToVisible must not jump scroll position")

        // 2. Click / activate field editor on a visible label in the middle of the transcript.
        let labels = findLabels(docView)
        let midLabel = try XCTUnwrap(labels.first(where: { $0.stringValue.contains("Turn 10") }))
        let beforeLabelHeight = midLabel.bounds.height
        let beforeLabelOriginInDoc = midLabel.convert(NSPoint.zero, to: docView).y

        // Measure glyph ink rows (first and last) BEFORE activating field editor vs WHILE field editor is active (empty selection).
        func inkRowBounds(in view: NSView) -> (first: Int, last: Int, rowCount: Int)? {
            guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
            view.cacheDisplay(in: view.bounds, to: rep)
            return inkRowBounds(of: rep)
        }
        func inkRowBounds(of rep: NSBitmapImageRep) -> (first: Int, last: Int, rowCount: Int)? {
            var first: Int?
            var last: Int?
            var nonEmptyRows = 0
            for y in 0..<rep.pixelsHigh {
                var rowHasInk = false
                for x in 0..<rep.pixelsWide {
                    if let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                       c.alphaComponent > 0.05 && (c.redComponent > 0.05 || c.greenComponent > 0.05 || c.blueComponent > 0.05) {
                        rowHasInk = true
                        break
                    }
                }
                if rowHasInk {
                    if first == nil { first = y }
                    last = y
                    nonEmptyRows += 1
                }
            }
            guard let first, let last else { return nil }
            return (first, last, nonEmptyRows)
        }
        let inkBefore = inkRowBounds(in: midLabel)
        midLabel.selectText(nil)
        window.layoutIfNeeded()
        let editor = try XCTUnwrap(midLabel.currentEditor() as? NSTextView, "Field editor must be active after selectText")
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        window.layoutIfNeeded()
        let inkWhileEditing = inkRowBounds(in: midLabel)
        // The field editor alone draws the text while selected; the cell drawing it too doubles it.
        let cellRep = try XCTUnwrap(midLabel.bitmapImageRepForCachingDisplay(in: midLabel.bounds))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: cellRep)
        midLabel.cell?.drawInterior(withFrame: midLabel.bounds, in: midLabel)
        NSGraphicsContext.restoreGraphicsState()
        XCTAssertNil(inkRowBounds(of: cellRep), "Cell must not draw text under an active field editor")
        if let b = inkBefore, let e = inkWhileEditing {
            XCTAssertEqual(b.first, e.first, accuracy: 2, "Top glyph row shifted on click: before=\(b.first) editing=\(e.first)")
            XCTAssertEqual(b.last, e.last, accuracy: 2, "Bottom glyph row shifted on click: before=\(b.last) editing=\(e.last)")
        }
        if let lm = editor.layoutManager, let tc = editor.textContainer {
            lm.ensureLayout(for: tc)
            let usedH = lm.usedRect(for: tc).height
            XCTAssertLessThanOrEqual(usedH, midLabel.bounds.height + 1, "Editor usedH (\(usedH)) must fit inside label bounds.height (\(midLabel.bounds.height)) without scrolling")
        }
        XCTAssertEqual(editor.textContainer?.lineFragmentPadding ?? -1, 2, accuracy: 0.1, "Field editor lineFragmentPadding must match cell padding (2pt) immediately upon activation")
        if let editorClip = editor.superview as? NSClipView {
            XCTAssertEqual(editorClip.bounds.origin.y, 0, accuracy: 0.5, "Field editor clip view must not scroll vertically inside label (found \(editorClip.bounds.origin.y))")
        }
        XCTAssertEqual(midLabel.bounds.height, beforeLabelHeight, accuracy: 0.5, "Label height must not change when clicked")
        XCTAssertEqual(midLabel.convert(NSPoint.zero, to: docView).y, beforeLabelOriginInDoc, accuracy: 0.5, "Label y must not shift when clicked")
        XCTAssertEqual(clip.bounds.origin.y, targetY, accuracy: 1, "Scroll position must not jump when clicking a label (was \(targetY), now \(clip.bounds.origin.y))")

        // 3. Move to another pane while a label holds the field editor.
        tree.updateDimming(activeLeaf: rightLeaf, enabled: true)
        window.makeFirstResponder(rightLeaf)
        window.layoutIfNeeded()
        XCTAssertEqual(midLabel.bounds.height, beforeLabelHeight, accuracy: 0.5, "Label height must not change when moving to another pane")
        XCTAssertEqual(midLabel.convert(NSPoint.zero, to: docView).y, beforeLabelOriginInDoc, accuracy: 0.5, "Label y must not shift when moving to another pane")
        XCTAssertEqual(clip.bounds.origin.y, targetY, accuracy: 1, "Scroll position must not jump when resigning field editor to another pane (was \(targetY), now \(clip.bounds.origin.y))")
    }

    @MainActor
    func testImageInVerticalTurnDoesNotCrushMainTranscriptWidth() throws {
        _ = NSApplication.shared
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp"}"#.utf8))

        // Build a valid 400x300 PNG blob so buildImage takes the resolved-image thumbnail branch (maxW = 240).
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 400,
            pixelsHigh: 300,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        let pngData = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        let b64 = pngData.base64EncodedString()
        let blobId = SHA256.hash(data: pngData).map { String(format: "%02x", $0) }.joined()
        session.handleApcPayload(Data("b;mime=image/png;\(b64)".utf8))

        session.handleApcPayload(Data(#"""
f;{"sf":"s:1","s":1,"ops":[
  ["add","main","s:1",null,{"id":"main","k":"col"}],
  ["add","t1","main",null,{"id":"t1","k":"col","p":{"role":"omp.assistant"}}],
  ["add","tool1","t1",null,{"id":"tool1","k":"tool","p":{"title":"read","status":"ok","collapsed":false}}],
  ["add","img1","tool1",null,{"id":"img1","k":"image","p":{"blob":"\#(blobId)","w":400,"h":300}}],
  ["add","t2","main",null,{"id":"t2","k":"col","p":{"role":"omp.assistant"}}],
  ["add","m2","t2",null,{"id":"m2","k":"md","p":{"text":"This assistant response must span the full pane width rather than collapsing to the 240pt image thumbnail width."}}]
]}
"""#.utf8))

        let view = TspSurfaceView(session: session)
        view.frame = NSRect(x: 0, y: 0, width: 860, height: 600)
        view.renderNow()
        view.layoutSubtreeIfNeeded()

        func findLabels(_ v: NSView) -> [TspSelectableLabel] {
            var out: [TspSelectableLabel] = []
            if let l = v as? TspSelectableLabel { out.append(l) }
            for sub in v.subviews { out.append(contentsOf: findLabels(sub)) }
            return out
        }
        func findImageViews(_ v: NSView) -> [NSImageView] {
            var out: [NSImageView] = []
            if let iv = v as? NSImageView { out.append(iv) }
            for sub in v.subviews { out.append(contentsOf: findImageViews(sub)) }
            return out
        }

        let responseLabel = try XCTUnwrap(findLabels(view).first { $0.stringValue.contains("full pane width") })
        XCTAssertGreaterThan(responseLabel.bounds.width, 750, "Assistant output must use full pane width (~816pt), not collapse to thumbnail width (\(responseLabel.bounds.width))")

        let imgView = try XCTUnwrap(findImageViews(view).first { $0.bounds.width >= 100 })
        XCTAssertEqual(imgView.bounds.width, 240, accuracy: 2, "Image thumbnail should stay at its 240pt display width")
    }

    @MainActor
    func testSubmittedPromptClearsEditorEvenWithUnackedEditAfterMentionEscapeEnter() throws {
        let editor = TspEditorTextView(frame: NSRect(x: 0, y: 0, width: 500, height: 80))
        editor.onEdit = { _, _, _, _, _, _, _ in }
        editor.onForwardKey = { _ in }

        // Type "check\n@foo" after omp had already echoed "check\n@fo", leaving the last edit unacked.
        editor.syncFromProgram(surfaceId: "s:1", nodeId: "input", text: "check\n@fo", cursorUtf16: 9)
        XCTAssertTrue(editor.shouldChangeText(in: NSRange(location: 9, length: 0), replacementString: "o"))
        editor.textStorage?.replaceCharacters(in: NSRange(location: 9, length: 0), with: "o")
        editor.didChangeText()
        XCTAssertEqual(editor.string, "check\n@foo")

        // Even WITHOUT pressing Return/Escape on editor (e.g. Escape+Enter arrived while focus was on terminal),
        // omp transitioning from non-empty text to "" after submit MUST clear the editor despite the unacked edit.
        editor.syncFromProgram(surfaceId: "s:1", nodeId: "input", text: "", cursorUtf16: 0)
        XCTAssertEqual(editor.string, "", "Post-submit empty text from omp must always clear the composer box")

        // Also verify Escape + Return directly on editor clears once omp echoes and resets to "".
        XCTAssertTrue(editor.shouldChangeText(in: NSRange(location: 0, length: 0), replacementString: "line1\n@model"))
        editor.textStorage?.replaceCharacters(in: NSRange(location: 0, length: 0), with: "line1\n@model")
        editor.didChangeText()
        let escEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}",
            isARepeat: false, keyCode: 0x35
        ))
        let returnEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
            isARepeat: false, keyCode: 0x24
        ))
        editor.keyDown(with: escEvent)
        editor.keyDown(with: returnEvent)
        editor.syncFromProgram(surfaceId: "s:1", nodeId: "input", text: "line1\n@model", cursorUtf16: 12)
        editor.syncFromProgram(surfaceId: "s:1", nodeId: "input", text: "", cursorUtf16: 0)
        XCTAssertEqual(editor.string, "", "Escape + Return submit must clear the composer box")
    }

    @MainActor
    func testUnrelatedEmptyDockSyncDoesNotClearUnackedRemoteTyping() throws {
        let editor = TspEditorTextView(frame: NSRect(x: 0, y: 0, width: 500, height: 80))
        var sentEdits: [(from: Int, to: Int, text: String, cursor: Int, len: Int)] = []
        editor.onEdit = { _, _, from, to, text, cursor, len in
            sentEdits.append((from, to, text, cursor, len))
        }

        // Empty composer; user starts typing over a high-latency remote link.
        editor.syncFromProgram(surfaceId: "s:1", nodeId: "input", text: "", cursorUtf16: 0)
        XCTAssertTrue(editor.shouldChangeText(in: NSRange(location: 0, length: 0), replacementString: "h"))
        editor.textStorage?.replaceCharacters(in: NSRange(location: 0, length: 0), with: "h")
        editor.didChangeText()
        XCTAssertTrue(editor.shouldChangeText(in: NSRange(location: 1, length: 0), replacementString: "ello world"))
        editor.textStorage?.replaceCharacters(in: NSRange(location: 1, length: 0), with: "ello world")
        editor.didChangeText()
        XCTAssertEqual(editor.string, "hello world")
        XCTAssertEqual(sentEdits.count, 1)

        // Before remote omp echoes "h", an unrelated dock/footer update re-syncs the editor with text "".
        editor.syncFromProgram(surfaceId: "s:1", nodeId: "input", text: "", cursorUtf16: 0)
        XCTAssertEqual(editor.string, "hello world", "Unrelated empty sync must not wipe unacked typing")

        // Once remote omp echoes "h", the queued tail "ello world" is sent with len=1.
        editor.syncFromProgram(surfaceId: "s:1", nodeId: "input", text: "h", cursorUtf16: 1)
        XCTAssertEqual(editor.string, "hello world")
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(sentEdits.count, 2)
        XCTAssertEqual(sentEdits[1].from, 1)
        XCTAssertEqual(sentEdits[1].to, 1)
        XCTAssertEqual(sentEdits[1].text, "ello world")
        XCTAssertEqual(sentEdits[1].len, 1)

        editor.syncFromProgram(surfaceId: "s:1", nodeId: "input", text: "hello world", cursorUtf16: 11)
        XCTAssertEqual(editor.string, "hello world")

        // If a slow echo ("hello world!") arrives after a retry was already sent ("hello world!?"),
        // clear the doomed retry and immediately send the diff ("?") against the new len instead of stalling.
        sentEdits.removeAll()
        XCTAssertTrue(editor.shouldChangeText(in: NSRange(location: 11, length: 0), replacementString: "!"))
        editor.textStorage?.replaceCharacters(in: NSRange(location: 11, length: 0), with: "!")
        editor.didChangeText()
        XCTAssertTrue(editor.shouldChangeText(in: NSRange(location: 12, length: 0), replacementString: "?"))
        editor.textStorage?.replaceCharacters(in: NSRange(location: 12, length: 0), with: "?")
        editor.didChangeText()
        RunLoop.main.run(until: Date().addingTimeInterval(0.65))
        XCTAssertEqual(sentEdits.count, 2, "Timeout should retry with combined diff from len=11")
        XCTAssertEqual(sentEdits[1].len, 11)

        // Slow echo of the first edit arrives; client immediately sends "?" with len=12.
        editor.syncFromProgram(surfaceId: "s:1", nodeId: "input", text: "hello world!", cursorUtf16: 12)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(editor.string, "hello world!?")
        XCTAssertEqual(sentEdits.count, 3)
        XCTAssertEqual(sentEdits[2].from, 12)
        XCTAssertEqual(sentEdits[2].to, 12)
        XCTAssertEqual(sentEdits[2].text, "?")
        XCTAssertEqual(sentEdits[2].len, 12)
    }

    @MainActor
    func testLazyHeaderResyncPreservesTypedPromptAndSyncsDraft() throws {
        _ = NSApplication.shared
        var mirrorEvents: [(sf: String, incarnation: UInt64, payload: String)] = []
        let session = TspSession(role: .mirror) { _ in }
        session.onMirrorInteraction = { sf, incarnation, data in
            mirrorEvents.append((sf, incarnation, String(decoding: data, as: UTF8.self)))
        }
        let hello = Data(#"q;{"q":"hello","v":[1],"features":["edit"]}"#.utf8)
        let open = Data(#"o;{"id":"s:1","mode":"inline","role":"omp.session","listen":true,"chat":true}"#.utf8)
        let frame = Data(#"""
f;{"sf":"s:1","s":1,"ops":[
  ["add","main","s:1",null,{"id":"main","k":"col"}],
  ["add","dock","s:1",null,{"id":"dock","k":"col"}],
  ["add","input","dock",null,{"id":"input","k":"editor","p":{"text":"","cursor":0}}],
  ["focus","input"]
]}
"""#.utf8)

        session.handleAppliedPayload(TspAppliedUpdate(payload: hello, surfaceID: nil, incarnation: nil, producerSequence: nil, updateSequence: 1, transient: false))
        session.handleAppliedPayload(TspAppliedUpdate(payload: open, surfaceID: "s:1", incarnation: 1, producerSequence: nil, updateSequence: 2, transient: false))
        session.handleAppliedPayload(TspAppliedUpdate(payload: frame, surfaceID: "s:1", incarnation: 1, producerSequence: 1, updateSequence: 3, transient: false))

        let view = TspSurfaceView(session: session)
        view.frame = NSRect(x: 0, y: 0, width: 700, height: 500)
        view.renderNow()

        // User starts typing while remote session is still loading.
        let editor = view.nativeEditorView
        XCTAssertTrue(editor.shouldChangeText(in: NSRange(location: 0, length: 0), replacementString: "check the remote logs"))
        editor.textStorage?.replaceCharacters(in: NSRange(location: 0, length: 0), with: "check the remote logs")
        editor.setSelectedRange(NSRange(location: 21, length: 0))
        editor.didChangeText()
        XCTAssertEqual(editor.string, "check the remote logs")
        mirrorEvents.removeAll()

        // Remote mux triggers a lazyRestoreHeader resync (reset: true, lazyHeader: true) for the same surface.
        view.isApplyingLazyHeader = true
        session.handleAppliedPayload(TspAppliedUpdate(payload: Data(), surfaceID: nil, incarnation: nil, producerSequence: nil, updateSequence: 4, transient: false, reset: true, lazyHeader: true))
        session.handleAppliedPayload(TspAppliedUpdate(payload: hello, surfaceID: nil, incarnation: nil, producerSequence: nil, updateSequence: 5, transient: false))
        session.handleAppliedPayload(TspAppliedUpdate(payload: open, surfaceID: "s:1", incarnation: 1, producerSequence: nil, updateSequence: 6, transient: false))
        session.handleAppliedPayload(TspAppliedUpdate(payload: frame, surfaceID: "s:1", incarnation: 1, producerSequence: 1, updateSequence: 7, transient: false))
        view.isApplyingLazyHeader = false
        view.renderNow()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertEqual(editor.string, "check the remote logs", "Lazy header resync must not wipe local prompt text")
        XCTAssertTrue(
            mirrorEvents.contains { $0.sf == "s:1" && $0.incarnation == 1 && $0.payload.contains("check the remote logs") },
            "Preserved prompt must be re-sent to remote omp after lazy header resync"
        )
    }

    @MainActor
    func testOmpSessionSurfaceReloadPreservesTypedPromptAndSyncsToNewSurface() throws {
        _ = NSApplication.shared
        var mirrorEvents: [(sf: String, incarnation: UInt64, payload: String)] = []
        let session = TspSession(role: .mirror) { _ in }
        session.onMirrorInteraction = { sf, incarnation, data in
            mirrorEvents.append((sf, incarnation, String(decoding: data, as: UTF8.self)))
        }
        let hello = Data(#"q;{"q":"hello","v":[1],"features":["edit"]}"#.utf8)
        let open1 = Data(#"o;{"id":"s:1","mode":"inline","role":"omp.session","listen":true,"chat":true}"#.utf8)
        let frame1 = Data(#"""
f;{"sf":"s:1","s":1,"ops":[
  ["add","main","s:1",null,{"id":"main","k":"col"}],
  ["add","dock","s:1",null,{"id":"dock","k":"col"}],
  ["add","input","dock",null,{"id":"input","k":"editor","p":{"text":"","cursor":0}}],
  ["focus","input"]
]}
"""#.utf8)

        session.handleAppliedPayload(TspAppliedUpdate(payload: hello, surfaceID: nil, incarnation: nil, producerSequence: nil, updateSequence: 1, transient: false))
        session.handleAppliedPayload(TspAppliedUpdate(payload: open1, surfaceID: "s:1", incarnation: 1, producerSequence: nil, updateSequence: 2, transient: false))
        session.handleAppliedPayload(TspAppliedUpdate(payload: frame1, surfaceID: "s:1", incarnation: 1, producerSequence: 1, updateSequence: 3, transient: false))

        let view = TspSurfaceView(session: session)
        view.frame = NSRect(x: 0, y: 0, width: 700, height: 500)
        view.renderNow()

        let editor = view.nativeEditorView
        XCTAssertTrue(editor.shouldChangeText(in: NSRange(location: 0, length: 0), replacementString: "fix the deploy"))
        editor.textStorage?.replaceCharacters(in: NSRange(location: 0, length: 0), with: "fix the deploy")
        editor.setSelectedRange(NSRange(location: 14, length: 0))
        editor.didChangeText()
        mirrorEvents.removeAll()

        // At the end of session resume load, omp opens a new incarnation of the inline omp.session surface with an empty composer.
        let open2 = Data(#"o;{"id":"s:2","mode":"inline","role":"omp.session","listen":true,"chat":true}"#.utf8)
        let frame2 = Data(#"""
f;{"sf":"s:2","s":1,"ops":[
  ["add","main","s:2",null,{"id":"main","k":"col"}],
  ["add","dock","s:2",null,{"id":"dock","k":"col"}],
  ["add","input2","dock",null,{"id":"input2","k":"editor","p":{"text":"","cursor":0}}],
  ["focus","input2"]
]}
"""#.utf8)
        session.handleAppliedPayload(TspAppliedUpdate(payload: open2, surfaceID: "s:2", incarnation: 2, producerSequence: nil, updateSequence: 4, transient: false))
        session.handleAppliedPayload(TspAppliedUpdate(payload: frame2, surfaceID: "s:2", incarnation: 2, producerSequence: 1, updateSequence: 5, transient: false))
        view.renderNow()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertEqual(editor.string, "fix the deploy", "Reloading inline omp.session surface with empty composer must preserve typed prompt")
        XCTAssertTrue(
            mirrorEvents.contains { $0.sf == "s:2" && $0.incarnation == 2 && $0.payload.contains("fix the deploy") },
            "Preserved prompt must be sent to the reloaded omp.session surface"
        )

        // Exiting back to shell (activeSurface == nil) must still clear the editor.
        session.handlePromptStart()
        view.renderNow()
        XCTAssertEqual(editor.string, "", "Exiting omp session must clear the editor")
    }

    @MainActor
    func testDockComposerNodeReplacementPreservesDraftWithoutLeakingToAskEditor() throws {
        let editor = TspEditorTextView(frame: NSRect(x: 0, y: 0, width: 500, height: 80))
        var sentEdits: [(nodeId: String, from: Int, to: Int, text: String, len: Int)] = []
        editor.onEdit = { _, nodeId, from, to, text, _, len in
            sentEdits.append((nodeId, from, to, text, len))
        }

        editor.syncFromProgram(surfaceId: "s:1", nodeId: "in1", text: "", cursorUtf16: 0, isDockComposer: true)
        XCTAssertTrue(editor.shouldChangeText(in: NSRange(location: 0, length: 0), replacementString: "continue loading"))
        editor.textStorage?.replaceCharacters(in: NSRange(location: 0, length: 0), with: "continue loading")
        editor.setSelectedRange(NSRange(location: 16, length: 0))
        editor.didChangeText()
        sentEdits.removeAll()

        // Dock rebuild replaces the composer node with a fresh empty editor node on the same surface.
        editor.syncFromProgram(surfaceId: "s:1", nodeId: "in2", text: "", cursorUtf16: 0, isDockComposer: true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(editor.string, "continue loading", "Replacing dock composer node with empty editor must preserve draft")
        XCTAssertEqual(sentEdits.count, 1)
        XCTAssertEqual(sentEdits[0].nodeId, "in2")
        XCTAssertEqual(sentEdits[0].text, "continue loading")
        XCTAssertEqual(sentEdits[0].len, 0)

        // Switching to a non-dock Ask editor must NOT leak the dock composer draft into Ask.
        editor.syncFromProgram(surfaceId: "s:1", nodeId: "ask-in", text: "", cursorUtf16: 0, isDockComposer: false)
        XCTAssertEqual(editor.string, "", "Switching from dock composer to Ask editor must clear to Ask's text")

        // Typing in Ask and returning to dock composer must NOT leak Ask text into dock composer.
        XCTAssertTrue(editor.shouldChangeText(in: NSRange(location: 0, length: 0), replacementString: "ask answer"))
        editor.textStorage?.replaceCharacters(in: NSRange(location: 0, length: 0), with: "ask answer")
        editor.didChangeText()
        editor.syncFromProgram(surfaceId: "s:1", nodeId: "in2", text: "", cursorUtf16: 0, isDockComposer: true)
        XCTAssertEqual(editor.string, "", "Switching from Ask editor back to dock composer must load dock's text")
    }

    @MainActor
    func testLateEchoAfterPendingEditTimeoutDoesNotClobberNewerLocalTyping() throws {
        let editor = TspEditorTextView(frame: NSRect(x: 0, y: 0, width: 500, height: 80))
        editor.pendingEditTimeoutSeconds = 0.02
        var sentEdits: [(from: Int, to: Int, text: String, len: Int)] = []
        editor.onEdit = { _, _, from, to, text, _, len in
            sentEdits.append((from, to, text, len))
        }

        editor.syncFromProgram(surfaceId: "s:1", nodeId: "input", text: "", cursorUtf16: 0, isDockComposer: true)
        XCTAssertTrue(editor.shouldChangeText(in: NSRange(location: 0, length: 0), replacementString: "h"))
        editor.textStorage?.replaceCharacters(in: NSRange(location: 0, length: 0), with: "h")
        editor.setSelectedRange(NSRange(location: 1, length: 0))
        editor.didChangeText()
        XCTAssertTrue(editor.shouldChangeText(in: NSRange(location: 1, length: 0), replacementString: "ello world"))
        editor.textStorage?.replaceCharacters(in: NSRange(location: 1, length: 0), with: "ello world")
        editor.setSelectedRange(NSRange(location: 11, length: 0))
        editor.didChangeText()

        // Wait past all 6 retry timeouts (7 * 0.02s = 0.14s) while remote omp is busy loading.
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        sentEdits.removeAll()

        // Remote omp finishes loading and echoes the first buffered edit "h".
        editor.pendingEditTimeoutSeconds = 0.5
        editor.syncFromProgram(surfaceId: "s:1", nodeId: "input", text: "h", cursorUtf16: 1, isDockComposer: true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(editor.string, "hello world", "Late echo after retry timeout must not wipe newer local typing")
        XCTAssertEqual(sentEdits.count, 1)
        XCTAssertEqual(sentEdits[0].from, 1)
        XCTAssertEqual(sentEdits[0].to, 1)
        XCTAssertEqual(sentEdits[0].text, "ello world")
        XCTAssertEqual(sentEdits[0].len, 1)
    }

    @MainActor
    func testTypoDecorUsesNormalTextColorAndSubtleDashedOrangeUnderline() throws {
        let editor = TspEditorTextView(frame: NSRect(x: 0, y: 0, width: 500, height: 80))
        let typoDecor = TspEditorDecor.parse(.array([
            .object([
                "from": .number(6),
                "to": .number(13),
                "s": .string("typo"),
            ]),
        ]))
        XCTAssertEqual(typoDecor.count, 1)
        XCTAssertTrue(typoDecor[0].isTypo)
        XCTAssertNil(typoDecor[0].resolvedForegroundColor, "Typo words must keep normal foreground text color instead of bright red")

        editor.syncFromProgram(surfaceId: "s:1", nodeId: "input", text: "hello wroldzz ok", cursorUtf16: 16, decor: typoDecor)
        let storage = try XCTUnwrap(editor.textStorage)
        let normalFg = try XCTUnwrap(storage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor)
        let typoFg = try XCTUnwrap(storage.attribute(.foregroundColor, at: 7, effectiveRange: nil) as? NSColor)
        XCTAssertEqual(typoFg, normalFg, "Typo word foreground color must match normal editor text")

        let underlineStyle = storage.attribute(.underlineStyle, at: 7, effectiveRange: nil) as? Int
        let expectedStyle = TspPalette.typoUnderlineStyle
        XCTAssertEqual(underlineStyle, expectedStyle, "Typo must use TspPalette.typoUnderlineStyle")

        let underlineColor = try XCTUnwrap((storage.attribute(.underlineColor, at: 7, effectiveRange: nil) as? NSColor)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(underlineColor.redComponent, underlineColor.blueComponent, "Typo underline should be warm light orange")
        XCTAssertGreaterThan(underlineColor.greenComponent, 0.55, "Typo underline should be light orange, not harsh red")
        XCTAssertLessThan(underlineColor.alphaComponent, 0.75, "Typo underline should be subtle")

        // Editing the misspelled word drops the overlapping typo decor and must immediately clear
        // the underline from the text storage (no stale orange underline bleeding onto new chars).
        let editRange = NSRange(location: 12, length: 1)
        XCTAssertTrue(editor.shouldChangeText(in: editRange, replacementString: ""))
        storage.replaceCharacters(in: editRange, with: "")
        editor.didChangeText()
        XCTAssertNil(storage.attribute(.underlineStyle, at: 7, effectiveRange: nil), "Editing a misspelled word must clear stale typo underline immediately")
        editor.syncFromProgram(surfaceId: "s:1", nodeId: "input", text: storage.string, cursorUtf16: 12)

        // Ctrl+. must forward to omp so spellcheck replacement suggestions open from the native editor.
        var forwarded: [NSEvent] = []
        editor.onForwardKey = { forwarded.append($0) }
        let ctrlDot = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.control],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: ".",
            charactersIgnoringModifiers: ".",
            isARepeat: false,
            keyCode: 0x2F
        ))
        editor.keyDown(with: ctrlDot)
        XCTAssertEqual(forwarded.count, 1, "Ctrl+. must forward to omp for spelling suggestions")
    }

    /// omp drops an `ev:edit` that arrives back-to-back with another and then rejects every later
    /// edit on the `len` mismatch, so a fast-typed ask answer was submitted truncated. The editor
    /// keeps one edit in flight, coalesces keys typed meanwhile, holds Return until omp holds every
    /// character, and resends from omp's last acknowledged text when an edit goes unanswered.
    @MainActor
    func testNativeEditorSendsOneEditAtATimeHoldsReturnAndResendsDroppedEdit() throws {
        let editor = TspEditorTextView(frame: NSRect(x: 0, y: 0, width: 500, height: 80))
        var events: [String] = []
        editor.onEdit = { _, _, from, to, text, cursor, len in
            events.append("edit:\(from)-\(to):\(text):c\(cursor):l\(len)")
        }
        editor.onForwardKey = { events.append("key:\($0.keyCode)") }
        func type(_ s: String) {
            let at = (editor.string as NSString).length
            XCTAssertTrue(editor.shouldChangeText(in: NSRange(location: at, length: 0), replacementString: s))
            editor.textStorage?.replaceCharacters(in: NSRange(location: at, length: 0), with: s)
            editor.didChangeText()
            editor.setSelectedRange(NSRange(location: at + (s as NSString).length, length: 0))
        }
        func spin(_ seconds: TimeInterval) {
            RunLoop.main.run(until: Date().addingTimeInterval(seconds))
        }
        let returnEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
            isARepeat: false, keyCode: 0x24
        ))

        editor.syncFromProgram(surfaceId: "s:1", nodeId: "input", text: "", cursorUtf16: 0)
        type("a")
        type("b")
        type("c")
        editor.keyDown(with: returnEvent)
        XCTAssertEqual(events, ["edit:0-0:a:c1:l0"], "Only one edit may be in flight; Return waits")

        editor.syncFromProgram(surfaceId: "s:1", nodeId: "input", text: "a", cursorUtf16: 1)
        spin(0.05)
        XCTAssertEqual(editor.string, "abc")
        XCTAssertEqual(events, ["edit:0-0:a:c1:l0", "edit:1-1:bc:c3:l1"], "Keys typed while in flight go as one edit on the ack")

        editor.syncFromProgram(surfaceId: "s:1", nodeId: "input", text: "abc", cursorUtf16: 3)
        spin(0.05)
        XCTAssertEqual(events.last, "key:36", "Return reaches omp only after it holds every character")

        // omp drops "x": no echo. The editor resends everything since the last ack.
        editor.syncFromProgram(surfaceId: "s:1", nodeId: "input", text: "", cursorUtf16: 0)
        events.removeAll()
        type("x")
        type("y")
        spin(0.7)
        XCTAssertEqual(events, ["edit:0-0:x:c1:l0", "edit:0-0:xy:c2:l0"])
        editor.syncFromProgram(surfaceId: "s:1", nodeId: "input", text: "xy", cursorUtf16: 2)
        XCTAssertEqual(editor.string, "xy")

        // Span diff never splits a surrogate pair.
        let span = TspEditorTextView.editSpan(from: "a😀b" as NSString, to: "a😃b" as NSString)
        XCTAssertEqual(span.from, 1)
        XCTAssertEqual(span.to, 3)
        XCTAssertEqual(span.text, "😃")
    }

    /// Return goes to omp to submit. The terminal's `interpretKeyEvents` can answer the editor (the
    /// active input context) with `insertNewline:`; that must not add a line under the prompt first.
    @MainActor
    func testForwardedReturnInsertsNoNewlineInNativeEditor() throws {
        _ = NSApplication.shared
        let editor = TspEditorTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 40))
        editor.isEditable = true
        editor.string = "hello"
        editor.setSelectedRange(NSRange(location: 5, length: 0))
        var forwarded: [UInt16] = []
        editor.onForwardKey = { event in
            forwarded.append(event.keyCode)
            editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            editor.insertText("\r", replacementRange: NSRange(location: NSNotFound, length: 0))
        }
        let returnKey = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 0x24
        ))
        editor.keyDown(with: returnKey)
        XCTAssertEqual(forwarded, [0x24])
        XCTAssertEqual(editor.string, "hello")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 5, length: 0))
    }

    @MainActor
    func testBlockquoteRendersWithDistinctContainerAndDoesNotShiftVerticallyOnClick() throws {
        _ = NSApplication.shared
        let md = """
        `198.13.252.83` (`node15` / `b200-node-15`) comment (updated `2026-12-12 04:04Z`):
        > Dead B200 GPU `0000:aa:00.0` (serial `1653425088170`) since 2026-11-25 (L2 DBE, Xid 48/79/119; falls back to `10de:2900`, Gen1). BoostRun ticket `BR-261126-9275`; drained/released by Particle (`fal-09`) 2026-12-01. 2026-12-09: BoostRun replacing two GPUs in slots 22 & 23 (VM `207.241.191.110`), waiting on vendor tracking/ETA (`PLAT-8421`).
        """
        let blocks = TspTextFormatter.parseMarkdownBlocks(md)
        XCTAssertEqual(blocks.count, 2)
        if case .blockquote(let qText, _) = blocks[1] {
            XCTAssertTrue(qText.contains("Dead B200 GPU"))
        } else {
            XCTFail("Expected second markdown block to be .blockquote")
        }

        // Verify inlineMarkdown assigns paragraphStyle to leading code spans too (prevents field-editor vertical jump).
        let captionAttr = TspTextFormatter.attributedString(forMarkdown: "`198.13.252.83` (`node15`):", sans: true)
        XCTAssertNotNil(captionAttr.attribute(.paragraphStyle, at: 0, effectiveRange: nil), "Leading inline code span must carry paragraphStyle")

        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp"}"#.utf8))
        let mdJson = try String(data: JSONSerialization.data(withJSONObject: md, options: [.fragmentsAllowed]), encoding: .utf8)!
        session.handleApcPayload(Data(#"f;{"sf":"s:1","s":1,"ops":[["add","main","s:1",null,{"id":"main","k":"col"}],["add","m1","main",null,{"id":"m1","k":"md","p":{"text":\#(mdJson)}}]]}"#.utf8))

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 400),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let view = TspSurfaceView(session: session)
        view.frame = NSRect(x: 0, y: 0, width: 760, height: 400)
        window.contentView = view
        view.renderNow()
        window.layoutIfNeeded()

        func findLabels(_ v: NSView) -> [TspSelectableLabel] {
            var out: [TspSelectableLabel] = []
            if let l = v as? TspSelectableLabel { out.append(l) }
            for sub in v.subviews { out.append(contentsOf: findLabels(sub)) }
            return out
        }
        func inkRowBounds(in target: NSView) -> (first: Int, last: Int)? {
            guard let rep = target.bitmapImageRepForCachingDisplay(in: target.bounds) else { return nil }
            target.cacheDisplay(in: target.bounds, to: rep)
            var first: Int?
            var last: Int?
            for y in 0..<rep.pixelsHigh {
                for x in 0..<rep.pixelsWide {
                    if let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                       c.alphaComponent > 0.05 && (c.redComponent > 0.08 || c.greenComponent > 0.08 || c.blueComponent > 0.08) {
                        if first == nil { first = y }
                        last = y
                        break
                    }
                }
            }
            guard let first, let last else { return nil }
            return (first, last)
        }

        let labels = findLabels(view)
        let quoteLabel = try XCTUnwrap(labels.first { $0.stringValue.contains("Dead B200 GPU") })
        let quoteContainer = try XCTUnwrap(quoteLabel.superview)
        XCTAssertGreaterThanOrEqual(quoteLabel.frame.minY, 6, "Blockquote must have clear top padding")
        XCTAssertGreaterThanOrEqual(quoteLabel.alignmentRect(forFrame: quoteLabel.frame).minX, 12, "Blockquote must have left rail + padding")
        XCTAssertGreaterThanOrEqual(quoteContainer.bounds.height - quoteLabel.frame.maxY, 6, "Blockquote must have clear bottom padding")

        // Verify clicking BOTH the caption (starting with inline code) and the blockquote label does not shift text vertically.
        let captionLabel = try XCTUnwrap(labels.first { $0.stringValue.contains("198.13.252.83") })
        for targetLabel in [captionLabel, quoteLabel] {
            let before = try XCTUnwrap(inkRowBounds(in: targetLabel))
            targetLabel.selectText(nil)
            window.layoutIfNeeded()
            if let ed = targetLabel.currentEditor() as? NSTextView {
                ed.setSelectedRange(NSRange(location: 0, length: 0))
            }
            window.layoutIfNeeded()
            let during = try XCTUnwrap(inkRowBounds(in: targetLabel))
            XCTAssertEqual(before.first, during.first, accuracy: 2, "Top glyph row shifted vertically on click: before=\(before.first), during=\(during.first)")
            XCTAssertEqual(before.last, during.last, accuracy: 2, "Bottom glyph row shifted vertically on click: before=\(before.last), during=\(during.last)")
            window.makeFirstResponder(nil)
        }
    }

    @MainActor
    func testComposerPasteRoutesPlainTextViaTerminalPasteNormalizingCrlfAndRejectsNilReplacementDesync() throws {
        let editor = TspEditorTextView(frame: NSRect(x: 0, y: 0, width: 500, height: 80))
        var pastedToTerminal: [String] = []
        var edits: [String] = []
        editor.onPasteTextToTerminal = { text in pastedToTerminal.append(text) }
        editor.onEdit = { _, _, from, to, text, cursor, len in
            edits.append("\(from)-\(to):\(text):c\(cursor):l\(len)")
        }
        editor.syncFromProgram(surfaceId: "s:1", nodeId: "input", text: "", cursorUtf16: 0)

        // 1. Pasting plain text with CRLF routes through onPasteTextToTerminal with normalized LF
        //    so omp stays authoritative and never submits stale older text on Enter.
        let pb = NSPasteboard.general
        let savedPb = pb.string(forType: .string)
        defer {
            pb.clearContents()
            if let savedPb { pb.setString(savedPb, forType: .string) }
        }
        pb.clearContents()
        pb.setString("first line\r\nsecond line", forType: .string)
        editor.paste(nil)
        XCTAssertEqual(pastedToTerminal, ["first line\nsecond line"])
        XCTAssertEqual(editor.string, "", "Local editor must wait for omp's authoritative post-paste frame")

        // 2. Attributed-only local mutation (`replacementString == nil`) must be rejected so local text never diverges from omp.
        XCTAssertFalse(editor.shouldChangeText(in: NSRange(location: 0, length: 0), replacementString: nil))
        XCTAssertTrue(edits.isEmpty)
    }

    @MainActor
    func testResponseLeftAlignmentDuplicateCompactionCollapseMultiParagraphQuoteAndActiveInactiveLineStability() throws {
        _ = NSApplication.shared
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp","font":"sans"}"#.utf8))

        let quoteMd = """
        > Hey team, could you check the leaf switch side for Rail 0 on `br-chl1-b200-tlv1-20` (`198.13.252.61`)?
        >
        > - Port: `0000:19:00.0` | MAC `c4:70:bd:50:82:5e`
        > - Host `mlxlink` shows it admin UP, stuck in `Polling` / `ETH_AN_FSM_ENABLE`
        >
        > This node is actively in use, so please don't reboot.
        """
        let multiLineMd = """
        Could you check the leaf switch port side first? This node is actively serving traffic — please do not reboot or take it offline. If physical work (reseat/optic swap) is needed, let us know and we'll schedule a maintenance window with our customer.
        """
        let quoteJson = try String(data: JSONSerialization.data(withJSONObject: quoteMd, options: [.fragmentsAllowed]), encoding: .utf8)!
        let multiJson = try String(data: JSONSerialization.data(withJSONObject: multiLineMd, options: [.fragmentsAllowed]), encoding: .utf8)!

        let frame = #"""
        f;{"sf":"s:1","s":1,"ops":[
          ["add","main","s:1",null,{"id":"main","k":"col","c":[
            {"id":"c1","k":"section","p":{"role":"omp.compaction","head":[{"t":"\uF0F3 Shaken \u2744 \u00B7 445K \u2192 183K tokens \u00B7 fallback from Spotlight","s":"muted"}]}},
            {"id":"c2","k":"card","p":{"role":"omp.compaction","head":[{"t":"\uF0F3 Shaken \u2744","s":"muted"}]}},
            {"id":"a1","k":"col","p":{"role":"omp.assistant"},"c":[
              {"id":"t1","k":"tool","p":{"name":"read","title":"Read","status":"done","frame":"inline","target":"customers/kling/vp/gpu-network-setup.sh.j2","meta":["43 lines"]}},
              {"id":"r1","k":"row","p":{"gap":"sm"},"c":[
                {"id":"r1/badicon","k":"icon","p":{"name":"unknown-nonexistent-icon"}},
                {"id":"r1/txt","k":"text","p":{"text":"Aligned row text"}}
              ]},
              {"id":"q1","k":"md","p":{"text":\#(quoteJson)}},
              {"id":"m1","k":"md","p":{"text":\#(multiJson)}}
            ]},
            {"id":"recap","k":"row","p":{"role":"omp.recap"},"c":[{"id":"recap/t","k":"text","p":{"text":"Checked nodes"}}]}
          ]}],
          ["add","dock","s:1",null,{"id":"dock","k":"col","c":[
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
            {"id":"gap","k":"col","p":{"role":"omp.editor-gap"}},
            {"id":"sp","k":"spacer","p":{"size":"lg"}},
            {"id":"ed","k":"col","p":{"role":"omp.editor"},"c":[
              {"id":"chips","k":"row","p":{"role":"omp.composer.chips","gap":"sm"},"c":[
                {"id":"chip1","k":"card","p":{"role":"omp.composer.chip","head":[{"t":"#1","s":"strong"}]},"c":[
                  {"id":"chip1/img","k":"image","p":{"alt":"#1"}},
                  {"id":"chip1/dim","k":"text","p":{"text":"1568x293"}}
                ]}
              ]},
              {"id":"line","k":"row","p":{"role":"omp.composer.line"},"c":[
                {"id":"input","k":"editor","p":{"text":"hello","cursor":5}}
              ]}
            ]}
          ]}],
          ["focus","input"]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 700),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let view = TspSurfaceView(session: session)
        view.sessionNameProvider = { "SLASH: Fix cterm" }
        view.frame = NSRect(x: 0, y: 0, width: 760, height: 700)
        window.contentView = view
        view.renderNow()
        window.layoutIfNeeded()

        func findLabels(_ v: NSView) -> [TspSelectableLabel] {
            var out: [TspSelectableLabel] = []
            if let l = v as? TspSelectableLabel { out.append(l) }
            for sub in v.subviews { out.append(contentsOf: findLabels(sub)) }
            return out
        }

        let labels = findLabels(view)

        // 1. Duplicate `Shaken` compaction stub must be collapsed (only 1 Shaken label, with full token info, no snowflake).
        let shakenLabels = labels.filter { $0.stringValue.contains("Shaken") }
        XCTAssertEqual(shakenLabels.count, 1, "Back-to-back duplicate Shaken compaction nodes must collapse to one")
        XCTAssertTrue(shakenLabels[0].stringValue.contains("445K"))
        XCTAssertFalse(shakenLabels[0].stringValue.contains("\u{2744}"))

        // 2. Multi-paragraph blockquote with bare `>` lines must NOT render literal `>` characters.
        let quoteLabel = try XCTUnwrap(labels.first { $0.stringValue.contains("Hey team") })
        XCTAssertFalse(quoteLabel.stringValue.contains("\n>"), "Bare > lines inside blockquote must become paragraph breaks, not literal '>'")

        // 3. Tool (`Read`), unmapped-icon row (`Aligned row text`), prose (`Could you check`), compaction (`Shaken`),
        //    and recap (`Recap: Checked nodes`) must ALL share the exact same left edge.
        let readLabel = try XCTUnwrap(labels.first { $0.stringValue == "Read" })
        XCTAssertTrue(labels.contains { $0.stringValue == "43 lines" })
        // The tool head leads with its icon; that leading edge lines up with prose.
        let readLead = try XCTUnwrap((readLabel.superview as? NSStackView)?.arrangedSubviews.first)
        let rowLabel = try XCTUnwrap(labels.first { $0.stringValue == "Aligned row text" })
        let proseLabel = try XCTUnwrap(labels.first { $0.stringValue.contains("Could you check the leaf switch") })
        let recapLabel = try XCTUnwrap(labels.first { $0.stringValue.contains("Recap: Checked nodes") })

        let baseX = proseLabel.convert(NSPoint.zero, to: view).x
        // Label glyphs start 2pt inside the field; the icon may sit on that glyph edge.
        XCTAssertEqual(readLead.convert(NSPoint.zero, to: view).x, baseX + 1, accuracy: 1.0, "Inline Read tool must align with prose")
        XCTAssertEqual(rowLabel.convert(NSPoint.zero, to: view).x, baseX, accuracy: 1.0, "Unmapped icon must not indent row text")
        XCTAssertEqual(shakenLabels[0].convert(NSPoint.zero, to: view).x, baseX, accuracy: 1.0, "Compaction marker must align with prose")
        XCTAssertEqual(recapLabel.convert(NSPoint.zero, to: view).x, baseX, accuracy: 1.0, "Recap line must align with prose")

        // 4. Multiline prose label height must comfortably exceed NSLayoutManager usedRect (never clips last line when inactive).
        let attr = proseLabel.attributedStringValue
        let storage = NSTextStorage(attributedString: attr)
        let container = NSTextContainer(containerSize: NSSize(width: proseLabel.bounds.width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 2
        let lm = NSLayoutManager()
        lm.addTextContainer(container)
        storage.addLayoutManager(lm)
        lm.ensureLayout(for: container)
        let usedH = lm.usedRect(for: container).height
        XCTAssertGreaterThanOrEqual(proseLabel.bounds.height, usedH, "Label height (\(proseLabel.bounds.height)) must fit full wrapped text (\(usedH)) so last line never disappears")

        // 5. Dock working spinner + image chip must sit tightly stacked (no huge void between spinner and chip).
        // `view` (TspSurfaceView) is unflipped (y=0 at bottom), so `stopLabel` sits above `chipCard` (larger y).
        let stopLabel = try XCTUnwrap(labels.first { $0.stringValue == "Stop" })
        let chipDimLabel = try XCTUnwrap(labels.first { $0.stringValue == "1568x293" })
        let chipCard = try XCTUnwrap(chipDimLabel.superview?.superview)
        let stopBottomY = view.convert(NSPoint(x: 0, y: stopLabel.bounds.maxY), from: stopLabel).y
        let chipTopY = view.convert(NSPoint(x: 0, y: 0), from: chipCard).y
        let gap = stopBottomY - chipTopY
        XCTAssertGreaterThanOrEqual(gap, 2, "Working row and image chip should have small clean spacing")
        XCTAssertLessThanOrEqual(gap, 16, "Working row must not float far above image chip (got \(gap)pt gap)")
    }

    @MainActor
    func testThinkingSectionLiveRendersFullHeaderWithTextElapsedAndRateWithoutClipping() throws {
        _ = NSApplication.shared
        let session = TspSession(role: .authoritative, writePty: { _ in })
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","undo","send"],"ver":"19.5.1"}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp","role":"omp.session"}"#.utf8))
        let frame = #"""
        f;{"sf":"s:1","s":1,"ops":[
          ["add","main","s:1",null,{"id":"main","k":"col"}],
          ["add","dock","s:1",null,{"id":"dock","k":"col"}],
          ["add","layer","s:1",null,{"id":"layer","k":"col"}],
          ["add","a1","main",null,{"id":"a1","k":"col","p":{"role":"omp.assistant"},"c":[
            {"id":"a1/think","k":"section","p":{"role":"omp.thinking.live","collapsible":true,"collapsed":true},"c":[
              {"id":"a1/think/head","k":"row","p":{"key":"head","gap":"sm"},"c":[
                {"id":"a1/think/spin","k":"spinner","p":{"style":"starburst","role":"omp.thinking.spin"}},
                {"id":"a1/think/lbl","k":"text","p":{"spans":[{"t":"Thinking\u2026","s":"muted"}]}},
                {"id":"a1/think/el","k":"elapsed","p":{"age":12400,"format":"short"}},
                {"id":"a1/think/rate","k":"rate","p":{"value":42.5,"unit":"tok/s"}}
              ]},
              {"id":"a1/think/body","k":"md","p":{"key":"body","text":"Internal reasoning text"}}
            ]}
          ]}],
          ["add","ed","dock",null,{"id":"ed","k":"editor","p":{"text":"","cursor":0,"placeholder":"Ask anything..."}}],
          ["focus","ed"]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))

        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 820, height: 500),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.contentView = view
        view.frame = NSRect(x: 0, y: 0, width: 820, height: 500)
        view.renderNow()
        view.layoutSubtreeIfNeeded()

        func allLabels(_ v: NSView) -> [TspSelectableLabel] {
            var out: [TspSelectableLabel] = []
            if let l = v as? TspSelectableLabel { out.append(l) }
            for sub in v.subviews { out.append(contentsOf: allLabels(sub)) }
            return out
        }
        let labels = allLabels(view)
        let thinkingLbl = try XCTUnwrap(labels.first { $0.stringValue.contains("Thinking") }, "Thinking… text must not be clipped by nested NSStackView")
        let elapsedLbl = try XCTUnwrap(labels.first { $0.stringValue.contains("12.") }, "Elapsed timer must render beside Thinking…")
        let rateLbl = try XCTUnwrap(labels.first { $0.stringValue.contains("42.5 tok/s") }, "Rate node must render tok/s")
        XCTAssertGreaterThan(thinkingLbl.bounds.width, 40)
        XCTAssertGreaterThan(thinkingLbl.bounds.height, 10)
        XCTAssertLessThan(thinkingLbl.bounds.height, 26, "Thinking header must stay compact single-line")
        XCTAssertGreaterThan(elapsedLbl.bounds.width, 20)
        XCTAssertGreaterThan(rateLbl.bounds.width, 40)

        // Native editor in a `.fullSizeContentView` window must never get automatic titlebar contentInsets (vertical centering bug).
        func allScrollViews(_ v: NSView) -> [NSScrollView] {
            var out: [NSScrollView] = []
            if let sv = v as? NSScrollView { out.append(sv) }
            for sub in v.subviews { out.append(contentsOf: allScrollViews(sub)) }
            return out
        }
        let editorScroll = try XCTUnwrap(allScrollViews(view).first { $0.documentView is TspEditorTextView })
        let editorView = try XCTUnwrap(editorScroll.documentView as? TspEditorTextView)
        XCTAssertFalse(editorScroll.automaticallyAdjustsContentInsets, "Editor scroll view must disable automatic titlebar content insets")
        XCTAssertEqual(editorScroll.contentInsets.top, 0, accuracy: 0.1)
        XCTAssertEqual(editorScroll.contentView.bounds.origin.y, 0, accuracy: 0.1)
        XCTAssertEqual(editorView.frame.origin.y, 0, accuracy: 0.1)

        // Occluding TSP view defers background renders and skips work when re-shown without changes.
        view.setOccluded(true)
        session.handleApcPayload(Data(#"f;{"sf":"s:1","s":2,"ops":[["set","a1/think/body",{"text":"Updated while occluded"}]]}"#.utf8))
        XCTAssertFalse(view.isRenderScheduled, "Occluded TSP view must not schedule main-thread renders while hidden")
        view.setOccluded(false)
        XCTAssertEqual(view.debugInspectionState["active"] as? Bool, true)
    }

    @MainActor
    func testSnapcompactedDedupStripsPlane15PuaAndDockStaysCompactWithSpacerWrappers() throws {
        _ = NSApplication.shared
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","undo"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp","font":"sans"}"#.utf8))

        // Plane 15 Material Design Nerd Font glyph (\u{F0126}) inside a generic roleless card stub right after omp.compaction.
        let frame = #"""
        f;{"sf":"s:1","s":1,"ops":[
          ["add","main","s:1",null,{"id":"main","k":"col","c":[
            {"id":"c1","k":"section","p":{"role":"omp.compaction","head":[{"t":"Snapcompacted \u00B7 705K \u2192 83K tokens","s":"muted"}]}},
            {"id":"c2","k":"card","p":{"head":[{"t":"\uD83C\uDD26 Snapcompacted"}]}},
            {"id":"req","k":"row","p":{"role":"omp.marker.request"},"c":[
              {"id":"req/t","k":"text","p":{"text":"stream silent 1m55s"}}
            ]}
          ]}],
          ["add","dock","s:1",null,{"id":"dock","k":"col","c":[
            {"id":"status","k":"col","c":[
              {"id":"w","k":"row","p":{"role":"omp.working","align":"center","gap":"sm"},"c":[
                {"id":"w/spin","k":"spinner","p":{"style":"starburst","tone":"accent"}},
                {"id":"w/age","k":"elapsed","p":{"age":633000,"format":"short"}},
                {"id":"w/sep","k":"text","p":{"text":"·","role":"omp.working.sep"}},
                {"id":"w/lbl","k":"shimmer","p":{"spans":[{"t":"Running fast ctermTests scheme (UiSnapshotTests, TspTests, PaneTreeTests)"}],"role":"omp.working.label"}},
                {"id":"w/fill","k":"row","p":{"grow":1}},
                {"id":"w/stop","k":"row","p":{"role":"omp.working.stop","gap":"xs","align":"center"},"c":[
                  {"id":"w/stop/k","k":"kbd","p":{"keys":["esc"]}},
                  {"id":"w/stop/t","k":"text","p":{"text":"Stop"}}
                ]}
              ]}
            ]},
            {"id":"spacerWrap","k":"col","c":[{"id":"spacerWrap/sp","k":"spacer","p":{"size":"lg"}}]},
            {"id":"emptyFlex","k":"col","p":{"grow":1}},
            {"id":"emptyCard","k":"card"},
            {"id":"emptyChk","k":"checklist","p":{"items":[]}},
            {"id":"ed","k":"col","p":{"role":"omp.editor"},"c":[
              {"id":"line","k":"row","p":{"role":"omp.composer.line"},"c":[
                {"id":"input","k":"editor","p":{"text":"","cursor":0,"placeholder":"Ask"}}
              ]}
            ]}
          ]}],
          ["focus","input"]
        ]}
        """#
        // Also test a real Plane 15 PUA scalar (U+F0126 -> UTF-16 surrogate pair \uDB80\uDD26).
        let frameWithPlane15 = frame.replacingOccurrences(of: #"\uD83C\uDD26"#, with: #"\uDB80\uDD26"#)
        session.handleApcPayload(Data(frameWithPlane15.utf8))

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1000, height: 900),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        view.sessionNameProvider = { "SLASH: Fix UI layout and alignment" }
        view.frame = NSRect(x: 0, y: 0, width: 1000, height: 900)
        window.contentView = view
        view.renderNow()
        window.layoutIfNeeded()

        func allLabels(_ root: NSView) -> [NSTextField] {
            var out: [NSTextField] = []
            if let tf = root as? NSTextField { out.append(tf) }
            for sub in root.subviews { out.append(contentsOf: allLabels(sub)) }
            return out
        }

        let labels = allLabels(view)
        // 1. Duplicate Snapcompacted (even with Plane 15 PUA icon and roleless card) must collapse to a single borderless line.
        let snapLabels = labels.filter { $0.stringValue.contains("Snapcompacted") }
        XCTAssertEqual(snapLabels.count, 1, "Duplicate Snapcompacted must collapse to one, got \(snapLabels.map(\.stringValue))")
        XCTAssertTrue(snapLabels[0].stringValue.contains("705K"))
        XCTAssertEqual(snapLabels[0].superview?.layer?.borderWidth ?? 0, 0)

        // 2. Dock with working row, spacer-only wrapper col, empty grow col, empty card, and composer must stay tight.
        let stopLabel = try XCTUnwrap(labels.first { $0.stringValue == "Stop" })
        let titleLabel = try XCTUnwrap(labels.first { $0.stringValue.contains("SLASH: Fix UI layout") })
        let workingRow = try XCTUnwrap(stopLabel.superview?.superview)
        XCTAssertLessThanOrEqual(workingRow.frame.height, 32, "omp.working row must not bloat vertically (got \(workingRow.frame.height)pt)")
        let stopBottomY = view.convert(NSPoint(x: 0, y: stopLabel.bounds.maxY), from: stopLabel).y
        let titleTopY = view.convert(NSPoint(x: 0, y: 0), from: titleLabel).y
        let gap = stopBottomY - titleTopY
        XCTAssertGreaterThanOrEqual(gap, 2)
        XCTAssertLessThanOrEqual(gap, 16, "Gap between working row and composer title must stay tight (got \(gap)pt)")
        XCTAssertLessThanOrEqual(view.dockContainer.frame.height, 180, "Dock container must stay compact (got \(view.dockContainer.frame.height)pt)")
    }

    @MainActor
    func testCompactionSurfaceReopenResetsScrollPreservesFocusAndSupportsDragAndDrop() throws {
        _ = NSApplication.shared
        var outboundPty: [Data] = []
        let session = TspSession(role: .authoritative) { data in
            outboundPty.append(data)
        }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","undo"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp","font":"sans"}"#.utf8))

        // Build a tall initial conversation and scroll up away from bottom.
        var initialOps: [Any] = [
            ["add", "main", "s:1", NSNull(), ["id": "main", "k": "col"]],
            ["add", "dock", "s:1", NSNull(), ["id": "dock", "k": "col", "c": [
                ["id": "ed", "k": "col", "p": ["role": "omp.editor"], "c": [
                    ["id": "line", "k": "row", "p": ["role": "omp.composer.line"], "c": [
                        ["id": "input", "k": "editor", "p": ["text": "", "cursor": 0]]
                    ]]
                ]]
            ]]],
            ["focus", "input"],
        ]
        for i in 0..<25 {
            initialOps.append(["add", "m\(i)", "main", NSNull(), [
                "id": "m\(i)", "k": "md",
                "p": ["text": "Turn \(i): " + String(repeating: "Long transcript line before snapcompaction. ", count: 4)]
            ]])
        }
        let initialFrame = try JSONSerialization.data(withJSONObject: ["sf": "s:1", "s": 1, "ops": initialOps])
        session.handleApcPayload(Data("f;".utf8) + initialFrame)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 500),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let view = TspSurfaceView(session: session)
        var terminalFocusRequests = 0
        var pastedDrops: [String] = []
        view.isActivePaneProvider = { true }
        view.onRequestTerminalFirstResponder = { terminalFocusRequests += 1 }
        view.onPasteTextToTerminal = { text in pastedDrops.append(text) }
        view.frame = NSRect(x: 0, y: 0, width: 900, height: 500)
        window.contentView = view
        view.renderNow()
        window.layoutIfNeeded()

        // Scroll up to middle of transcript.
        let clip = view.mainScrollView.contentView
        let midY = floor(max(0, view.mainContentView.frame.height - clip.bounds.height) * 0.5)
        XCTAssertGreaterThan(midY, 200)
        clip.scroll(to: NSPoint(x: 0, y: midY))
        view.mainScrollView.reflectScrolledClipView(clip)

        // Simulate compaction reopening the SAME surface ID ("s:1", new incarnation), WITHOUT sending ["focus","input"],
        // plus a non-modal toast in `layer` and a live `omp.working` row in `dock`.
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp","font":"sans"}"#.utf8))
        let compactedFrame = #"""
        f;{"sf":"s:1","s":1,"ops":[
          ["add","main","s:1",null,{"id":"main","k":"col","c":[
            {"id":"cmp","k":"section","p":{"role":"omp.compaction","head":[{"t":"Snapcompacted \u00B7 705K \u2192 83K tokens","s":"muted"}]}},
            {"id":"a1","k":"col","p":{"role":"omp.assistant"},"c":[
              {"id":"a1/m","k":"md","p":{"text":"Post-compaction visible turn."}}
            ]}
          ]}],
          ["add","layer","s:1",null,{"id":"layer","k":"col","c":[
            {"id":"t1","k":"toast","p":{"text":"Snapcompacted","tone":"info"}}
          ]}],
          ["add","dock","s:1",null,{"id":"dock","k":"col","c":[
            {"id":"w","k":"row","p":{"role":"omp.working","align":"center","gap":"sm"},"c":[
              {"id":"w/spin","k":"spinner","p":{"tone":"accent"}},
              {"id":"w/lbl","k":"shimmer","p":{"spans":[{"t":"Reading TspTests"}],"role":"omp.working.label"}},
              {"id":"w/fill","k":"row","p":{"grow":1}}
            ]},
            {"id":"ed","k":"col","p":{"role":"omp.editor"},"c":[
              {"id":"line","k":"row","p":{"role":"omp.composer.line"},"c":[
                {"id":"input","k":"editor","p":{"text":"","cursor":0,"placeholder":"Ask"}}
              ]}
            ]}
          ]}]
        ]}
        """#
        session.handleApcPayload(Data(compactedFrame.utf8))
        view.renderNow()
        window.layoutIfNeeded()

        // 1. Scroll must reset cleanly to 0 (not stay stranded at midY > docHeight showing empty black screen).
        XCTAssertEqual(clip.bounds.origin.y, 0, accuracy: 1.0, "Compacted surface reopen must not leave scroll stranded past document end")

        // 2. Non-modal toast in layer must NOT be treated as a modal overlay, and editor must keep focus even when doc.focusedId is nil.
        XCTAssertFalse(session.hasModalLayerOverlay, "Toast in layer must not be treated as modal overlay")
        XCTAssertTrue(view.isUsingNativeEditor, "Inline dock composer must remain active even when focusedId is nil after compaction")
        XCTAssertTrue(window.firstResponder === view.nativeEditorView, "Native editor must retain focus after compaction")
        terminalFocusRequests = 0

        // 3. Updating omp.working.label while typing must update in-place without unmounting nativeEditorBox or stealing focus.
        let editorSuperviewBefore = view.nativeEditorBox.superview
        session.handleApcPayload(Data(#"f;{"sf":"s:1","s":2,"ops":[["set","w/lbl",{"spans":[{"t":"Editing TspSurfaceView.swift"}]}]]}"#.utf8))
        view.renderNow()
        XCTAssertTrue(view.nativeEditorBox.superview === editorSuperviewBefore, "Updating omp.working.label must not tear down dockContainer / unmount nativeEditorBox")
        XCTAssertTrue(window.firstResponder === view.nativeEditorView, "Native editor must never lose focus during working label updates")
        XCTAssertEqual(terminalFocusRequests, 0, "renderNow must not kick focus back to terminal while typing in inline dock editor")

        // 4. Drag-and-drop file URLs (including macOS file-reference URLs) must remain registered and resolve cleanly.
        XCTAssertTrue(view.nativeEditorView.registeredDraggedTypes.contains(.fileURL), "Native editor must explicitly register .fileURL for drag-and-drop")
        let tmpFile = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cterm drop test \(UUID().uuidString).png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: tmpFile)
        defer { try? FileManager.default.removeItem(at: tmpFile) }

        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        pb.clearContents()
        let refURL = (tmpFile as NSURL).fileReferenceURL() ?? tmpFile
        pb.writeObjects([refURL as NSURL])
        let resolved = try XCTUnwrap(TspSurfaceView.pasteText(from: pb, fileURLsOnly: true))
        XCTAssertFalse(resolved.contains("/.file/id="), "File-reference URLs must not leak /.file/id= paths (got \(resolved))")
        let expectedPath = ((refURL as NSURL).filePathURL ?? tmpFile).path
        XCTAssertEqual(resolved, ShellEscape.escape(expectedPath), "File-reference URLs must resolve to real escaped POSIX paths")
        _ = outboundPty
        _ = pastedDrops
    }

    // MARK: - Markdown list nesting, emphasis, clicks, compaction toast

    func testMarkdownBlocksNestedInListItemsAlignWithItemText() throws {
        let md = """
        1. Ran the command:

           ```sh
           sleep 45 && echo done
           ```

           The command exited cleanly.
        2. Read files.
           - nested child

        | Step | Result |
        |---|---|
        | 1 | ok |
        """
        let blocks = TspTextFormatter.parseMarkdownBlocks(md)
        XCTAssertEqual(blocks.count, 4)
        guard case let .code(_, codeText, codeIndent) = blocks[1] else { return XCTFail("expected code, got \(blocks[1])") }
        XCTAssertEqual(codeText, "sleep 45 && echo done", "fence indentation is stripped from code lines")
        XCTAssertEqual(codeIndent, 26, "code sits under the `1.` item text, not the marker")
        guard case let .table(_, _, _, tableIndent) = blocks[3] else { return XCTFail("expected table") }
        XCTAssertEqual(tableIndent, 0, "unindented table after the list is not nested")

        guard case let .prose(prose, list) = blocks[2] else { return XCTFail("expected prose") }
        let attr = TspTextFormatter.attributedString(forMarkdown: prose, sans: true, list: list)
        XCTAssertTrue(attr.string.hasPrefix("The command exited cleanly."), "continuation drops its indentation spaces")
        let continuation = try XCTUnwrap(attr.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
        XCTAssertEqual(continuation.firstLineHeadIndent, 26)
        XCTAssertEqual(continuation.headIndent, 26)
        let childRange = (attr.string as NSString).range(of: "nested child")
        let child = try XCTUnwrap(attr.attribute(.paragraphStyle, at: childRange.location, effectiveRange: nil) as? NSParagraphStyle)
        XCTAssertGreaterThanOrEqual(child.firstLineHeadIndent, 26, "nested marker never hangs left of the parent item text")
    }

    func testInlineBoldAndCodeInsideItalicRender() throws {
        let attr = TspTextFormatter.attributedString(forMarkdown: "a **bold** b *see `code` here*", sans: true)
        XCTAssertEqual(attr.string, "a bold b see code here")
        let ns = attr.string as NSString
        let boldFont = try XCTUnwrap(attr.attribute(.font, at: ns.range(of: "bold").location, effectiveRange: nil) as? NSFont)
        let plainFont = try XCTUnwrap(attr.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
        XCTAssertGreaterThan(
            NSFontManager.shared.weight(of: boldFont), NSFontManager.shared.weight(of: plainFont),
            "**bold** must render heavier than regular body text"
        )
        let codeFont = try XCTUnwrap(attr.attribute(.font, at: ns.range(of: "code").location, effectiveRange: nil) as? NSFont)
        XCTAssertTrue(codeFont.isFixedPitch, "`code` inside *italic* renders as inline code, not literal backticks")
        let seeFont = try XCTUnwrap(attr.attribute(.font, at: ns.range(of: "see").location, effectiveRange: nil) as? NSFont)
        XCTAssertTrue(NSFontManager.shared.traits(of: seeFont).contains(.italicFontMask))
    }

    @MainActor
    func testClickableBoxOwnsClicksOnSelectableLabels() {
        _ = NSApplication.shared
        let box = TspInteractiveBox(frame: NSRect(x: 0, y: 0, width: 200, height: 40))
        box.onClick = { _ in }
        let label = TspSelectableLabel(labelWithString: "No agents running")
        label.isSelectable = true
        label.frame = box.bounds
        box.addSubview(label)
        let container = NSView(frame: box.frame)
        container.addSubview(box)
        XCTAssertTrue(container.hitTest(NSPoint(x: 100, y: 20)) === box, "label text must not swallow the row's click")

        let inner = TspInteractiveBox(frame: NSRect(x: 0, y: 0, width: 40, height: 40))
        inner.onClick = { _ in }
        box.addSubview(inner)
        XCTAssertTrue(container.hitTest(NSPoint(x: 20, y: 20)) === inner, "nested interactive views keep their own clicks")
    }

    /// An ask option's `value` is its tag ("Recommended"); a click selects the option node itself.
    @MainActor
    func testAskOptionClickSelectsTheItemNotItsTag() throws {
        _ = NSApplication.shared
        var writes: [String] = []
        let session = TspSession(role: .authoritative) { writes.append(String(decoding: $0, as: UTF8.self)) }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","send"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp","role":"omp.session"}"#.utf8))
        session.handleApcPayload(Data(#"""
        f;{"sf":"s:1","s":1,"ops":[["add","main","s:1",null,{"id":"main","k":"col"}],["add","dock","s:1",null,{"id":"dock","k":"col"}],
        ["add","2","dock",null,{"id":"2","k":"col","p":{"role":"omp.editor.ask","gap":"md"},"c":[
        {"id":"2.question","k":"md","p":{"role":"omp.ask.question","text":"How should starved frames be handled?"}},
        {"id":"2.q0","k":"list","p":{"role":"omp.ask.options","selected":"2.q0/option:0"},"c":[
        {"id":"2.q0/option:0","k":"item","p":{"role":"omp.ask.option","label":[{"t":"Drop them"}]}},
        {"id":"2.q0/option:1","k":"item","p":{"role":"omp.ask.option","label":[{"t":"Park them"}],"value":[{"t":"Recommended"}],"tone":"accent"}}]},
        {"id":"2.actions","k":"row","p":{"role":"omp.actions"},"c":[{"id":"2.actions/submit","k":"button","p":{"role":"omp.btn","text":"Submit","tone":"accent","actions":{"click":"submit"}}}]}]}]]}
        """#.utf8))
        let view = TspSurfaceView(session: session)
        view.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        view.renderNow()

        func find(_ id: String, in root: NSView) -> NSView? {
            if root.identifier?.rawValue == "tsp:\(id)" { return root }
            for sub in root.subviews { if let hit = find(id, in: sub) { return hit } }
            return nil
        }
        let option = try XCTUnwrap(find("2.q0/option:1", in: view) as? TspInteractiveBox)
        let click = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
        writes.removeAll()
        option.onClick?(click)
        let select = try XCTUnwrap(writes.first { $0.contains(#""ev":"select""#) })
        XCTAssertTrue(select.contains(#""id":"2.q0""#), select)
        XCTAssertTrue(select.contains(#""item":"2.q0/option:1""#), select)
    }

    /// The inline ask's text field (an editor in `main`) holds the one native editor while focused;
    /// the dock composer yields it instead of taking it back on its rebuild.
    @MainActor
    func testFocusedInlineAskFieldKeepsNativeEditorOverDockComposer() throws {
        _ = NSApplication.shared
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","undo","send"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp","role":"omp.session"}"#.utf8))
        session.handleApcPayload(Data(#"""
        f;{"sf":"s:1","s":1,"ops":[["add","main","s:1",null,{"id":"main","k":"col"}],["add","dock","s:1",null,{"id":"dock","k":"col"}],
        ["add","t","main",null,{"id":"t","k":"col","p":{"role":"omp.ask.card"},"c":[{"id":"t.field","k":"col","p":{"role":"omp.ask.field"},"c":[
        {"id":"t.label","k":"text","p":{"role":"omp.ask.label","spans":[{"t":"What should a parked frame keep?"}]}},
        {"id":"u.input","k":"editor","p":{"text":"","cursor":0}}]}]}],
        ["add","k.input","dock",null,{"id":"k.input","k":"editor","p":{"text":"","cursor":0}}],
        ["focus","u.input"]]}
        """#.utf8))
        let view = TspSurfaceView(session: session)
        view.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        view.renderNow()
        XCTAssertTrue(view.nativeEditorBox.isDescendant(of: view.mainScrollView), "focused inline field shows the native editor")

        // While the inline ask card is active, the dock composer stays disabled even if focus leaves the field.
        session.handleApcPayload(Data(#"f;{"sf":"s:1","s":2,"ops":[["focus","k.input"]]}"#.utf8))
        view.renderNow()
        XCTAssertFalse(view.nativeEditorBox.isDescendant(of: view.dockContainer), "dock composer stays disabled while ask card is active")
        func find(_ id: String, in root: NSView) -> NSView? {
            if root.identifier?.rawValue == "tsp:\(id)" { return root }
            for sub in root.subviews { if let hit = find(id, in: sub) { return hit } }
            return nil
        }
        XCTAssertNotNil(find("u.input", in: view.mainScrollView), "the unfocused inline field keeps its static face")

        // Once the ask card is dismissed, the dock composer re-enables and takes the native editor back.
        session.handleApcPayload(Data(#"f;{"sf":"s:1","s":3,"ops":[["del","t"],["focus","k.input"]]}"#.utf8))
        view.renderNow()
        XCTAssertTrue(view.nativeEditorBox.isDescendant(of: view.dockContainer), "composer takes the native editor back after ask ends")
    }

    /// When a normal inline ask card (`omp.ask.card` with options) appears in `main` alongside the
    /// dock composer, the composer is disabled, keyboard focus shifts to the terminal/ask card (so
    /// Up/Down/Enter reach omp's question), `esc Cancel` aborts, and dismissing re-enables composer.
    @MainActor
    func testInlineAskCardDisablesComposerShiftsFocusAndEscCancelWorks() throws {
        _ = NSApplication.shared
        var writes: [Data] = []
        let session = TspSession(role: .authoritative) { writes.append($0) }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","undo","send"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp","role":"omp.session"}"#.utf8))
        session.handleApcPayload(Data(#"""
        f;{"sf":"s:1","s":1,"ops":[
          ["add","main","s:1",null,{"id":"main","k":"col"}],
          ["add","dock","s:1",null,{"id":"dock","k":"col","c":[
            {"id":"k.input","k":"editor","p":{"text":"","cursor":0}}
          ]}],
          ["focus","k.input"]
        ]}
        """#.utf8))

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: true)
        let view = TspSurfaceView(session: session)
        view.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        window.contentView = view
        view.isActivePaneProvider = { true }
        var terminalFocusRequests = 0
        view.onRequestTerminalFirstResponder = { terminalFocusRequests += 1 }
        view.renderNow()
        XCTAssertTrue(view.isUsingNativeEditor, "composer owns native editor before ask appears")
        XCTAssertTrue(window.firstResponder === view.nativeEditorView)

        // Now an inline ask card with radio options appears in `main`.
        writes.removeAll()
        terminalFocusRequests = 0
        session.handleApcPayload(Data(#"""
        f;{"sf":"s:1","s":2,"ops":[
          ["add","t","main",null,{"id":"t","k":"col","p":{"role":"omp.ask.card","gap":"md"},"c":[
            {"id":"t.head","k":"row","p":{"role":"omp.ask.card.head","gap":"sm"},"c":[
              {"id":"t.head/0","k":"text","p":{"role":"omp.ask.card.tag","spans":[{"t":"ask","s":"accent"}]}}
            ]},
            {"id":"t.opts","k":"list","p":{"role":"omp.ask.options","selected":"t.opts/0"},"c":[
              {"id":"t.opts/0","k":"item","p":{"role":"omp.ask.option","label":[{"t":"Option A"}]}},
              {"id":"t.opts/1","k":"item","p":{"role":"omp.ask.option","label":[{"t":"Option B"}]}}
            ]}
          ]}]
        ]}
        """#.utf8))
        view.renderNow()

        XCTAssertFalse(view.isUsingNativeEditor, "dock composer must be disabled while ask card is open")
        XCTAssertNil(view.nativeEditorBox.superview, "native editor must not stay mounted in disabled composer")
        XCTAssertGreaterThan(terminalFocusRequests, 0, "focus must shift away from composer to terminal/question")
        let focusWrites = writes.map { String(decoding: $0, as: UTF8.self) }
        XCTAssertTrue(focusWrites.contains { $0.contains(#""ev":"focus""#) && $0.contains(#""id":"t""#) },
                      "cterm must shift omp focus to the ask card: \(focusWrites)")

        // Clicking `esc Cancel` sends Escape (0x1B) when no explicit cancel button exists.
        func find(_ id: String, in root: NSView) -> NSView? {
            if root.identifier?.rawValue == id { return root }
            for sub in root.subviews { if let hit = find(id, in: sub) { return hit } }
            return nil
        }
        let escHint = try XCTUnwrap(find("tsp:ask.esc.cancel", in: view) as? TspInteractiveBox)
        let click = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
        writes.removeAll()
        escHint.onClick?(click)
        XCTAssertTrue(writes.contains(Data([0x1B])), "clicking esc Cancel sends Escape to PTY")

        // Removing the ask card re-enables the dock composer and restores native editor focus.
        session.handleApcPayload(Data(#"f;{"sf":"s:1","s":3,"ops":[["del","t"],["focus","k.input"]]}"#.utf8))
        view.renderNow()
        XCTAssertTrue(view.isUsingNativeEditor, "dock composer re-enables once ask card is gone")
        XCTAssertTrue(view.nativeEditorBox.isDescendant(of: view.dockContainer))
    }

    /// Regression: inline `omp.overlay.hook-select` / `omp.overlay.hook-confirm` dialogs (e.g.
    /// omp's `cfg://` setting-change approval prompt mounted in `dock` or `main` alongside the
    /// dock composer) must follow the standard ask path: disable the dock composer, release native
    /// editor focus to the terminal so Up/Down/Enter reach omp, support `esc Cancel`, and re-enable
    /// the composer on dismiss. An embedded `input` inside `omp.overlay.hook-input` / `hook-select`
    /// must still mount `nativeEditorBox` while the dock composer stays disabled.
    @MainActor
    func testInlineHookSelectDialogDisablesComposerShiftsFocusAndSupportsEmbeddedInput() throws {
        _ = NSApplication.shared
        var writes: [Data] = []
        let session = TspSession(role: .authoritative) { writes.append($0) }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","undo","send"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp","role":"omp.session"}"#.utf8))
        session.handleApcPayload(Data(#"""
        f;{"sf":"s:1","s":1,"ops":[
          ["add","main","s:1",null,{"id":"main","k":"col"}],
          ["add","dock","s:1",null,{"id":"dock","k":"col","c":[
            {"id":"k.input","k":"editor","p":{"text":"","cursor":0}}
          ]}],
          ["focus","k.input"]
        ]}
        """#.utf8))

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: true)
        let view = TspSurfaceView(session: session)
        view.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        window.contentView = view
        view.isActivePaneProvider = { true }
        var terminalFocusRequests = 0
        view.onRequestTerminalFirstResponder = { terminalFocusRequests += 1 }
        view.renderNow()
        XCTAssertTrue(view.isUsingNativeEditor, "composer owns native editor before dialog appears")
        XCTAssertTrue(window.firstResponder === view.nativeEditorView)

        // 1. Mount `omp.overlay.hook-select` in `dock` above the composer (the `cfg://` setting approval shape).
        writes.removeAll()
        terminalFocusRequests = 0
        session.handleApcPayload(Data(#"""
        f;{"sf":"s:1","s":2,"ops":[
          ["add","o","dock","k.input",{"id":"o","k":"col","p":{"role":"omp.overlay.hook-select"},"c":[
            {"id":"o/head","k":"col","p":{"role":"omp.hook-select.head","gap":"xs"},"c":[
              {"id":"o/title","k":"text","p":{"role":"omp.hook-select.title","spans":[{"t":"Allow setting change?"}]}}
            ]},
            {"id":"o/list","k":"list","p":{"role":"omp.hook-select.options","selected":"o/list/1","max":{"lines":6}},"c":[
              {"id":"o/list/0","k":"item","p":{"label":[{"t":"Always for this session"}]}},
              {"id":"o/list/1","k":"item","p":{"label":[{"t":"Allow once"}]}},
              {"id":"o/list/2","k":"item","p":{"label":[{"t":"Deny"}]}}
            ]}
          ]}]
        ]}
        """#.utf8))
        view.renderNow()

        XCTAssertFalse(view.isUsingNativeEditor, "dock composer must be disabled while hook-select is open")
        XCTAssertNil(view.nativeEditorBox.superview, "native editor must not stay mounted in disabled composer")
        XCTAssertGreaterThan(terminalFocusRequests, 0, "focus must shift away from composer to terminal so Up/Down/Enter work")
        let focusWrites = writes.map { String(decoding: $0, as: UTF8.self) }
        XCTAssertTrue(focusWrites.contains { $0.contains(#""ev":"focus""#) && $0.contains(#""id":"o""#) },
                      "cterm must shift omp focus to the hook-select dialog: \(focusWrites)")

        // Clicking `esc Cancel` sends Escape to PTY.
        func find(_ id: String, in root: NSView) -> NSView? {
            if root.identifier?.rawValue == id { return root }
            for sub in root.subviews { if let hit = find(id, in: sub) { return hit } }
            return nil
        }
        let escHint = try XCTUnwrap(find("tsp:ask.esc.cancel", in: view) as? TspInteractiveBox)
        let click = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
        writes.removeAll()
        escHint.onClick?(click)
        XCTAssertTrue(writes.contains(Data([0x1B])), "clicking esc Cancel sends Escape to PTY")

        // Dismissing re-enables the dock composer and restores native editor focus.
        session.handleApcPayload(Data(#"f;{"sf":"s:1","s":3,"ops":[["del","o"],["focus","k.input"]]}"#.utf8))
        view.renderNow()
        XCTAssertTrue(view.isUsingNativeEditor, "dock composer re-enables once hook-select is dismissed")
        XCTAssertTrue(view.nativeEditorBox.isDescendant(of: view.dockContainer))

        // 2. Same check when `omp.overlay.hook-confirm` is mounted in `main`.
        writes.removeAll()
        terminalFocusRequests = 0
        session.handleApcPayload(Data(#"""
        f;{"sf":"s:1","s":4,"ops":[
          ["add","c","main",null,{"id":"c","k":"col","p":{"role":"omp.overlay.hook-confirm"},"c":[
            {"id":"c/list","k":"list","p":{"role":"omp.hook-select.options","selected":"c/list/0","max":{"lines":6}},"c":[
              {"id":"c/list/0","k":"item","p":{"label":[{"t":"Allow once"}]}},
              {"id":"c/list/1","k":"item","p":{"label":[{"t":"Deny"}]}}
            ]}
          ]}]
        ]}
        """#.utf8))
        view.renderNow()
        XCTAssertFalse(view.isUsingNativeEditor, "dock composer must be disabled while hook-confirm is in main")
        XCTAssertNil(view.nativeEditorBox.superview)
        XCTAssertGreaterThan(terminalFocusRequests, 0)

        // 3. `omp.overlay.hook-input` with an embedded input inside `dock`: embedded input mounts
        // `nativeEditorBox` when focused, while the dock composer remains disabled.
        session.handleApcPayload(Data(#"""
        f;{"sf":"s:1","s":5,"ops":[
          ["del","c"],
          ["add","hi","dock","k.input",{"id":"hi","k":"col","p":{"role":"omp.overlay.hook-input"},"c":[
            {"id":"hi/field","k":"input","p":{"text":"","cursor":0,"placeholder":"Value"}}
          ]}],
          ["focus","hi"]
        ]}
        """#.utf8))
        view.renderNow()
        XCTAssertTrue(view.isUsingNativeEditor, "embedded input inside hook-input takes native editor")
        XCTAssertEqual(view.nativeEditorView.activeNodeId, "hi/field")
        XCTAssertNotNil(find("tsp:ask.esc.cancel", in: view), "dock composer remains disabled alongside hook-input")

        // 4. Generic non-overlay focused list in `dock` must not have focus stolen back by `userActivelyEditingInline`.
        session.handleApcPayload(Data(#"f;{"sf":"s:1","s":6,"ops":[["del","hi"],["focus","k.input"]]}"#.utf8))
        view.renderNow()
        XCTAssertTrue(view.isUsingNativeEditor)
        XCTAssertTrue(window.firstResponder === view.nativeEditorView)

        terminalFocusRequests = 0
        session.handleApcPayload(Data(#"""
        f;{"sf":"s:1","s":7,"ops":[
          ["add","gen","dock","k.input",{"id":"gen","k":"list","p":{"selected":"gen/0","max":{"lines":6}},"c":[
            {"id":"gen/0","k":"item","p":{"label":[{"t":"Yes"}]}},
            {"id":"gen/1","k":"item","p":{"label":[{"t":"No"}]}}
          ]}],
          ["focus","gen"]
        ]}
        """#.utf8))
        view.renderNow()
        XCTAssertFalse(view.isUsingNativeEditor, "explicit focus on a non-editor node must release native editor")
        XCTAssertGreaterThan(terminalFocusRequests, 0)
    }

    /// Regression: dock widgets such as autoresearch render keybind hints using `role: "omp.overlay.hints"`
    /// inside `dock`. That non-prompt role must NOT be treated as an active inline ask/prompt or disable
    /// the dock composer with "Answer the question above".
    @MainActor
    func testDockWidgetOverlayHintsDoesNotDisableComposer() throws {
        _ = NSApplication.shared
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","undo","send"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp","role":"omp.session"}"#.utf8))
        session.handleApcPayload(Data(#"""
        f;{"sf":"s:1","s":1,"ops":[
          ["add","main","s:1",null,{"id":"main","k":"col"}],
          ["add","dock","s:1",null,{"id":"dock","k":"col","c":[
            {"id":"w.ar","k":"row","p":{"gap":"sm"},"c":[
              {"id":"w.ar/txt","k":"text","p":{"spans":[{"t":"autoresearch 46 runs"}]}},
              {"id":"w.ar/hints","k":"row","p":{"role":"omp.overlay.hints","gap":"md"},"c":[
                {"id":"w.ar/hints/0","k":"row","p":{"gap":"xs"},"c":[
                  {"id":"w.ar/hints/0/k","k":"kbd","p":{"keys":"^x"}},
                  {"id":"w.ar/hints/0/l","k":"text","p":{"spans":[{"t":"expand"}]}}
                ]}
              ]}
            ]},
            {"id":"k.input","k":"editor","p":{"text":"","cursor":0}}
          ]}],
          ["focus","k.input"]
        ]}
        """#.utf8))

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: true)
        let view = TspSurfaceView(session: session)
        view.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        window.contentView = view
        view.isActivePaneProvider = { true }
        view.renderNow()

        func find(_ id: String, in root: NSView) -> NSView? {
            if root.identifier?.rawValue == id { return root }
            for sub in root.subviews { if let hit = find(id, in: sub) { return hit } }
            return nil
        }

        XCTAssertTrue(view.isUsingNativeEditor, "omp.overlay.hints in dock widget must not disable native editor")
        XCTAssertTrue(view.nativeEditorBox.isDescendant(of: view.dockContainer), "dock composer must remain mounted")
        XCTAssertTrue(window.firstResponder === view.nativeEditorView, "dock composer must retain keyboard focus")
        XCTAssertNil(find("tsp:ask.esc.cancel", in: view), "disabled ask composer placeholder must not appear")
        XCTAssertFalse(TspDocument.isInlinePromptRole("omp.overlay.hints"))
        XCTAssertFalse(TspDocument.isInlinePromptRole("omp.overlay.autoresearch"))
        XCTAssertTrue(TspDocument.isInlinePromptRole("omp.overlay.hook-select"))
        XCTAssertTrue(TspDocument.isInlinePromptRole("omp.overlay.hook-confirm"))
        XCTAssertTrue(TspDocument.isInlinePromptRole("omp.overlay.hook-input"))
        XCTAssertTrue(TspDocument.isInlinePromptRole("omp.overlay.hook-editor"))
        XCTAssertTrue(TspDocument.isInlinePromptRole("omp.overlay.permission"))
        XCTAssertTrue(TspDocument.isInlinePromptRole("omp.overlay.ask"))
        XCTAssertTrue(TspDocument.isInlinePromptRole("omp.overlay.planReview"))
    }

    /// Regression: selecting `Other…` in an `omp.ask.card` adds an `editor` child under the `item`
    /// node while `omp.ask.card` keeps focus. The embedded editor must mount `nativeEditorBox`, take
    /// keyboard focus (even when `dock` also rebuilds), accept clicks through the option's
    /// `TspInteractiveBox`, and release focus when another option is selected. Meanwhile, the
    /// disabled dock composer must keep its 64pt height and vertical position across option changes.
    @MainActor
    func testAskOtherOptionMountsInlineEditorAcceptsClicksAndKeepsDisabledComposerHeight() throws {
        _ = NSApplication.shared
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","undo","send"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp","role":"omp.session"}"#.utf8))
        session.handleApcPayload(Data(#"""
        f;{"sf":"s:1","s":1,"ops":[
          ["add","main","s:1",null,{"id":"main","k":"col","c":[
            {"id":"t","k":"col","p":{"role":"omp.ask.card","gap":"md"},"c":[
              {"id":"t.open","k":"col","p":{"role":"omp.ask.open"},"c":[
                {"id":"t.q","k":"md","p":{"role":"omp.ask.question","text":"Next step?"}},
                {"id":"t.opts","k":"list","p":{"role":"omp.ask.options","selected":"t.opts/o0"},"c":[
                  {"id":"t.opts/o0","k":"item","p":{"role":"omp.ask.option","label":[{"t":"Ship 0.72"}],"tone":"accent"}},
                  {"id":"t.opts/o1","k":"item","p":{"role":"omp.ask.option","label":[{"t":"Try another alpha"}]}},
                  {"id":"t.opts/other","k":"item","p":{"role":"omp.ask.option","label":[{"t":"Other…"}]}}
                ]}
              ]}
            ]}
          ]}],
          ["add","dock","s:1",null,{"id":"dock","k":"col","c":[
            {"id":"comp.line","k":"row","p":{"role":"omp.composer.line"},"c":[
              {"id":"k.input","k":"editor","p":{"text":"","cursor":0}},
              {"id":"k.mic","k":"button","p":{"role":"omp.composer.dictation","title":"Dictate","actions":{"click":"dictate"}}}
            ]}
          ]}],
          ["focus","t"]
        ]}
        """#.utf8))

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: true)
        let view = TspSurfaceView(session: session)
        view.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        window.contentView = view
        view.isActivePaneProvider = { true }
        var terminalFocusRequests = 0
        view.onRequestTerminalFirstResponder = { terminalFocusRequests += 1 }
        view.renderNow()
        view.layoutSubtreeIfNeeded()

        func find(_ id: String, in root: NSView) -> NSView? {
            if root.identifier?.rawValue == id { return root }
            for sub in root.subviews { if let hit = find(id, in: sub) { return hit } }
            return nil
        }

        // Disabled dock composer keeps full 3-line height and mounts no mic or submit buttons.
        let disabledBox0 = try XCTUnwrap(find("tsp:k.input", in: view.dockContainer))
        XCTAssertNil(find("tsp:cterm.composer.submit", in: view.dockContainer))
        XCTAssertNil(find("tsp:k.mic", in: view.dockContainer))
        let boxRect0 = disabledBox0.convert(disabledBox0.bounds, to: view.dockContainer)
        XCTAssertEqual(boxRect0.height, view.nativeEditorMinHeight, accuracy: 0.5, "disabled dock composer must preserve 3-line height")

        // Switching to the second radio option must not change composer height or vertical position.
        session.handleApcPayload(Data(#"""
        f;{"sf":"s:1","s":2,"ops":[
          ["set","t.opts",{"selected":"t.opts/o1"}],
          ["set","t.opts/o0",{"tone":null}],
          ["set","t.opts/o1",{"tone":"accent"}]
        ]}
        """#.utf8))
        view.renderNow()
        view.layoutSubtreeIfNeeded()
        let disabledBox1 = try XCTUnwrap(find("tsp:k.input", in: view.dockContainer))
        let boxRect1 = disabledBox1.convert(disabledBox1.bounds, to: view.dockContainer)
        XCTAssertEqual(boxRect1.height, view.nativeEditorMinHeight, accuracy: 0.5, "composer height must not shrink when changing option")
        XCTAssertEqual(boxRect1.minY, boxRect0.minY, accuracy: 0.5, "composer must not shift vertically when changing option")

        // Selecting Other… adds an embedded editor child under t.opts/other (and also touch dock to
        // verify rebuildDockContent does not clobber main's native editor focus).
        session.handleApcPayload(Data(#"""
        f;{"sf":"s:1","s":3,"ops":[
          ["set","t.opts",{"selected":"t.opts/other"}],
          ["set","t.opts/o1",{"tone":null}],
          ["add","t.opts/other/input","t.opts/other",null,{"id":"t.opts/other/input","k":"editor","p":{"placeholder":"type your own","sendable":false,"maxLines":4,"text":"","cursor":0}}],
          ["set","k.mic",{"title":"Dictate now"}]
        ]}
        """#.utf8))
        view.renderNow()
        view.layoutSubtreeIfNeeded()

        XCTAssertTrue(view.isUsingNativeEditor, "Other… editor must activate native editor")
        XCTAssertTrue(view.nativeEditorBox.isDescendant(of: view.mainScrollView), "Other… editor must mount inside ask card")
        XCTAssertEqual(view.nativeEditorView.activeNodeId, "t.opts/other/input")
        XCTAssertTrue(window.firstResponder === view.nativeEditorView, "Other… editor must receive keyboard focus")

        // Clicking inside the embedded editor must hit the editor, not be swallowed by the option row box.
        let otherOptionBox = try XCTUnwrap(find("tsp:t.opts/other", in: view.mainScrollView) as? TspInteractiveBox)
        let editorCenterInOption = view.nativeEditorBox.convert(
            NSPoint(x: view.nativeEditorBox.bounds.midX, y: view.nativeEditorBox.bounds.midY),
            to: otherOptionBox
        )
        let hit = otherOptionBox.hitTest(otherOptionBox.convert(editorCenterInOption, to: otherOptionBox.superview))
        XCTAssertTrue(hit?.isDescendant(of: view.nativeEditorBox) == true, "clicks inside Other… editor must reach the text view, got \(String(describing: hit))")

        // Deselecting Other… removes the embedded editor child and returns focus to the terminal.
        terminalFocusRequests = 0
        session.handleApcPayload(Data(#"""
        f;{"sf":"s:1","s":4,"ops":[
          ["del","t.opts/other/input"],
          ["set","t.opts",{"selected":"t.opts/o0"}],
          ["set","t.opts/o0",{"tone":"accent"}]
        ]}
        """#.utf8))
        view.renderNow()
        XCTAssertFalse(view.isUsingNativeEditor, "deselecting Other… must release native editor")
        XCTAssertNil(view.nativeEditorBox.superview, "native editor must unmount when Other… editor is removed")
        XCTAssertGreaterThan(terminalFocusRequests, 0, "focus must return to terminal for option navigation")
    }

    /// Regression: when an ask card arrives while a tab is occluded, its catch-up render is deferred.
    /// Switching back to that tab calls `focusNativeEditorIfEligible()` before the dock rebuilds; it
    /// must not ping-pong `makeFirstResponder` with the terminal view until stack overflow.
    @MainActor
    func testAskArrivingWhileOccludedDoesNotRecurseOnTabFocus() throws {
        final class FakeTerminalHostView: NSView {
            weak var tspOverlayView: TspSurfaceView?
            var becomeFirstResponderCount = 0

            override var acceptsFirstResponder: Bool { true }

            override func becomeFirstResponder() -> Bool {
                let accepted = super.becomeFirstResponder()
                if accepted {
                    becomeFirstResponderCount += 1
                    if becomeFirstResponderCount > 10 {
                        // Break infinite recursion so a regression fails cleanly instead of overflowing the stack.
                        return accepted
                    }
                    _ = tspOverlayView?.focusNativeEditorIfEligible()
                }
                return accepted
            }
        }

        _ = NSApplication.shared
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","undo","send"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp","role":"omp.session"}"#.utf8))
        session.handleApcPayload(Data(#"""
        f;{"sf":"s:1","s":1,"ops":[
          ["add","main","s:1",null,{"id":"main","k":"col"}],
          ["add","dock","s:1",null,{"id":"dock","k":"col","c":[
            {"id":"k.input","k":"editor","p":{"text":"","cursor":0}}
          ]}],
          ["focus","k.input"]
        ]}
        """#.utf8))

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: true)
        let terminal = FakeTerminalHostView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        let view = TspSurfaceView(session: session)
        view.frame = terminal.bounds
        terminal.addSubview(view)
        terminal.tspOverlayView = view
        window.contentView = terminal
        view.isActivePaneProvider = { true }
        view.onRequestTerminalFirstResponder = { [weak window, weak terminal] in
            guard let window, let terminal, window.firstResponder !== terminal else { return }
            window.makeFirstResponder(terminal)
        }
        view.renderNow()
        XCTAssertTrue(view.isUsingNativeEditor)
        XCTAssertTrue(window.firstResponder === view.nativeEditorView)

        // Move tab to background (occluded, another tab owns first responder) and deliver an ask card while occluded.
        _ = window.makeFirstResponder(nil)
        view.setOccluded(true)
        session.handleApcPayload(Data(#"""
        f;{"sf":"s:1","s":2,"ops":[
          ["add","t","main",null,{"id":"t","k":"col","p":{"role":"omp.ask.card","gap":"md"},"c":[
            {"id":"t.opts","k":"list","p":{"role":"omp.ask.options","selected":"t.opts/0"},"c":[
              {"id":"t.opts/0","k":"item","p":{"role":"omp.ask.option","label":[{"t":"Option A"}]}}
            ]}
          ]}]
        ]}
        """#.utf8))

        // Switch back to the tab: `setOccluded(false)` defers rendering, then `mountSelectedTab()`
        // calls `focusNativeEditorIfEligible()` immediately.
        terminal.becomeFirstResponderCount = 0
        view.setOccluded(false)
        let focusedEditor = view.focusNativeEditorIfEligible()
        XCTAssertFalse(focusedEditor, "dock composer disabled for ask must not take first responder")
        XCTAssertLessThanOrEqual(terminal.becomeFirstResponderCount, 1, "must not ping-pong first responder with terminal")

        // Terminal becoming first responder while still pre-render must also not bounce back to editor.
        terminal.becomeFirstResponderCount = 0
        _ = window.makeFirstResponder(terminal)
        XCTAssertTrue(window.firstResponder === terminal)
        XCTAssertEqual(terminal.becomeFirstResponderCount, 1, "terminal must become first responder once without recursion")
    }

    /// omp focuses the dock ask card (it owns the keys) rather than its open text field: the field
    /// still takes the native editor over the composer, and keeps it while the user types.
    @MainActor
    func testTypingInFocusedDockAskCardFieldKeepsKeyboardFocus() throws {
        _ = NSApplication.shared
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","undo","send"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp","role":"omp.session"}"#.utf8))
        session.handleApcPayload(Data(#"""
        f;{"sf":"s:1","s":1,"ops":[["add","main","s:1",null,{"id":"main","k":"col"}],["add","dock","s:1",null,{"id":"dock","k":"col"}],
        ["add","a","dock",null,{"id":"a","k":"col","p":{"role":"omp.ask.card","gap":"md"},"c":[{"id":"a.q0","k":"col","p":{"role":"omp.ask.field"},"c":[
        {"id":"a.label","k":"text","p":{"role":"omp.ask.label","spans":[{"t":"What should a parked frame keep?"}]}},
        {"id":"a.input","k":"input","p":{"text":"","cursor":0,"sendable":false}}]}]}],
        ["add","k.input","dock",null,{"id":"k.input","k":"editor","p":{"text":"","cursor":0}}],
        ["focus","a"]]}
        """#.utf8))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: true)
        let view = TspSurfaceView(session: session)
        view.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        window.contentView = view
        view.isActivePaneProvider = { true }
        view.renderNow()
        XCTAssertEqual(view.nativeEditorView.activeNodeId, "a.input", "the card's field holds the native editor")
        XCTAssertTrue(window.firstResponder === view.nativeEditorView, "the focused card routes typing into its field")

        view.nativeEditorView.insertText("x", replacementRange: NSRange(location: NSNotFound, length: 0))
        session.handleApcPayload(Data(#"f;{"sf":"s:1","s":2,"ops":[["set","a.input",{"text":"x","cursor":1}]]}"#.utf8))
        view.renderNow()
        XCTAssertEqual(view.nativeEditorView.activeNodeId, "a.input")
        XCTAssertTrue(window.firstResponder === view.nativeEditorView, "focus left the field: \(String(describing: window.firstResponder))")
        XCTAssertEqual(view.nativeEditorView.string, "x")
    }

    /// Regression: typing in an `Other…` editor inside a docked `omp.ask.card` alongside `omp.tray`
    /// must update the editor in place (no dock teardown per keystroke), keep the ask question title
    /// visible, and never crush the tray card's doing line or action pill under the dock height cap.
    @MainActor
    func testDockAskCardOtherTypingUpdatesInPlaceAndNeverCrushesTitleOrTrayCard() throws {
        _ = NSApplication.shared
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","undo","send"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp","role":"omp.session"}"#.utf8))
        session.handleApcPayload(Data(#"""
        f;{"sf":"s:1","s":1,"ops":[
          ["add","main","s:1",null,{"id":"main","k":"col"}],
          ["add","dock","s:1",null,{"id":"dock","k":"col","c":[
            {"id":"status","k":"row","p":{"role":"omp.status"},"c":[
              {"id":"status.t","k":"text","p":{"text":"1m 23s · Working..."}}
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
                    {"id":"a.opts/other/input","k":"editor","p":{"text":"how about all remote config","cursor":27,"sendable":false}}
                  ]}
                ]}
              ]}
            ]},
            {"id":"k.input","k":"editor","p":{"text":"","cursor":0}}
          ]}],
          ["focus","a"]
        ]}
        """#.utf8))

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 520), styleMask: [.titled], backing: .buffered, defer: true)
        let view = TspSurfaceView(session: session)
        view.frame = NSRect(x: 0, y: 0, width: 800, height: 520)
        window.contentView = view
        view.isActivePaneProvider = { true }
        view.renderNow()
        view.layoutSubtreeIfNeeded()

        func findId(_ id: String, in root: NSView) -> NSView? {
            if root.identifier?.rawValue == id { return root }
            for sub in root.subviews { if let hit = findId(id, in: sub) { return hit } }
            return nil
        }

        func findLabel(containing needle: String, in root: NSView) -> NSTextField? {
            if let tf = root as? NSTextField, tf.stringValue.contains(needle) { return tf }
            for sub in root.subviews { if let hit = findLabel(containing: needle, in: sub) { return hit } }
            return nil
        }

        func assertDockHealthy(_ step: String) throws {
            let questionLabel = try XCTUnwrap(findLabel(containing: "MemberRecord", in: view.dockContainer), "\(step): ask question label missing")
            XCTAssertGreaterThanOrEqual(questionLabel.frame.height, 14, "\(step): ask question title crushed to \(questionLabel.frame.height)pt")

            let doingLabel = try XCTUnwrap(findLabel(containing: "Complete assignment thoroughly", in: view.dockContainer), "\(step): tray doing label missing")
            XCTAssertGreaterThanOrEqual(doingLabel.frame.height, 11, "\(step): tray doing label crushed to \(doingLabel.frame.height)pt")

            let metaLabel = try XCTUnwrap(findLabel(containing: "google/gemini-4-neon", in: view.dockContainer), "\(step): tray meta label missing")
            XCTAssertEqual(metaLabel.stringValue, "google/gemini-4-neon", "\(step): tray meta must strip tokens and cost")
            let lookPill = try XCTUnwrap(findId("tsp:tray.c1.look", in: view.dockContainer), "\(step): tray Look button missing")
            XCTAssertGreaterThanOrEqual(lookPill.frame.height, 16, "\(step): tray action pill crushed to \(lookPill.frame.height)pt")

            let doingRect = doingLabel.convert(doingLabel.bounds, to: view.dockContainer)
            let metaRect = metaLabel.convert(metaLabel.bounds, to: view.dockContainer)
            let lookRect = lookPill.convert(lookPill.bounds, to: view.dockContainer)
            XCTAssertFalse(metaRect.intersects(lookRect), "\(step): tray action pill overlaps meta label (\(lookRect) vs \(metaRect))")
            XCTAssertLessThan(metaRect.minY - doingRect.maxY, lookRect.minY - metaRect.maxY, "\(step): model line should sit closer to doing line than action button")

            let audit = ViewLayoutAudit.audit(view.dockContainer)
            XCTAssertTrue(audit.zeroSizeVisibleTexts.isEmpty, "\(step): zero-size texts: \(audit.zeroSizeVisibleTexts)")
            XCTAssertTrue(audit.clippedVisibleTexts.isEmpty, "\(step): clipped texts: \(audit.clippedVisibleTexts)")
            XCTAssertTrue(audit.siblingOverlaps.isEmpty, "\(step): sibling overlaps: \(audit.siblingOverlaps)")
        }

        try assertDockHealthy("initial")
        let initialDockStack = try XCTUnwrap(view.dockContainer.subviews.first)

        // Simulate typing characters into the Other… editor and receiving omp echoes.
        for (idx, suffix) in ["!", "!?", "!? "].enumerated() {
            let text = "how about all remote config" + suffix
            session.handleApcPayload(Data(#"f;{"sf":"s:1","s":\#(idx + 2),"ops":[["set","a.opts/other/input",{"text":"\#(text)","cursor":\#(text.utf16.count)}]]}"#.utf8))
            view.renderNow()
            view.layoutSubtreeIfNeeded()
            XCTAssertTrue(view.dockContainer.subviews.first === initialDockStack, "keystroke \(idx + 1) must update ask editor in place without rebuilding dock")
            try assertDockHealthy("keystroke \(idx + 1)")
        }

        // When the tray card carries an effort level, it appears on the model line while tokens/cost stay stripped.
        session.handleApcPayload(Data(#"f;{"sf":"s:1","s":5,"ops":[["set","tray.c1",{"effort":"high"}]]}"#.utf8))
        view.renderNow()
        view.layoutSubtreeIfNeeded()
        let metaWithEffort = try XCTUnwrap(findLabel(containing: "google/gemini-4-neon", in: view.dockContainer))
        XCTAssertEqual(metaWithEffort.stringValue, "google/gemini-4-neon · high")
    }

    @MainActor
    func testCompactionStatusToastCollapsesIntoCompactionLine() throws {
        _ = NSApplication.shared
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp"}"#.utf8))
        session.handleApcPayload(Data(#"""
        f;{"sf":"s:1","s":1,"ops":[["add","main","s:1",null,{"id":"main","k":"col"}],
        ["add","c1","main",null,{"id":"c1","k":"section","p":{"role":"omp.compaction","collapsible":true,"collapsed":true,"head":[{"t":"\uf083"},{"t":"Snapcompacted · 705K → 83K tokens"}]},"c":[{"id":"c1/0","k":"md","p":{"text":"summary"}}]}],
        ["add","t1","main",null,{"id":"t1","k":"toast","p":{"role":"omp.toast.status","text":"\uf083 Snapcompacted","ttl":2400}}]]}
        """#.utf8))
        let view = TspSurfaceView(session: session)
        view.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        view.renderNow()
        XCTAssertEqual(view.debugInspectionState["main_item_count"] as? Int, 1, "status toast duplicating the compaction line is dropped")
    }

    /// End-to-end mirror <-> authoritative round-trip for mobile composer typing "Do you work",
    /// receiving omp's echo, bumping subtreeVersion, and submitting CR.
    func testMirrorComposerEditEchoAndSubmitRoundTrip() {
        var hostPtyWrites: [Data] = []
        let authoritative = TspSession(role: .authoritative) { data in
            hostPtyWrites.append(data)
        }
        var clientPtyWrites: [Data] = []
        let mirror = TspSession(role: .mirror) { data in
            clientPtyWrites.append(data)
        }
        mirror.onMirrorInteraction = { surfaceID, incarnation, payload in
            authoritative.forwardClientInteraction(surfaceID: surfaceID, incarnation: incarnation, payload: payload)
        }

        // Authoritative receives omp hello + open + initial composer dock frame.
        authoritative.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","undo","send"]}"#.utf8))
        authoritative.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp","role":"omp.session","listen":true}"#.utf8))
        authoritative.handleApcPayload(Data(#"""
        f;{"sf":"s:1","s":1,"ops":[
          ["add","main","s:1",null,{"id":"main","k":"col"}],
          ["add","dock","s:1",null,{"id":"dock","k":"col"}],
          ["add","ed_wrap","dock",null,{"id":"ed_wrap","k":"col","p":{"role":"omp.editor"},"c":[
            {"id":"ctx","k":"meter","p":{"role":"omp.composer.context","value":0.02,"label":"2%","total":"1M","title":"Context 2% used\n18K of 1M tokens\nAuto-compact at 69%"}},
            {"id":"line","k":"row","p":{"role":"omp.composer.line"},"c":[
              {"id":"ed","k":"editor","p":{"text":"","cursor":0,"placeholder":"What are we cooking?"}}
            ]},
            {"id":"bar","k":"row","p":{"role":"omp.composer.bar"},"c":[
              {"id":"m","k":"row","p":{"role":"omp.composer.model"},"c":[{"id":"mn","k":"text","p":{"text":"Gemini 4 Neon"}}]},
              {"id":"ef","k":"row","p":{"role":"omp.composer.effort"},"c":[{"id":"et","k":"text","p":{"text":"medium"}}]},
              {"id":"sn","k":"kbd","p":{"role":"omp.composer.send","keys":["enter"]}}
            ]}
          ]}]
        ]}
        """#.utf8))

        // Restore canonical state onto the iOS mirror client.
        for update in authoritative.canonicalRestoreUpdates() {
            mirror.handleAppliedPayload(update)
        }
        XCTAssertTrue(mirror.supportsNativeEdit)
        let beforeVersion = mirror.activeSurface?.document.node("ed_wrap")?.subtreeVersion ?? 0

        // Mirror sends ev:edit for "Do you work".
        hostPtyWrites.removeAll()
        mirror.sendEdit(surfaceId: "s:1", nodeId: "ed", from: 0, to: 0, text: "Do you work", cursor: 11, len: 0)
        XCTAssertEqual(hostPtyWrites.count, 1)
        let forwarded = String(data: hostPtyWrites[0], encoding: .utf8) ?? ""
        XCTAssertTrue(forwarded.contains(#""ev":"edit""#))
        XCTAssertTrue(forwarded.contains(#""text":"Do you work""#))

        // Authoritative receives omp's echo frame and forwards it to the mirror.
        var appliedUpdates: [TspAppliedUpdate] = []
        authoritative.onAppliedUpdate = { appliedUpdates.append($0) }
        authoritative.handleApcPayload(Data(#"f;{"sf":"s:1","s":2,"ops":[["set","ed",{"text":"Do you work","cursor":11}]]}"#.utf8))
        XCTAssertEqual(appliedUpdates.count, 1)
        mirror.handleAppliedPayload(appliedUpdates[0])

        let afterVersion = mirror.activeSurface?.document.node("ed_wrap")?.subtreeVersion ?? 0
        XCTAssertGreaterThan(afterVersion, beforeVersion)
        XCTAssertEqual(mirror.activeSurface?.document.node("ed")?.props["text"]?.stringValue, "Do you work")

        // Mirror submits CR.
        mirror.sendRawPty(Data([0x0D]))
        XCTAssertEqual(clientPtyWrites, [Data([0x0D])])
    }

    func testSharedTspPaletteFontsIconsAndSyntaxHighlighter() {
        // Bundled Geist & Nerd Font fallback resolve cleanly.
        let body = TspPalette.unscaledBodyFont(size: 15, weight: .regular)
        XCTAssertGreaterThan(body.pointSize, 14)
        for icon in ["branch", "pr", "tool.bash", "skill", "lightbulb", "context.compaction", "sparkles", "gear"] {
            XCTAssertNotNil(TspPalette.symbolName(forIcon: icon))
        }
        for scalar: UInt32 in [0xF0EB, 0xF03E, 0xF15C, 0xF008, 0xF023, 0xF126] {
            XCTAssertNotNil(TspPalette.nerdSymbolNames[scalar])
        }
        let spans = TspSyntaxHighlighter.spans(for: "let x = 42 // comment", language: .swift)
        XCTAssertFalse(spans.isEmpty)
    }

    func testHelloAdvertisesHoldAndSessionEmitsHoldEvent() {
        XCTAssertTrue(TspCapabilities.supportedFeatures.contains("hold"))
        XCTAssertEqual(TspPalette.symbolName(forIcon: "mic"), "mic")

        var writes: [Data] = []
        let session = TspSession(writePty: { writes.append($0) })
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"features":["hold"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","listen":true}"#.utf8))
        let helloReply = writes.compactMap { String(data: $0, encoding: .utf8) }.first ?? ""
        XCTAssertTrue(helloReply.contains(#""hold""#))
        writes.removeAll()

        session.sendHold(surfaceId: "s:1", nodeId: "ed", key: "space", on: true)
        session.sendHold(surfaceId: "s:1", nodeId: "ed", key: "space", on: false)
        XCTAssertEqual(writes.count, 2)
        guard writes.count == 2 else { return }
        let onPayload = String(data: writes[0], encoding: .utf8) ?? ""
        let offPayload = String(data: writes[1], encoding: .utf8) ?? ""
        XCTAssertTrue(onPayload.contains(#""ev":"hold""#))
        XCTAssertTrue(onPayload.contains(#""id":"ed""#))
        XCTAssertTrue(onPayload.contains(#""key":"space""#))
        XCTAssertTrue(onPayload.contains(#""on":true"#))
        XCTAssertTrue(offPayload.contains(#""on":false"#))

        // Mirror sessions (used by mux-backed cTerm windows) must forward `hold` events.
        var mirrorPayloads: [Data] = []
        let mirror = TspSession(role: .mirror, writePty: { _ in })
        mirror.onMirrorInteraction = { _, _, data in mirrorPayloads.append(data) }
        mirror.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","listen":true}"#.utf8))
        mirror.sendHold(surfaceId: "s:1", nodeId: "ed", key: "space", on: true)
        mirror.sendHold(surfaceId: "s:1", nodeId: "ed", key: "space", on: false)
        XCTAssertEqual(mirrorPayloads.count, 2, "Mirror session must forward hold events to mux")
        if mirrorPayloads.count == 2 {
            let mOn = String(data: mirrorPayloads[0], encoding: .utf8) ?? ""
            let mOff = String(data: mirrorPayloads[1], encoding: .utf8) ?? ""
            XCTAssertTrue(mOn.contains(#""ev":"hold""#))
            XCTAssertTrue(mOn.contains(#""on":true"#))
            XCTAssertTrue(mOff.contains(#""on":false"#))
        }
    }

    @MainActor
    func testEditorHoldTapHoldRepeatAndRelease() {
        let window = NSWindow(
            contentRect: NSRect(x: -4000, y: -4000, width: 420, height: 120),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let tv = TspEditorTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 80))
        tv.isEditable = true
        window.contentView?.addSubview(tv)
        _ = window.makeFirstResponder(tv)
        tv.holdDurationSeconds = 0.03
        tv.syncFromProgram(surfaceId: "s:1", nodeId: "ed", text: "", cursorUtf16: 0, holdKeys: ["space", "shift+space", "f13"])

        var holdEvents: [(String, Bool)] = []
        tv.onEdit = { [weak tv] sf, id, from, to, text, cursor, _ in
            guard let tv else { return }
            let echoed = (tv.string as NSString).replacingCharacters(in: NSRange(location: from, length: to - from), with: text)
            DispatchQueue.main.async {
                tv.syncFromProgram(surfaceId: sf, nodeId: id, text: echoed, cursorUtf16: cursor, holdKeys: tv.holdKeys)
            }
        }
        tv.onHold = { _, _, key, on in
            holdEvents.append((key, on))
        }

        func makeKey(_ type: NSEvent.EventType, chars: String, keyCode: UInt16, mods: NSEvent.ModifierFlags = [], repeat isRepeat: Bool = false) -> NSEvent {
            NSEvent.keyEvent(
                with: type,
                location: .zero,
                modifierFlags: mods,
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: 0,
                context: nil,
                characters: chars,
                charactersIgnoringModifiers: chars,
                isARepeat: isRepeat,
                keyCode: keyCode
            )!
        }

        // 1. Chord matching helper checks.
        XCTAssertEqual(TspEditorTextView.matchingHoldKey(for: makeKey(.keyDown, chars: " ", keyCode: 0x31), in: tv.holdKeys), "space")
        XCTAssertEqual(TspEditorTextView.matchingHoldKey(for: makeKey(.keyDown, chars: " ", keyCode: 0x31, mods: .shift), in: tv.holdKeys), "shift+space")
        XCTAssertEqual(TspEditorTextView.matchingHoldKey(for: makeKey(.keyDown, chars: "", keyCode: 0x69), in: tv.holdKeys), "f13")
        XCTAssertNil(TspEditorTextView.matchingHoldKey(for: makeKey(.keyDown, chars: "a", keyCode: 0x00), in: tv.holdKeys))

        // 2. Quick tap: types one space, emits no hold event.
        tv.keyDown(with: makeKey(.keyDown, chars: " ", keyCode: 0x31))
        tv.keyUp(with: makeKey(.keyUp, chars: " ", keyCode: 0x31))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.06))
        XCTAssertEqual(tv.string, " ")
        XCTAssertTrue(holdEvents.isEmpty)

        // 3. Hold past threshold: initial space types, auto-repeats swallowed, emits on:true then on:false on keyUp.
        tv.syncFromProgram(surfaceId: "s:1", nodeId: "ed", text: "", cursorUtf16: 0, holdKeys: ["space"])
        tv.keyDown(with: makeKey(.keyDown, chars: " ", keyCode: 0x31))
        tv.keyDown(with: makeKey(.keyDown, chars: " ", keyCode: 0x31, repeat: true))
        tv.keyDown(with: makeKey(.keyDown, chars: " ", keyCode: 0x31, repeat: true))
        XCTAssertEqual(tv.string, " ", "Auto-repeats of a held key must be swallowed")
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.06))
        XCTAssertEqual(holdEvents.count, 1)
        XCTAssertEqual(tv.string, "", "Triggering hold must remove the initial space typed on keyDown")
        if holdEvents.count == 1 {
            XCTAssertEqual(holdEvents[0].0, "space")
            XCTAssertEqual(holdEvents[0].1, true)
        }
        // Transient reparenting (e.g. dock rebuild when omp shows the recording block) must not release the hold.
        tv.isReparenting = true
        tv.removeFromSuperview()
        window.contentView?.addSubview(tv)
        _ = window.makeFirstResponder(tv)
        tv.isReparenting = false
        XCTAssertEqual(holdEvents.count, 1, "Dock reparenting must preserve an active hold")
        tv.keyUp(with: makeKey(.keyUp, chars: " ", keyCode: 0x31))
        XCTAssertEqual(holdEvents.count, 2)
        if holdEvents.count == 2 {
            XCTAssertEqual(holdEvents[1].0, "space")
            XCTAssertEqual(holdEvents[1].1, false)
        }

        // 4. Another key pressed while held releases the hold before typing the new key.
        holdEvents.removeAll()
        tv.syncFromProgram(surfaceId: "s:1", nodeId: "ed", text: "", cursorUtf16: 0, holdKeys: ["space"])
        tv.keyDown(with: makeKey(.keyDown, chars: " ", keyCode: 0x31))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.06))
        XCTAssertEqual(holdEvents.count, 1)
        tv.keyDown(with: makeKey(.keyDown, chars: "a", keyCode: 0x00))
        XCTAssertEqual(holdEvents.count, 2)
        if holdEvents.count == 2 { XCTAssertEqual(holdEvents[1].1, false) }
        XCTAssertTrue(tv.string.hasSuffix("a"))

        // 5. Losing focus / resetting surface releases an active hold.
        holdEvents.removeAll()
        tv.syncFromProgram(surfaceId: "s:1", nodeId: "ed", text: "", cursorUtf16: 0, holdKeys: ["space"])
        tv.keyDown(with: makeKey(.keyDown, chars: " ", keyCode: 0x31))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.06))
        XCTAssertEqual(holdEvents.count, 1)
        _ = window.makeFirstResponder(nil)
        XCTAssertEqual(holdEvents.count, 2)
        if holdEvents.count == 2 { XCTAssertEqual(holdEvents[1].1, false) }
    }

    @MainActor
    func testDockBlobUpdateKeepsMainItemsCachedAndVisibleSlotsMounted() throws {
        _ = NSApplication.shared
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","undo"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp","font":"sans"}"#.utf8))

        // Build a long transcript so far-off slots are detached while bottom slots stay mounted.
        var mainChildren: [String] = []
        for i in 0..<30 {
            let body = Array(repeating: "Turn \(i) body text line with enough words to wrap across multiple lines.", count: 5).joined(separator: " ")
            mainChildren.append(#"{"id":"m\#(i)","k":"col","p":{"role":"omp.assistant"},"c":[{"id":"m\#(i)/t","k":"text","p":{"text":"\#(body)"}}]}"#)
        }
        // Include one main item with a blob ref to verify blob-referencing items still rebuild on blob arrival.
        mainChildren.append(#"{"id":"m_img","k":"col","p":{"role":"omp.user"},"c":[{"id":"m_img/i","k":"image","p":{"blob":"b_main","alt":"inline"}}]}"#)

        let frame1 = #"""
        f;{"sf":"s:1","s":1,"ops":[
          ["add","main","s:1",null,{"id":"main","k":"col","c":[\#(mainChildren.joined(separator: ","))]}],
          ["add","dock","s:1",null,{"id":"dock","k":"col","c":[
            {"id":"ed","k":"editor","p":{"text":"","placeholder":"Ask"}}
          ]}]
        ]}
        """#
        session.handleApcPayload(Data(frame1.utf8))

        let window = NSWindow(
            contentRect: NSRect(x: -4000, y: -4000, width: 800, height: 500),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let view = TspSurfaceView(session: session)
        window.contentView = view
        view.frame = NSRect(x: 0, y: 0, width: 800, height: 500)
        view.renderNow()

        let textSlotBefore = try XCTUnwrap(view.mainItemCache["m29"]?.slot)
        let imgSlotBefore = try XCTUnwrap(view.mainItemCache["m_img"]?.slot)
        XCTAssertTrue(textSlotBefore.isContentAttached)
        XCTAssertFalse(try XCTUnwrap(view.mainItemCache["m0"]?.slot).isContentAttached, "Far-off top item should be detached")

        // Simulate dropping an image into the composer: blob frame arrives + dock grows with thumbnail.
        let pngBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a8b8AAAAASUVORK5CYII="
        session.handleApcPayload(Data(#"b;{"id":"b_dock","mime":"image/png","data":"\#(pngBase64)"}"#.utf8))
        let frame2 = #"""
        f;{"sf":"s:1","s":2,"ops":[
          ["add","dock/thumb","dock",0,{"id":"dock/thumb","k":"image","p":{"blob":"b_dock","alt":"dropped","w":80,"h":80}}]
        ]}
        """#
        session.handleApcPayload(Data(frame2.utf8))
        view.renderNow()

        XCTAssertTrue(view.mainItemCache["m29"]?.slot === textSlotBefore, "Non-blob main items must not be torn down when a composer image blob arrives")
        XCTAssertTrue(view.mainItemCache["m_img"]?.slot !== imgSlotBefore, "Blob-referencing main items must still rebuild when blobVersion changes")

        // Every slot overlapping the visible viewport must be attached.
        let clip = view.mainScrollView.contentView.bounds
        let visibleSlots = view.mainStack.arrangedSubviews.compactMap { $0 as? TspMainItemSlot }.filter { slot in
            let frame = view.mainStack.convert(slot.frame, to: view.mainContentView)
            return frame.intersects(clip)
        }
        XCTAssertFalse(visibleSlots.isEmpty, "Viewport must contain visible transcript items")
        for slot in visibleSlots {
            XCTAssertTrue(slot.isContentAttached, "Visible slot must remain attached after image drop")
            XCTAssertGreaterThan(slot.bounds.height, 0)
        }
    }

    @MainActor
    func testReturningFromOccludedTabAfterResizeKeepsVisibleSlotsMounted() throws {
        _ = NSApplication.shared
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","undo"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp","font":"sans"}"#.utf8))

        var mainChildren: [String] = []
        for i in 0..<30 {
            let body = Array(repeating: "Paragraph \(i) with wrapping body text across lines for reflow.", count: 6).joined(separator: " ")
            mainChildren.append(#"{"id":"p\#(i)","k":"col","p":{"role":"omp.assistant"},"c":[{"id":"p\#(i)/t","k":"text","p":{"text":"\#(body)"}}]}"#)
        }
        let frame1 = #"""
        f;{"sf":"s:1","s":1,"ops":[
          ["add","main","s:1",null,{"id":"main","k":"col","c":[\#(mainChildren.joined(separator: ","))]}],
          ["add","dock","s:1",null,{"id":"dock","k":"col","c":[
            {"id":"ed","k":"editor","p":{"text":"","placeholder":"Ask"}}
          ]}]
        ]}
        """#
        session.handleApcPayload(Data(frame1.utf8))

        let window = NSWindow(
            contentRect: NSRect(x: -4000, y: -4000, width: 900, height: 500),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let view = TspSurfaceView(session: session)
        window.contentView = view
        view.frame = NSRect(x: 0, y: 0, width: 900, height: 500)
        view.renderNow()

        // Switch away from tab, resize window while occluded (no TSP updates), then return to tab.
        view.setOccluded(true)
        view.frame = NSRect(x: 0, y: 0, width: 460, height: 500)
        view.layoutSubtreeIfNeeded()
        view.setOccluded(false)

        let clip = view.mainScrollView.contentView.bounds
        let visibleSlots = view.mainStack.arrangedSubviews.compactMap { $0 as? TspMainItemSlot }.filter { slot in
            let frame = view.mainStack.convert(slot.frame, to: view.mainContentView)
            return frame.intersects(clip)
        }
        XCTAssertFalse(visibleSlots.isEmpty, "Viewport must contain visible transcript items after returning to tab")
        for slot in visibleSlots {
            XCTAssertTrue(slot.isContentAttached, "Every visible slot must be attached immediately on tab return")
            XCTAssertGreaterThan(slot.bounds.height, 0)
        }
    }

    @MainActor
    func testTurnCopyAnswerCopiesImmediatelyAndWhitespaceSelectionDoesNotClobberPasteboard() throws {
        _ = NSApplication.shared
        var events: [String] = []
        let session = TspSession(role: .authoritative) { data in
            events.append(String(decoding: data, as: UTF8.self))
        }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","send"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","chat":true,"font":"mono","role":"omp.session"}"#.utf8))
        session.handleApcPayload(Data(#"""
        f;{"sf":"s:1","s":1,"ops":[
          ["add","main","s:1",null,{"id":"main","k":"col","c":[
            {"id":"main/1","k":"card","p":{"role":"omp.user","tone":"user"},"c":[
              {"id":"main/1/1","k":"md","p":{"text":"User prompt text"}},
              {"id":"main/1/tools","k":"row","p":{"role":"omp.user.tools"},"c":[
                {"id":"main/1/tools/copy","k":"icon","p":{"name":"copy","actions":{"click":"copy-message"}}},
                {"id":"main/1/tools/dot","k":"text","p":{"text":"·"}},
                {"id":"main/1/tools/time","k":"text","p":{"text":"18:54"}}
              ]}
            ]},
            {"id":"main/2","k":"col","p":{"role":"omp.assistant"},"c":[
              {"id":"main/2/think","k":"section","p":{"role":"omp.thinking"},"c":[
                {"id":"main/2/think/b","k":"md","p":{"text":"secret thought"}}
              ]},
              {"id":"main/2/tool","k":"tool","p":{"title":"read foo.swift","status":"done"}},
              {"id":"main/2/t0","k":"md","p":{"text":"First answer paragraph."}},
              {"id":"main/2/t1","k":"md","p":{"text":"Second answer paragraph."}},
              {"id":"main/2/turn-usage","k":"row","p":{"role":"omp.turn.usage"},"c":[
                {"id":"main/2/turn-usage/copy","k":"icon","p":{"name":"copy","actions":{"click":"copy-answer"}}},
                {"id":"main/2/turn-usage/dot","k":"text","p":{"text":"·"}},
                {"id":"main/2/turn-usage/text","k":"text","p":{"text":"1.2s · 4k tok"}}
              ]}
            ]}
          ]}]
        ]}
        """#.utf8))

        let window = NSWindow(
            contentRect: NSRect(x: -4000, y: -4000, width: 900, height: 500),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let view = TspSurfaceView(session: session)
        window.contentView = view
        view.frame = NSRect(x: 0, y: 0, width: 900, height: 500)
        view.renderNow()
        view.layoutSubtreeIfNeeded()

        func findView(id rawId: String, in root: NSView) -> NSView? {
            if root.identifier?.rawValue == rawId { return root }
            for sub in root.subviews {
                if let found = findView(id: rawId, in: sub) { return found }
            }
            return nil
        }

        // 1. Copy button hitbox is compact and text metadata (dots/timestamps/stats) is omitted from the hover bars.
        let copyBox = try XCTUnwrap(findView(id: "tsp:main/2/turn-usage/copy", in: view) as? TspInteractiveBox)
        XCTAssertGreaterThanOrEqual(copyBox.bounds.width, 16)
        XCTAssertLessThanOrEqual(copyBox.bounds.width, 24)
        XCTAssertGreaterThanOrEqual(copyBox.bounds.height, 13)
        XCTAssertLessThanOrEqual(copyBox.bounds.height, 18)
        XCTAssertNil(findView(id: "tsp:main/2/turn-usage/dot", in: view))
        XCTAssertNil(findView(id: "tsp:main/2/turn-usage/text", in: view))

        let userCopyBox = try XCTUnwrap(findView(id: "tsp:main/1/tools/copy", in: view) as? TspInteractiveBox)
        XCTAssertLessThanOrEqual(userCopyBox.bounds.width, 24)
        XCTAssertNil(findView(id: "tsp:main/1/tools/dot", in: view))
        XCTAssertNil(findView(id: "tsp:main/1/tools/time", in: view))

        // 2. Clicking copy-answer populates pasteboard immediately from the document AND emits action.
        let pb = NSPasteboard.general
        let prev = pb.string(forType: .string)
        defer {
            pb.clearContents()
            if let prev { pb.setString(prev, forType: .string) }
        }
        pb.clearContents()
        pb.setString("SENTINEL", forType: .string)

        let surface = try XCTUnwrap(session.activeSurface)
        let answerCopyNode = try XCTUnwrap(surface.document.node("main/2/turn-usage/copy"))
        view.performAction("copy-answer", node: answerCopyNode, surface: surface, event: nil, sourceView: copyBox)
        XCTAssertEqual(pb.string(forType: .string), "First answer paragraph.\n\nSecond answer paragraph.")
        XCTAssertTrue(events.contains { $0.contains(#""act":"copy-answer""#) && $0.contains(#""id":"main/2/turn-usage/copy""#) })

        // 3. Whitespace-only selection in a selectable label must never clobber the pasteboard.
        let answerLabel = try XCTUnwrap(findView(id: "tsp:main/2/t0", in: view) as? TspSelectableLabel)
        let editor = NSTextView()
        editor.string = "Hello \n\t world"
        editor.delegate = answerLabel
        editor.setSelectedRange(NSRange(location: 5, length: 4)) // " \n\t "
        view.handleFieldEditorSelectionChanged(editor)
        XCTAssertEqual(pb.string(forType: .string), "First answer paragraph.\n\nSecond answer paragraph.")

        // 4. Hidden hover pill passes clicks through; once hovered, mouseDown hits copyBox and swaps icon to checkmark.
        pb.clearContents()
        pb.setString("SENTINEL2", forType: .string)
        let copyCenterInWindow = copyBox.convert(NSPoint(x: copyBox.bounds.midX, y: copyBox.bounds.midY), to: nil)
        let unhoveredHit = view.hitTest(view.convert(copyCenterInWindow, from: nil))
        XCTAssertFalse(unhoveredHit === copyBox, "Unhovered top-right pill must not swallow clicks on underlying text")

        let replyHover = try XCTUnwrap(TspHoverRevealContainer.findContainer(containing: copyBox))
        TspHoverRevealContainer.simulateHover(on: replyHover)
        defer { TspHoverRevealContainer.clearSimulatedHover() }
        let hitView = view.hitTest(view.convert(copyCenterInWindow, from: nil))
        XCTAssertTrue(hitView === copyBox, "Clicking hovered copy button must hit TspInteractiveBox, got \(String(describing: hitView))")
        let clickEvent = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: copyCenterInWindow,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1.0
        ))
        hitView?.mouseDown(with: clickEvent)
        XCTAssertEqual(pb.string(forType: .string), "First answer paragraph.\n\nSecond answer paragraph.")
        let iconView = copyBox.subviews.first?.subviews.first as? NSImageView
        XCTAssertEqual(iconView?.contentTintColor, TspPalette.success)

        // 5. Clicking copy-message populates pasteboard immediately from the user prompt card.
        let userCopyNode = try XCTUnwrap(surface.document.node("main/1/tools/copy"))
        view.performAction("copy-message", node: userCopyNode, surface: surface, event: nil, sourceView: nil)
        XCTAssertEqual(pb.string(forType: .string), "User prompt text")

        // 6. Full markdown extraction preserves fenced code blocks, tables, sections, and rewound turns.
        session.handleApcPayload(Data(#"""
        f;{"sf":"s:1","s":2,"ops":[
          ["add","main/3","main",null,{"id":"main/3","k":"col","p":{"role":"omp.assistant.rewound"},"c":[
            {"id":"main/3/md","k":"md","p":{"text":"Intro with **bold**."}},
            {"id":"main/3/code","k":"code","p":{"lang":"swift","text":"let x = 1"}},
            {"id":"main/3/tbl","k":"table","p":{"cols":["A","B"],"rows":[["1","2"]]}},
            {"id":"main/3/sec","k":"section","p":{"title":"Notes"},"c":[
              {"id":"main/3/sec/t","k":"md","p":{"text":"Detail line."}}
            ]},
            {"id":"main/3/rewound","k":"badge","p":{"role":"omp.assistant.rewound-tag","text":"rewound"}},
            {"id":"main/3/turn-usage","k":"row","p":{"role":"omp.turn.usage"},"c":[
              {"id":"main/3/turn-usage/copy","k":"icon","p":{"name":"copy","role":"omp.turn.copy","actions":{"click":"copy-answer"}}}
            ]}
          ]}]
        ]}
        """#.utf8))
        let rewoundCopyNode = try XCTUnwrap(surface.document.node("main/3/turn-usage/copy"))
        let richMarkdown = TspTextFormatter.copyMarkdown(forAction: "copy-answer", node: rewoundCopyNode, in: surface.document)
        XCTAssertEqual(
            richMarkdown,
            "Intro with **bold**.\n\n```swift\nlet x = 1\n```\n\n| A | B |\n| --- | --- |\n| 1 | 2 |\n\n**Notes**\n\nDetail line."
        )
    }

    /// Block copy buttons emitted as `button` (with no `actions` prop) or `icon` with generic
    /// `"copy"` / omitted `actions` must copy full markdown in both assistant blocks and prompt boxes.
    @MainActor
    func testTurnCopyButtonVariantsAndPromptCopy() throws {
        var events: [String] = []
        let session = TspSession(role: .authoritative) { data in
            if let s = String(data: data, encoding: .utf8) { events.append(s) }
        }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"features":["events"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","listen":true}"#.utf8))
        let blockMd = "Spawned 3 agents:\n\n| Agent | Branch |\n| --- | --- |\n| A1 | feat/a1 |\n\nI'll integrate all 3 onto main."
        let blockMdJson = try String(data: JSONSerialization.data(withJSONObject: blockMd, options: [.fragmentsAllowed]), encoding: .utf8)!
        session.handleApcPayload(Data(#"""
        f;{"sf":"s:1","s":1,"ops":[
          ["add","main","s:1",null,{"id":"main","k":"col","c":[
            {"id":"main/u1","k":"card","p":{"role":"omp.user","tone":"user"},"c":[
              {"id":"main/u1/m","k":"md","p":{"text":"Prompt text to copy"}},
              {"id":"main/u1/tools","k":"row","p":{"role":"omp.user.tools"},"c":[
                {"id":"main/u1/tools/cp","k":"icon","p":{"name":"copy","actions":{"click":"copy"}}}
              ]}
            ]},
            {"id":"main/a1","k":"col","p":{"role":"omp.assistant"},"c":[
              {"id":"main/a1/m","k":"md","p":{"text":\#(blockMdJson)}},
              {"id":"main/a1/u","k":"row","p":{"role":"omp.turn.usage"},"c":[
                {"id":"main/a1/u/cp","k":"button","p":{"role":"omp.turn.copy","icon":"copy"}}
              ]}
            ]},
            {"id":"main/a2","k":"col","p":{"role":"omp.assistant"},"c":[
              {"id":"main/a2/m","k":"md","p":{"text":"Second block reply."}},
              {"id":"main/a2/u","k":"row","p":{"role":"omp.turn.usage"},"c":[
                {"id":"main/a2/u/cp","k":"icon","p":{"name":"copy"}}
              ]}
            ]}
          ]}]
        ]}
        """#.utf8))

        let window = NSWindow(
            contentRect: NSRect(x: -4000, y: -4000, width: 900, height: 600),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let view = TspSurfaceView(session: session)
        window.contentView = view
        view.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        view.renderNow()
        view.layoutSubtreeIfNeeded()

        func findView(id rawId: String, in root: NSView) -> NSView? {
            if root.identifier?.rawValue == rawId { return root }
            for sub in root.subviews {
                if let found = findView(id: rawId, in: sub) { return found }
            }
            return nil
        }

        let pb = NSPasteboard.general
        let prev = pb.string(forType: .string)
        defer {
            pb.clearContents()
            if let prev { pb.setString(prev, forType: .string) }
        }

        func clickCopy(id: String) throws {
            let box = try XCTUnwrap(findView(id: id, in: view) as? TspInteractiveBox, "missing interactive box \(id)")
            let hover = try XCTUnwrap(TspHoverRevealContainer.findContainer(containing: box))
            TspHoverRevealContainer.simulateHover(on: hover)
            let pt = box.convert(NSPoint(x: box.bounds.midX, y: box.bounds.midY), to: nil)
            let hit = view.hitTest(view.convert(pt, from: nil))
            XCTAssertTrue(hit === box, "expected hit on \(id), got \(String(describing: hit))")
            let down = try XCTUnwrap(NSEvent.mouseEvent(
                with: .leftMouseDown, location: pt, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1.0
            ))
            hit?.mouseDown(with: down)
            TspHoverRevealContainer.clearSimulatedHover()
        }

        // 1. Prompt box copy icon with generic `"copy"` action and no role.
        pb.clearContents()
        pb.setString("SENTINEL", forType: .string)
        try clickCopy(id: "tsp:main/u1/tools/cp")
        XCTAssertEqual(pb.string(forType: .string), "Prompt text to copy")

        // 2. Assistant block copy button (`k: "button"`, `role: "omp.turn.copy"`, no `actions` prop).
        pb.clearContents()
        pb.setString("SENTINEL", forType: .string)
        try clickCopy(id: "tsp:main/a1/u/cp")
        XCTAssertEqual(pb.string(forType: .string), blockMd)

        // 3. Assistant block copy icon with no `actions` prop at all.
        pb.clearContents()
        pb.setString("SENTINEL", forType: .string)
        try clickCopy(id: "tsp:main/a2/u/cp")
        XCTAssertEqual(pb.string(forType: .string), "Second block reply.")
    }

    /// Moving the pointer diagonally from a hovered user prompt or assistant turn across the margin
    /// below the box toward the right-aligned copy/edit icons must keep the hover bar revealed, and
    /// clicking any pixel of the revealed pill (including its bottom edge overlapping the next turn)
    /// must hit the action button instead of the turn below.
    @MainActor
    func testTurnHoverPillSurvivesCorridorAndOverlapHitTest() throws {
        _ = NSApplication.shared
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","send"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","chat":true,"font":"sans","role":"omp.session"}"#.utf8))
        session.handleApcPayload(Data(#"""
        f;{"sf":"s:1","s":1,"ops":[
          ["add","main","s:1",null,{"id":"main","k":"col","c":[
            {"id":"main/u1","k":"card","p":{"role":"omp.user","tone":"user"},"c":[
              {"id":"main/u1/m","k":"md","p":{"text":"User prompt message to copy or edit"}},
              {"id":"main/u1/tools","k":"row","p":{"role":"omp.user.tools"},"c":[
                {"id":"main/u1/tools/copy","k":"icon","p":{"name":"copy","actions":{"click":"copy-message"}}},
                {"id":"main/u1/tools/edit","k":"icon","p":{"name":"edit","actions":{"click":"edit-message"}}}
              ]}
            ]},
            {"id":"main/a1","k":"col","p":{"role":"omp.assistant"},"c":[
              {"id":"main/a1/m","k":"md","p":{"text":"Assistant reply body directly below the user prompt."}},
              {"id":"main/a1/usage","k":"row","p":{"role":"omp.turn.usage"},"c":[
                {"id":"main/a1/usage/copy","k":"icon","p":{"name":"copy","actions":{"click":"copy-answer"}}}
              ]}
            ]},
            {"id":"main/u2","k":"card","p":{"role":"omp.user","tone":"user"},"c":[
              {"id":"main/u2/m","k":"md","p":{"text":"Second user prompt below assistant reply."}}
            ]}
          ]}]
        ]}
        """#.utf8))

        let window = NSWindow(
            contentRect: NSRect(x: -4000, y: -4000, width: 700, height: 420),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let view = TspSurfaceView(session: session)
        window.contentView = view
        view.frame = NSRect(x: 0, y: 0, width: 700, height: 420)
        view.renderNow()
        view.layoutSubtreeIfNeeded()

        func findView(id rawId: String, in root: NSView) -> NSView? {
            if root.identifier?.rawValue == rawId { return root }
            for sub in root.subviews {
                if let found = findView(id: rawId, in: sub) { return found }
            }
            return nil
        }

        let userCopyBox = try XCTUnwrap(findView(id: "tsp:main/u1/tools/copy", in: view) as? TspInteractiveBox)
        let userPill = try XCTUnwrap(findView(id: "tsp:main/u1/tools", in: view))
        let userHover = try XCTUnwrap(TspHoverRevealContainer.findContainer(containing: userCopyBox))

        let replyCopyBox = try XCTUnwrap(findView(id: "tsp:main/a1/usage/copy", in: view) as? TspInteractiveBox)
        let replyPill = try XCTUnwrap(findView(id: "tsp:main/a1/usage", in: view))
        let replyHover = try XCTUnwrap(TspHoverRevealContainer.findContainer(containing: replyCopyBox))

        defer { TspHoverRevealContainer.clearSimulatedHover() }

        // 1. User prompt: moving diagonally below the card (left of the pill) keeps the pill revealed.
        TspHoverRevealContainer.revealForTesting(userHover)
        XCTAssertEqual(userPill.alphaValue, 1)

        let userHoverWin = userHover.convert(userHover.bounds, to: nil)
        let userPillWin = userPill.convert(userPill.bounds, to: nil)
        // Point in the empty corridor below the card's left half, aligned vertically with the pill.
        let userCorridorPt = NSPoint(x: userHoverWin.minX + 60, y: userPillWin.midY)
        XCTAssertLessThan(userCorridorPt.x, userPillWin.minX, "Test point must be to the left of the pill")
        view.updatePointerHover(atWindowPoint: userCorridorPt)
        XCTAssertTrue(TspHoverRevealContainer.currentHovered === userHover, "Hover must survive moving through corridor below user prompt card")
        XCTAssertEqual(userPill.alphaValue, 1, "User prompt copy/edit icons must remain visible while moving toward them")

        // 2. Clicking the bottom edge of the user prompt copy icon (which overlaps the next turn's top edge)
        //    must still hit the copy button, not the assistant turn below.
        let userCopyWin = userCopyBox.convert(userCopyBox.bounds, to: nil)
        let userCopyBottomPt = NSPoint(x: userCopyWin.midX, y: userCopyWin.minY + 1.5)
        let bottomHit = view.hitTest(view.convert(userCopyBottomPt, from: nil))
        XCTAssertTrue(bottomHit === userCopyBox, "Bottom edge of user prompt copy button must hit copyBox, got \(String(describing: bottomHit))")

        // 3. Briefly stepping outside the corridor and returning before the grace period expires keeps it revealed.
        let farBelowPt = NSPoint(x: userHoverWin.midX, y: userPillWin.minY - 40)
        view.updatePointerHover(atWindowPoint: farBelowPt)
        XCTAssertEqual(userPill.alphaValue, 1, "Brief overshoot outside hover zone must not hide icons immediately")
        view.updatePointerHover(atWindowPoint: NSPoint(x: userCopyWin.midX, y: userCopyWin.midY))
        RunLoop.current.run(until: Date().addingTimeInterval(0.32))
        XCTAssertEqual(userPill.alphaValue, 1, "Returning to the icon within grace period must cancel pending hide")

        // 4. Staying outside the hover zone hides the pill after the grace period.
        XCTAssertFalse(userHover.containsInActiveHoverZone(windowPoint: farBelowPt), "farBelowPt \(farBelowPt) should be outside zone \(userHover.activeHoverZoneRect()) (userHoverWin=\(userHoverWin), userPillWin=\(userPillWin))")
        view.updatePointerHover(atWindowPoint: farBelowPt)
        RunLoop.current.run(until: Date().addingTimeInterval(0.35))
        XCTAssertEqual(userPill.alphaValue, 0, "Staying outside hover zone must hide icons after grace period (currentHovered=\(String(describing: TspHoverRevealContainer.currentHovered)))")

        // 5. Assistant turn: moving through the corridor below the response keeps the copy icon revealed.
        TspHoverRevealContainer.revealForTesting(replyHover)
        XCTAssertEqual(replyPill.alphaValue, 1)
        let replyHoverWin = replyHover.convert(replyHover.bounds, to: nil)
        let replyPillWin = replyPill.convert(replyPill.bounds, to: nil)
        let replyCorridorPt = NSPoint(x: replyHoverWin.minX + 60, y: replyPillWin.midY)
        XCTAssertLessThan(replyCorridorPt.x, replyPillWin.minX, "Test point must be to the left of the assistant pill")
        view.updatePointerHover(atWindowPoint: replyCorridorPt)
        XCTAssertTrue(TspHoverRevealContainer.currentHovered === replyHover, "Hover must survive moving through corridor below assistant turn")
        XCTAssertEqual(replyPill.alphaValue, 1, "Assistant copy icon must remain visible while moving toward it")
    }

    /// Dragging across multiple markdown blocks, tables, and separate response blocks selects and copies
    /// the combined text across all spanned labels.
    @MainActor
    func testCrossBlockTranscriptTextSelection() throws {
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"features":["events"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","listen":true}"#.utf8))
        let md1 = "First intro paragraph.\n\n| Agent | Scope |\n| --- | --- |\n| Alpha | Wire |\n\nTrailing summary line."
        let md1Json = try String(data: JSONSerialization.data(withJSONObject: md1, options: [.fragmentsAllowed]), encoding: .utf8)!
        session.handleApcPayload(Data(#"""
        f;{"sf":"s:1","s":1,"ops":[
          ["add","main","s:1",null,{"id":"main","k":"col","c":[
            {"id":"main/a1","k":"col","p":{"role":"omp.assistant"},"c":[
              {"id":"main/a1/m","k":"md","p":{"text":\#(md1Json)}}
            ]},
            {"id":"main/a2","k":"col","p":{"role":"omp.assistant"},"c":[
              {"id":"main/a2/m","k":"md","p":{"text":"Second response block text."}}
            ]}
          ]}]
        ]}
        """#.utf8))

        let window = NSWindow(
            contentRect: NSRect(x: -4000, y: -4000, width: 900, height: 600),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let view = TspSurfaceView(session: session)
        window.contentView = view
        view.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        view.renderNow()
        view.layoutSubtreeIfNeeded()

        func allLabels(in root: NSView) -> [TspSelectableLabel] {
            var out: [TspSelectableLabel] = []
            if let l = root as? TspSelectableLabel, l.isSelectable { out.append(l) }
            for s in root.subviews { out.append(contentsOf: allLabels(in: s)) }
            return out
        }

        let labels = allLabels(in: view.mainStack)
        let firstLabel = try XCTUnwrap(labels.first { $0.stringValue.contains("First intro paragraph") })
        let lastLabel = try XCTUnwrap(labels.first { $0.stringValue.contains("Second response block text") })

        let startPt = firstLabel.convert(NSPoint(x: 2, y: firstLabel.bounds.midY), to: nil)
        let endPt = lastLabel.convert(NSPoint(x: lastLabel.bounds.maxX - 2, y: lastLabel.bounds.midY), to: nil)

        let pb = NSPasteboard.general
        let prev = pb.string(forType: .string)
        defer {
            pb.clearContents()
            if let prev { pb.setString(prev, forType: .string) }
        }
        pb.clearContents()
        pb.setString("SENTINEL", forType: .string)

        let ts = ProcessInfo.processInfo.systemUptime
        let down = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: startPt, modifierFlags: [], timestamp: ts,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1.0
        ))
        let drag = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDragged, location: endPt, modifierFlags: [], timestamp: ts + 0.02,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1.0
        ))
        let up = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp, location: endPt, modifierFlags: [], timestamp: ts + 0.04,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 0.0
        ))

        firstLabel.mouseDown(with: down)
        firstLabel.mouseDragged(with: drag)
        firstLabel.mouseUp(with: up)

        let copied = try XCTUnwrap(pb.string(forType: .string))
        XCTAssertTrue(copied.contains("First intro paragraph."), "Missing first paragraph: \(copied)")
        XCTAssertTrue(copied.contains("Alpha\tWire"), "Missing table row with tab separator: \(copied)")
        XCTAssertTrue(copied.contains("Trailing summary line."), "Missing trailing paragraph: \(copied)")
        XCTAssertTrue(copied.contains("Second response block text."), "Missing second response block: \(copied)")
        XCTAssertTrue(view.hasTranscriptSelection)

        // Escape clears the active cross-block selection.
        let esc = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ts + 0.06,
            windowNumber: window.windowNumber, context: nil, characters: "\u{1B}",
            charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53
        ))
        XCTAssertNil(view.handleSelectionKeyDown(esc))
        XCTAssertFalse(view.hasTranscriptSelection)
    }

    func testLazyPerChildRestoreBeforeAnchorAndDaemonSearch() throws {
        let auth = TspSession(role: .authoritative) { _ in }
        auth.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"features":["blobs","dock","settle","scroll"]}"#.utf8))
        auth.handleApcPayload(Data(#"o;{"id":"chat","mode":"inline","chat":true,"listen":true}"#.utf8))

        // Store two blobs: one referenced by an older child, one by the newest child.
        let blobOldData = Data("old-blob-bytes".utf8)
        let blobNewData = Data("new-blob-bytes".utf8)
        auth.handleApcPayload(Data("b;mime=text/plain;\(blobOldData.base64EncodedString())".utf8))
        auth.handleApcPayload(Data("b;mime=text/plain;\(blobNewData.base64EncodedString())".utf8))
        let blobOldID = auth.chatSurface.map { _ in
            // Compute SHA-256 hex via canonical blob restore
            ""
        } ?? ""
        _ = blobOldID

        let longText = String(repeating: "L", count: TspWire.advertisedApcBytes + 4096)
        let opsFrame: [String: Any] = [
            "sf": "chat",
            "s": 1,
            "ops": [
                ["add", "main", "chat", NSNull(), ["id": "main", "k": "col"]],
                ["add", "dock", "chat", NSNull(), ["id": "dock", "k": "col"]],
                ["add", "dock/ed", "dock", NSNull(), ["id": "dock/ed", "k": "edit", "p": ["text": "draft"]]],
                ["focus", "dock/ed"],
                ["add", "t0", "main", NSNull(), ["id": "t0", "k": "col"]],
                ["add", "t0/p", "t0", NSNull(), ["id": "t0/p", "k": "text", "p": ["text": "Alpha needle one"]]],
                ["add", "t0/hid", "t0", NSNull(), ["id": "t0/hid", "k": "text", "p": ["text": "needle hidden", "hidden": true]]],
                ["settle", "t0"],
                ["add", "t1", "main", NSNull(), ["id": "t1", "k": "col"]],
                ["add", "t1/p", "t1", NSNull(), ["id": "t1/p", "k": "text", "p": ["text": longText]]],
                ["settle", "t1"],
                ["add", "t2", "main", NSNull(), ["id": "t2", "k": "col"]],
                ["add", "t2/p", "t2", NSNull(), ["id": "t2/p", "k": "text", "p": ["text": "Omega NEEDLE two needle"]]],
            ],
        ]
        let frameJSON = try JSONSerialization.data(withJSONObject: opsFrame)
        auth.handleApcPayload(Data("f;".utf8) + frameJSON)

        let authSurface = try XCTUnwrap(auth.chatSurface)
        XCTAssertEqual(authSurface.document.mainChildIDs, ["t0", "t1", "t2"])

        // 1. Daemon search over unloaded children ["t0", "t1"] skips hidden nodes and matches case-insensitively.
        let search = authSurface.document.searchMainChildren(childIDs: ["t0", "t1"], query: "needle")
        XCTAssertEqual(search.total, 1)
        XCTAssertEqual(search.hits.count, 1)
        XCTAssertEqual(search.hits[0].nodeID, "t0")
        XCTAssertEqual(search.hits[0].count, 1)

        // 2. Lazy header + newest-first per-child restore into mirror matches authoritative suffix identically.
        let mirror = TspSession(role: .mirror) { _ in }
        var sentBlobs: Set<String> = []
        let header = auth.lazyRestoreHeader(sentBlobIDs: &sentBlobs)
        XCTAssertEqual(header.chatSurfaceID, "chat")
        XCTAssertEqual(header.chatIncarnation, authSurface.incarnation)
        for u in header.updates {
            mirror.handleAppliedPayload(u)
        }

        let mirrorSurface = try XCTUnwrap(mirror.chatSurface)
        XCTAssertEqual(mirrorSurface.document.mainChildIDs, [])
        XCTAssertEqual(mirrorSurface.document.node("dock/ed")?.props["text"]?.stringValue, "draft")
        XCTAssertEqual(mirrorSurface.document.focusedId, "dock/ed")

        // Pull t2 (before nil), then t1 (before t2), then t0 (before t1).
        var oldestLoaded: String? = nil
        for childID in ["t2", "t1", "t0"] {
            let unit = try XCTUnwrap(auth.lazyRestoreMainChild(
                surfaceID: authSurface.id,
                incarnation: authSurface.incarnation,
                childID: childID,
                beforeID: oldestLoaded,
                sentBlobIDs: &sentBlobs
            ))
            for u in unit.updates {
                mirror.handleAppliedPayload(u)
            }
            oldestLoaded = childID
        }

        XCTAssertEqual(mirrorSurface.document.mainChildIDs, ["t0", "t1", "t2"])
        XCTAssertEqual(mirrorSurface.document.node("t0/p")?.props["text"]?.stringValue, "Alpha needle one")
        XCTAssertEqual(mirrorSurface.document.node("t1/p")?.props["text"]?.stringValue, longText)
        XCTAssertEqual(mirrorSurface.document.node("t2/p")?.props["text"]?.stringValue, "Omega NEEDLE two needle")
        XCTAssertEqual(mirrorSurface.document.node("t0")?.settled, true)
        XCTAssertEqual(mirrorSurface.document.node("t1")?.settled, true)
        XCTAssertEqual(mirrorSurface.document.node("t2")?.settled, false)
    }

    func testPickerItemsAddAndItemsDelMergeIntoItems() throws {
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp"}"#.utf8))

        let openFrame = #"""
        f;{"sf":"s:1","s":1,"ops":[
          ["add","main","s:1",null,{"id":"main","k":"col"}],
          ["add","layer","s:1",null,{"id":"layer","k":"col"}],
          ["add","p1","layer",null,{"id":"p1","k":"picker","p":{
            "title":"Models",
            "items":[
              {"id":"m1","label":"Gemini 4 Neon","chips":[{"text":"default","on":true,"dot":"thinkingMedium"}]},
              {"id":"m2","label":"Gemini Helium","chips":[]}
            ],
            "itemsAdd":[
              {"id":"m3","label":"GPT-6.2 Sol","chips":[]}
            ]
          }}]
        ]}
        """#
        session.handleApcPayload(Data(openFrame.utf8))
        let doc = try XCTUnwrap(session.activeSurface?.document)
        let p1 = try XCTUnwrap(doc.node("p1"))
        XCTAssertNil(p1.props["itemsAdd"], "itemsAdd delta should be merged into items and cleared")
        XCTAssertEqual(p1.props["items"]?.arrayValue?.compactMap { $0["id"]?.stringValue }, ["m1", "m2", "m3"])

        // Consecutive set ops with itemsAdd must accumulate rather than overwrite earlier deltas.
        let delta1 = #"""
        f;{"sf":"s:1","s":2,"ops":[
          ["set","p1",{"itemsAdd":[
            {"id":"m2","label":"Gemini Helium","chips":[{"text":"smol","on":true,"dot":"thinkingMedium"}]}
          ]}]
        ]}
        """#
        let delta2 = #"""
        f;{"sf":"s:1","s":3,"ops":[
          ["set","p1",{"itemsAdd":[
            {"id":"m1","label":"Gemini 4 Neon","chips":[{"text":"default","on":true,"dot":"thinkingMedium"},{"text":"advisor","on":true,"dot":"thinkingHigh"}]},
            {"id":"m4","label":"Claude Opus 5.5","chips":[]}
          ]}]
        ]}
        """#
        session.handleApcPayload(Data(delta1.utf8))
        session.handleApcPayload(Data(delta2.utf8))

        let merged = try XCTUnwrap(doc.node("p1")?.props["items"]?.arrayValue)
        XCTAssertEqual(merged.compactMap { $0["id"]?.stringValue }, ["m1", "m2", "m3", "m4"])
        XCTAssertEqual(merged[0]["chips"]?.arrayValue?.count, 2, "m1 updated in-place")
        XCTAssertEqual(merged[1]["chips"]?.arrayValue?.first?["text"]?.stringValue, "smol", "m2 update from earlier delta preserved")

        let delFrame = #"""
        f;{"sf":"s:1","s":4,"ops":[
          ["set","p1",{"itemsDel":["m3"]}]
        ]}
        """#
        session.handleApcPayload(Data(delFrame.utf8))
        let afterDel = try XCTUnwrap(doc.node("p1")?.props["items"]?.arrayValue)
        XCTAssertEqual(afterDel.compactMap { $0["id"]?.stringValue }, ["m1", "m2", "m4"])
        XCTAssertNil(doc.node("p1")?.props["itemsDel"])
    }

    func testCapabilitiesAdvertiseChartAdoptLinksWindow() {
        XCTAssertTrue(TspCapabilities.supportedKinds.contains("chart"))
        XCTAssertTrue(TspCapabilities.supportedFeatures.contains("adopt"))
        XCTAssertTrue(TspCapabilities.supportedFeatures.contains("links"))
        XCTAssertTrue(TspCapabilities.supportedFeatures.contains("window"))
    }

    func testAdoptReopensKeptInlineSurfaceAndReportsGoneForUnknown() throws {
        var writes: [Data] = []
        let session = TspSession(writePty: { writes.append($0) })
        session.handleApcPayload(Data(#"o;{"id":"s:adopt","mode":"inline","title":"omp"}"#.utf8))
        session.handleApcPayload(Data(#"f;{"sf":"s:adopt","s":1,"ops":[["add","main","s:adopt",null,{"id":"main","k":"col"}],["add","t1","main",null,{"id":"t1","k":"text","p":{"text":"kept"}}]]}"#.utf8))
        XCTAssertEqual(session.inlineSurface?.document.node("t1")?.props["text"]?.stringValue, "kept")

        // Close with keep: true, then adopt.
        session.handleApcPayload(Data(#"x;{"id":"s:adopt","keep":true}"#.utf8))
        XCTAssertNil(session.inlineSurface)
        writes.removeAll()

        session.handleApcPayload(Data(#"o;{"id":"s:adopt","mode":"inline","adopt":true,"title":"omp-reopened"}"#.utf8))
        XCTAssertEqual(session.inlineSurface?.id, "s:adopt")
        XCTAssertEqual(session.inlineSurface?.title, "omp-reopened")
        XCTAssertEqual(session.inlineSurface?.document.node("t1")?.props["text"]?.stringValue, "kept")
        XCTAssertTrue(writes.isEmpty, "successful adopt must not emit gone")

        // Close with keep: false, then adopt must emit gone.
        session.handleApcPayload(Data(#"x;{"id":"s:adopt","keep":false}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:adopt","mode":"inline","adopt":true}"#.utf8))
        XCTAssertNil(session.inlineSurface)
        let goneText = writes.map { String(decoding: $0, as: UTF8.self) }.joined()
        XCTAssertTrue(goneText.contains(#""ev":"gone""#))
        XCTAssertTrue(goneText.contains(#""s:adopt""#))
    }

    func testStrikeSpanTokenAppliesStrikethroughWithoutDelTint() {
        let spans: [TspValue] = [
            .object(["t": .string("$20"), "s": .string("muted strike")]),
        ]
        let attr = TspTextFormatter.attributedString(forSpans: spans, sans: true)
        XCTAssertEqual(attr.string, "$20")
        let style = attr.attribute(.strikethroughStyle, at: 0, effectiveRange: nil) as? Int
        XCTAssertEqual(style, NSUnderlineStyle.single.rawValue)
        XCTAssertNil(attr.attribute(.backgroundColor, at: 0, effectiveRange: nil))
    }

    @MainActor
    func testMarkdownCustomLinkSchemesRouteActionLink() throws {
        var writes: [Data] = []
        let session = TspSession(writePty: { writes.append($0) })
        let surfaceView = TspSurfaceView(session: session)
        session.handleApcPayload(Data(#"o;{"id":"s:md","mode":"inline","title":"omp"}"#.utf8))
        session.handleApcPayload(Data(#"f;{"sf":"s:md","s":1,"ops":[["add","main","s:md",null,{"id":"main","k":"col"}],["add","m1","main",null,{"id":"m1","k":"md","p":{"text":"See [ticket](ext://open/42?tab=diff)","links":["ext"]}}]]}"#.utf8))
        let doc = try XCTUnwrap(session.activeSurface?.document)
        let mdNode = try XCTUnwrap(doc.node("m1"))
        let ctx = surfaceView.markdownContext(for: mdNode, marks: [])
        let attr = TspTextFormatter.withMarkdownContext(ctx) {
            TspTextFormatter.inlineMarkdown("See [ticket](ext://open/42?tab=diff)", sans: true, size: 13, weight: .regular, color: TspPalette.fg)
        }
        let ticketRange = (attr.string as NSString).range(of: "ticket")
        XCTAssertNotEqual(ticketRange.location, NSNotFound)
        let linkAttr = try XCTUnwrap(attr.attribute(.link, at: ticketRange.location, effectiveRange: nil))
        writes.removeAll()
        XCTAssertTrue(surfaceView.handleMarkdownLink(linkAttr, in: nil, at: 0))
        let sent = writes.map { String(decoding: $0, as: UTF8.self) }.joined()
        XCTAssertTrue(sent.contains(#""ev":"action""#))
        XCTAssertTrue(sent.contains(#""act":"link""#))
        XCTAssertTrue(sent.contains(#""value":"ext://open/42?tab=diff""#))
    }

    @MainActor
    func testDiffStreamStaysUnifiedUntilComplete() {
        let session = TspSession(writePty: { _ in })
        let surfaceView = TspSurfaceView(session: session)
        let diffText = "@@ -1,1 +1,1 @@\n-old\n+new\n"
        let streamingNode = TspNode(
            id: "d1",
            kind: "diff",
            props: ["text": .string(diffText), "mode": .string("split"), "stream": .bool(true)],
            parentId: nil,
            version: 1,
            nowMs: 0
        )
        let streamingView = surfaceView.buildDiff(streamingNode, doc: nil)
        let streamingContainer = streamingView.subviews.compactMap { $0 as? TspDiffContainerView }.first
        XCTAssertEqual(streamingContainer?.isShowingSplit, false)

        let settledNode = TspNode(
            id: "d2",
            kind: "diff",
            props: ["text": .string(diffText), "mode": .string("split"), "stream": .bool(false)],
            parentId: nil,
            version: 1,
            nowMs: 0
        )
        let settledView = surfaceView.buildDiff(settledNode, doc: nil)
        let settledContainer = settledView.subviews.compactMap { $0 as? TspDiffContainerView }.first
        XCTAssertEqual(settledContainer?.isShowingSplit, true)
    }

    @MainActor
    func testBarsChartRendersWithMarksAndSummary() throws {
        let session = TspSession(writePty: { _ in })
        let surfaceView = TspSurfaceView(session: session)
        session.handleApcPayload(Data(#"o;{"id":"s:ch","mode":"inline"}"#.utf8))
        let surface = try XCTUnwrap(session.inlineSurface)
        let node = TspNode(
            id: "c1",
            kind: "chart",
            props: [
                "kind": .string("bars"),
                "series": .array([
                    .object(["label": .string("Mon"), "value": .number(10)]),
                    .object(["label": .string("Tue"), "value": .number(25), "tone": .string("success")]),
                ]),
                "marks": .array([
                    .object(["value": .number(20), "tone": .string("warning"), "title": .string("target 20")]),
                ]),
                "summary": .string("Peak 25"),
                "size": .string("sm"),
            ],
            parentId: nil,
            version: 1,
            nowMs: 0
        )
        let view = surfaceView.buildChart(node, doc: surface.document, surface: surface, sans: true, nowMs: 0)
        let stack = try XCTUnwrap(view as? NSStackView)
        let bars = stack.arrangedSubviews.compactMap { $0 as? TspBarsChartView }.first
        XCTAssertNotNil(bars)
        XCTAssertGreaterThan(bars?.intrinsicContentSize.height ?? 0, 50)
    }

    @MainActor
    func testWindowedPickerRendersPlaceholdersAndEmitsRangeEvent() throws {
        var writes: [Data] = []
        let session = TspSession(writePty: { writes.append($0) })
        session.handleApcPayload(Data(#"o;{"id":"s:win","mode":"inline"}"#.utf8))
        let surface = try XCTUnwrap(session.inlineSurface)

        let items: [TspValue] = (0 ..< 5).map { i in
            .object(["id": .string("item-\(i)"), "label": .string("Session \(i)")])
        }
        let order: [TspValue] = (0 ..< 5).map { .string("item-\($0)") }
        let pickerNode = TspNode(
            id: "p1",
            kind: "picker",
            props: [
                "title": .string("Sessions"),
                "items": .array(items),
                "order": .array(order),
                "window": .object(["at": .number(0), "size": .number(50)]),
            ],
            parentId: nil,
            version: 1,
            nowMs: 0
        )

        let picker = TspPickerView()
        picker.frame = NSRect(x: 0, y: 0, width: 640, height: 320)
        var requested: [(Int, Int)] = []
        picker.onRange = { from, to in
            requested.append((from, to))
            session.sendRange(surfaceId: surface.id, nodeId: pickerNode.id, from: from, to: to)
        }
        picker.update(
            node: pickerNode,
            doc: surface.document,
            surface: surface,
            sans: true,
            closeAction: "close",
            buildPreviewChild: { _ in NSView() }
        )
        picker.layoutSubtreeIfNeeded()

        XCTAssertEqual(picker.entries.count, 50)
        if case .item = picker.entries[0] {} else { XCTFail("row 0 should be loaded item") }
        if case .placeholder = picker.entries[20] {} else { XCTFail("row 20 should be placeholder") }

        writes.removeAll()
        requested.removeAll()
        picker.tableView.scrollRowToVisible(30)
        picker.requestVisiblePlaceholderRangeIfNeeded()

        XCTAssertFalse(requested.isEmpty, "scrolling into placeholder rows must request a range")
        let sent = writes.map { String(decoding: $0, as: UTF8.self) }.joined()
        XCTAssertTrue(sent.contains(#""ev":"range""#))
        XCTAssertTrue(sent.contains(#""id":"p1""#))
    }

    @MainActor
    func testComposerPasteChipAndChangeEvent() throws {
        var writes: [Data] = []
        let session = TspSession(writePty: { writes.append($0) })
        let surfaceView = TspSurfaceView(session: session)
        session.handleApcPayload(Data(#"o;{"id":"s:paste","mode":"inline"}"#.utf8))
        let surface = try XCTUnwrap(session.inlineSurface)

        let chipNode = TspNode(
            id: "chip1",
            kind: "card",
            props: [
                "role": .string("omp.composer.chip"),
                "kind": .string("paste"),
                "head": .string("Paste #1"),
                "meta": .string("3 lines"),
                "expansion": .string("line1\nline2\nline3"),
            ],
            parentId: nil,
            version: 1,
            nowMs: 0
        )
        let chipView = surfaceView.buildComposerChip(chipNode, doc: surface.document, surface: surface, sans: true, nowMs: 0)
        let box = try XCTUnwrap(chipView as? TspInteractiveBox)
        XCTAssertNotNil(box.onClick)

        writes.removeAll()
        session.sendChange(surfaceId: surface.id, nodeId: chipNode.id, value: .string("edited paste"))
        let sent = writes.map { String(decoding: $0, as: UTF8.self) }.joined()
        XCTAssertTrue(sent.contains(#""ev":"change""#))
        XCTAssertTrue(sent.contains(#""id":"chip1""#))
        XCTAssertTrue(sent.contains(#""value":"edited paste""#))
    }

    @MainActor
    func testWorkingRowElementsShareVerticalInkCenter() throws {
        _ = NSApplication.shared
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:wk","mode":"inline","title":"omp"}"#.utf8))
        let frame = #"""
        f;{"sf":"s:wk","s":1,"ops":[
          ["add","main","s:wk",null,{"id":"main","k":"col"}],
          ["add","dock","s:wk",null,{"id":"dock","k":"col"}],
          ["add","working","dock",null,{"id":"working","k":"row","p":{"role":"omp.working","align":"center","gap":"sm"},"c":[
            {"id":"w/spin","k":"spinner","p":{"style":"starburst","tone":"accent"}},
            {"id":"w/elapsed","k":"elapsed","p":{"age":88000,"format":"short"}},
            {"id":"w/sep","k":"text","p":{"text":"·","role":"omp.working.sep"}},
            {"id":"w/label","k":"shimmer","p":{"spans":[{"t":"MNNVL"}],"role":"omp.working.label"}},
            {"id":"w/fill","k":"row","p":{"grow":1}}
          ]}]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))

        let view = TspSurfaceView(session: session)
        view.frame = NSRect(x: 0, y: 0, width: 520, height: 200)
        view.renderNow()
        view.layoutSubtreeIfNeeded()

        func allLabels(in root: NSView) -> [NSTextField] {
            var out: [NSTextField] = []
            if let tf = root as? NSTextField { out.append(tf) }
            for sub in root.subviews { out.append(contentsOf: allLabels(in: sub)) }
            return out
        }

        // Measure rendered ink midY of each label in the working row (using full 6-dot braille for spinner).
        let labels = allLabels(in: view)
        let spinLabel = try XCTUnwrap(labels.first { $0.stringValue.unicodeScalars.first.map { (0x2800...0x28FF).contains($0.value) } == true })
        let elapsedLabel = try XCTUnwrap(labels.first { $0.stringValue == "1m 28s" })
        let sepLabel = try XCTUnwrap(labels.first { $0.stringValue == "·" })
        let shimmerLabel = try XCTUnwrap(labels.first { $0.stringValue == "MNNVL" })

        // Render full 6-dot braille so spinner ink represents the full 6-dot cell band.
        let spinAttrs = spinLabel.attributedStringValue.attributes(at: 0, effectiveRange: nil)
        spinLabel.attributedStringValue = NSAttributedString(string: "⠿", attributes: spinAttrs)
        view.layoutSubtreeIfNeeded()

        let scale: CGFloat = 2
        let bounds = view.bounds
        let pw = Int(bounds.width * scale)
        let ph = Int(bounds.height * scale)
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: pw, pixelsHigh: ph,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        rep.size = bounds.size
        view.cacheDisplay(in: bounds, to: rep)

        func inkMidY(for label: NSTextField) -> CGFloat {
            let r = label.convert(label.bounds, to: view)
            let x0 = max(0, Int(floor(r.minX * scale)))
            let x1 = min(pw - 1, Int(ceil(r.maxX * scale)))
            // In NSBitmapImageRep, y=0 is top; view is flipped? Check view.isFlipped.
            let yStart = max(0, Int(floor((view.isFlipped ? r.minY : (bounds.height - r.maxY)) * scale)) - 2)
            let yEnd = min(ph - 1, Int(ceil((view.isFlipped ? r.maxY : (bounds.height - r.minY)) * scale)) + 2)
            var minInkY = ph
            var maxInkY = -1
            for py in yStart...yEnd {
                for px in x0...x1 {
                    let c = rep.colorAt(x: px, y: py)
                    let lum = max(c?.redComponent ?? 0, max(c?.greenComponent ?? 0, c?.blueComponent ?? 0))
                    if lum > 0.15 {
                        if py < minInkY { minInkY = py }
                        if py > maxInkY { maxInkY = py }
                    }
                }
            }
            return CGFloat(minInkY + maxInkY) / (2.0 * scale)
        }

        let entries: [(String, NSTextField)] = [
            ("spinner", spinLabel),
            ("elapsed", elapsedLabel),
            ("sep", sepLabel),
            ("shimmer", shimmerLabel),
        ]
        var mids: [(String, CGFloat)] = []
        for (name, lbl) in entries {
            mids.append((name, inkMidY(for: lbl)))
        }
        let values = mids.map(\.1)
        let spread = (values.max() ?? 0) - (values.min() ?? 0)
        XCTAssertLessThanOrEqual(spread, 0.5, "Working row elements must share vertical ink center (spread=\(spread)pt): \(mids)")
    }

    func testFormatCostUsageText() {
        XCTAssertEqual(TspTextFormatter.formatCostUsageText("$24.77(+100.15)"), "$24.77(+$100.15)")
        XCTAssertEqual(TspTextFormatter.formatCostUsageText("$24.77 (+100.15)"), "$24.77 (+$100.15)")
        XCTAssertEqual(TspTextFormatter.formatCostUsageText("$24.77(+$100.15)"), "$24.77(+$100.15)")
        XCTAssertEqual(TspTextFormatter.formatCostUsageText("<$0.01(+0.05)"), "<$0.01(+$0.05)")
        XCTAssertEqual(TspTextFormatter.formatCostUsageText("$0.42"), "$0.42")
        XCTAssertEqual(TspTextFormatter.formatCostUsageText("42(+5)"), "42(+5)")
        XCTAssertEqual(TspTextFormatter.formatCostUsageText("\u{F067A} 24.77(+100.15)"), "\u{F067A} 24.77(+$100.15)")
        XCTAssertEqual(TspTextFormatter.formatCostUsageText("11.7s · 3.6K tok · $0.05 this turn"), "11.7s · 3.6K tok · $0.05")
        XCTAssertEqual(TspTextFormatter.formatCostUsageText("\u{F067A} 0.05 this turn"), "\u{F067A} 0.05")
        XCTAssertEqual(TspTextFormatter.formatCostUsageText("saved this turn"), "saved this turn")
        // Advisor spend readouts (`\u{EA70}`, `\u{1F441}`, `(adv)`) → `+ adv $...`
        XCTAssertEqual(TspTextFormatter.formatCostUsageText("$13.74 + \u{EA70} 0.70"), "$13.74 + adv $0.70")
        XCTAssertEqual(TspTextFormatter.formatCostUsageText("$13.74 + \u{EA70} $0.70"), "$13.74 + adv $0.70")
        XCTAssertEqual(TspTextFormatter.formatCostUsageText("$13.74 (+1.20) + \u{EA70} 0.70"), "$13.74 (+$1.20) + adv $0.70")
        XCTAssertEqual(TspTextFormatter.formatCostUsageText("\u{F067A} 13.74 + \u{EA70} 0.70"), "\u{F067A} 13.74 + adv \u{F067A} 0.70")
        XCTAssertEqual(TspTextFormatter.formatCostUsageText("\u{F067A} 13.74 + \u{EA70} $0.70"), "\u{F067A} 13.74 + adv $0.70")
        XCTAssertEqual(TspTextFormatter.formatCostUsageText("$13.74 + \u{EA70} \u{F067A} 0.70"), "$13.74 + adv \u{F067A} 0.70")
        XCTAssertEqual(TspTextFormatter.formatCostUsageText("$13.74 + \u{1F441} 0.70"), "$13.74 + adv $0.70")
        XCTAssertEqual(TspTextFormatter.formatCostUsageText("$13.74 + \u{1F441}\u{FE0F} 0.70"), "$13.74 + adv $0.70")
        XCTAssertEqual(TspTextFormatter.formatCostUsageText("$13.74 + 0.70 (adv)"), "$13.74 + adv $0.70")
        XCTAssertEqual(TspTextFormatter.formatCostUsageText("\u{EA70} $0.70"), "adv $0.70")
        XCTAssertEqual(TspTextFormatter.formatCostUsageText("Session cost $13.74 + \u{EA70} 0.70"), "Session cost $13.74 + adv $0.70")
    }

    @MainActor
    func testComposerUsageFormatsDeltaCostAndLiveUpdates() throws {
        _ = NSApplication.shared
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","undo","send"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp","role":"omp.session"}"#.utf8))
        let frame = #"""
        f;{"sf":"s:1","s":1,"ops":[
          ["add","main","s:1",null,{"id":"main","k":"col","c":[]}],
          ["add","dock","s:1",null,{"id":"dock","k":"col","c":[
            {"id":"ed","k":"col","p":{"role":"omp.editor"},"c":[
              {"id":"line","k":"row","p":{"role":"omp.composer.line"},"c":[
                {"id":"input","k":"editor","p":{"text":"","cursor":0,"placeholder":"Ask"}}
              ]},
              {"id":"bar","k":"row","p":{"role":"omp.composer.bar"},"c":[
                {"id":"bar/u","k":"text","p":{"role":"omp.composer.usage","text":"$24.77(+100.15)"}}
              ]}
            ]}
          ]}]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))
        let window = NSWindow(
            contentRect: NSRect(x: -4000, y: -4000, width: 800, height: 400),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let view = TspSurfaceView(session: session)
        view.frame = window.contentView!.bounds
        window.contentView?.addSubview(view)
        view.renderNow()

        func findLabel(_ text: String, in root: NSView) -> NSTextField? {
            if let lbl = root as? NSTextField, lbl.stringValue == text { return lbl }
            for sub in root.subviews { if let hit = findLabel(text, in: sub) { return hit } }
            return nil
        }

        XCTAssertNotNil(findLabel("$24.77(+$100.15)", in: view))

        let patch = #"""
        f;{"sf":"s:1","s":2,"ops":[
          ["set","bar/u",{"text":"$25.00(+101.20)"}]
        ]}
        """#
        session.handleApcPayload(Data(patch.utf8))
        view.renderNow()
        XCTAssertNotNil(findLabel("$25.00(+$101.20)", in: view))

        // Subscription-covered cost (`U+F067A`) renders as normal `$amount` with strikethrough
        // across the full amount, and toggling to API-billed `$amount` with identical plain text
        // clears the strikethrough.
        let subPatch = #"""
        f;{"sf":"s:1","s":3,"ops":[
          ["set","bar/u",{"text":"\#("\u{F067A}") 24.84"}]
        ]}
        """#
        session.handleApcPayload(Data(subPatch.utf8))
        view.renderNow()
        let subLbl = try XCTUnwrap(findLabel("$24.84", in: view))
        var effectiveRange = NSRange(location: 0, length: 0)
        let subStrike = subLbl.attributedStringValue.attribute(.strikethroughStyle, at: 0, effectiveRange: &effectiveRange) as? Int
        XCTAssertEqual(subStrike, NSUnderlineStyle.single.rawValue)
        XCTAssertEqual(effectiveRange, NSRange(location: 0, length: "$24.84".utf16.count))

        let apiPatch = #"""
        f;{"sf":"s:1","s":4,"ops":[
          ["set","bar/u",{"text":"$24.84"}]
        ]}
        """#
        session.handleApcPayload(Data(apiPatch.utf8))
        view.renderNow()
        let apiLbl = try XCTUnwrap(findLabel("$24.84", in: view))
        XCTAssertNil(apiLbl.attributedStringValue.attribute(.strikethroughStyle, at: 0, effectiveRange: nil))

        let advPatch = #"""
        f;{"sf":"s:1","s":5,"ops":[
          ["set","bar/u",{"text":"$13.74 + \#("\u{EA70}") 0.70","title":"Session cost $13.74 + \#("\u{EA70}") 0.70"}]
        ]}
        """#
        session.handleApcPayload(Data(advPatch.utf8))
        view.renderNow()
        let advLbl = try XCTUnwrap(findLabel("$13.74 + adv $0.70", in: view))
        XCTAssertEqual(advLbl.toolTip, "Session cost $13.74 + adv $0.70")

        let subAdvPatch = #"""
        f;{"sf":"s:1","s":6,"ops":[
          ["set","bar/u",{"text":"\#("\u{F067A}") 13.74 + \#("\u{EA70}") 0.70"}]
        ]}
        """#
        session.handleApcPayload(Data(subAdvPatch.utf8))
        view.renderNow()
        let subAdvLbl = try XCTUnwrap(findLabel("$13.74 + adv $0.70", in: view))
        var advRange = NSRange(location: 0, length: 0)
        XCTAssertEqual(
            subAdvLbl.attributedStringValue.attribute(.strikethroughStyle, at: 0, effectiveRange: &advRange) as? Int,
            NSUnderlineStyle.single.rawValue
        )
        XCTAssertEqual(advRange, NSRange(location: 0, length: "$13.74".utf16.count))
        let advAmountOffset = "$13.74 + adv ".utf16.count
        XCTAssertEqual(
            subAdvLbl.attributedStringValue.attribute(.strikethroughStyle, at: advAmountOffset, effectiveRange: &advRange) as? Int,
            NSUnderlineStyle.single.rawValue
        )
        XCTAssertEqual(advRange, NSRange(location: advAmountOffset, length: "$0.70".utf16.count))
    }

    func testCurrencyRunsAndStrikethroughTranslation() {
        let subRuns = TspTextFormatter.currencyRuns(from: "\u{F067A} 24.84")
        XCTAssertEqual(subRuns.count, 1)
        XCTAssertEqual(subRuns[0].text, "$24.84")
        XCTAssertTrue(subRuns[0].strikethrough)

        let deltaAttr = TspTextFormatter.costUsageAttributedString(
            "\u{F067A} 24.77(+100.15)",
            attributes: [.foregroundColor: NSColor.white]
        )
        XCTAssertEqual(deltaAttr.string, "$24.77(+$100.15)")
        var range = NSRange(location: 0, length: 0)
        XCTAssertEqual(
            deltaAttr.attribute(.strikethroughStyle, at: 0, effectiveRange: &range) as? Int,
            NSUnderlineStyle.single.rawValue
        )
        XCTAssertEqual(range, NSRange(location: 0, length: deltaAttr.length))

        let ltRuns1 = TspTextFormatter.currencyRuns(from: "\u{F067A} <0.01")
        XCTAssertEqual(ltRuns1.map(\.text), ["<$0.01"])
        XCTAssertEqual(ltRuns1.map(\.strikethrough), [true])

        let ltRuns2 = TspTextFormatter.currencyRuns(from: "<\u{F067A}0.01")
        XCTAssertEqual(ltRuns2.map(\.text), ["<$0.01"])
        XCTAssertEqual(ltRuns2.map(\.strikethrough), [true])

        let nerdDollarRuns = TspTextFormatter.currencyRuns(from: "\u{F155} 0.18")
        XCTAssertEqual(nerdDollarRuns.map(\.text), ["$0.18"])
        XCTAssertEqual(nerdDollarRuns.map(\.strikethrough), [false])

        let embeddedRuns = TspTextFormatter.currencyRuns(from: "12.3k · \u{F067A} 24.84 · 4.2s")
        XCTAssertEqual(embeddedRuns.map(\.text), ["12.3k · ", "$24.84", " · 4.2s"])
        XCTAssertEqual(embeddedRuns.map(\.strikethrough), [false, true, false])

        let standaloneRuns = TspTextFormatter.currencyRuns(from: "\u{F067A}")
        XCTAssertEqual(standaloneRuns.map(\.text), ["$"])
        XCTAssertEqual(standaloneRuns.map(\.strikethrough), [true])
    }

    func testLazyRestoreHeaderKeepsScreenPickerWhenInlineSessionOpen() throws {
        // Reproduces `omp -r`: omp opens an empty inline `omp.session` surface (`s:1`), then
        // opens a covering screen picker (`s:2`, also `role: "omp.session"`). Lazy restore must
        // only page `chatSurface` (`s:1`) and include `s:2`'s full `main` subtree.
        let authority = TspSession(role: .authoritative) { _ in }
        var appliedKinds: [TspAppliedKind] = []
        authority.onAppliedUpdateWithDelivery = { update in
            appliedKinds.append(update.kind)
            return true
        }
        authority.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp","role":"omp.session"}"#.utf8))
        authority.handleApcPayload(Data(#"f;{"sf":"s:1","s":1,"ops":[["add","main","s:1",null,{"id":"main","k":"col"}],["add","dock","s:1",null,{"id":"dock","k":"col"}],["add","layer","s:1",null,{"id":"layer","k":"col"}]]}"#.utf8))
        authority.handleApcPayload(Data(#"o;{"id":"s:2","mode":"screen","title":"omp","role":"omp.session"}"#.utf8))
        authority.handleApcPayload(Data(#"f;{"sf":"s:2","s":1,"ops":[["add","main","s:2",null,{"id":"main","k":"col"}],["add","dock","s:2",null,{"id":"dock","k":"col"}],["add","layer","s:2",null,{"id":"layer","k":"col"}],["add","main/0","main",null,{"id":"main/0","k":"picker","p":{"title":"Resume session","size":"screen","items":[{"id":"a","label":"Session A"}],"selected":"a"}}]]}"#.utf8))

        XCTAssertEqual(authority.inlineSurface?.chat, true)
        XCTAssertEqual(authority.screenSurface?.chat, false)
        XCTAssertEqual(authority.chatSurface?.id, "s:1")
        XCTAssertEqual(appliedKinds.filter { if case .open(chat: true) = $0 { return true }; return false }.count, 1)

        var sentBlobs: Set<String> = []
        let header = authority.lazyRestoreHeader(sentBlobIDs: &sentBlobs)
        XCTAssertEqual(header.chatSurfaceID, "s:1")

        let mirror = TspSession(role: .mirror) { _ in }
        for update in header.updates {
            mirror.handleAppliedPayload(update)
        }
        let picker = mirror.screenSurface?.document.node("main/0")
        XCTAssertNotNil(picker, "Screen picker main/0 must be present in lazyRestoreHeader")
        XCTAssertEqual(picker?.kind, "picker")
    }

    func testLazyRestoreHeaderAgreesWithChatSurfaceWhenBothSurfacesMarkedChat() throws {
        // Even if a program explicitly sends `"chat":true` on both inline and screen surfaces,
        // `lazyRestoreHeader` and `clientNeedsBlob` must only page `chatSurface` (`s:1`).
        let authority = TspSession(role: .authoritative) { _ in }
        authority.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","chat":true}"#.utf8))
        authority.handleApcPayload(Data(#"f;{"sf":"s:1","s":1,"ops":[["add","main","s:1",null,{"id":"main","k":"col"}],["add","t1","main",null,{"id":"t1","k":"text","p":{"text":"turn 1"}}]]}"#.utf8))
        authority.handleApcPayload(Data(#"o;{"id":"s:2","mode":"screen","chat":true}"#.utf8))
        authority.handleApcPayload(Data(#"f;{"sf":"s:2","s":1,"ops":[["add","main","s:2",null,{"id":"main","k":"col"}],["add","p0","main",null,{"id":"p0","k":"picker","p":{"title":"Pick"}}]]}"#.utf8))

        var sentBlobs: Set<String> = []
        let header = authority.lazyRestoreHeader(sentBlobIDs: &sentBlobs)
        XCTAssertEqual(header.chatSurfaceID, authority.chatSurface?.id)
        XCTAssertEqual(header.chatSurfaceID, "s:1")

        let mirror = TspSession(role: .mirror) { _ in }
        for update in header.updates {
            mirror.handleAppliedPayload(update)
        }
        XCTAssertNil(mirror.inlineSurface?.document.node("t1"), "Paged chat surface main children belong to lazy window, not header")
        XCTAssertNotNil(mirror.screenSurface?.document.node("p0"), "Non-paged screen surface must be restored in full")
    }

    func testCapabilitiesAdvertiseDocMenuAndTree() {
        XCTAssertTrue(TspCapabilities.supportedKinds.contains("doc"))
        XCTAssertTrue(TspCapabilities.supportedKinds.contains("menu"))
        XCTAssertTrue(TspCapabilities.supportedKinds.contains("tree"))
    }

    func testDocMenuTreeEventEncoding() throws {
        var sent: [Data] = []
        let session = TspSession(role: .authoritative) { sent.append($0) }
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"screen","listen":true}"#.utf8))
        session.handleApcPayload(Data(##"f;{"sf":"s:1","s":1,"ops":[["add","main","s:1",null,{"id":"main","k":"col"}],["add","d1","main",null,{"id":"d1","k":"doc","p":{"text":"# Plan","edit":true,"comment":true}}],["add","m1","main",null,{"id":"m1","k":"menu","p":{"text":"Model","items":[{"id":"tier:0","label":"Fast","radio":"tier","checked":true}]}}],["add","t1","main",null,{"id":"t1","k":"tree","p":{"nodes":[{"id":"p0","label":"Phase 1","open":true,"children":[{"id":"p0.0","label":"Step A"}]}]}}]]}"##.utf8))
        // Verify incoming `text` op updates `doc` node without rejection (`doc` in `TspDocument.textKinds`).
        session.handleApcPayload(Data(##"f;{"sf":"s:1","s":2,"ops":[["text","d1","append","\n## Next"]]}"##.utf8))
        XCTAssertEqual(session.screenSurface?.document.node("d1")?.props["text"]?.stringValue, "# Plan\n## Next")
        sent.removeAll()

        session.sendDocChange(surfaceId: "s:1", nodeId: "d1", text: "# Updated")
        session.sendComment(surfaceId: "s:1", nodeId: "d1", quote: "Plan", at: 2, note: "Tighten scope")
        session.sendCommentNote(surfaceId: "s:1", nodeId: "d1", commentId: "c1", note: "Updated note")
        session.sendUncomment(surfaceId: "s:1", nodeId: "d1", commentId: "c1")
        session.sendEditing(surfaceId: "s:1", nodeId: "d1", on: true)
        session.sendAction(surfaceId: "s:1", nodeId: "m1", rawAction: "tier=1", checked: true, splitRawAction: false)
        session.sendToggleOpen(surfaceId: "s:1", nodeId: "t1", open: false, item: "p0")

        let payloads: [[String: TspValue]] = try sent.map { raw in
            let inner = Data(raw.dropFirst(6).dropLast(2))
            let msg = try XCTUnwrap(TspWire.split(inner))
            XCTAssertEqual(msg.verb, "e")
            return try XCTUnwrap(try TspValue.parseJSON(msg.body).objectValue)
        }
        XCTAssertEqual(payloads.count, 7)

        XCTAssertEqual(payloads[0]["ev"]?.stringValue, "change")
        XCTAssertEqual(payloads[0]["text"]?.stringValue, "# Updated")
        XCTAssertNil(payloads[0]["value"])

        XCTAssertEqual(payloads[1]["ev"]?.stringValue, "comment")
        XCTAssertEqual(payloads[1]["quote"]?.stringValue, "Plan")
        XCTAssertEqual(payloads[1]["at"]?.intValue, 2)
        XCTAssertEqual(payloads[1]["note"]?.stringValue, "Tighten scope")

        XCTAssertEqual(payloads[2]["ev"]?.stringValue, "comment")
        XCTAssertEqual(payloads[2]["comment"]?.stringValue, "c1")
        XCTAssertEqual(payloads[2]["note"]?.stringValue, "Updated note")

        XCTAssertEqual(payloads[3]["ev"]?.stringValue, "uncomment")
        XCTAssertEqual(payloads[3]["comment"]?.stringValue, "c1")

        XCTAssertEqual(payloads[4]["ev"]?.stringValue, "editing")
        XCTAssertEqual(payloads[4]["on"]?.boolValue, true)

        XCTAssertEqual(payloads[5]["ev"]?.stringValue, "action")
        XCTAssertEqual(payloads[5]["act"]?.stringValue, "tier=1")
        XCTAssertNil(payloads[5]["value"])
        XCTAssertEqual(payloads[5]["checked"]?.boolValue, true)

        XCTAssertEqual(payloads[6]["ev"]?.stringValue, "toggle")
        XCTAssertEqual(payloads[6]["open"]?.boolValue, false)
        XCTAssertEqual(payloads[6]["item"]?.stringValue, "p0")
    }

    func testApplyFrameHeadroomFastPathAndTightAdmissionFallback() throws {
        let doc = TspDocument(surfaceId: "s:1")
        var capacityCalls = 0
        var headroom = 1024 * 1024
        var allowAdmission = true

        let addMain: [TspValue] = [
            .array([.string("add"), .string("main"), .string("s:1"), .null, .object([
                "id": .string("main"), "k": .string("col"), "c": .array([
                    .object(["id": .string("m0"), "k": .string("text"), "p": .object(["text": .string("hi")])]),
                ]),
            ])]),
        ]
        let r1 = doc.applyFrame(
            ops: addMain,
            requestRetainedCapacity: { _, _ in capacityCalls += 1; return allowAdmission },
            availableRetainedBytes: { headroom }
        )
        XCTAssertTrue(r1.errors.isEmpty)
        XCTAssertEqual(capacityCalls, 0, "Sufficient headroom must bypass snapshot + admission callback")
        XCTAssertEqual(doc.node("m0")?.props["text"]?.stringValue, "hi")

        // Non-growing ops (focus/settle/del) must also bypass admission even when headroom is 0.
        headroom = 0
        let nonGrowing: [TspValue] = [
            .array([.string("settle"), .string("m0")]),
            .array([.string("focus"), .string("m0")]),
        ]
        let r2 = doc.applyFrame(
            ops: nonGrowing,
            requestRetainedCapacity: { _, _ in capacityCalls += 1; return false },
            availableRetainedBytes: { headroom }
        )
        XCTAssertTrue(r2.errors.isEmpty)
        XCTAssertEqual(capacityCalls, 0)

        // Tight headroom with growing op must fall back to snapshot + requestRetainedCapacity and roll back on rejection.
        allowAdmission = false
        let growAsk: [TspValue] = [
            .array([.string("add"), .string("m_ask"), .string("main"), .null, .object([
                "id": .string("m_ask"), "k": .string("card"), "p": .object(["role": .string("omp.ask.card")]),
            ])]),
        ]
        let r3 = doc.applyFrame(
            ops: growAsk,
            requestRetainedCapacity: { _, _ in capacityCalls += 1; return allowAdmission },
            availableRetainedBytes: { headroom }
        )
        XCTAssertEqual(capacityCalls, 1)
        XCTAssertEqual(r3.errors.count, 1)
        XCTAssertNil(doc.node("m_ask"), "Rejected op must roll back cleanly")
        XCTAssertTrue(doc.askCardNodeIds.isEmpty, "Rejected ask card must not leak into askCardNodeIds")

        // Allow admission, verify askCardNodeIds tracks add, set role change, and del.
        allowAdmission = true
        let r4 = doc.applyFrame(
            ops: growAsk,
            requestRetainedCapacity: { _, _ in capacityCalls += 1; return allowAdmission },
            availableRetainedBytes: { headroom }
        )
        XCTAssertTrue(r4.errors.isEmpty)
        XCTAssertEqual(doc.askCardNodeIds, ["m_ask"])

        let clearRole: [TspValue] = [
            .array([.string("set"), .string("m_ask"), .object(["role": .null])]),
        ]
        _ = doc.applyFrame(ops: clearRole)
        XCTAssertTrue(doc.askCardNodeIds.isEmpty)

        let restoreRole: [TspValue] = [
            .array([.string("set"), .string("m_ask"), .object(["role": .string("omp.ask.card")])]),
        ]
        _ = doc.applyFrame(ops: restoreRole)
        XCTAssertEqual(doc.askCardNodeIds, ["m_ask"])

        let delAsk: [TspValue] = [
            .array([.string("del"), .string("m_ask")]),
        ]
        _ = doc.applyFrame(ops: delAsk)
        XCTAssertTrue(doc.askCardNodeIds.isEmpty)
    }

    func testNormalizedBlobIDAndCollection() {
        let lower = String(repeating: "a1b2c3d4", count: 8)
        let upper = lower.uppercased()
        XCTAssertEqual(TspValue.normalizedBlobID(from: lower), lower)
        XCTAssertEqual(TspValue.normalizedBlobID(from: upper), lower)
        XCTAssertNil(TspValue.normalizedBlobID(from: String(lower.dropLast())))
        XCTAssertNil(TspValue.normalizedBlobID(from: lower + "0"))
        XCTAssertNil(TspValue.normalizedBlobID(from: String(repeating: "g", count: 64)))
        XCTAssertNil(TspValue.normalizedBlobID(from: String(repeating: "é", count: 64)))

        var collected = Set<String>()
        let tree = TspValue.object([
            "text": .string("hello world"),
            "nested": .array([.string(upper), .number(42), .object(["blob": .string(lower)])]),
        ])
        tree.collectReferencedBlobIDs(into: &collected)
        XCTAssertEqual(collected, [lower])
    }

    @MainActor
    func testComposerBarGenericSegOmitsUnmappedIconAndTrimsWhitespace() {
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp","font":"sans"}"#.utf8))
        let frame = #"""
        f;{"sf":"s:1","s":1,"ops":[
          ["add","main","s:1",null,{"id":"main","k":"col"}],
          ["add","dock","s:1",null,{"id":"dock","k":"col","c":[
            {"id":"ed","k":"col","p":{"role":"omp.editor"},"c":[
              {"id":"line","k":"row","p":{"role":"omp.composer.line"},"c":[
                {"id":"input","k":"editor","p":{"text":"","cursor":0,"placeholder":"Ask"}}
              ]},
              {"id":"bar","k":"row","p":{"role":"omp.composer.bar"},"c":[
                {"id":"bar/model","k":"row","p":{"role":"omp.composer.model"},"c":[
                  {"id":"bar/model/name","k":"text","p":{"spans":[{"t":"Gemini 4 Neon"}]}}
                ]},
                {"id":"bar/extras","k":"status","p":{"role":"omp.composer.extras"},"c":[
                  {"id":"bar/extras/git","k":"seg","p":{"icon":"branch","spans":[{"t":"main"}]}},
                  {"id":"bar/extras/collab","k":"seg","p":{"icon":"collab","spans":[{"t":" collab:1 "}]}},
                  {"id":"bar/extras/text","k":"seg","p":{"icon":"unknown-icon","text":"  extra  "}}
                ]},
                {"id":"bar/usage","k":"text","p":{"role":"omp.composer.usage","text":"$0.24"}}
              ]}
            ]}
          ]}],
          ["add","layer","s:1",null,{"id":"layer","k":"col"}],
          ["focus","input"]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 860, height: 600),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let view = TspSurfaceView(session: session)
        view.workingDirectoryProvider = { "~/src/cterm" }
        view.frame = window.contentView!.bounds
        view.autoresizingMask = [.width, .height]
        window.contentView?.addSubview(view)
        view.renderNow()
        view.layoutSubtreeIfNeeded()

        func findBarRow(_ root: NSView) -> TspComposerBarRow? {
            if let r = root as? TspComposerBarRow { return r }
            for sub in root.subviews { if let f = findBarRow(sub) { return f } }
            return nil
        }
        func findLabel(containing needle: String, in root: NSView) -> NSTextField? {
            if let l = root as? NSTextField, l.stringValue.contains(needle) { return l }
            for sub in root.subviews { if let f = findLabel(containing: needle, in: sub) { return f } }
            return nil
        }

        let barRow = try! XCTUnwrap(findBarRow(view))
        let collabLabel = try! XCTUnwrap(findLabel(containing: "collab:1", in: barRow))
        XCTAssertEqual(collabLabel.stringValue, "collab:1", "Generic seg spans must trim leading/trailing whitespace")
        let collabColor = collabLabel.attributedStringValue.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        XCTAssertEqual(collabColor, TspPalette.footerFg, "Generic footer seg spans must use footerFg instead of bright fg")

        let collabRow = try! XCTUnwrap(collabLabel.superview as? NSStackView)
        XCTAssertEqual(collabRow.arrangedSubviews.count, 1, "Unmapped icon must not insert a 0-width spacer into seg NSStackView")

        let extraLabel = try! XCTUnwrap(findLabel(containing: "extra", in: barRow))
        XCTAssertEqual(extraLabel.stringValue, "extra", "Generic seg plain text must trim leading/trailing whitespace")
        let extraRow = try! XCTUnwrap(extraLabel.superview as? NSStackView)
        XCTAssertEqual(extraRow.arrangedSubviews.count, 1, "Unmapped icon must not insert a 0-width spacer into plain-text seg NSStackView")

        // Verify symmetric spacing around `collab:1` between its surrounding `·` separators.
        guard let collabIdx = barRow.arrangedSubviews.firstIndex(where: { $0 === collabRow }),
              collabIdx > 0,
              collabIdx + 1 < barRow.arrangedSubviews.count else {
            return XCTFail("Expected collab seg between two dot separators")
        }
        let leftDot = barRow.arrangedSubviews[collabIdx - 1]
        let rightDot = barRow.arrangedSubviews[collabIdx + 1]
        let leftDotRect = leftDot.convert(leftDot.bounds, to: barRow)
        let collabLabelRect = collabLabel.convert(collabLabel.bounds, to: barRow)
        let rightDotRect = rightDot.convert(rightDot.bounds, to: barRow)
        let leftGap = collabLabelRect.minX - leftDotRect.maxX
        let rightGap = rightDotRect.minX - collabLabelRect.maxX
        XCTAssertEqual(leftGap, rightGap, accuracy: 0.5, "collab:1 must have symmetric horizontal gaps (left=\(leftGap), right=\(rightGap))")
    }

}

