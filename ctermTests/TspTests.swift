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
        let allowed = TspCapabilities.supportedKindsSet
        let addErrors = doc.applyFrame(ops: [
            .array([.string("add"), .string("ed"), .string("s:1"), .null, .object([
                "id": .string("ed"),
                "k": .string("editor"),
                "p": .object(["text": .string("a😀b")]),
            ])]),
        ], allowedKinds: allowed, nowMs: 1000)
        XCTAssertTrue(addErrors.isEmpty)
        XCTAssertEqual(doc.node("ed")?.props["text"]?.stringValue, "a😀b")

        // "a" (1) + "😀" (2 UTF-16 units: indices 1,2) + "b" (1: index 3) => total 4 UTF-16 units.
        // Splitting inside the surrogate pair at offset 2 MUST fail without mutating text.
        let badStart = doc.applyFrame(ops: [
            .array([.string("splice"), .string("ed"), .number(2), .number(1), .string("X")]),
        ], allowedKinds: allowed, nowMs: 1001)
        XCTAssertEqual(badStart.count, 1)
        XCTAssertEqual(doc.node("ed")?.props["text"]?.stringValue, "a😀b")

        // Replacing the whole emoji at UTF-16 range 1..<3 succeeds.
        let good = doc.applyFrame(ops: [
            .array([.string("splice"), .string("ed"), .number(1), .number(2), .string("OK")]),
        ], allowedKinds: allowed, nowMs: 1002)
        XCTAssertTrue(good.isEmpty)
        XCTAssertEqual(doc.node("ed")?.props["text"]?.stringValue, "aOKb")
    }

    func testAtomicAddValidationAndDirtySubtreeStamps() {
        let doc = TspDocument(surfaceId: "s:1", nowMs: 1000)
        let allowed = TspCapabilities.supportedKindsSet

        // Subtree contains an invalid child kind → entire `add` must be rejected atomically.
        let errs = doc.applyFrame(ops: [
            .array([.string("add"), .string("box"), .string("s:1"), .null, .object([
                "id": .string("box"),
                "k": .string("col"),
                "c": .array([
                    .object(["id": .string("bad"), "k": .string("not_a_real_kind")]),
                ]),
            ])]),
        ], allowedKinds: allowed, nowMs: 1000)
        XCTAssertEqual(errs.count, 1)
        XCTAssertNil(doc.node("box"))
        XCTAssertNil(doc.node("bad"))

        // Valid add + text append updates ancestor subtreeVersion.
        let ok = doc.applyFrame(ops: [
            .array([.string("add"), .string("main"), .string("s:1"), .null, .object(["id": .string("main"), "k": .string("col")])]),
            .array([.string("add"), .string("m1"), .string("main"), .null, .object(["id": .string("m1"), "k": .string("md"), "p": .object(["text": .string("hi")])])]),
        ], allowedKinds: allowed, nowMs: 1000)
        XCTAssertTrue(ok.isEmpty)
        let beforeRootSubtree = doc.root.subtreeVersion

        _ = doc.applyFrame(ops: [
            .array([.string("text"), .string("m1"), .string("append"), .string(" there")]),
        ], allowedKinds: allowed, nowMs: 1005)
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

    @MainActor
    func testReplayRealOmpFixturesIntoSessionAndAppKitSurfaceView() throws {
        let fixturePaths = [
            "/Users/chris/src/tern/crates/tern/goldens/fixtures/omp-composer-idle.jsonl",
            "/Users/chris/src/tern/crates/tern/goldens/fixtures/omp-chat.jsonl",
        ]
        let existing = fixturePaths.filter { FileManager.default.fileExists(atPath: $0) }
        guard !existing.isEmpty else {
            throw XCTSkip("Local Tern golden fixtures not present")
        }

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
        XCTAssertNotNil(mdHeading.attribute(.backgroundColor, at: paneRange.location, effectiveRange: nil), "Inline code inside bold heading must get code pill background")
        let tblHeader = TspTextFormatter.inlineMarkdown("Column `foo_bar`", sans: true, size: 12.5, weight: .semibold, color: .white)
        XCTAssertFalse(tblHeader.string.contains("`"), "Table headers must format inline code backticks")
        let colRange = (tblHeader.string as NSString).range(of: "foo_bar")
        XCTAssertNotEqual(colRange.location, NSNotFound)
        XCTAssertNotNil(tblHeader.attribute(.backgroundColor, at: colRange.location, effectiveRange: nil), "Table header inline code must get code pill background")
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

        // 1. Non-selectable model label must pass hitTest through to its interactive box parent.
        let modelLabel = try XCTUnwrap(findModelLabel(view))
        XCTAssertNil(modelLabel.hitTest(NSPoint(x: 4, y: 4)))
        let interactiveParent = try XCTUnwrap(modelLabel.superview)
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

        // 2. Blurring editor (focus -> null) keeps nativeEditorBox mounted with identical 78pt height (no fallback swap/jump).
        let editorBefore = try XCTUnwrap(findEditor(view))
        let boxBefore = try XCTUnwrap(editorBefore.enclosingScrollView?.superview)
        let heightBefore = boxBefore.frame.height
        XCTAssertEqual(heightBefore, 78, accuracy: 0.5)

        session.handleApcPayload(Data(#"f;{"sf":"s:1","s":2,"ops":[["focus",null]]}"#.utf8))
        view.renderNow()

        let editorAfter = try XCTUnwrap(findEditor(view))
        let boxAfter = try XCTUnwrap(editorAfter.enclosingScrollView?.superview)
        XCTAssertTrue(editorAfter === editorBefore, "Dock editor should keep nativeEditorView mounted on blur")
        XCTAssertEqual(boxAfter.frame.height, heightBefore, accuracy: 0.5)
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
        // Effort sits right after model name (6pt alignment-rect gap ≈ 1-2 spaces, vs 16pt normal spacing).
        XCTAssertEqual(wideBar.customSpacing(after: try XCTUnwrap(wideBar.modelView)), 6, accuracy: 0.5)
        XCTAssertLessThan(wideEffortRect.minX - wideModelRect.maxX, 8)
        XCTAssertEqual(wideBar.spacing, 16, accuracy: 0.5)
        XCTAssertFalse(wideCtx.isHidden)
        XCTAssertEqual(branchLbl.lineBreakMode, .byTruncatingTail)

        // On tight widths: spacing halves (16 -> 8), context hides completely, and directory + branch shrink together equally.
        view.frame = NSRect(x: 0, y: 0, width: 420, height: 400)
        view.renderNow()
        view.layoutSubtreeIfNeeded()
        let tightDir = try XCTUnwrap(findLabel("~/src/very/deep/nested/project/directory", in: view))
        let tightBranch = try XCTUnwrap(findLabel("feature/very-long-branch-name", in: view))
        let tightBar = try XCTUnwrap(findBarRow(view))
        XCTAssertEqual(tightBar.spacing, 8, accuracy: 0.5, "Expected half spacing when bar is tight")
        XCTAssertEqual(tightBar.contextView?.isHidden, true, "Expected context to hide completely when not enough space")
        XCTAssertGreaterThan(tightDir.frame.width, 40, "Directory must not collapse to near-zero while branch stays wide")
        XCTAssertEqual(tightDir.frame.width, tightBranch.frame.width, accuracy: 2.0, "Directory and branch should shrink together equally when constrained")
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

    @MainActor
    func testBlobUploadQueryComposerChipAndInlinePromptImage() throws {
        _ = NSApplication.shared
        var replies: [String] = []
        let session = TspSession(role: .authoritative) { data in
            replies.append(String(decoding: data, as: UTF8.self))
        }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","undo","send"]}"#.utf8))

        // Replay real omp-composer-attachments.jsonl fixture (contains verb `b` PNG blob, `omp.composer.chip`, and `omp.user.images`).
        let fixturePath = "/Users/chris/src/tern/crates/tern/goldens/fixtures/omp-composer-attachments.jsonl"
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
        // Chip `#1` header must NOT have an underline, and chip container must keep fixed compact width (140pt).
        if let chipHeader = labels.first(where: { $0.stringValue.contains("#1") && $0.attributedStringValue.length > 0 }) {
            let hasUnderline = chipHeader.attributedStringValue.attribute(.underlineStyle, at: chipHeader.attributedStringValue.length - 1, effectiveRange: nil) != nil
            XCTAssertFalse(hasUnderline, "Composer chip `#1` label must not be underlined")
        }
        view.layoutSubtreeIfNeeded()
        if let dimsLbl = labels.first(where: { $0.stringValue == "400x119" }),
           let chipCard = dimsLbl.superview?.superview?.superview {
            XCTAssertEqual(chipCard.bounds.width, 140, accuracy: 1.0, "Composer image chip must have fixed compact width")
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

        // 2. Enter on a concrete skill item emits ev:activate (inserts inline with lightbulb);
        //    Enter on the `skill:` prefix stub or a non-skill command returns false so Enter forwards normally.
        var sentPayloads: [String] = []
        let session = TspSession(role: .authoritative, writePty: { data in
            sentPayloads.append(String(decoding: data, as: UTF8.self))
        })
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","undo","send"],"ver":"19.5.1"}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp","role":"omp.session"}"#.utf8))
        session.handleApcPayload(Data(#"f;{"sf":"s:1","s":1,"ops":[["add","main","s:1",null,{"id":"main","k":"col"}],["add","dock","s:1",null,{"id":"dock","k":"col"}],["add","layer","s:1",null,{"id":"layer","k":"col"}],["add","ed","dock",null,{"id":"ed","k":"editor","p":{"text":"/feat","cursor":5}}],["focus","ed"],["add","complete","layer",null,{"id":"complete","k":"overlay","p":{"role":"omp.autocomplete","anchor":{"caret":"ed"}},"c":[{"id":"sel","k":"col","p":{"role":"omp.select"},"c":[{"id":"list","k":"list","p":{"selected":"list/skill:feature"},"c":[{"id":"list/skill:","k":"item","p":{"icon":"skill","label":[{"t":"skill:"}]}},{"id":"list/skill:feature","k":"item","p":{"icon":"skill","label":[{"t":"skill:feature"}]}},{"id":"list/model","k":"item","p":{"icon":"model","label":[{"t":"model"}]}}]}]}]}]]}"#.utf8))

        sentPayloads.removeAll()
        XCTAssertTrue(session.activateSelectedSkillAutocomplete(), "Concrete skill selection must autocomplete via Tab on Enter")
        XCTAssertEqual(sentPayloads, ["\t"])

        // `skill:` stub must ALSO send Tab on Enter (expands `/skill:` instead of submitting `/`).
        sentPayloads.removeAll()
        session.handleApcPayload(Data(#"f;{"sf":"s:1","s":2,"ops":[["set","list",{"selected":"list/skill:"}]]}"#.utf8))
        XCTAssertTrue(session.activateSelectedSkillAutocomplete(), "`skill:` stub must expand via Tab on Enter instead of submitting")
        XCTAssertEqual(sentPayloads, ["\t"])

        // Regular slash command (`model`) must NOT intercept Enter.
        sentPayloads.removeAll()
        session.handleApcPayload(Data(#"f;{"sf":"s:1","s":3,"ops":[["set","list",{"selected":"list/model"}]]}"#.utf8))
        XCTAssertFalse(session.activateSelectedSkillAutocomplete())
        XCTAssertTrue(sentPayloads.isEmpty)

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
            allowedKinds: TspCapabilities.supportedKindsSet,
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
                allowedKinds: TspCapabilities.supportedKindsSet,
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
                allowedKinds: TspCapabilities.supportedKindsSet,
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
            allowedKinds: TspCapabilities.supportedKindsSet,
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
        XCTAssertGreaterThanOrEqual(style.paragraphSpacingBefore, 14, "Heading must have clear top margin above it")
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
        // Rule wrapper has 13pt height (6pt top + 1pt line + 6pt bottom) plus custom spacing >= 14pt before heading.
        XCTAssertGreaterThanOrEqual(ruleView.frame.height, 12)
        // NSStackView uses bottom-up coordinates when non-flipped; measure visual vertical gap cleanly either way.
        let ruleCenterY = ruleView.frame.midY
        let visualGap = mdStack.isFlipped
            ? (headingView.frame.minY - ruleCenterY)
            : (ruleCenterY - headingView.frame.maxY)
        XCTAssertGreaterThanOrEqual(visualGap, 20, "Heading after horizontal rule must have generous clearance from rule line")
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

        // Invalid / partial streaming mermaid syntax must keep the readable code fallback cleanly.
        let badFallback = NSView()
        let badView = TspMermaidContainerView(mermaidSource: "flowchart LR\n  A -->", fallbackView: badFallback)
        RunLoop.main.run(until: Date().addingTimeInterval(0.35))
        XCTAssertFalse(badView.isRendered, "Invalid mermaid syntax must remain on fallback code block")
        XCTAssertEqual(badView.makeCopyMermaidMenu().items.map(\.title), ["Copy Mermaid"])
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

}
