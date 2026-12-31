import AppKit
import XCTest

/// Switching the session model from the native composer, end to end against real omp wire shapes:
/// the footer model chip and Alt+P open omp's model picker, the effort chip opens the level menu.
/// Fixtures in `Fixtures/` are omp 19.7.1 frames captured from a live session.
final class TspModelSwitchTests: XCTestCase {
    private var written: [Data] = []
    private var events: [String] { written.map { String(decoding: $0, as: UTF8.self) } }

    private static let modelId = "dock/composer/composer/bar/model"
    /// Both footer layouts omp draws: the effort inside the model chip (`compactThinkingLevel`) or
    /// as its own `omp.composer.effort` row after it.
    private static let layouts: [(name: String, fixture: String, effortId: String)] = [
        ("inline effort", "omp-19.7.1-composer.json", "dock/composer/composer/bar/model/effort"),
        ("effort row", "omp-19.7.1-composer-effort-row.json", "dock/composer/composer/bar/effort"),
    ]

    private static func fixture(_ name: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/\(name)")
        let data = try Data(contentsOf: url)
        // Compact to one line: an APC frame body is a single JSON value.
        let value = try JSONSerialization.jsonObject(with: data)
        return String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
    }

    // MARK: - Harness

    @MainActor
    private func makeComposer(
        _ composer: String,
        width: CGFloat = 900,
        height: CGFloat = 600,
        extraOps: String = ""
    ) throws -> (TspSurfaceView, TspSession, NSWindow) {
        _ = NSApplication.shared
        let session = TspSession(role: .authoritative) { [weak self] data in self?.written.append(data) }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","undo","send"],"ver":"19.7.1"}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp","role":"omp.session","chat":true}"#.utf8))
        let ops = [
            #"["add","main","s:1",null,{"id":"main","k":"col"}]"#,
            #"["add","dock","s:1",null,{"id":"dock","k":"col"}]"#,
            #"["add","dock/composer","dock",null,{"id":"dock/composer","k":"col","c":[\#(composer)]}]"#,
            #"["add","layer","s:1",null,{"id":"layer","k":"col"}]"#,
            #"["focus","dock/composer/composer/line/input"]"#,
        ] + (extraOps.isEmpty ? [] : [extraOps])
        session.handleApcPayload(Data(#"f;{"sf":"s:1","s":1,"ops":[\#(ops.joined(separator: ","))]}"#.utf8))
        XCTAssertFalse(events.contains { $0.contains(#""ev":"error""#) }, "omp's composer frame must apply cleanly: \(events)")

        // Never ordered in (TestDesktopGuard): hit-testing and layout work on an unordered window.
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        let view = TspSurfaceView(session: session)
        view.frame = NSRect(x: 0, y: 0, width: width, height: height)
        window.contentView = view
        view.renderNow()
        window.layoutIfNeeded()
        view.layoutSubtreeIfNeeded()
        written.removeAll()
        return (view, session, window)
    }

    @MainActor
    private func find<T: NSView>(_ type: T.Type, in root: NSView, where match: (T) -> Bool = { _ in true }) -> T? {
        if let v = root as? T, !v.isHiddenOrHasHiddenAncestor, match(v) { return v }
        for sub in root.subviews {
            if let found = find(type, in: sub, where: match) { return found }
        }
        return nil
    }

    @MainActor
    private func tspView(_ id: String, in root: NSView) -> NSView? {
        find(NSView.self, in: root) { $0.identifier?.rawValue == "tsp:\(id)" }
    }

    @MainActor
    private func label(_ text: String, in root: NSView) -> NSTextField? {
        find(NSTextField.self, in: root) { $0.stringValue == text }
    }

    /// A real click: AppKit hit-testing from the window's frame view picks the view, which gets
    /// `mouseDown` with an event at that window point — nested click targets included.
    @MainActor
    private func click(atWindowPoint point: NSPoint, in window: NSWindow) throws {
        let frameView = try XCTUnwrap(window.contentView?.superview)
        let hit = try XCTUnwrap(frameView.hitTest(frameView.convert(point, from: nil)), "nothing at \(point)")
        XCTAssertTrue(hit.acceptsFirstMouse(for: nil) || hit is NSTextField,
                      "\(type(of: hit)) at \(point) must act on the first click in a window that is not key")
        let down = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
        hit.mouseDown(with: down)
    }

    @MainActor
    private func windowRect(of view: NSView) -> NSRect {
        view.convert(view.bounds, to: nil)
    }

    @MainActor
    private func click(_ view: NSView, in window: NSWindow) throws {
        let r = windowRect(of: view)
        try click(atWindowPoint: NSPoint(x: r.midX, y: r.midY), in: window)
    }

    private func actions(_ act: String) -> [String] {
        events.filter { $0.contains(#""ev":"action""#) && $0.contains(#""act":"\#(act)""#) }
    }

    private func spin(_ seconds: TimeInterval = 0.05) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    // MARK: - Unknown kinds never drop omp's UI

    /// omp 19.7 put a `chart` (the "Frontier" scatter) in the model picker; rejecting the unknown kind
    /// dropped the whole picker, so Alt+P, the model chip and `/model` all showed nothing.
    @MainActor
    func testOmpModelPickerWithChartIsAppliedAndDrawn() throws {
        let picker = try Self.fixture("omp-19.7.1-model-picker.json")
        let (view, session, _) = try makeComposer(try Self.fixture("omp-19.7.1-composer.json"))
        session.handleApcPayload(Data(#"f;{"sf":"s:1","s":2,"ops":[["add","layer/0","layer",null,\#(picker)]]}"#.utf8))
        view.renderNow()
        view.layoutSubtreeIfNeeded()

        XCTAssertFalse(events.contains { $0.contains(#""ev":"error""#) }, "picker frame must not be rejected: \(events)")
        let doc = try XCTUnwrap(session.activeSurface?.document)
        XCTAssertEqual(doc.node("layer/0")?.kind, "picker")
        XCTAssertEqual(doc.node("layer/0/frontier")?.kind, "chart", "the unknown kind is kept, not dropped")
        let pickerView = try XCTUnwrap(find(TspPickerView.self, in: view), "the model picker must be on screen")
        XCTAssertGreaterThanOrEqual(pickerView.tableView.numberOfRows, 3, "every model row is listed")
        XCTAssertGreaterThan(pickerView.bounds.height, 100)

        // omp's follow-up ops address ids inside the picker, the chart included.
        session.handleApcPayload(Data(#"f;{"sf":"s:1","s":3,"ops":[["set","layer/0",{"selected":"google-vertex/gemini-4-neon"}],["set","layer/0/frontier",{"selected":"google-vertex/gemini-4-neon"}],["del","layer/0"]]}"#.utf8))
        view.renderNow()
        XCTAssertFalse(events.contains { $0.contains(#""ev":"error""#) }, "\(events)")
        XCTAssertNil(doc.node("layer/0/frontier"))
        XCTAssertNil(find(TspPickerView.self, in: view), "closing the picker removes it")
    }

    /// Any kind cterm does not know (omp keeps adding them) is kept with its subtree: its children
    /// draw, its text draws dim, and later ops anchored on its ids apply.
    @MainActor
    func testUnknownKindsKeepTheirSubtreeAnchorsAndText() throws {
        for kind in ["sparkline", "map", "timeline", "x-omp-future"] {
            written.removeAll()
            let (view, session, _) = try makeComposer(try Self.fixture("omp-19.7.1-composer.json"), extraOps: #"""
            ["add","card","main",null,{"id":"card","k":"card","c":[
              {"id":"before","k":"text","p":{"text":"Before \#(kind)"}},
              {"id":"u1","k":"\#(kind)","c":[{"id":"u1/kid","k":"text","p":{"text":"Child of \#(kind)"}}]},
              {"id":"u2","k":"\#(kind)","p":{"title":"Title of \#(kind)","points":[{"x":1,"y":2}]}},
              {"id":"u3","k":"\#(kind)","p":{"points":[]}},
              {"id":"after","k":"text","p":{"text":"After \#(kind)"}}
            ]}]
            """#)
            let doc = try XCTUnwrap(session.activeSurface?.document)
            for id in ["card", "before", "u1", "u1/kid", "u2", "u3", "after"] {
                XCTAssertNotNil(doc.node(id), "\(kind): \(id) kept")
            }
            for text in ["Before \(kind)", "⚠︎ unsupported block: \(kind)", "Child of \(kind)", "Title of \(kind)", "After \(kind)"] {
                XCTAssertNotNil(label(text, in: view), "\(kind): \(text) drawn")
            }
            session.handleApcPayload(Data(#"f;{"sf":"s:1","s":2,"ops":[["add","mid","card","u3",{"id":"mid","k":"text","p":{"text":"Inserted before u3"}}],["set","u2",{"title":"Retitled"}],["add","u3/kid","u3",null,{"id":"u3/kid","k":"\#(kind)"}],["del","u1"]]}"#.utf8))
            view.renderNow()
            XCTAssertFalse(events.contains { $0.contains(#""ev":"error""#) }, "\(kind): \(events)")
            XCTAssertEqual(doc.node("card")?.children, ["before", "u2", "mid", "u3", "after"], kind)
            XCTAssertNotNil(label("Retitled", in: view), kind)
            XCTAssertNil(label("Child of \(kind)", in: view), kind)
        }
    }

    @MainActor
    func testNodeWithoutKindIsStillRejectedAtomically() throws {
        let doc = TspDocument(surfaceId: "s:1", nowMs: 0)
        let result = doc.applyFrame(ops: [
            .array([.string("add"), .string("box"), .string("s:1"), .null, .object([
                "id": .string("box"), "k": .string("col"),
                "c": .array([.object(["id": .string("bad")])]),
            ])]),
        ], nowMs: 0)
        XCTAssertEqual(result.errors.count, 1)
        XCTAssertNil(doc.node("box"))
        XCTAssertNil(doc.node("bad"))
    }

    // MARK: - Model chip

    /// Every point of the model chip — name, the gap before the inline effort, its edges — opens
    /// omp's model picker with exactly one `status.model` action; the effort part does not.
    @MainActor
    func testModelChipClickAnywhereSendsStatusModel() throws {
        for (layout, fixture, effortId) in Self.layouts {
            let (view, _, window) = try makeComposer(try Self.fixture(fixture))
            let chip = try XCTUnwrap(tspView(Self.modelId, in: view), "\(layout): model chip")
            let name = try XCTUnwrap(label("Opus 5.5", in: chip), "\(layout): model name")
            let chipRect = windowRect(of: chip)
            let nameRect = windowRect(of: name)
            XCTAssertGreaterThan(chipRect.width, 20, layout)
            var points = [
                NSPoint(x: nameRect.midX, y: nameRect.midY),
                NSPoint(x: chipRect.minX + 1, y: chipRect.midY),
                NSPoint(x: chipRect.midX, y: chipRect.midY),
            ]
            let effortRect = windowRect(of: try XCTUnwrap(tspView(effortId, in: view), "\(layout): effort chip"))
            XCTAssertGreaterThan(effortRect.minX, nameRect.maxX, "\(layout): effort follows the model name")
            if effortRect.maxX <= chipRect.maxX {
                // Inline effort: the gap between name and effort is still the model chip.
                points.append(NSPoint(x: (nameRect.maxX + effortRect.minX) / 2, y: chipRect.midY))
            } else {
                points.append(NSPoint(x: chipRect.maxX - 1, y: chipRect.maxY - 1))
            }
            for point in points {
                written.removeAll()
                try click(atWindowPoint: point, in: window)
                let sent = actions("status.model")
                XCTAssertEqual(sent.count, 1, "\(layout): click at \(point) in \(chipRect) must open the model picker: \(events)")
                XCTAssertTrue(sent.first?.contains(#""id":"\#(Self.modelId)""#) == true, "\(layout): \(sent)")
                XCTAssertNil(view.activeOptionMenu, layout)
            }
        }
    }

    // MARK: - Effort chip

    /// The effort chip opens the level menu above itself and inside the pane (it used to open off
    /// the top of the pane), the levels are omp's, and picking one sends `thinking.set`.
    @MainActor
    func testEffortChipOpensMenuAboveItselfAndPickSendsThinkingSet() throws {
        let cases: [(layout: Int, width: CGFloat, pick: String)] = [(0, 900, "high"), (0, 360, "off"), (1, 900, "xhigh"), (1, 360, "max")]
        for (index, width, pick) in cases {
            let (name, fixture, effortId) = Self.layouts[index]
            let layout = "\(name) @\(Int(width))pt"
            let (view, _, window) = try makeComposer(try Self.fixture(fixture), width: width)
            let effortChip = try XCTUnwrap(tspView(effortId, in: view), "\(layout): effort chip")
            XCTAssertNotNil(label("medium", in: effortChip), "\(layout): the chip shows the level")
            try click(effortChip, in: window)
            XCTAssertTrue(actions("status.model").isEmpty, "\(layout): the effort chip must not open the model picker")
            let menu = try XCTUnwrap(view.activeOptionMenu, "\(layout): effort menu opens")
            window.layoutIfNeeded()
            view.layoutSubtreeIfNeeded()

            let menuRect = windowRect(of: menu)
            let chipRect = windowRect(of: effortChip)
            let paneRect = windowRect(of: view)
            XCTAssertTrue(paneRect.contains(menuRect), "\(layout): menu \(menuRect) must sit inside the pane \(paneRect)")
            XCTAssertGreaterThanOrEqual(menuRect.minY, chipRect.maxY, "\(layout): menu \(menuRect) opens above the chip \(chipRect)")
            XCTAssertLessThan(menuRect.minY - chipRect.maxY, 20, "\(layout): menu stays next to the chip")
            XCTAssertEqual(menu.options.map(\.id), ["off", "auto", "low", "medium", "high", "xhigh", "max"], layout)
            XCTAssertEqual(menu.options.first { $0.isCurrent }?.id, "medium", layout)

            let row = try XCTUnwrap(menu.options.firstIndex { $0.id == pick })
            menu.tableView.layoutSubtreeIfNeeded()
            let rowRect = menu.tableView.convert(menu.tableView.rect(ofRow: row), to: nil)
            XCTAssertTrue(menuRect.contains(NSPoint(x: rowRect.midX, y: rowRect.midY)), "\(layout): row \(pick) is visible")
            try click(atWindowPoint: NSPoint(x: rowRect.midX, y: rowRect.midY), in: window)

            let set = actions("thinking.set")
            XCTAssertEqual(set.count, 1, "\(layout): \(events)")
            XCTAssertTrue(set.first?.contains(#""value":"\#(pick)""#) == true, "\(layout): \(set)")
            XCTAssertNil(view.activeOptionMenu, "\(layout): picking closes the menu")
        }
    }

    @MainActor
    func testEffortMenuClickOutsideClosesWithoutSending() throws {
        let (view, _, window) = try makeComposer(try Self.fixture("omp-19.7.1-composer.json"))
        try click(try XCTUnwrap(tspView(Self.layouts[0].effortId, in: view)), in: window)
        XCTAssertNotNil(view.activeOptionMenu)
        window.layoutIfNeeded()
        try click(atWindowPoint: NSPoint(x: view.bounds.midX, y: view.bounds.maxY - 40), in: window)
        XCTAssertNil(view.activeOptionMenu)
        XCTAssertTrue(actions("thinking.set").isEmpty, "\(events)")
        XCTAssertTrue(actions("status.model").isEmpty, "\(events)")
    }

    // MARK: - Alt+P

    private static func altP() throws -> NSEvent {
        // Option+P: the system types `π`; omp binds Alt+P (`app.model.selectTemporary`).
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.option], timestamp: 0,
            windowNumber: 0, context: nil, characters: "π", charactersIgnoringModifiers: "p",
            isARepeat: false, keyCode: 0x23
        ))
    }

    /// Alt+P in the native composer reaches omp's PTY as the meta sequence ESC p, never as `π`.
    @MainActor
    func testAltPInComposerWritesMetaPToThePty() throws {
        let (view, _, window) = try makeComposer(try Self.fixture("omp-19.7.1-composer.json"))
        let editor = view.nativeEditorView
        XCTAssertTrue(editor.isDescendant(of: view), "the composer draws the native editor")
        XCTAssertTrue(window.makeFirstResponder(editor))
        editor.keyDown(with: try Self.altP())
        XCTAssertEqual(written, [Data([0x1B, 0x70])])
        XCTAssertEqual(editor.string, "", "π must not be typed into the prompt")
    }

    /// Typed text reaches omp before Alt+P: ESC p waits for omp to acknowledge the pending edit.
    @MainActor
    func testAltPWaitsForThePendingEditAck() throws {
        let editor = TspEditorTextView(frame: NSRect(x: 0, y: 0, width: 500, height: 80))
        var sent: [String] = []
        editor.onEdit = { _, _, _, _, text, _, _ in sent.append("edit:\(text)") }
        editor.onSendRawPty = { sent.append("raw:\(Array($0))") }
        editor.onForwardKey = { sent.append("key:\($0.keyCode)") }
        editor.syncFromProgram(surfaceId: "s:1", nodeId: "input", text: "", cursorUtf16: 0, decor: [], ghost: "")
        XCTAssertTrue(editor.shouldChangeText(in: NSRange(location: 0, length: 0), replacementString: "a"))
        editor.textStorage?.replaceCharacters(in: NSRange(location: 0, length: 0), with: "a")
        editor.didChangeText()

        editor.keyDown(with: try Self.altP())
        XCTAssertEqual(sent, ["edit:a"], "ESC p waits for the in-flight edit")
        editor.syncFromProgram(surfaceId: "s:1", nodeId: "input", text: "a", cursorUtf16: 1, decor: [], ghost: "")
        spin()
        XCTAssertEqual(sent, ["edit:a", "raw:[27, 112]"])
        XCTAssertEqual(editor.string, "a")
    }
}
