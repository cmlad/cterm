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

    // MARK: Click stability

    /// Clicking a markdown label swaps in the TextKit 2 field editor, which places `lineSpacing`
    /// above each line where the cell drew it below: every line must keep its pixel rows.
    func testClickingMarkdownLabelKeepsEveryLineInPlace() throws {
        let md = """
        ### Optional terminal features (omp works without them)

        - **`inline`**: an `o` message with `inline:true` on a `screen` surface draws it in place of the live inline chat and keeps the inline document hidden until it closes.
        - **`jobs`**: right-click a running or queued job in the working row (omp 19.5.0).

        ---
        Plain paragraph after a rule.
        1. numbered item
        ## Input and launch
        Closing line.
        """
        let session = makeSession()
        let json = try String(data: JSONSerialization.data(withJSONObject: md, options: [.fragmentsAllowed]), encoding: .utf8)!
        send(session, seq: 1, ops: roots() + #",["add","m1","main",null,{"id":"m1","k":"md","p":{"text":\#(json)}}]"#)

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        let view = TspSurfaceView(session: session)
        view.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        window.contentView = view
        view.renderNow()
        window.layoutIfNeeded()

        /// Vertical midpoints (in pixels) of each run of rows holding glyph ink.
        func lineMidpoints(_ label: NSView) -> [Double] {
            guard let rep = label.bitmapImageRepForCachingDisplay(in: label.bounds) else { return [] }
            label.cacheDisplay(in: label.bounds, to: rep)
            var mids: [Double] = []
            var runStart: Int?
            for y in 0...rep.pixelsHigh {
                let inked = y < rep.pixelsHigh && (0..<rep.pixelsWide).contains { x in
                    guard let c = rep.colorAt(x: x, y: y) else { return false }
                    return c.alphaComponent > 0.3 && max(c.redComponent, c.greenComponent, c.blueComponent) > 0.3
                }
                if inked, runStart == nil { runStart = y }
                if !inked, let start = runStart {
                    mids.append(Double(start + y - 1) / 2)
                    runStart = nil
                }
            }
            return mids
        }

        let mdLabels = labels(in: view).compactMap { $0 as? TspSelectableLabel }.filter { $0.isSelectable }
        var lineCount = 0
        for label in mdLabels {
            let frameBefore = label.convert(label.bounds, to: nil)
            let before = lineMidpoints(label)
            lineCount += before.count
            label.selectText(nil)
            (label.currentEditor() as? NSTextView)?.setSelectedRange(NSRange(location: 3, length: 0))
            window.layoutIfNeeded()
            let during = lineMidpoints(label)
            XCTAssertEqual(label.convert(label.bounds, to: nil), frameBefore)
            XCTAssertEqual(during.count, before.count, label.stringValue)
            for (b, d) in zip(before, during) {
                // Antialiasing may move one edge row; a spacing mismatch moves the whole line ≥ 1pt.
                XCTAssertEqual(b, d, accuracy: 0.5, "\(label.stringValue.prefix(20)): line at \(b) moved to \(d) on click")
            }
            window.makeFirstResponder(nil)
        }
        XCTAssertGreaterThanOrEqual(lineCount, 8)
    }

    /// The field editor that takes over on click must wrap exactly where the label drew: at any
    /// width, a word that fit at a line's end must not re-wrap (rtp-ut moved to the next line).
    func testClickingLabelNeverRewrapsAtAnyWidth() throws {
        let md = "- For each base name it counts only names of the exact form `<base>-<number>`. So `rtp-ut-2-01` and `rtp-ut-us-01` don't count toward `rtp-ut`."
        let session: TspSession
        if let dump = ProcessInfo.processInfo.environment["CTERM_PROBE_DUMP"] {
            session = TspSession(role: .authoritative) { _ in }
            session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8))
            let payloads = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: dump))) as? [String])
            for p in payloads { session.handleApcPayload(Data(p.utf8)) }
        } else {
            session = makeSession()
            let json = try String(data: JSONSerialization.data(withJSONObject: md, options: [.fragmentsAllowed]), encoding: .utf8)!
            send(session, seq: 1, ops: roots() + #",["add","m1","main",null,{"id":"m1","k":"md","p":{"text":\#(json)}}]"#)
        }
        final class KeyWindow: NSWindow {
            override var isKeyWindow: Bool { true }
            override var canBecomeKey: Bool { true }
        }
        let window: NSWindow = ProcessInfo.processInfo.environment["CTERM_PROBE_KEY"] != nil
            ? KeyWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
            : NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        let view = TspSurfaceView(session: session)
        window.contentView = view
        var mismatches: [String] = []
        var tried = 0
        if ProcessInfo.processInfo.environment["CTERM_PROBE_LAYER"] != nil {
            window.setContentSize(NSSize(width: 700, height: 400))
            view.frame = NSRect(x: 0, y: 0, width: 700, height: 400)
            view.renderNow()
            window.layoutIfNeeded()
            window.display()
            if let label = labels(in: view).compactMap({ $0 as? TspSelectableLabel }).first(where: { $0.stringValue.contains("rtp-ut") }) {
                let layer = label.layer
                print("[layer] wantsLayer=\(label.wantsLayer) wantsUpdateLayer=\(label.wantsUpdateLayer) layer=\(layer.map { String(describing: type(of: $0)) } ?? "nil") contents=\(layer?.contents.map { String(describing: type(of: $0)) } ?? "nil") sublayers=\(layer?.sublayers?.map { String(describing: type(of: $0)) } ?? []) policy=\(label.layerContentsRedrawPolicy.rawValue) canDrawSubviewsIntoLayer=\(label.canDrawSubviewsIntoLayer)")
                var anc: NSView? = label.superview
                while let a = anc, !(a is TspSurfaceView) {
                    if a.canDrawSubviewsIntoLayer || a.layer?.drawsAsynchronously == true { print("[layer] ancestor \(type(of: a)) canDrawSubviewsIntoLayer=\(a.canDrawSubviewsIntoLayer)") }
                    anc = a.superview
                }
            }
        }
        if ProcessInfo.processInfo.environment["CTERM_PROBE_TK1"] != nil,
           let fieldEditor = window.fieldEditor(true, for: nil) as? NSTextView {
            _ = fieldEditor.layoutManager
        }
        let maxWidth = CGFloat(Double(ProcessInfo.processInfo.environment["CTERM_PROBE_MAXW"] ?? "") ?? 900)
        for width in stride(from: CGFloat(420), through: maxWidth, by: 1) {
            window.setContentSize(NSSize(width: width, height: 400))
            view.frame = NSRect(x: 0, y: 0, width: width, height: 400)
            view.renderNow()
            window.layoutIfNeeded()
            func target() -> TspSelectableLabel? {
                labels(in: view).compactMap({ $0 as? TspSelectableLabel }).first(where: { $0.isSelectable && $0.stringValue.contains("rtp-ut-2-01 and") })
            }
            var found = target()
            var y: CGFloat = 0
            while found == nil, y < 200_000 {
                view.scrollMain(toY: y)
                view.renderNow()
                window.layoutIfNeeded()
                found = target()
                y += 300
            }
            guard let label = found else { continue }
            label.scrollToVisible(label.bounds)
            window.layoutIfNeeded()
            tried += 1
            if ProcessInfo.processInfo.environment["CTERM_PROBE_SINGLE"] != nil {
                // Like the find bar or a one-line label: edit a single-line field in the same window first.
                let single = NSTextField(string: "find me")
                single.usesSingleLineMode = true
                single.cell?.wraps = false
                single.cell?.isScrollable = true
                single.frame = NSRect(x: 0, y: 0, width: 160, height: 22)
                view.addSubview(single)
                window.makeFirstResponder(single)
                window.makeFirstResponder(nil)
                single.removeFromSuperview()
            }
            let before = ClickShiftProbe.inkLines(label)
            let pt = label.convert(NSPoint(x: 40, y: label.isFlipped ? 6 : label.bounds.height - 6), to: nil)
            func ev(_ type: NSEvent.EventType) -> NSEvent {
                NSEvent.mouseEvent(with: type, location: pt, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                   windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            }
            let up = Timer(timeInterval: 0.01, repeats: false) { _ in
                MainActor.assumeIsolated { NSApp.postEvent(ev(.leftMouseUp), atStart: false) }
            }
            RunLoop.current.add(up, forMode: .common)
            label.mouseDown(with: ev(.leftMouseDown))
            up.invalidate()
            let editor = label.currentEditor() as? NSTextView
            if ProcessInfo.processInfo.environment["CTERM_PROBE_TK1"] != nil {
                // What hovering a link while text is selected does (`setHoverUnderline`/`linkHit`).
                _ = label.updateLinkHover(at: NSPoint(x: 40, y: 6))
            }
            window.layoutIfNeeded()
            let during = ClickShiftProbe.inkLines(label)
            if ProcessInfo.processInfo.environment["CTERM_PROBE_LINES"] != nil, let editor {
                func lines(_ m: NSTextLayoutManager) -> [String] {
                    var out: [String] = []
                    m.enumerateTextLayoutFragments(from: m.documentRange.location, options: [.ensuresLayout]) { f in
                        for l in f.textLineFragments { out.append(l.attributedString.attributedSubstring(from: l.characterRange).string) }
                        return true
                    }
                    return out
                }
                let attr = label.attributedStringValue
                let title = label.cell!.titleRect(forBounds: label.bounds)
                let cs = NSTextContentStorage(); let m = NSTextLayoutManager(); m.usesFontLeading = false
                cs.addTextLayoutManager(m); let tc = NSTextContainer(size: NSSize(width: title.width, height: 0)); tc.lineFragmentPadding = 2
                m.textContainer = tc; cs.attributedString = attr
                let idle = lines(m)
                var ed = editor.textLayoutManager.map(lines) ?? []
                if editor.textLayoutManager == nil, let lm = editor.layoutManager, let tc = editor.textContainer {
                    ed = ["<TK1>"]
                    lm.enumerateLineFragments(forGlyphRange: lm.glyphRange(for: tc)) { _, _, _, glyphs, _ in
                        ed.append((editor.string as NSString).substring(with: lm.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)))
                    }
                }
                let ts = NSTextStorage(attributedString: attr); let lm = NSLayoutManager(); ts.addLayoutManager(lm)
                let tc1 = NSTextContainer(size: NSSize(width: title.width, height: .greatestFiniteMagnitude)); tc1.lineFragmentPadding = 2; lm.addTextContainer(tc1)
                var tk1: [String] = []
                lm.enumerateLineFragments(forGlyphRange: lm.glyphRange(for: tc1)) { _, _, _, glyphs, _ in
                    tk1.append((attr.string as NSString).substring(with: lm.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)))
                }
                let norm: ([String]) -> [String] = { $0.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) } }
                if norm(idle) != norm(ed) || norm(idle) != norm(tk1) || idle.contains(where: { $0.hasSuffix("rtp-") }) || width == 420 {
                    print("[lines] w=\(width) tk2=\(idle.map { String($0.suffix(12)) }) editor=\(ed.map { String($0.suffix(12)) }) tk1=\(tk1.map { String($0.suffix(12)) })")
                }
            }
            if during.count != before.count {
                let cell = label.cell!.titleRect(forBounds: label.bounds).width
                mismatches.append("width \(width): lines \(before.count)→\(during.count) cellTitle=\(cell) editorFrame=\(editor?.frame.width ?? -1) container=\(editor?.textContainer?.size.width ?? -1) pad=\(editor?.textContainer?.lineFragmentPadding ?? -1) inset=\(editor?.textContainerInset.width ?? -1)")
            }
            window.makeFirstResponder(nil)
        }
        XCTAssertGreaterThan(tried, 400)
        XCTAssertTrue(mismatches.isEmpty, "\(mismatches.count) widths re-wrap on click:\n" + mismatches.prefix(8).joined(separator: "\n"))
    }

    /// Selectable labels must use a TextKit 1 field editor (avoiding AppKit's TextKit 2
    /// `_bellerophonTrackMouseWithMouseDownEvent:` 100% CPU hang) while preserving link hover underline.
    func testLinkHoverWhileSelectedUsesTextKit1FieldEditor() throws {
        let text = TspTextFormatter.inlineMarkdown("see [docs](https://fal.ai) now", sans: true, size: 13, weight: .regular, color: TspPalette.fg)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        let label = TspSelectableLabel(labelWithAttributedString: text)
        label.isSelectable = true
        label.allowsEditingTextAttributes = true // as `makeLabel`: the field editor keeps `.link` runs
        label.frame = NSRect(x: 0, y: 0, width: 400, height: 24)
        window.contentView?.addSubview(label)
        label.selectText(nil)
        let editor = try XCTUnwrap(label.currentEditor() as? NSTextView)
        XCTAssertNil(editor.textLayoutManager, "field editor must use TextKit 1, not TextKit 2")
        XCTAssertNotNil(editor.layoutManager)

        let linkStart = ("see " as NSString).length
        let linkRect = try XCTUnwrap(editor.tspRect(forCharacterRange: NSRange(location: linkStart, length: 4)))
        let onLink = label.convert(NSPoint(x: linkRect.midX, y: linkRect.midY), from: editor)
        XCTAssertTrue(label.updateLinkHover(at: onLink))
        XCTAssertNotNil(editor.tspDrawingAttribute(.underlineStyle, at: linkStart + 1), "the hovered link underlines")
        XCTAssertFalse(label.updateLinkHover(at: label.convert(NSPoint(x: linkRect.minX - 20, y: linkRect.midY), from: editor)))
        XCTAssertNil(editor.tspDrawingAttribute(.underlineStyle, at: linkStart + 1))
        XCTAssertNil(editor.textLayoutManager)
    }

    func testPointerCursorForLinksTextAndEmptySpace() throws {
        let session = TspSession(writePty: { _ in })
        let surface = TspSurfaceView(session: session)
        surface.frame = NSRect(x: 0, y: 0, width: 600, height: 240)
        surface.isHidden = false
        surface.setOccluded(false)

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 240), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView?.addSubview(surface)

        let text = TspTextFormatter.inlineMarkdown("see [docs](https://fal.ai) now", sans: true, size: 13, weight: .regular, color: TspPalette.fg)
        let label = TspSelectableLabel(labelWithAttributedString: text)
        label.isSelectable = true
        label.allowsEditingTextAttributes = true
        label.frame = NSRect(x: 20, y: 120, width: 500, height: 24)
        surface.addSubview(label)
        surface.layoutSubtreeIfNeeded()

        // Measure exact link and text positions via a temporary layout matching the label cell.
        let storage = NSTextStorage(attributedString: text)
        let lm = NSLayoutManager()
        lm.usesFontLeading = false
        let tc = NSTextContainer(containerSize: NSSize(width: label.bounds.width, height: .greatestFiniteMagnitude))
        tc.lineFragmentPadding = 2
        lm.addTextContainer(tc)
        storage.addLayoutManager(lm)
        lm.ensureLayout(for: tc)
        let titleRect = label.cell!.titleRect(forBounds: label.bounds)

        let plainGlyph = lm.glyphRange(forCharacterRange: NSRange(location: 0, length: 3), actualCharacterRange: nil)
        let plainRect = lm.boundingRect(forGlyphRange: plainGlyph, in: tc).offsetBy(dx: titleRect.minX, dy: titleRect.minY)
        let linkStart = ("see " as NSString).length
        let linkGlyph = lm.glyphRange(forCharacterRange: NSRange(location: linkStart, length: 4), actualCharacterRange: nil)
        let linkRect = lm.boundingRect(forGlyphRange: linkGlyph, in: tc).offsetBy(dx: titleRect.minX, dy: titleRect.minY)

        let onPlain = label.convert(NSPoint(x: plainRect.midX, y: plainRect.midY), to: nil)
        let onLink = label.convert(NSPoint(x: linkRect.midX, y: linkRect.midY), to: nil)
        let onLabelEmptyRight = label.convert(NSPoint(x: label.bounds.maxX - 10, y: titleRect.midY), to: nil)
        let onBackground = surface.convert(NSPoint(x: 10, y: 20), to: nil)

        // Idle label: link -> pointingHand, text -> iBeam, empty space in label -> arrow, background -> arrow.
        surface.updatePointerHover(atWindowPoint: onLink)
        XCTAssertTrue(surface.lastPointerCursor === NSCursor.pointingHand, "hovering link must use pointingHand")

        surface.updatePointerHover(atWindowPoint: onPlain)
        XCTAssertTrue(surface.lastPointerCursor === NSCursor.iBeam, "hovering text must use iBeam")

        surface.updatePointerHover(atWindowPoint: onLabelEmptyRight)
        XCTAssertTrue(surface.lastPointerCursor === NSCursor.arrow, "empty space right of text in label must use arrow")

        surface.updatePointerHover(atWindowPoint: onBackground)
        XCTAssertTrue(surface.lastPointerCursor === NSCursor.arrow, "empty surface background must use arrow")

        // Selected label (active field editor): same cursor rules must hold.
        label.selectText(nil)
        XCTAssertNotNil(label.currentEditor())

        surface.updatePointerHover(atWindowPoint: onLink)
        XCTAssertTrue(surface.lastPointerCursor === NSCursor.pointingHand, "hovering link while selected must use pointingHand")

        surface.updatePointerHover(atWindowPoint: onPlain)
        XCTAssertTrue(surface.lastPointerCursor === NSCursor.iBeam, "hovering text while selected must use iBeam")

        surface.updatePointerHover(atWindowPoint: onLabelEmptyRight)
        XCTAssertTrue(surface.lastPointerCursor === NSCursor.arrow, "empty space right of text while selected must use arrow")

        window.makeFirstResponder(nil)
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
        XCTAssertTrue(TspCapabilities.supportedFeatures.contains("jobs"))
        XCTAssertTrue(TspCapabilities.supportedFeatures.contains("inline"))
    }

    // MARK: Callouts & footnotes

    func testGfmCalloutParsesKindAndBody() {
        let blocks = TspTextFormatter.parseMarkdownBlocks("> Plain quote.\n\n> [!warning]\n> Acks arrive after paint.\n> Second line.")
        XCTAssertEqual(blocks.count, 2)
        guard case let .blockquote(quote, _) = blocks[0] else { return XCTFail("expected blockquote") }
        XCTAssertEqual(quote, "Plain quote.")
        guard case let .callout(kind, title, body, _) = blocks[1] else { return XCTFail("expected callout") }
        XCTAssertEqual(kind, "warning")
        XCTAssertEqual(title, "")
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

    func testScrollLatchPicksAxisFromFirstPointsOfTravel() throws {
        // A sideways swipe whose first event leans vertical still pans; the transcript, which got
        // `began` while the axis was undecided, also gets the end.
        var latch = TspScrollAxisLatch()
        var r = latch.route(try scrollEvent(dx: 1, dy: 2, phase: .began), canPan: true)
        XCTAssertNil(r.panX)
        XCTAssertTrue(r.forward)
        r = latch.route(try scrollEvent(dx: 5, dy: 1, phase: .changed), canPan: true)
        XCTAssertEqual(r.panX, 6, "catches up the undecided travel")
        XCTAssertFalse(r.forward)
        r = latch.route(try scrollEvent(dx: 3, dy: 2, phase: .changed), canPan: true)
        XCTAssertEqual(r.panX, 3)
        r = latch.route(try scrollEvent(dx: 0, dy: 0, phase: .ended), canPan: true)
        XCTAssertTrue(r.forward)
        r = latch.route(try scrollEvent(dx: 4, dy: 1, momentum: .begin), canPan: true)
        XCTAssertEqual(r.panX, 4, "own momentum keeps panning")
        XCTAssertFalse(r.forward)

        // Vertical swipes and foreign momentum go to the transcript.
        latch = TspScrollAxisLatch()
        XCTAssertNil(latch.route(try scrollEvent(dx: 1, dy: 3, phase: .began), canPan: true).panX)
        r = latch.route(try scrollEvent(dx: 2, dy: 6, phase: .changed), canPan: true)
        XCTAssertNil(r.panX)
        XCTAssertTrue(r.forward)
        _ = latch.route(try scrollEvent(dx: 6, dy: 0, phase: .began), canPan: true)
        _ = latch.route(try scrollEvent(dx: 0, dy: 0, phase: .ended), canPan: true)
        r = latch.route(try scrollEvent(dx: 0, dy: 8, momentum: .continuous), canPan: true)
        XCTAssertNil(r.panX, "momentum of a gesture begun elsewhere is not captured")
        XCTAssertTrue(r.forward)

        // Nothing to pan: everything passes through.
        latch = TspScrollAxisLatch()
        _ = latch.route(try scrollEvent(dx: 6, dy: 0, phase: .began), canPan: false)
        r = latch.route(try scrollEvent(dx: 6, dy: 0, phase: .changed), canPan: false)
        XCTAssertNil(r.panX)
        XCTAssertTrue(r.forward)
    }

    private func scrollEvent(
        dx: Int32,
        dy: Int32,
        phase: CGScrollPhase? = nil,
        momentum: CGMomentumScrollPhase? = nil
    ) throws -> NSEvent {
        let cg = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0
        ))
        cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        if let phase { cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue)) }
        if let momentum { cg.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(momentum.rawValue)) }
        let event = try XCTUnwrap(NSEvent(cgEvent: cg))
        XCTAssertEqual(event.scrollingDeltaX, CGFloat(dx), "synthesized event carries its delta")
        return event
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

    // MARK: Directives

    private typealias Formatter = TspTextFormatter

    private func directive(_ block: Formatter.MarkdownBlock?) -> Formatter.MarkdownDirectiveBlock? {
        guard case let .directive(directive, _)? = block else { return nil }
        return directive
    }

    private func prose(_ block: Formatter.MarkdownBlock?) -> String? {
        guard case let .prose(text, _)? = block else { return nil }
        return text
    }

    func testDirectiveOpenersReadNamesAliasesAndTitles() {
        XCTAssertEqual(Formatter.directiveOpener(":::note"), .init(colons: 3, name: .callout("note"), title: ""))
        XCTAssertEqual(Formatter.directiveOpener("::: Warning  Breaking change "),
                       .init(colons: 3, name: .callout("warning"), title: "Breaking change"))
        XCTAssertEqual(Formatter.directiveOpener(":::tip[Use this]"), .init(colons: 3, name: .callout("tip"), title: "Use this"))
        XCTAssertEqual(Formatter.directiveOpener("::::TABS"), .init(colons: 4, name: .tabs, title: ""))
        XCTAssertEqual(Formatter.directiveOpener(":::fold More"), .init(colons: 3, name: .details, title: "More"))
        XCTAssertEqual(Formatter.directiveOpener(":::timeline")?.name, .steps)
        XCTAssertEqual(Formatter.directiveOpener(":::metrics")?.name, .stats)
        XCTAssertEqual(Formatter.directiveOpener(":::grid")?.name, .cards)
        for no in [":::spoiler", ":::note:", "::note", ":::", ":::1note"] {
            XCTAssertNil(Formatter.directiveOpener(no), no)
        }
        XCTAssertEqual(Formatter.directiveCloser("::::  \t"), 4)
        XCTAssertNil(Formatter.directiveCloser("::: x"))
        XCTAssertEqual(Formatter.directiveCloserTarget([4, 3, 3], closing: 3), 2)
        XCTAssertEqual(Formatter.directiveCloserTarget([4, 3, 3], closing: 4), 0)
        XCTAssertEqual(Formatter.directiveCloserTarget([4, 3, 3], closing: 5), 2, "fewer colons: the innermost")
        XCTAssertNil(Formatter.directiveCloserTarget([4], closing: 3))
    }

    func testTabsCloseByCountWhetherWrappedWithMoreOrEqualColons() {
        let expected: Formatter.MarkdownDirectiveBlock = .panes(.tab, [
            .init(title: "A", body: "one"), .init(title: "B", body: "two"),
        ])
        for md in [
            "::::tabs\n:::tab A\none\n:::\n:::tab B\ntwo\n:::\n::::\nafter",
            ":::tabs\n:::tab A\none\n:::\n:::tab B\ntwo\n:::\n:::\nafter",
            ":::tab A\none\n:::\n\n:::tab B\ntwo\n:::\nafter",
        ] {
            let blocks = Formatter.parseMarkdownBlocks(md)
            XCTAssertEqual(blocks.count, 2, md)
            XCTAssertEqual(directive(blocks.first), expected, md)
            XCTAssertEqual(prose(blocks.last), "after", md)
        }
        // Blocks inside `:::tabs` before the first tab lead it; a group with no tab is its body.
        let led = Formatter.parseMarkdownBlocks(":::tabs\nintro\n:::tab A\nx\n:::\n:::")
        XCTAssertEqual(directive(led.first), .panes(.tab, [.init(title: "A", body: "intro\n\nx")]))
        XCTAssertEqual(prose(Formatter.parseMarkdownBlocks(":::columns\njust text\n:::").first), "just text")
    }

    func testDirectiveClosersFewerColonsUnclosedFencesAndUnknownNames() {
        guard case let .callout(kind, _, body, _)? = Formatter.parseMarkdownBlocks(":::note\nbody\n::::\nafter").first else {
            return XCTFail("expected callout")
        }
        XCTAssertEqual(kind, "note")
        XCTAssertEqual(body, "body", "a longer closer closes the innermost directive with fewer colons")

        guard case let .callout(_, _, kept, _)? = Formatter.parseMarkdownBlocks("::::note\nbody\n:::\nmore\n::::").first else {
            return XCTFail("expected callout")
        }
        XCTAssertEqual(kept, "body\n:::\nmore", "a shorter closer than every open directive is text")

        XCTAssertEqual(directive(Formatter.parseMarkdownBlocks(":::details\nhidden\n\nstill").first),
                       .details(summary: "", body: "hidden\n\nstill"), "an unclosed directive runs to the end")

        guard case let .callout(_, _, fenced, _)? = Formatter.parseMarkdownBlocks(":::note\n```\n:::\n```\nend\n:::\nout").first else {
            return XCTFail("expected callout")
        }
        XCTAssertEqual(fenced, "```\n:::\n```\nend", "colon lines in a fence are code")

        let unknown = Formatter.parseMarkdownBlocks(":::spoiler\ntext\n:::")
        XCTAssertEqual(unknown.count, 1)
        XCTAssertEqual(prose(unknown.first), ":::spoiler\ntext\n:::", "an unknown name stays text")

        // Nested: a fold inside a tab keeps the tab's closer for the tab.
        let nested = Formatter.parseMarkdownBlocks("::::tabs\n:::tab A\n:::details More\ninner\n:::\nrest\n:::\n::::")
        XCTAssertEqual(directive(nested.first), .panes(.tab, [.init(title: "A", body: ":::details More\ninner\n:::\nrest")]))
        XCTAssertEqual(directive(Formatter.parseMarkdownBlocks(":::details More\ninner\n:::").first),
                       .details(summary: "More", body: "inner"))
    }

    func testCalloutTitlesAliasesAndInsight() {
        func callout(_ md: String) -> (kind: String, title: String, body: String)? {
            guard case let .callout(kind, title, body, _)? = Formatter.parseMarkdownBlocks(md).first else { return nil }
            return (kind, title, body)
        }
        let quote = callout("> [!warning] Breaking change\n> Acks moved.")
        XCTAssertEqual(quote?.kind, "warning")
        XCTAssertEqual(quote?.title, "Breaking change")
        XCTAssertEqual(quote?.body, "Acks moved.")
        XCTAssertEqual(callout("> [!INSIGHT]\n> x")?.kind, "insight")
        XCTAssertEqual(callout("> [!hint]\n> x")?.kind, "tip")
        let bracket = callout(":::danger[Stop here]\nx\n:::")
        XCTAssertEqual(bracket?.kind, "caution")
        XCTAssertEqual(bracket?.title, "Stop here")
        XCTAssertEqual(callout(":::INFO\nx\n:::")?.kind, "note")
        XCTAssertEqual(callout(":::warn Careful\nx\n:::")?.title, "Careful")
        XCTAssertEqual(callout(":::error\nx\n:::")?.kind, "caution")
        XCTAssertEqual(TspSurfaceView.calloutStyle("insight").title, "Insight")
    }

    func testStepsStatsAndTreeParse() {
        let steps = directive(Formatter.parseMarkdownBlocks(
            ":::steps\nPlan:\n- ✓ Parse the fence\n- ✗ Render diagrams\n  with detail\n- ○ Ship\n- [x] Tested\n- no marker\n:::"
        ).first)
        XCTAssertEqual(steps, .steps([
            .markdown("Plan:"),
            .steps([
                .init(status: .done, text: "Parse the fence"),
                .init(status: .failed, text: "Render diagrams\nwith detail"),
                .init(status: .pending, text: "Ship"),
                .init(status: .done, text: "Tested"),
                .init(status: .pending, text: "no marker"),
            ]),
        ]))

        let stats = directive(Formatter.parseMarkdownBlocks(
            ":::stats\n- 42 · tests\n- 120ms → 80ms · p95 latency\n- **3** -> **6**\n:::\n"
        ).first)
        XCTAssertEqual(stats, .stats(before: "", tiles: [
            .init(from: nil, value: "42", label: "tests", delta: nil, body: ""),
            .init(from: "120ms", value: "80ms", label: "p95 latency", delta: -33, body: ""),
            .init(from: "**3**", value: "**6**", label: nil, delta: 100, body: ""),
        ], after: ""))

        let tree = directive(Formatter.parseMarkdownBlocks(
            "Layout:\n\n:::tree\n- src/\n  - main.rs\n  - ui/\n- Cargo.toml\n:::"
        ).last)
        XCTAssertEqual(tree, .tree(before: "", nodes: [
            .init(label: "src/", isDirectory: true, children: [
                .init(label: "main.rs", isDirectory: false, children: []),
                .init(label: "ui/", isDirectory: true, children: []),
            ]),
            .init(label: "Cargo.toml", isDirectory: false, children: []),
        ], after: ""))
    }

    func testCardsAndColumnsGroupPanes() {
        XCTAssertEqual(directive(Formatter.parseMarkdownBlocks(":::cards\n:::card One\na\n:::\n:::card Two\nb\n:::\n:::").first),
                       .panes(.card, [.init(title: "One", body: "a"), .init(title: "Two", body: "b")]))
        XCTAssertEqual(directive(Formatter.parseMarkdownBlocks(":::column\nleft\n:::\n:::column Right\nright\n:::").first),
                       .panes(.column, [.init(title: "", body: "left"), .init(title: "Right", body: "right")]))
    }

    // MARK: Inline tags & file locations

    func testInferenceTagBecomesAWarningPillOutsideCodeAndLinks() {
        let pill = TspTextFormatter.inlineMarkdown("Likely [INFERENCE] cached and [Inference].", sans: true, size: 13, weight: .regular, color: .white)
        XCTAssertFalse(pill.string.lowercased().contains("[inference]"), pill.string)
        XCTAssertEqual(pill.string.filter { $0 == "\u{FFFC}" }.count, 2, "both tags draw as pills")
        let code = TspTextFormatter.inlineMarkdown("`[INFERENCE]`", sans: true, size: 13, weight: .regular, color: .white)
        XCTAssertEqual(code.string, "[INFERENCE]", "code keeps the tag literal")
        let link = TspTextFormatter.inlineMarkdown("[INFERENCE](https://example.com)", sans: true, size: 13, weight: .regular, color: .white)
        XCTAssertEqual(link.string, "INFERENCE", "a link's text stays a link")
    }

    func testBareAndAngleUrlsBecomeLinks() {
        func links(_ text: String) -> [String: String] {
            let out = TspTextFormatter.inlineMarkdown(text, sans: true, size: 13, weight: .regular, color: .white)
            var found: [String: String] = [:]
            out.enumerateAttribute(.link, in: NSRange(location: 0, length: out.length)) { value, range, _ in
                if let href = value as? String { found[(out.string as NSString).substring(with: range)] = href }
            }
            return found
        }
        XCTAssertEqual(links("See https://example.com/a_b__init__.py, then (www.x.dev/p)."), [
            "https://example.com/a_b__init__.py": "https://example.com/a_b__init__.py",
            "www.x.dev/p": "http://www.x.dev/p",
        ])
        XCTAssertEqual(links("Wiki https://en.wikipedia.org/wiki/Foo_(bar)! and https://a.io/?x=1&amp;"),
                       ["https://en.wikipedia.org/wiki/Foo_(bar)": "https://en.wikipedia.org/wiki/Foo_(bar)",
                        "https://a.io/?x=1": "https://a.io/?x=1"])
        XCTAssertEqual(links("<https://a.io/x> <me@a.io> <javascript:alert(1)> <a b>"),
                       ["https://a.io/x": "https://a.io/x", "me@a.io": "mailto:me@a.io"])
        XCTAssertEqual(links("xhttps://a.io ftp://a.io https:// `https://a.io` [doc](https://d.io)"),
                       ["https://a.io": "https://a.io", "doc": "https://d.io"])
        // Inline code with surrounding command text, quotes, brackets, and tables all linkify bare URLs.
        XCTAssertEqual(links("run `curl https://api.example.com/v1/users?limit=10` and `\"https://b.io/x\"`"), [
            "https://api.example.com/v1/users?limit=10": "https://api.example.com/v1/users?limit=10",
            "https://b.io/x": "https://b.io/x",
        ])
        XCTAssertEqual(links("quoted \"https://q.io/a\", bracket [https://b.io/c], key=https://k.io/d"), [
            "https://q.io/a": "https://q.io/a",
            "https://b.io/c": "https://b.io/c",
            "https://k.io/d": "https://k.io/d",
        ])
        let bold = TspTextFormatter.inlineMarkdown("**see https://a.io**", sans: true, size: 13, weight: .regular, color: .white)
        XCTAssertEqual(bold.string, "see https://a.io")

        // Code blocks, spans, ANSI output, and data table cells linkify bare URLs without false positives.
        let codeLines = TspSurfaceView.highlightedLines(
            ["let url = \"https://example.com/docs\" // see www.swift.org/download", "let x = self.www.foo"],
            language: .swift,
            font: TspPalette.monoFont(size: 12),
            color: TspPalette.fg
        )
        var codeLinks: [String: String] = [:]
        for line in codeLines {
            line.enumerateAttribute(.link, in: NSRange(location: 0, length: line.length)) { value, range, _ in
                if let url = value as? URL {
                    codeLinks[(line.string as NSString).substring(with: range)] = url.absoluteString
                }
            }
        }
        XCTAssertEqual(codeLinks, [
            "https://example.com/docs": "https://example.com/docs",
            "www.swift.org/download": "http://www.swift.org/download",
        ])

        let cell = TspSurfaceView.tableCellString(.string("https://linear.app/issue/ABC-1"), sans: true, size: 13, mono: false)
        let cellLink = cell.attribute(.link, at: 0, effectiveRange: nil) as? URL
        XCTAssertEqual(cellLink?.absoluteString, "https://linear.app/issue/ABC-1")
    }

    func testFileLocationsInProseNeedASeparatorOrPositionAndAnExtension() {
        XCTAssertEqual(
            TspTextFormatter.proseLocations(in: "See src/a.rs:42, (a.ts#L4) and ./b.md:3:7 or x.rs:10-20. Also crates/x/y.rs here."),
            ["src/a.rs:42", "a.ts#L4", "./b.md:3:7", "x.rs:10-20", "crates/x/y.rs"]
        )
        XCTAssertEqual(
            TspTextFormatter.proseLocations(in: "ui.now and/or styles/*.css Makefile:3 localhost:8080 0.0.0.0:3000 https://x.dev/a.html e.g. done."),
            []
        )
        XCTAssertEqual(TspTextFormatter.proseLocations(in: "x=b.rs:4 and c.rs:5:text"), ["c.rs:5"], "a location needs a left boundary")

        let whole = TspTextFormatter.markdownLocation("src/foo.ts:42-50")
        XCTAssertEqual(whole, .init(path: "src/foo.ts", line: 42, column: nil, endLine: 50))
        XCTAssertEqual(TspTextFormatter.markdownLocation("./a/b.rs:3:7")?.column, 7)
        XCTAssertNil(TspTextFormatter.markdownLocation("foo.ts"))
        XCTAssertNil(TspTextFormatter.markdownLocation("foo.ts:0"))

        let url = TspTextFormatter.locationURL(.init(path: "src/a.rs", line: 3, column: 7), cwd: "/tmp/proj")
        XCTAssertEqual(url?.absoluteString, "file:///tmp/proj/src/a.rs")
        XCTAssertNil(TspTextFormatter.locationURL(.init(path: "src/a.rs"), cwd: nil), "a relative path needs a folder")

        // A whole code span is a chip linking to the file, resolved under the md `cwd`.
        let chip = TspTextFormatter.withMarkdownContext(.init(cwd: "/tmp/proj")) {
            TspTextFormatter.inlineMarkdown("open `src/a.rs:12` now", sans: true, size: 13, weight: .regular, color: .white)
        }
        XCTAssertEqual(TspTextFormatter.removingJoiners(chip.string), "open src/a.rs:12 now")
        let link = chip.attribute(.link, at: (chip.string as NSString).range(of: "a.rs").location, effectiveRange: nil) as? URL
        XCTAssertEqual(link?.absoluteString, "file:///tmp/proj/src/a.rs")
    }

    func testClickingALocationChipOpensTheFileUnderTheNodeCwd() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cterm-open-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("src"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data().write(to: dir.appendingPathComponent("src/a.md"))
        let cwd = dir.standardizedFileURL.path
        let session = makeSession()
        send(session, seq: 1, ops: roots() + #",["add","m","main",null,{"id":"m","k":"md","p":{"text":"Fix src/a.md:9 first","cwd":"\#(cwd)"}}]"#)
        let view = TspSurfaceView(session: session)
        var opened: [URL] = []
        view.onOpenURL = { opened.append($0) }
        view.frame = NSRect(x: 0, y: 0, width: 700, height: 300)
        view.renderNow()
        let label = try XCTUnwrap(labels(in: view).first {
            TspTextFormatter.removingJoiners($0.stringValue).contains("src/a.md:9")
        } as? TspSelectableLabel)
        let attr = label.attributedStringValue
        let link = try XCTUnwrap(attr.attribute(.link, at: (attr.string as NSString).range(of: "a.md").location, effectiveRange: nil))
        XCTAssertTrue(label.textView(NSTextView(), clickedOnLink: link, at: 0))
        XCTAssertEqual(opened.map(\.absoluteString), ["file://\(cwd)/src/a.md"])
    }

    /// A path that is not a local plain text document (another host's, relative with no folder,
    /// or an existing file of another type, e.g. a script) copies its path as written, without the
    /// position, and flashes green; nothing opens.
    func testClickingALocationChipNotALocalTextDocumentCopiesItsPath() throws {
        let missing = "~/.cterm-missing-\(UUID().uuidString)/notes.md"
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cterm-copy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data().write(to: dir.appendingPathComponent("run.sh"))
        let session = makeSession()
        send(session, seq: 1, ops: roots() + #"""
        ,["add","m","main",null,{"id":"m","k":"md","p":{"text":"Edit \#(missing):3 now","cwd":"/tmp/proj"}}]
        ,["add","r","main",null,{"id":"r","k":"md","p":{"text":"Then src/b.rs:4 too"}}]
        ,["add","s","main",null,{"id":"s","k":"md","p":{"text":"Never ./run.sh:1 here","cwd":"\#(dir.path)"}}]
        """#)
        let view = TspSurfaceView(session: session)
        var opened: [URL] = []
        view.onOpenURL = { opened.append($0) }
        view.frame = NSRect(x: 0, y: 0, width: 700, height: 300)
        view.renderNow()

        let saved = NSPasteboard.general.string(forType: .string)
        defer {
            NSPasteboard.general.clearContents()
            if let saved { NSPasteboard.general.setString(saved, forType: .string) }
        }
        for (needle, expected) in [("notes.md", missing), ("b.rs", "src/b.rs"), ("run.sh", "./run.sh")] {
            let label = try XCTUnwrap(labels(in: view).first {
                TspTextFormatter.removingJoiners($0.stringValue).contains(needle)
            } as? TspSelectableLabel)
            let attr = label.attributedStringValue
            let index = (attr.string as NSString).range(of: needle).location
            let link = try XCTUnwrap(attr.attribute(.link, at: index, effectiveRange: nil))
            let textView = NSTextView()
            textView.textStorage?.setAttributedString(attr)
            XCTAssertTrue(label.textView(textView, clickedOnLink: link, at: index))
            XCTAssertEqual(NSPasteboard.general.string(forType: .string), expected)
            let flash = textView.tspDrawingAttribute(.foregroundColor, at: index)
            XCTAssertEqual(flash as? NSColor, TspPalette.success, "the copied chip flashes green")
            XCTAssertNotNil(textView.textLayoutManager, "the flash keeps the text view on TextKit 2")
        }
        XCTAssertEqual(opened, [])
    }

    func testAPathWrapsAsOneWordAndCopiesAndFindsWithoutJoiners() throws {
        let path = "cterm/Tsp/TspSurfaceView+Ask.swift:12"
        let source = "Plain words before it, then `\(path)` after it."
        let text = TspTextFormatter.withMarkdownContext(.init(cwd: "/tmp/proj")) {
            TspTextFormatter.inlineMarkdown(source, sans: true, size: 13, weight: .regular, color: .white)
        }
        /// Line index of each UTF-16 offset when `string` wraps at `width`, laid out with TextKit 2
        /// as selectable labels draw.
        func lines(_ string: NSAttributedString, width: CGFloat) -> (Int) -> Int {
            let content = NSTextContentStorage()
            let manager = NSTextLayoutManager()
            content.addTextLayoutManager(manager)
            manager.textContainer = NSTextContainer(size: NSSize(width: width, height: 0))
            content.attributedString = string
            var starts: [Int] = []
            manager.enumerateTextLayoutFragments(from: manager.documentRange.location, options: [.ensuresLayout]) { fragment in
                let base = manager.offset(from: manager.documentRange.location, to: fragment.rangeInElement.location)
                starts += fragment.textLineFragments.map { base + $0.characterRange.location }
                return true
            }
            return { offset in starts.lastIndex { $0 <= offset } ?? 0 }
        }
        // A width the path fits in, where the same text without joiners breaks inside the path.
        let plain = NSMutableAttributedString(attributedString: text)
        while case let joiner = (plain.string as NSString).range(of: TspTextFormatter.wordJoiner, options: .literal),
              joiner.location != NSNotFound {
            plain.deleteCharacters(in: joiner)
        }
        let plainPath = (plain.string as NSString).range(of: path)
        // Room for the path plus line fragment padding, so it can fit on a line of its own.
        let pathWidth = Int(plain.attributedSubstring(from: plainPath).size().width.rounded(.up)) + 30
        let width = try XCTUnwrap((pathWidth...900).map(CGFloat.init).first { width in
            let line = lines(plain, width: width)
            return line(plainPath.location) != line(NSMaxRange(plainPath) - 1)
        })

        let joined = text.string as NSString
        let drawnPath = try XCTUnwrap(TspFindText.ranges(of: path, in: joined).first, "find matches the drawn path")
        XCTAssertEqual(TspTextFormatter.removingJoiners(joined.substring(with: drawnPath)), path)
        let line = lines(text, width: width)
        XCTAssertEqual(line(drawnPath.location), line(NSMaxRange(drawnPath) - 1), "the path wraps as one word at width \(width)")

        let editor = TspSelectableFieldEditor()
        editor.string = text.string
        editor.setSelectedRange(drawnPath)
        let board = NSPasteboard(name: NSPasteboard.Name("cterm-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        XCTAssertTrue(editor.writeSelection(to: board, types: editor.writablePasteboardTypes))
        XCTAssertEqual(board.string(forType: .string), path, "a copied path has no hidden characters")
    }

    // MARK: Marks

    func testMarksPlaceByOffsetsElseEarliestThenLongestMatch() {
        let placed = TspTextFormatter.placingMarks(
            [.object(["t": .string("[Paste #1]"), "from": .number(4), "to": .number(14)])],
            in: "see [Paste #1] ok [Paste #1]"
        )
        XCTAssertEqual(placed.unicodeScalars.map(\.value).filter { $0 >= 0x100000 }, [0x100000], "from/to place one mark")
        XCTAssertEqual(Array(placed.unicodeScalars)[4].value, 0x100000)

        let loose = TspTextFormatter.placingMarks(
            [.object(["t": .string("ab")]), .object(["t": .string("abc")])],
            in: "xabcx ab"
        )
        XCTAssertEqual(loose.unicodeScalars.map(\.value), [
            UInt32(("x" as Unicode.Scalar).value), 0x100001, UInt32(("x" as Unicode.Scalar).value),
            UInt32((" " as Unicode.Scalar).value), 0x100000,
        ], "the earliest match wins, the longest on a tie, at every occurrence")
    }

    func testFleetMarkIsAStatusChipSendingFleetThreadAndPasteMarkExpands() throws {
        var sent: [String] = []
        let session = TspSession(role: .authoritative) { data in sent.append(String(decoding: data, as: UTF8.self)) }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp","listen":true}"#.utf8))
        let marks = ##"[{"t":"@scout","s":"statusLineSubagents strong","href":"agent://scout","status":"running","from":4,"to":10},{"t":"[Paste #1]","s":"accent strong","fg":"#ffb366","expansion":"line one\nline two","from":15,"to":25}]"##
        send(session, seq: 1, ops: roots() + #",["add","m","main",null,{"id":"m","k":"md","p":{"text":"ask @scout and [Paste #1] now","marks":\#(marks)}}]"#)
        let view = TspSurfaceView(session: session)
        view.frame = NSRect(x: 0, y: 0, width: 700, height: 300)
        view.renderNow()
        let label = try XCTUnwrap(labels(in: view).first { $0.stringValue.hasPrefix("ask ") } as? TspSelectableLabel)
        let attr = label.attributedStringValue
        XCTAssertEqual(attr.string, "ask \u{FFFC} and \u{FFFC} now", "marks draw as chips in place of their text")
        XCTAssertEqual(attr.attribute(.toolTip, at: 4, effectiveRange: nil) as? String, "@scout")
        let fleet = try XCTUnwrap(attr.attribute(.link, at: 4, effectiveRange: nil) as? URL)
        XCTAssertEqual(fleet.scheme, "cterm-md")
        XCTAssertEqual(fleet.host, "fleet")
        let before = sent.count
        XCTAssertTrue(label.textView(NSTextView(), clickedOnLink: fleet, at: 0))
        let action = try XCTUnwrap(sent.dropFirst(before).first { $0.contains("fleet.thread") })
        XCTAssertTrue(action.contains(#""val":"scout""#) || action.contains(#""value":"scout""#), action)
        XCTAssertTrue(action.contains(#""id":"m""#), action)

        let paste = try XCTUnwrap(attr.attribute(.link, at: 10, effectiveRange: nil) as? URL)
        XCTAssertEqual(paste.host, "expand")
        XCTAssertEqual(view.markdownExpansion(nodeId: "m", mark: 1), "line one\nline two")
    }

    // MARK: Interactive directives

    func testFoldAndTabStateSurvivesRebuilds() throws {
        let session = makeSession()
        let md = #":::details Why\nBecause **reasons**.\n:::\n\n:::tabs\n:::tab First\nalpha\n:::\n:::tab Second\nbeta\n:::\n:::"#
        send(session, seq: 1, ops: roots() + #",["add","m","main",null,{"id":"m","k":"md","p":{"text":"\#(md)"}}]"#)
        let view = TspSurfaceView(session: session)
        view.frame = NSRect(x: 0, y: 0, width: 700, height: 500)
        view.renderNow()
        var details = try XCTUnwrap(find(TspMarkdownDetailsView.self, in: view))
        XCTAssertFalse(details.isOpen)
        XCTAssertNil(details.bodyView, "a closed fold builds no body")
        details.header.onClick?(try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
        XCTAssertTrue(details.isOpen)
        var tabs = try XCTUnwrap(find(TspMarkdownTabsView.self, in: view))
        XCTAssertEqual(tabs.selected, 0)
        tabs.select(1)
        XCTAssertTrue(labels(in: tabs.selectedPanel ?? NSView()).contains { $0.stringValue.contains("beta") })

        // A streamed edit rebuilds the node; the reader's choices stay.
        send(session, seq: 2, ops: #"["set","m",{"text":"\#(md)\n\nmore"}]"#)
        view.renderNow()
        details = try XCTUnwrap(find(TspMarkdownDetailsView.self, in: view))
        tabs = try XCTUnwrap(find(TspMarkdownTabsView.self, in: view))
        XCTAssertTrue(details.isOpen)
        XCTAssertTrue(labels(in: details.bodyView ?? NSView()).contains { $0.stringValue.contains("Because reasons") })
        XCTAssertEqual(tabs.selected, 1)
    }

    func testDiffFenceSplitsIntoFileSectionsWithPaths() {
        let text = "diff --git a/x/old.rs b/x/new.rs\nindex 1..2\n--- a/x/old.rs\n+++ b/x/new.rs\n@@ -1 +1 @@\n-a\n+b\ndiff --git a/y.rs b/y.rs\n--- a/y.rs\n+++ /dev/null\n@@ -1 +0,0 @@\n-gone"
        let files = TspTextFormatter.markdownDiffFiles(path: nil, text: text)
        XCTAssertEqual(files.map(\.path), ["x/new.rs", "y.rs"])
        XCTAssertEqual(files.first?.text, "@@ -1 +1 @@\n-a\n+b")
        XCTAssertEqual(TspTextFormatter.markdownDiffFiles(path: "info.rs", text: "-a\n+b").first?.path, "info.rs")
        XCTAssertTrue(TspTextFormatter.markdownDiffFiles(path: nil, text: "just context").isEmpty, "no change draws as code")
    }

    func testSelectableLabelFindsLinkUnderPointOnly() throws {
        _ = NSApplication.shared
        let font = NSFont.systemFont(ofSize: 13)
        let text = NSMutableAttributedString(string: "plain words here ", attributes: [.font: font])
        text.append(NSAttributedString(string: "the link", attributes: [.font: font, .link: "https://fal.ai"]))
        let label = TspSelectableLabel(labelWithAttributedString: text)
        label.isSelectable = true
        label.frame = NSRect(x: 0, y: 0, width: 400, height: 24)
        let title = try XCTUnwrap(label.cell).titleRect(forBounds: label.bounds)
        let plainWidth = NSAttributedString(string: "plain words here ", attributes: [.font: font]).size().width
        let linkWidth = NSAttributedString(string: "the link", attributes: [.font: font]).size().width
        let midY = title.midY
        XCTAssertFalse(label.hasLink(at: NSPoint(x: title.minX + 10, y: midY)))
        XCTAssertTrue(label.hasLink(at: NSPoint(x: title.minX + 2 + plainWidth + linkWidth / 2, y: midY)))
        XCTAssertFalse(label.hasLink(at: NSPoint(x: title.minX + plainWidth + linkWidth + 60, y: midY)), "past the text end")
    }

    func testMarkdownLinkUnderlinesOnlyWhileHovered() throws {
        _ = NSApplication.shared
        let text = TspTextFormatter.inlineMarkdown("see [docs](https://fal.ai) now", sans: true, size: 13, weight: .regular, color: TspPalette.fg)
        let linkStart = ("see " as NSString).length
        XCTAssertNil(text.attribute(.underlineStyle, at: linkStart, effectiveRange: nil), "links rest without underline")
        let label = TspSelectableLabel(labelWithAttributedString: text)
        label.isSelectable = true
        label.frame = NSRect(x: 0, y: 0, width: 400, height: 24)
        let title = try XCTUnwrap(label.cell).titleRect(forBounds: label.bounds)
        let font = try XCTUnwrap(text.attribute(.font, at: linkStart, effectiveRange: nil) as? NSFont)
        let lead = NSAttributedString(string: "see ", attributes: [.font: font]).size().width
        let onLink = NSPoint(x: title.minX + 2 + lead + 8, y: title.midY)

        XCTAssertTrue(label.updateLinkHover(at: onLink))
        var range = NSRange()
        XCTAssertNotNil(label.attributedStringValue.attribute(.underlineStyle, at: linkStart, effectiveRange: &range))
        XCTAssertEqual(range, NSRange(location: linkStart, length: 4), "only the hovered link")

        XCTAssertFalse(label.updateLinkHover(at: NSPoint(x: title.minX + 4, y: title.midY)))
        XCTAssertNil(label.attributedStringValue.attribute(.underlineStyle, at: linkStart, effectiveRange: nil))
    }

    func testInlineCodeUsesOneColorForPathsAndCode() {
        func color(_ md: String) -> NSColor? {
            TspTextFormatter.inlineMarkdown(md, sans: true, size: 13, weight: .regular, color: TspPalette.fg)
                .attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        }
        XCTAssertEqual(color("`cterm/Tsp/`"), TspPalette.code)
        XCTAssertEqual(color("`€0.9851/GPU-h`"), TspPalette.code)
        XCTAssertEqual(color("`let x = 1`"), TspPalette.code)
    }

    func testMultiBacktickInlineCodeSpansFollowCommonMark() {
        func render(_ md: String) -> NSAttributedString {
            TspTextFormatter.inlineMarkdown(md, sans: true, size: 13, weight: .regular, color: TspPalette.fg)
        }

        let singleBacktick = render("Layer 1 + `` ` `` for left")
        XCTAssertEqual(singleBacktick.string, "Layer 1 + ` for left")
        let tickPos = ("Layer 1 + " as NSString).length
        XCTAssertEqual(singleBacktick.attribute(.foregroundColor, at: tickPos, effectiveRange: nil) as? NSColor, TspPalette.code)

        let nestedDouble = render("``` ``code`` ```")
        XCTAssertEqual(nestedDouble.string, "``code``")
        XCTAssertEqual(nestedDouble.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, TspPalette.code)

        let unclosedRun = render("a `` b `c` d")
        XCTAssertEqual(unclosedRun.string, "a `` b c d")
        let cPos = ("a `` b " as NSString).length
        XCTAssertEqual(unclosedRun.attribute(.foregroundColor, at: cPos, effectiveRange: nil) as? NSColor, TspPalette.code)

        XCTAssertEqual(render("` `").string, " ")
        XCTAssertEqual(render("`  `").string, "  ")
        XCTAssertEqual(render("` foo `").string, "foo")
    }
}
