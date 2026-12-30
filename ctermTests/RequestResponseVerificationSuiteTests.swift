import AppKit
import CoreText
import CryptoKit
import Foundation
import XCTest

/// Comprehensive Request/Response Visual Verification Suite for cTerm's native omp (TSP) UI.
///
/// Designed after auditing every past visual regression complaint so that:
/// 1. Every deliberate design choice (palette hierarchy, single inline-code green, single uniform
///    file-path blue, hover-only link underlines, +1pt body vs dock font bump, symmetric margins,
///    left-aligned hover footers, Nerd Font / SF Symbol glyph coverage) is codified and asserted.
/// 2. Every historical regression class (wrong/asymmetric margins, misaligned icons/spinners/keycaps,
///    missing `[?]` tofu glyphs, inconsistent colors, missing/blank charts, broken Mermaid/SVG,
///    buggy/narrow/clipped tables, empty hanging nested bullets, text shifting/re-wrapping/doubling
///    on click, disappearing lines on inactive pane, overlapping usage stats, garbled picker lists)
///    is caught automatically across both narrow and wide panes with 2x Retina visual snapshots.
@MainActor
final class RequestResponseVerificationSuiteTests: XCTestCase {
    // MARK: - Snapshot Output & Offscreen Window

    private static var snapshotDirectory: URL {
        if let envDir = ProcessInfo.processInfo.environment["CTERM_SNAPSHOT_DIR"], !envDir.isEmpty {
            return URL(fileURLWithPath: envDir, isDirectory: true)
        }
        let sourceURL = URL(fileURLWithPath: #filePath)
        let repoRoot = sourceURL.deletingLastPathComponent().deletingLastPathComponent()
        return repoRoot.appendingPathComponent(".build/snapshots-verification-suite", isDirectory: true)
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

    private func makeSession(
        surfaceId: String = "s:suite",
        mode: String = "inline",
        title: String = "Verification Suite",
        font: String = "sans",
        chat: Bool = true,
        onSend: @escaping (Data) -> Void = { _ in }
    ) -> TspSession {
        let session = TspSession(role: .authoritative, writePty: onSend)
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","hold"]}"#.utf8))
        let chatProp = chat ? #","chat":true"# : ""
        let open = #"o;{"id":"\#(surfaceId)","mode":"\#(mode)","title":"\#(title)","role":"omp.session","font":"\#(font)"\#(chatProp)}"#
        session.handleApcPayload(Data(open.utf8))
        return session
    }

    private func jsonEscape(_ text: String) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: text, options: [.fragmentsAllowed])
        return try XCTUnwrap(String(data: data, encoding: .utf8))
    }

    // MARK: - Multi-Layer Visual Invariant Engine

    private func findView(tspId: String, in root: NSView) -> NSView? {
        if root.identifier?.rawValue == "tsp:\(tspId)" { return root }
        for sub in root.subviews {
            if let hit = findView(tspId: tspId, in: sub) { return hit }
        }
        return nil
    }

    private func findAllViews<T: NSView>(ofType _: T.Type, in root: NSView) -> [T] {
        var result: [T] = []
        func walk(_ v: NSView) {
            if v.isHidden || v.alphaValue <= 0.001 { return }
            if let match = v as? T { result.append(match) }
            for sub in v.subviews { walk(sub) }
        }
        walk(root)
        return result
    }

    private func relativeLuminance(_ color: NSColor) -> CGFloat {
        let c = color.usingColorSpace(.sRGB) ?? color
        return 0.2126 * c.redComponent + 0.7152 * c.greenComponent + 0.0722 * c.blueComponent
    }

    private func assertColorEqual(
        _ lhs: NSColor?,
        _ rhs: NSColor,
        accuracy: CGFloat = 0.02,
        _ message: String = "",
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard let a = lhs?.usingColorSpace(.sRGB), let b = rhs.usingColorSpace(.sRGB) else {
            XCTFail("Could not convert color to sRGB: \(String(describing: lhs)) vs \(rhs) — \(message)", file: file, line: line)
            return
        }
        XCTAssertEqual(a.redComponent, b.redComponent, accuracy: accuracy, "\(message) (R)", file: file, line: line)
        XCTAssertEqual(a.greenComponent, b.greenComponent, accuracy: accuracy, "\(message) (G)", file: file, line: line)
        XCTAssertEqual(a.blueComponent, b.blueComponent, accuracy: accuracy, "\(message) (B)", file: file, line: line)
    }

    /// Audits every visible `NSTextField` and `NSTextView` in `root` via CoreText to catch:
    /// - U+FFFD replacement characters
    /// - Unreplaced Nerd Font PUA codepoints from `TspPalette.nerdSymbolNames`
    /// - Missing glyphs (`glyph == 0`) or `LastResort` font fallback (renders as `[?]` tofu boxes)
    private func auditGlyphCoverage(
        in root: NSView,
        name: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        var issues: [String] = []

        func inspectAttributed(_ attr: NSAttributedString, context: String, allowEditorInlineCoverPua: Bool = false) {
            let full = attr.string
            guard !full.isEmpty else { return }

            for scalar in full.unicodeScalars {
                if scalar.value == 0xFFFD {
                    issues.append("\(context): contains U+FFFD replacement char")
                }
                if !allowEditorInlineCoverPua, TspPalette.nerdSymbolNames[scalar.value] != nil {
                    issues.append("\(context): unreplaced Nerd PUA U+\(String(scalar.value, radix: 16, uppercase: true))")
                }
            }

            // Inspect line-by-line via CoreText (skipping attachment placeholder U+FFFC and invisible formatters).
            let ns = full as NSString
            var offset = 0
            while offset < ns.length {
                let lineRange = ns.lineRange(for: NSRange(location: offset, length: 0))
                offset = NSMaxRange(lineRange)
                let sub = attr.attributedSubstring(from: lineRange)
                let ctLine = CTLineCreateWithAttributedString(sub)
                let runs = CTLineGetGlyphRuns(ctLine) as? [CTRun] ?? []
                for run in runs {
                    let count = CTRunGetGlyphCount(run)
                    guard count > 0 else { continue }
                    let attrs = CTRunGetAttributes(run) as NSDictionary
                    // Skip inline NSTextAttachment runs.
                    if attrs[NSAttributedString.Key.attachment] != nil { continue }
                    guard let ctFont = attrs[kCTFontAttributeName] else { continue }
                    let fontRef = ctFont as! CTFont
                    let psName = CTFontCopyPostScriptName(fontRef) as String
                    let runRange = CTRunGetStringRange(run)
                    let slice = (sub.string as NSString).substring(with: NSRange(location: runRange.location, length: runRange.length))
                    let trimmed = slice.trimmingCharacters(in: .whitespacesAndNewlines)
                    // Ignore pure zero-width/format characters (e.g. U+2060 word joiner, U+200A hair space, U+FFFC attachment).
                    let meaningful = trimmed.unicodeScalars.filter {
                        $0.value != 0xFFFC && $0.value != 0x2060 && $0.value != 0x200A && $0.value != 0x200B && $0.value != 0xFEFF
                    }
                    guard !meaningful.isEmpty else { continue }

                    if psName == "LastResort" {
                        let hexes = meaningful.map { "U+\(String($0.value, radix: 16, uppercase: true))" }.joined(separator: ",")
                        issues.append("\(context): LastResort fallback for \"\(trimmed.prefix(24))\" (\(hexes))")
                        continue
                    }

                    var glyphs = [CGGlyph](repeating: 0, count: count)
                    CTRunGetGlyphs(run, CFRange(location: 0, length: count), &glyphs)
                    var indices = [CFIndex](repeating: 0, count: count)
                    CTRunGetStringIndices(run, CFRange(location: 0, length: count), &indices)
                    for i in 0..<count where glyphs[i] == 0 {
                        let charIdx = indices[i]
                        if charIdx >= 0, charIdx < (sub.string as NSString).length {
                            let ch = (sub.string as NSString).character(at: charIdx)
                            if ch == 0xFFFC || ch == 0x2060 || ch == 0x200A || ch == 0x200B || ch == 0x000A || ch == 0x000D || ch == 0x0009 || ch == 0x0020 {
                                continue
                            }
                            issues.append("\(context): glyph==0 for U+\(String(ch, radix: 16, uppercase: true)) in font \(psName)")
                        }
                    }
                }
            }
        }

        func walk(_ v: NSView) {
            if v.isHidden || v.alphaValue <= 0.001 || v is NSScroller { return }
            if let tf = v as? NSTextField {
                let id = tf.identifier?.rawValue ?? "NSTextField"
                inspectAttributed(tf.attributedStringValue, context: id)
            } else if let tv = v as? NSTextView, let storage = tv.textStorage {
                // `TspEditorTextView` deliberately retains Nerd PUA codepoints in `textStorage`
                // so UTF-16 cursor offsets match omp 1:1 while drawing SF Symbols via inline cover.
                let isNativeEditor = tv is TspEditorTextView
                let id = tv.identifier?.rawValue ?? (isNativeEditor ? "TspEditorTextView" : "NSTextView")
                inspectAttributed(storage, context: id, allowEditorInlineCoverPua: isNativeEditor)
            }
            for sub in v.subviews { walk(sub) }
        }
        walk(root)

        XCTAssertTrue(
            issues.isEmpty,
            "[\(name)] glyph/tofu issues (\(issues.count)): \(issues.prefix(12).joined(separator: "; "))",
            file: file,
            line: line
        )
    }

    /// Counts non-black foreground ink pixels in a rendered view (catches blank/missing charts, SVGs, or body text).
    private func countInkPixels(in view: NSView, threshold: UInt8 = 32) -> (inkPixels: Int, minY: Int?, maxY: Int?) {
        guard view.bounds.width >= 1, view.bounds.height >= 1,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            return (0, nil, nil)
        }
        view.cacheDisplay(in: view.bounds, to: rep)
        guard rep.bitsPerSample == 8, let base = rep.bitmapData else { return (0, nil, nil) }
        let spp = rep.samplesPerPixel
        let bpr = rep.bytesPerRow
        let w = rep.pixelsWide
        let h = rep.pixelsHigh
        var count = 0
        var firstY: Int?
        var lastY: Int?
        for y in 0..<h {
            let row = base + y * bpr
            for x in 0..<w {
                let p = row + x * spp
                if max(p[0], p[1], p[2]) > threshold {
                    count += 1
                    if firstY == nil { firstY = y }
                    lastY = y
                }
            }
        }
        return (count, firstY, lastY)
    }

    /// Full invariant pass: layout audit + CoreText glyph/tofu audit + non-blank check + 2x Retina snapshot.
    private func verifyAndSnapshot(
        _ name: String,
        view: NSView,
        window: NSWindow,
        requireInk: Bool = true,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        _ = window
        view.layoutSubtreeIfNeeded()

        let audit = ViewLayoutAudit.audit(view)
        XCTAssertTrue(audit.invalidFrames.isEmpty, "[\(name)] invalid frames: \(audit.invalidFrames)", file: file, line: line)
        XCTAssertTrue(audit.zeroSizeVisibleTexts.isEmpty, "[\(name)] zero-size texts: \(audit.zeroSizeVisibleTexts)", file: file, line: line)
        XCTAssertTrue(audit.zeroSizeVisibleControls.isEmpty, "[\(name)] zero-size controls: \(audit.zeroSizeVisibleControls)", file: file, line: line)
        XCTAssertTrue(audit.clippedVisibleTexts.isEmpty, "[\(name)] clipped texts: \(audit.clippedVisibleTexts)", file: file, line: line)
        XCTAssertTrue(audit.horizontalOverflows.isEmpty, "[\(name)] horizontal overflows: \(audit.horizontalOverflows)", file: file, line: line)
        XCTAssertTrue(audit.siblingOverlaps.isEmpty, "[\(name)] sibling overlaps: \(audit.siblingOverlaps)", file: file, line: line)
        XCTAssertTrue(audit.singleLineMultilineVoids.isEmpty, "[\(name)] single-line newline voids: \(audit.singleLineMultilineVoids)", file: file, line: line)

        VisualInvariantAudit.audit(view, name: name, file: file, line: line)
        auditGlyphCoverage(in: view, name: name, file: file, line: line)

        if requireInk {
            let ink = countInkPixels(in: view)
            XCTAssertGreaterThan(ink.inkPixels, 25, "[\(name)] rendered surface looks blank (ink=\(ink.inkPixels))", file: file, line: line)
        }

        let outURL = Self.snapshotDirectory.appendingPathComponent("\(name).png")
        let dims = try ViewSnapshotter.renderView(view, to: outURL, scale: 2.0)
        XCTAssertGreaterThan(dims.width, 0, file: file, line: line)
        XCTAssertGreaterThan(dims.height, 0, file: file, line: line)
        XCTAssertTrue(FileManager.default.fileExists(atPath: outURL.path), file: file, line: line)
    }

    // MARK: - 01: Deliberate Palette, Typography Hierarchy & 100% Icon/Glyph Coverage

    func test01_DeliberatePaletteFontsAndGlyphCoverage() throws {
        // 1. Deliberate background luminance hierarchy:
        //    canvas (0) < codeBg < tableHeaderBg < cardBg < userCardBg (so code & tables stay
        //    visibly darker than user prompt bubbles, even when pane is inactive/dimmed).
        XCTAssertLessThan(relativeLuminance(TspPalette.canvasBg), relativeLuminance(TspPalette.codeBg))
        XCTAssertLessThan(relativeLuminance(TspPalette.codeBg), relativeLuminance(TspPalette.tableHeaderBg))
        XCTAssertLessThan(relativeLuminance(TspPalette.tableHeaderBg), relativeLuminance(TspPalette.cardBg))
        XCTAssertLessThan(relativeLuminance(TspPalette.cardBg), relativeLuminance(TspPalette.userCardBg))

        // 2. Deliberate semantic color separation:
        //    inline code green != link blue != hyperlink vivid blue != skill lavender.
        XCTAssertNotEqual(TspPalette.code.usingColorSpace(.sRGB), TspPalette.link.usingColorSpace(.sRGB))
        XCTAssertNotEqual(TspPalette.link.usingColorSpace(.sRGB), TspPalette.hyperlink.usingColorSpace(.sRGB))
        XCTAssertNotEqual(TspPalette.code.usingColorSpace(.sRGB), TspPalette.success.usingColorSpace(.sRGB),
                          "Inline code green must stay softened relative to vivid success green")
        XCTAssertEqual(TspPalette.tokenColor("mdCode"), TspPalette.code)
        XCTAssertEqual(TspPalette.tokenColor("customMessageLabel"), TspPalette.skill)

        // 3. Deliberate font size hierarchy: conversation body (+1pt) vs composer dock (+0pt).
        let bodySize = TspPalette.withSizeBump(1) { TspPalette.bodyFont(size: 13).pointSize }
        let dockSize = TspPalette.withSizeBump(0) { TspPalette.bodyFont(size: 13).pointSize }
        XCTAssertEqual(bodySize - dockSize, 1.0, accuracy: 0.01, "Body text must read 1pt larger than dock/footer")

        // 4. Spellcheck decoration uses subtle dotted orange underline.
        XCTAssertEqual(
            TspPalette.typoUnderlineStyle,
            NSUnderlineStyle.single.rawValue | NSUnderlineStyle.patternDot.rawValue,
            "Spellcheck underline must use short dotted bars"
        )

        // 5. Every mapped SF Symbol icon in TspPalette must exist on macOS (zero nil images).
        let allIconNames = [
            "chev", "chev-up", "chev-r", "back", "branch", "pr", "copy", "edit", "refresh",
            "rewind", "check", "x", "x-circle", "slash-circle", "search", "terminal", "file",
            "read", "file-plus", "code", "braces", "write", "glob", "eval", "shield-alert",
            "folder", "download", "lightbulb", "skill", "warning", "info", "octagon-alert",
            "gear", "time", "model", "star", "sparkles", "bolt", "lock", "eye", "trash",
            "plus", "minus", "shield", "plan", "list", "prompt", "globe", "agents", "agent",
            "job", "send", "database", "message", "mcp", "plug", "host", "compass", "inbox",
            "swap", "gauge", "stats", "share", "pin", "question", "rocket", "bug", "power",
            "keyboard", "tools", "wrench", "package", "mic", "voice", "pause", "play",
            "signIn", "brain", "activity", "commit", "corner-down-right", "link", "open",
            "type", "wand", "speculation", "stop", "home", "image", "forward", "key-round",
            "appearance", "interaction", "omp", "wave", "goal", "prewalk", "context", "session",
            "jobs", "news", "tree", "eraser", "compress", "expand", "vibrate", "handoff",
            "rule", "stethoscope", "redo", "computer", "broadcast",
            // Dotted forms used by omp:
            "icon.pin", "cmd.gear", "tool.bash", "context.compaction",
        ]
        for icon in allIconNames {
            let sym = TspPalette.symbolName(forIcon: icon)
            XCTAssertNotNil(sym, "Missing symbol mapping for TSP icon '\(icon)'")
            if let sym {
                XCTAssertNotNil(
                    NSImage(systemSymbolName: sym, accessibilityDescription: nil),
                    "SF Symbol '\(sym)' for TSP icon '\(icon)' does not exist on this OS"
                )
            }
        }

        // 6. Every Nerd Font PUA codepoint mapped in `nerdSymbolNames` must replace cleanly with an attachment.
        let bodyFont = TspPalette.bodyFont(size: 13)
        for (scalar, symName) in TspPalette.nerdSymbolNames {
            XCTAssertNotNil(
                NSImage(systemSymbolName: symName, accessibilityDescription: nil),
                "SF Symbol '\(symName)' for Nerd PUA U+\(String(scalar, radix: 16, uppercase: true)) is missing"
            )
            let raw = String(UnicodeScalar(scalar)!) + " item"
            let attr = TspTextFormatter.attributedStringReplacingAttachmentGlyphs(
                raw,
                attributes: [.font: bodyFont, .foregroundColor: TspPalette.fg],
                font: bodyFont
            )
            XCTAssertFalse(
                attr.string.unicodeScalars.contains { $0.value == scalar },
                "Nerd PUA U+\(String(scalar, radix: 16, uppercase: true)) leaked into attributed string"
            )
            var foundAttachment = false
            attr.enumerateAttribute(.attachment, in: NSRange(location: 0, length: attr.length)) { val, _, _ in
                if val is NSTextAttachment { foundAttachment = true }
            }
            XCTAssertTrue(foundAttachment, "Expected SF Symbol attachment for U+\(String(scalar, radix: 16, uppercase: true))")
        }

        // 7. Bundled Nerd Font cascade resolves BMP PUA (git branch U+F418) and Plane-15 session icons
        //    without falling back to LastResort (no `[?]` tofu in tab/session titles!).
        let nerdProbes: [(String, String)] = [
            ("\u{F418}", "BMP Nerd git branch (0xF418)"),
            ("\u{F024B}", "Plane-15 Nerd folder icon"),
            ("\u{F06A9}", "Plane-15 Nerd robot icon"),
            ("\u{F018F}", "Plane-15 Nerd copy icon"),
            ("\u{E712}", "BMP Devicon Linux glyph"),
        ]
        for (glyphStr, label) in nerdProbes {
            let probeAttr = NSAttributedString(string: glyphStr, attributes: [.font: bodyFont])
            let line = CTLineCreateWithAttributedString(probeAttr)
            let runs = CTLineGetGlyphRuns(line) as? [CTRun] ?? []
            XCTAssertFalse(runs.isEmpty, "No glyph runs for \(label)")
            for run in runs {
                let attrs = CTRunGetAttributes(run) as NSDictionary
                let f = attrs[kCTFontAttributeName] as! CTFont
                let psName = CTFontCopyPostScriptName(f) as String
                XCTAssertNotEqual(psName, "LastResort", "\(label) fell back to LastResort (tofu!)")
                var g: CGGlyph = 0
                CTRunGetGlyphs(run, CFRange(location: 0, length: 1), &g)
                XCTAssertNotEqual(g, 0, "\(label) resolved to missing glyph 0 in \(psName)")
            }
        }
    }

    // MARK: - 02: Request Side — Composer, Chips, Paste Block, Secret Paste, Ghost Text, Dictation & Footer

    func test02_RequestComposerStatesAttachmentsSecretsAndAlignment() throws {
        let session = makeSession(surfaceId: "s:req", title: "Request Composer")
        let previewImg = NSImage(size: NSSize(width: 240, height: 120), flipped: false) { rect in
            NSColor.systemTeal.setFill()
            rect.fill()
            NSColor.systemOrange.setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 70, dy: 20)).fill()
            return true
        }
        let previewPng = try XCTUnwrap(
            NSBitmapImageRep(data: try XCTUnwrap(previewImg.tiffRepresentation))?.representation(using: .png, properties: [:])
        )
        let previewBlobID = SHA256.hash(data: previewPng).map { String(format: "%02x", $0) }.joined()
        let composerText = "\u{F0EB} feature attach \u{F03E} #1 and \u{F15C} #2 plus \u{F008} #3 and check teh wrappng line alignment"
        let composerJson = try jsonEscape(composerText)
        let frame = #"""
        f;{"sf":"s:req","s":1,"ops":[
          ["add","main","s:req",null,{"id":"main","k":"col","c":[
            {"id":"u0","k":"card","p":{"role":"omp.user","tone":"user"},"c":[
              {"id":"u0/m","k":"md","p":{"text":"Verify composer chips, paste preview width, ghost text alignment, dictation column, and footer segments."}}
            ]}
          ]}],
          ["add","dock","s:req",null,{"id":"dock","k":"col","c":[
            {"id":"ed","k":"col","p":{"role":"omp.editor"},"c":[
              {"id":"chips","k":"row","p":{"role":"omp.composer.chips","gap":"sm","wrap":true},"c":[
                {"id":"chip0","k":"card","p":{"role":"omp.composer.chip","head":[{"t":"\uF03E #1","s":"strong"}]},"c":[
                  {"id":"chip0/img","k":"image","p":{"blob":"\#(previewBlobID)","w":240,"h":120,"alt":"#1"}},
                  {"id":"chip0/dim","k":"text","p":{"text":"240x120"}}
                ]},
                {"id":"chip1","k":"card","p":{"role":"omp.composer.chip","head":[{"t":"#2","s":"strong"}]},"c":[
                  {"id":"chip1/p","k":"text","p":{"spans":[{"t":"ERROR 2026-12-28 node-tracker admission check failed\nHost: gb200-va11-042\nReason: ib0 link down\nAction: drained for diagnostics","s":"muted"}],"wrap":"none","lines":4}},
                  {"id":"chip1/n","k":"text","p":{"spans":[{"t":"+18 lines","s":"dim"}],"wrap":"none"}}
                ]}
              ]},
              {"id":"line","k":"row","p":{"role":"omp.composer.line"},"c":[
                {"id":"input","k":"editor","p":{"text":\#(composerJson),"cursor":\#(composerText.utf16.count),"ghost":" and run verification suite","placeholder":"Ask"}}
              ]},
              {"id":"bar","k":"row","p":{"role":"omp.composer.bar"},"c":[
                {"id":"bar/m","k":"row","p":{"role":"omp.composer.model"},"c":[{"id":"bar/m/t","k":"text","p":{"spans":[{"t":"Gemini 4 Neon"}]}}]},
                {"id":"bar/e","k":"row","p":{"role":"omp.composer.effort"},"c":[{"id":"bar/e/g","k":"effort","p":{"level":"medium","levels":["auto","low","medium","high","xhigh"]}}]},
                {"id":"bar/r","k":"rate","p":{"role":"omp.composer.rate","value":73.4,"unit":"tok/s"}},
                {"id":"bar/c","k":"text","p":{"role":"omp.composer.context","spans":[{"t":"24%","s":"info"}]}},
                {"id":"bar/u","k":"text","p":{"role":"omp.composer.usage","text":"$0.42"}},
                {"id":"bar/ex","k":"row","p":{"role":"omp.composer.extras"},"c":[
                  {"id":"bar/git","k":"seg","p":{"icon":"branch","text":"main *2 ?4","tone":"warning"}}
                ]}
              ]}
            ]}
          ]}],
          ["focus","input"]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))

        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        view.workingDirectoryProvider = { "~/src/cterm" }
        view.nativeDictationEnabled = true
        view.applyNativeDictationState(.idle)
        let window = makeOffscreenWindow(width: 820, height: 420, contentView: view)
        view.renderNow()

        // Blob arriving AFTER the frame referencing it must be marked needed for lazy clients and
        // replace the placeholder icon with the actual thumbnail image on re-render.
        XCTAssertTrue(session.clientNeedsBlob(previewBlobID, loadedChatChildIDs: []))
        session.handleApcPayload(Data("b;mime=image/png;\(previewPng.base64EncodedString())".utf8))
        view.renderNow()

        try verifyAndSnapshot("suite_02_request_composer_idle", view: view, window: window)

        let imageChip = try XCTUnwrap(findView(tspId: "chip0", in: view))
        func collectImageViews(_ root: NSView) -> [NSImageView] {
            ((root as? NSImageView).map { [$0] } ?? []) + root.subviews.flatMap(collectImageViews)
        }
        let thumbImageViews = collectImageViews(imageChip)
        XCTAssertTrue(
            thumbImageViews.contains { iv in
                guard let img = iv.image, img.isValid else { return false }
                return !img.isTemplate && img.size.width >= 200 && img.size.height >= 100
            },
            "Image attachment chip must render the actual image preview, not the fallback photo symbol"
        )

        // Deliberate choice: paste attachment chip must NOT collapse to a tiny narrow column.
        let pasteChip = try XCTUnwrap(findView(tspId: "chip1", in: view))
        XCTAssertGreaterThanOrEqual(
            pasteChip.frame.width, 300,
            "Composer paste chip must stay wide (half/full width), not collapse narrowly: \(pasteChip.frame)"
        )

        // Deliberate choice: mic & submit buttons sit cleanly stacked with matching size and equal gap to editor.
        let micBox = try XCTUnwrap(view.nativeDictationMicBox)
        let submitBox = try XCTUnwrap(findView(tspId: "cterm.composer.submit", in: view))
        let micRect = micBox.convert(micBox.bounds, to: nil)
        let submitRect = submitBox.convert(submitBox.bounds, to: nil)
        let editorBox = try XCTUnwrap(view.nativeEditorView.enclosingScrollView?.superview)
        let editorRect = editorBox.convert(editorBox.bounds, to: nil)
        XCTAssertEqual(micRect.width, submitRect.width, accuracy: 0.5, "Mic and Submit buttons must share width")
        XCTAssertEqual(micRect.height, submitRect.height, accuracy: 0.5, "Mic and Submit buttons must share height")
        XCTAssertGreaterThanOrEqual(micRect.width, 32, "Action buttons must remain easy to hit")
        XCTAssertGreaterThanOrEqual(micRect.height, 26, "Action buttons must remain easy to hit")
        // Window coordinates are bottom-left (+Y is up): mic sits above submit.
        let verticalGapBetweenButtons = micRect.minY - submitRect.maxY
        let horizontalGapToEditor = micRect.minX - editorRect.maxX
        XCTAssertGreaterThanOrEqual(verticalGapBetweenButtons, 2.0, "Mic and Submit must have clean vertical separation")
        XCTAssertEqual(horizontalGapToEditor, verticalGapBetweenButtons, accuracy: 3.0, "Gap between action column and editor must match Mic/Submit gap")

        // Dictation recording must NOT cause the composer box to jump vertically!
        let editorYBefore = editorRect.origin.y
        view.applyNativeDictationState(.recording(level: 0.65, startedAtUptime: ProcessInfo.processInfo.systemUptime - 8, partialPreview: ""))
        view.layoutSubtreeIfNeeded()
        let editorYAfter = editorBox.convert(editorBox.bounds, to: nil).origin.y
        XCTAssertEqual(editorYBefore, editorYAfter, accuracy: 0.5, "Starting dictation must not jump the composer box")
        try verifyAndSnapshot("suite_02_request_composer_recording", view: view, window: window)

        // Secret paste overlay: single masked token with dimmed `…` separators, never split into 3 spaced words.
        let secretSession = makeSession(surfaceId: "s:sec", title: "Secret Paste")
        let secretFrame = #"""
        f;{"sf":"s:sec","s":1,"ops":[
          ["add","main","s:sec",null,{"id":"main","k":"col"}],
          ["add","dock","s:sec",null,{"id":"dock","k":"col","c":[
            {"id":"o","k":"col","p":{"role":"omp.overlay.hook-select"},"c":[
              {"id":"o/head","k":"col","p":{"role":"omp.hook-select.head","gap":"xs"},"c":[
                {"id":"o/line","k":"row","p":{"role":"omp.secret-paste.line","align":"center","gap":"md"},"c":[
                  {"id":"o/title","k":"text","p":{"role":"omp.hook-select.title","spans":[{"t":"Looks like a secret"}]}},
                  {"id":"o/value","k":"row","p":{"role":"omp.secret-paste.value","align":"center"},"c":[
                    {"id":"o/value/h","k":"text","p":{"spans":[{"t":"sk_live_","s":"mono"}]}},
                    {"id":"o/value/c","k":"text","p":{"role":"omp.secret-paste.censor","spans":[{"t":"xK9mQ2pLw4","s":"mono"}]}},
                    {"id":"o/value/t","k":"text","p":{"spans":[{"t":"9fZ1","s":"mono"}]}}
                  ]},
                  {"id":"o/facts","k":"text","p":{"role":"omp.secret-paste.facts","spans":[{"t":"API key · 32 chars","s":"muted"}]}}
                ]}
              ]},
              {"id":"o/list","k":"list","p":{"role":"omp.hook-select.options"},"c":[
                {"id":"o/list/plain","k":"item","p":{"icon":"eye","label":"Not a secret","detail":[{"t":"Paste as plain text","s":"muted"}]}}
              ]}
            ]}
          ]}]
        ]}
        """#
        secretSession.handleApcPayload(Data(secretFrame.utf8))
        let secView = TspSurfaceView(session: secretSession)
        let secWin = makeOffscreenWindow(width: 760, height: 240, contentView: secView)
        secView.renderNow()
        let secValueLabel = try XCTUnwrap(findView(tspId: "o/value", in: secView) as? NSTextField)
        XCTAssertEqual(secValueLabel.stringValue, "sk_live_…xK9mQ2pLw4…9fZ1")
        try verifyAndSnapshot("suite_02_request_secret_paste", view: secView, window: secWin)
    }

    // MARK: - 03: Markdown Typography, Links, Paths, Pills & Unified Inline Code

    func test03_MarkdownTypographyLinksPathsPillsAndCodeConsistency() throws {
        // Deliberate inline markdown contracts verified directly on attributed string runs:
        let inlineSample = """
        Check `inline_code`, **bold `bold_code`**, `cterm/Tsp/TspPalette.swift:42`, \
        [Docs](https://example.com/docs), https://example.org/bare, <https://example.net/angle>, \
        <dev@example.com>, keep snake_case_identifier unslanted, *italic*, \
        [INFERENCE] inferred claim, literal `[INFERENCE]` in code, and source[^1].
        """
        let attr = TspTextFormatter.withMarkdownContext(.init(cwd: "/Users/chris/src/cterm")) {
            TspTextFormatter.attributedString(forMarkdown: inlineSample, sans: true)
        }
        let str = attr.string as NSString

        // 1. Unified inline code color (NO vivid/light 3-green split, NO background fill on markdown inline code!).
        for token in ["inline_code", "bold_code", "[INFERENCE]"] {
            let r = str.range(of: token)
            XCTAssertNotEqual(r.location, NSNotFound, "Missing inline code token '\(token)'")
            let attrs = attr.attributes(at: r.location, effectiveRange: nil)
            assertColorEqual(attrs[.foregroundColor] as? NSColor, TspPalette.code, "Inline code '\(token)' must use unified TspPalette.code")
            XCTAssertNil(attrs[.backgroundColor], "Inline code '\(token)' must have no background fill")
            let font = try XCTUnwrap(attrs[.font] as? NSFont)
            XCTAssertTrue(font.isFixedPitch, "Inline code '\(token)' must be monospace")
        }

        // 2. File path chip: single uniform light blue (`TspPalette.link`), NO gray/bold split,
        //    word-joiner keeps `/` attached, tooltip strips `:42`.
        let pathNeedle = "cterm/\u{2060}Tsp/\u{2060}TspPalette.swift:42"
        let pathRange = str.range(of: pathNeedle)
        XCTAssertNotEqual(pathRange.location, NSNotFound, "File path must insert word-joiner after '/' so lines don't orphan '/'")
        var pathRunCount = 0
        attr.enumerateAttributes(in: pathRange) { attrs, _, _ in
            pathRunCount += 1
            assertColorEqual(attrs[.foregroundColor] as? NSColor, TspPalette.link, "File path must use single uniform TspPalette.link color")
            XCTAssertEqual(attrs[.toolTip] as? String, "cterm/Tsp/TspPalette.swift", "Path tooltip must strip :42 line number")
            XCTAssertNotNil(attrs[.link], "File path must be clickable")
        }
        XCTAssertEqual(pathRunCount, 1, "File path must be one uniform styled run (no gray/bold split)")

        // 3. Links (markdown + bare + angle + mailto): vivid hyperlink blue, NO rest underline, `.tspHoverUnderline` set.
        for linkText in ["Docs", "https://example.org/bare", "https://example.net/angle", "dev@example.com"] {
            let r = str.range(of: linkText)
            XCTAssertNotEqual(r.location, NSNotFound, "Missing link '\(linkText)'")
            let attrs = attr.attributes(at: r.location, effectiveRange: nil)
            assertColorEqual(attrs[.foregroundColor] as? NSColor, TspPalette.hyperlink, "Link '\(linkText)' must use vivid TspPalette.hyperlink")
            XCTAssertNil(attrs[.underlineStyle], "Link '\(linkText)' must not be underlined at rest")
            XCTAssertNotNil(attrs[.tspHoverUnderline], "Link '\(linkText)' must underline on hover")
            XCTAssertNotNil(attrs[.link], "Link '\(linkText)' must carry .link")
        }

        // 4. Intraword underscores stay non-italic (`snake_case_identifier`).
        let snakeRange = str.range(of: "snake_case_identifier")
        XCTAssertNotEqual(snakeRange.location, NSNotFound)
        let snakeFont = try XCTUnwrap(attr.attribute(.font, at: snakeRange.location, effectiveRange: nil) as? NSFont)
        XCTAssertFalse(snakeFont.fontDescriptor.symbolicTraits.contains(.italic), "snake_case_identifier must not italicize")

        // 5. [INFERENCE] in prose becomes an attachment pill, while `[INFERENCE]` in inline code stays literal (verified above).
        var foundInferencePill = false
        var foundFootnotePill = false
        attr.enumerateAttributes(in: NSRange(location: 0, length: attr.length)) { attrs, _, _ in
            if attrs[.attachment] is NSTextAttachment {
                if attrs[.toolTip] as? String == "[INFERENCE]" { foundInferencePill = true }
                if attrs[.toolTip] as? String == "Source 1" { foundFootnotePill = true }
            }
        }
        XCTAssertTrue(foundInferencePill, "Prose [INFERENCE] must render as a pill attachment")
        XCTAssertTrue(foundFootnotePill, "Footnote [^1] must render as a superscript pill attachment")

        // 6. Headings: deliberate spacingBefore > spacingAfter (never glued to text above with giant gap below).
        for level in 1...4 {
            let sp = TspTextFormatter.headingSpacing(level: level)
            XCTAssertGreaterThan(sp.before, sp.after, "Heading H\(level) must have more margin above than below")
        }

        // Render full typography showcase in a live TspSurfaceView and snapshot.
        let md = """
        # Heading 1 — Typography & Inline Styles

        ## Heading 2 — Links, Paths & Code

        \(inlineSample)

        ### Heading 3 — Subtle Hierarchy

        Regular prose with **strong emphasis**, *italic emphasis*, `mono_token`, and a horizontal rule below.

        ---

        [^1]: Verified primary source from `cterm/Tsp/TspPalette.swift:12`.
        """
        let session = makeSession(surfaceId: "s:typo", title: "Typography")
        let mdJson = try jsonEscape(md)
        let frame = #"""
        f;{"sf":"s:typo","s":1,"ops":[
          ["add","main","s:typo",null,{"id":"main","k":"col","c":[
            {"id":"a1","k":"col","p":{"role":"omp.assistant"},"c":[
              {"id":"a1/md","k":"md","p":{"text":\#(mdJson),"cwd":"/Users/chris/src/cterm"}}
            ]}
          ]}]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))
        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        let window = makeOffscreenWindow(width: 820, height: 560, contentView: view)
        view.renderNow()

        try verifyAndSnapshot("suite_03_markdown_typography_links_paths", view: view, window: window)
    }

    // MARK: - 04: Markdown Lists — Nested Bullets, Ordered Lists, Continuations & Nested Blocks

    func test04_MarkdownListsNestedBulletsOrderedAndContinuations() throws {
        let md = """
        ### Nested Unordered & Ordered Lists

        - Depth 0 bullet with `inline_code` and a long wrapping explanation that must hang cleanly under the item text rather than drifting back to column zero.
          - Depth 1 nested bullet using hollow circle `◦` in system font (never empty hanging bullet!).
            - Depth 2 deeply nested bullet with a path `cterm/Tsp/TspTextFormatter.swift:770`.
          - Second depth 1 item with a continuation paragraph:

            This continuation paragraph aligns with its parent list item text.

        1. First ordered step with **bold** lead.
        2. Second ordered step containing a nested code block and blockquote:

           ```swift
           let indent = list.depth * 18
           ```

           > Nested quote inside ordered item 2 stays indented under the item.

        10. Double-digit ordered marker aligns cleanly at tab stop without pushing text weirdly.
        """

        // Direct attributed-string check for bullet invariants (no empty hanging bullet, monotonic indents).
        let attr = TspTextFormatter.attributedString(forMarkdown: md, sans: true)
        let str = attr.string
        XCTAssertFalse(str.contains("•\t\n"), "Bullet must never hang empty on its own line")
        XCTAssertFalse(str.contains("◦\t\n"), "Nested bullet must never hang empty on its own line")
        XCTAssertTrue(str.contains("•\t\u{2060}"), "Depth-0 bullet must include word-joiner after tab")
        XCTAssertTrue(str.contains("◦\t\u{2060}"), "Depth-1+ bullet must use ◦ + tab + word-joiner")

        // Verify monotonic indentation across depth 0 < depth 1 < depth 2.
        let ns = str as NSString
        func firstLineIndent(of needle: String) throws -> CGFloat {
            let r = ns.range(of: needle)
            XCTAssertNotEqual(r.location, NSNotFound, "Missing '\(needle)'")
            let p = try XCTUnwrap(attr.attribute(.paragraphStyle, at: r.location, effectiveRange: nil) as? NSParagraphStyle)
            return p.firstLineHeadIndent
        }
        let d0 = try firstLineIndent(of: "Depth 0 bullet")
        let d1 = try firstLineIndent(of: "Depth 1 nested")
        let d2 = try firstLineIndent(of: "Depth 2 deeply")
        XCTAssertLessThan(d0, d1, "Depth 1 bullet must indent further than Depth 0")
        XCTAssertLessThan(d1, d2, "Depth 2 bullet must indent further than Depth 1")

        let session = makeSession(surfaceId: "s:lists", title: "Lists")
        let mdJson = try jsonEscape(md)
        let frame = #"""
        f;{"sf":"s:lists","s":1,"ops":[
          ["add","main","s:lists",null,{"id":"main","k":"col","c":[
            {"id":"a1","k":"col","p":{"role":"omp.assistant"},"c":[
              {"id":"a1/md","k":"md","p":{"text":\#(mdJson)}}
            ]}
          ]}]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))
        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        let window = makeOffscreenWindow(width: 760, height: 680, contentView: view)
        view.renderNow()

        try verifyAndSnapshot("suite_04_markdown_lists_nested", view: view, window: window)

        // Also test at narrow width (440pt) so wrapping bullets never clip or orphan markers!
        let narrowWin = makeOffscreenWindow(width: 440, height: 840, contentView: view)
        view.renderNow()
        try verifyAndSnapshot("suite_04_markdown_lists_narrow", view: view, window: narrowWin)
    }

    // MARK: - 05: Blockquotes, All 6 Callout Kinds & All Rich Directives

    func test05_MarkdownBlockquotesCalloutsAndAllDirectives() throws {
        let md = """
        > Standard blockquote must be visually indented with a left rail — never raw `>` characters and never runaway empty vertical space.

        :::note Note Callout
        Informational callout rendered with `info` tone and icon.
        :::

        :::tip Tip Callout
        Actionable tip rendered with `success` green tone.
        :::

        :::important Important Callout
        Critical invariant rendered with `skill` violet tone.
        :::

        :::warning Warning Callout
        Risk alert rendered with amber `warning` tone.
        :::

        :::caution Caution Callout
        Destructive danger rendered with red `error` tone.
        :::

        :::insight Insight Callout
        Key architectural insight rendered with teal tone.
        :::

        > [!WARN] GitHub-style Alias Callout
        > Alias `warn` maps cleanly to canonical `warning`.

        :::details Expandable Evidence Log
        Hidden detail body with `inline_code` and a bullet:
        - Line 1 of folded evidence
        - Line 2 of folded evidence
        :::

        ::::tabs
        :::tab Swift
        ```swift
        let verified = true
        ```
        :::
        :::tab Bash
        ```bash
        echo "verified"
        ```
        :::
        ::::

        ::::columns
        :::column Before
        Asymmetric margins and drifting colors.
        :::
        :::column After
        Verified invariants at every width.
        :::
        ::::

        ::::cards
        :::card Layout Audit
        Zero clipping, zero overflow, zero invalid frames.
        :::
        :::card Glyph Audit
        Zero LastResort / tofu fallbacks across all text runs.
        :::
        ::::

        :::steps
        - ✓ Audited all past visual complaint sessions
        - ✓ Built deterministic invariant engine
        - ○ Ship once reviewed
        :::

        :::stats
        - 17 · Verification scenarios
        - 0 → 0 · Tofu glyphs
        - 100% · SF Symbol coverage
        :::

        :::tree
        - cterm/
          - Tsp/
            - TspPalette.swift
            - TspTextFormatter.swift
        - ctermTests/
          - RequestResponseVerificationSuiteTests.swift
        :::
        """
        let session = makeSession(surfaceId: "s:dir", title: "Quotes & Directives")
        let mdJson = try jsonEscape(md)
        let frame = #"""
        f;{"sf":"s:dir","s":1,"ops":[
          ["add","main","s:dir",null,{"id":"main","k":"col","c":[
            {"id":"a1","k":"col","p":{"role":"omp.assistant"},"c":[
              {"id":"a1/md","k":"md","p":{"text":\#(mdJson)}}
            ]}
          ]}]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))
        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        let window = makeOffscreenWindow(width: 860, height: 1850, contentView: view)
        view.renderNow()

        // Verify no raw `>` prefix leaked into rendered blockquote labels.
        let labels = findAllViews(ofType: NSTextField.self, in: view)
        for lbl in labels {
            XCTAssertFalse(lbl.stringValue.trimmingCharacters(in: .whitespaces).hasPrefix("> "),
                           "Raw markdown '>' leaked into rendered text: \(lbl.stringValue)")
        }

        // Verify all 6 callout tones are distinct.
        let calloutKinds = ["note", "tip", "important", "warning", "caution", "insight"]
        let colors = Set(calloutKinds.map { TspSurfaceView.calloutStyle($0).color.usingColorSpace(.sRGB) })
        XCTAssertEqual(colors.count, 6, "All 6 callout kinds must have distinct deliberate colors")

        // Verify `:::details` toggles open cleanly without layout violations.
        let detailsViews = findAllViews(ofType: TspMarkdownDetailsView.self, in: view)
        XCTAssertEqual(detailsViews.count, 1)
        if let det = detailsViews.first {
            let hClosed = det.fittingSize.height
            det.setOpen(true)
            view.layoutSubtreeIfNeeded()
            let hOpen = det.fittingSize.height
            XCTAssertGreaterThan(hOpen, hClosed + 10, "Opening :::details must expand content")
        }

        // Verify `::::tabs` switches tabs cleanly.
        let tabViews = findAllViews(ofType: TspMarkdownTabsView.self, in: view)
        XCTAssertEqual(tabViews.count, 1)
        if let tv = tabViews.first {
            tv.select(1)
            view.layoutSubtreeIfNeeded()
        }

        try verifyAndSnapshot("suite_05_quotes_callouts_directives", view: view, window: window)
    }

    // MARK: - 06: Markdown & Native Tables (Alignments, Wide Horizontal Scroll & Narrow Pane)

    func test06_MarkdownAndNativeTablesNarrowAndWideScrollable() throws {
        let md = """
        ### Aligned Markdown Table

        | Subsystem | Owner | Latency | Status |
        | :--- | :---: | ---: | :--- |
        | `TspPalette` | macOS + iOS | 0.1ms | `PASS` |
        | `TspTextFormatter` | shared | 1.2ms | [Verified](https://example.com) |
        | `TspMermaidRenderer` | WebKit | 48.0ms | `PASS` |

        ### Wide 8-Column Scrollable Table

        | Node | Region | GPU | IB Link | Temp | Power | Driver | Remediation |
        | :--- | :--- | :--- | :--- | ---: | ---: | :--- | :--- |
        | `gb200-va11-001` | us-east-va11 | 4x GB200 | Up 400G | 54°C | 2410W | 570.124 | Healthy — no action needed |
        | `gb200-va11-002` | us-east-va11 | 4x GB200 | Degraded | 68°C | 2590W | 570.124 | Drain & re-seat QSFP-DD transceiver |
        """
        let session = makeSession(surfaceId: "s:tbl", title: "Tables")
        let mdJson = try jsonEscape(md)
        let frame = #"""
        f;{"sf":"s:tbl","s":1,"ops":[
          ["add","main","s:tbl",null,{"id":"main","k":"col","c":[
            {"id":"a1","k":"col","p":{"role":"omp.assistant"},"c":[
              {"id":"a1/md","k":"md","p":{"text":\#(mdJson)}},
              {"id":"a1/native_tbl","k":"table","p":{"headers":["Target","Tests","Duration","Result"],"rows":[
                ["TspMarkdownTests","38","0.3s","PASS"],
                ["UiSnapshotTests","32","2.4s","PASS"],
                ["RequestResponseVerificationSuiteTests","17","1.8s","PASS"]
              ]}}
            ]}
          ]}]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))
        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }

        // Wide pane render: single-line rows in unshrunk table must NEVER phantom-wrap to double height!
        let wideWin = makeOffscreenWindow(width: 980, height: 640, contentView: view)
        view.renderNow()
        let wideLabels = findAllViews(ofType: NSTextField.self, in: view)
        let r1 = try XCTUnwrap(wideLabels.first { $0.stringValue == "macOS + iOS" })
        let r2 = try XCTUnwrap(wideLabels.first { $0.stringValue == "shared" })
        let r3 = try XCTUnwrap(wideLabels.first { $0.stringValue == "WebKit" })
        XCTAssertEqual(r1.frame.height, r2.frame.height, accuracy: 2.0,
                       "Single-line cell 'macOS + iOS' must not phantom-wrap to double row height (\(r1.frame.height) vs \(r2.frame.height))")
        XCTAssertEqual(r2.frame.height, r3.frame.height, accuracy: 2.0)
        try verifyAndSnapshot("suite_06_tables_wide", view: view, window: wideWin)

        // Narrow pane render: wide table must live inside a horizontal scroll container so it pans cleanly!
        let narrowWin = makeOffscreenWindow(width: 480, height: 740, contentView: view)
        view.renderNow()
        let horizScrollers = findAllViews(ofType: NSScrollView.self, in: view).filter {
            $0.hasHorizontalScroller || $0.identifier?.rawValue == ViewLayoutAudit.horizontalScrollExemptIdentifier
        }
        XCTAssertFalse(horizScrollers.isEmpty, "Wide table in narrow pane must provide a horizontal scroll container")
        try verifyAndSnapshot("suite_06_tables_narrow_scrollable", view: view, window: narrowWin)
    }

    // MARK: - 07: Code Blocks, Syntax Highlighting, Diffs, Shell, ANSI & JSON Tree

    func test07_CodeBlocksSyntaxDiffsAnsiShellAndJson() throws {
        let md = #"""
        Fenced Swift code block with syntax highlighting and top-right Copy button:

        ```swift
        struct VerificationGate {
            let maxShiftPx: Double = 0.75
            func check(_ delta: Double) -> Bool { abs(delta) <= maxShiftPx }
        }
        ```

        Fenced Markdown diff block:

        ```diff cterm/Tsp/TspPalette.swift
        @@ -82,4 +82,4 @@
        -    static let code = srgb(0.36, 0.80, 0.56, 1)
        +    static let code = srgb(0.50, 0.76, 0.60, 1)
             static let warning = srgb(0.84, 0.65, 0.36, 1)
        ```
        """#
        let session = makeSession(surfaceId: "s:code", title: "Code & Diffs")
        let mdJson = try jsonEscape(md)
        let ansiJson = try jsonEscape("\u{001B}[32mPASS\u{001B}[0m 17/17 checks · \u{001B}[33m0 warnings\u{001B}[0m · \u{001B}[31m0 failures\u{001B}[0m")
        let frame = #"""
        f;{"sf":"s:code","s":1,"ops":[
          ["add","main","s:code",null,{"id":"main","k":"col","c":[
            {"id":"a1","k":"col","p":{"role":"omp.assistant"},"c":[
              {"id":"a1/md","k":"md","p":{"text":\#(mdJson)}},
              {"id":"a1/shell","k":"shell","p":{"cmd":"xcodebuild -scheme ctermTests test","text":"Test Suite 'RequestResponseVerificationSuiteTests' passed."}},
              {"id":"a1/diff","k":"diff","p":{"text":"@@ -1,3 +1,3 @@\n context line\n-old value\n+new value"}},
              {"id":"a1/ansi","k":"ansi","p":{"text":\#(ansiJson)}},
              {"id":"a1/json","k":"json","p":{"value":{"suite":"visual","invariants":["layout","glyphs","colors","margins"],"passed":true}}}
            ]}
          ]}]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))
        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        let window = makeOffscreenWindow(width: 840, height: 820, contentView: view)
        view.renderNow()

        try verifyAndSnapshot("suite_07_code_diffs_shell_ansi_json", view: view, window: window)
    }

    // MARK: - 08: Charts (Spark, Heatmap, Scatter/Pareto), Inline SVG, Image & Mermaid

    func test08_ChartsSparkHeatmapScatterSvgAndMermaid() throws {
        let svgCode = """
        <svg viewBox="0 0 360 90" xmlns="http://www.w3.org/2000/svg">
          <rect x="10" y="15" width="100" height="60" rx="8" fill="#172554" stroke="#60a5fa" stroke-width="2"/>
          <text x="60" y="50" fill="#e2e8f0" font-size="13" text-anchor="middle">Request</text>
          <line x1="110" y1="45" x2="148" y2="45" stroke="#94a3b8" stroke-width="2"/>
          <rect x="148" y="15" width="100" height="60" rx="8" fill="#14532d" stroke="#34d399" stroke-width="2"/>
          <text x="198" y="50" fill="#e2e8f0" font-size="13" text-anchor="middle">TSP Frame</text>
          <line x1="248" y1="45" x2="278" y2="45" stroke="#94a3b8" stroke-width="2"/>
          <rect x="278" y="15" width="72" height="60" rx="8" fill="#3b0764" stroke="#c084fc" stroke-width="2"/>
          <text x="314" y="50" fill="#e2e8f0" font-size="13" text-anchor="middle">Audit</text>
        </svg>
        """
        // Tricky Mermaid diagram with slashes and parenthesized labels (regression guard for Mermaid v11 parser bugs).
        let mermaidSource = """
        flowchart LR
          A["User Prompt (Composer)"] --> B["cterm-mux / TSP"]
          B --> C["TspSurfaceView (AppKit)"]
          C --> D["2x Retina Snapshot"]
        """
        let mermaidMd = "```mermaid\n\(mermaidSource)\n```"

        let sparkSeries = [12, 45, 30, 88, 64, 120, 95, 160, 140, 210].enumerated().map { idx, v in
            #"{"value":\#(v),"title":"D\#(idx + 1): \#(v)"}"#
        }.joined(separator: ",")
        let heatRow = "[0, 0.25, 0.5, 0.75, 1.0, 0.5, 0.25, 0, 0.5, 1.0, 0.75, 0.25]"
        let heatCells = "[" + Array(repeating: heatRow, count: 5).joined(separator: ",") + "]"

        let svgJson = try jsonEscape(svgCode)
        let mdJson = try jsonEscape(mermaidMd)

        let visibleWindowsBefore = NSApp.windows.filter { $0.isVisible }.count

        let session = makeSession(surfaceId: "s:charts", title: "Charts & Diagrams")
        let frame = #"""
        f;{"sf":"s:charts","s":1,"ops":[
          ["add","main","s:charts",null,{"id":"main","k":"col","c":[
            {"id":"a1","k":"col","p":{"role":"omp.assistant"},"c":[
              {"id":"ch/spark_row","k":"row","p":{"align":"center","gap":"md"},"c":[
                {"id":"ch/spark_lbl","k":"text","p":{"text":"Sparkline:"}},
                {"id":"ch/spark","k":"chart","p":{"kind":"spark","token":"accent","series":[\#(sparkSeries)]}}
              ]},
              {"id":"ch/heat","k":"chart","p":{"kind":"heatmap","token":"success","rows":["Mon","Tue","Wed","Thu","Fri"],"cols":[{"at":0,"label":"Jan"},{"at":6,"label":"Jul"}],"cells":\#(heatCells)}},
              {"id":"ch/scatter","k":"chart","p":{"kind":"scatter","size":"lg","xLog":true,"xUnit":"$","xLabel":"$/M","yLabel":"Int","frontier":"up-left","selected":"neon","points":[
                {"id":"helium","label":"Helium","x":1.5,"y":55,"size":108},
                {"id":"sol","label":"Sol","x":2.1,"y":54,"size":62},
                {"id":"neon","label":"Neon","x":3.15,"y":59,"size":73},
                {"id":"opus","label":"Opus","x":4.2,"y":55,"size":100}
              ]}},
              {"id":"ch/svg","k":"code","p":{"lang":"svg","text":\#(svgJson)}},
              {"id":"ch/mermaid","k":"md","p":{"text":\#(mdJson)}}
            ]}
          ]}]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))
        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        let window = makeOffscreenWindow(width: 820, height: 960, contentView: view)
        view.renderNow()

        // Wait briefly for async Mermaid WebKit render.
        let deadline = Date().addingTimeInterval(5.0)
        while Date() < deadline && TspMermaidRenderer.shared.cachedResult(for: mermaidSource) == nil {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        view.layoutSubtreeIfNeeded()

        // Assert ZERO stray visible NSWindows created by Mermaid renderer (regression guard for Cmd+` ghost window!).
        let visibleWindowsAfter = NSApp.windows.filter { $0.isVisible }.count
        XCTAssertEqual(visibleWindowsAfter, visibleWindowsBefore, "Mermaid rendering must never spawn a visible NSWindow")

        // Assert every chart & SVG view actually drew real foreground ink (catches blank/missing charts!).
        let spark = try XCTUnwrap(findView(tspId: "ch/spark", in: view))
        let heat = try XCTUnwrap(findView(tspId: "ch/heat", in: view))
        let scatter = try XCTUnwrap(findView(tspId: "ch/scatter", in: view))
        let svgViews = findAllViews(ofType: TspSvgContainerView.self, in: view)
        XCTAssertEqual(svgViews.count, 1, "Inline SVG must render into TspSvgContainerView")
        XCTAssertGreaterThan(countInkPixels(in: spark).inkPixels, 20, "Sparkline chart rendered blank!")
        XCTAssertGreaterThan(countInkPixels(in: heat).inkPixels, 40, "Heatmap chart rendered blank!")
        XCTAssertGreaterThan(countInkPixels(in: scatter).inkPixels, 40, "Scatter/Pareto chart rendered blank!")
        if let svgView = svgViews.first {
            XCTAssertGreaterThan(countInkPixels(in: svgView).inkPixels, 50, "Inline SVG rendered blank!")
        }
        let mermaidViews = findAllViews(ofType: TspMermaidContainerView.self, in: view)
        XCTAssertEqual(mermaidViews.count, 1, "Mermaid block must render into TspMermaidContainerView")

        try verifyAndSnapshot("suite_08_charts_svg_mermaid", view: view, window: window)
    }

    // MARK: - 09: Tools, Thinking, Compaction/Recap, Notices, Meters & Unknown Block Kind

    func test09_ToolsThinkingCompactionRecapNoticesAndUnknownKind() throws {
        let session = makeSession(surfaceId: "s:tools", title: "Tools & Lifecycle")
        let frame = #"""
        f;{"sf":"s:tools","s":1,"ops":[
          ["add","main","s:tools",null,{"id":"main","k":"col","c":[
            {"id":"w","k":"col","p":{"role":"omp.welcome"},"c":[
              {"id":"w/t","k":"text","p":{"text":"cTerm Native omp Session"}}
            ]},
            {"id":"n1","k":"row","p":{"role":"omp.notice.info","gap":"sm"},"c":[
              {"id":"n1/i","k":"icon","p":{"name":"info","tone":"info"}},
              {"id":"n1/t","k":"text","p":{"text":"Session restored from mux snapshot."}}
            ]},
            {"id":"cmp","k":"row","p":{"role":"omp.notice.compaction","gap":"sm"},"c":[
              {"id":"cmp/i","k":"icon","p":{"name":"compaction","tone":"muted"}},
              {"id":"cmp/t","k":"text","p":{"spans":[{"t":"Snapcompacted · 142K → 28K tokens","s":"muted"}]}}
            ]},
            {"id":"rcp","k":"col","p":{"role":"omp.recap"},"c":[
              {"id":"rcp/t","k":"text","p":{"spans":[{"t":"Recap: visual verification harness initialized.","s":"muted"}]}}
            ]},
            {"id":"u1","k":"card","p":{"role":"omp.user","tone":"user"},"c":[
              {"id":"u1/m","k":"md","p":{"text":"Audit tools, thinking, compaction, and unknown future blocks."}}
            ]},
            {"id":"th","k":"section","p":{"role":"omp.thinking","head":[{"t":"Thought for 3.2s","s":"muted"}],"open":true},"c":[
              {"id":"th/m","k":"md","p":{"text":"Checking left alignment across `Read`, `Grep`, `Edit`, and `Eval` tool rows."}}
            ]},
            {"id":"t_read","k":"tool","p":{"name":"read","title":"Read","target":"cterm/Tsp/TspPalette.swift","targetKind":"path","meta":"542 lines","status":"done","tone":"success"}},
            {"id":"t_grep","k":"tool","p":{"name":"grep","title":"Grep","target":"TspPalette.code","meta":"4 matches","status":"done","tone":"success"}},
            {"id":"t_expired","k":"tool","p":{"name":"read","title":"Read","target":"expired-old-output.log","targetKind":"path","meta":"evicted","status":"done","tone":"muted","expired":true}},
            {"id":"t_err","k":"tool","p":{"name":"bash","title":"Bash","target":"xcodebuild test","meta":"exit 1","status":"error","tone":"error"},"c":[
              {"id":"t_err/o","k":"code","p":{"text":"error: cannot find 'missingSymbol' in scope"}}
            ]},
            {"id":"err_card","k":"card","p":{"role":"omp.error","tone":"error","head":[{"t":"Provider Error","s":"error"}]},"c":[
              {"id":"err_card/m","k":"text","p":{"role":"omp.error.message","text":"Rate limit exceeded (HTTP 429) — retrying with backoff."}}
            ]},
            {"id":"kv1","k":"kv","p":{"items":[
              {"k":[{"t":"Branch","s":"muted"}],"v":[{"t":"main","s":"mono"}]},
              {"k":[{"t":"Status","s":"muted"}],"v":[{"t":"Clean","s":"success"}]}
            ]}},
            {"id":"st1","k":"stats","p":{"items":[
              {"label":"Checked","value":"17","tone":"success"},
              {"label":"Warnings","value":"0","tone":"muted"},
              {"label":"Failed","value":"0","tone":"info"}
            ]}},
            {"id":"chk1","k":"checklist","p":{"items":[
              {"label":"Verify alignment","status":"done"},
              {"label":"Verify margins","status":"active"},
              {"label":"Verify glyphs","status":"pending"}
            ]}},
            {"id":"mtr","k":"meter","p":{"value":0.68,"style":"bar","tone":"accent","label":"68%"}},
            {"id":"tst","k":"toast","p":{"text":"Verification pass complete","tone":"success"}},
            {"id":"fut","k":"future_unseen_widget_v9","p":{"text":"Graceful fallback for future omp block kind"}}
          ]}]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))
        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        let window = makeOffscreenWindow(width: 820, height: 960, contentView: view)
        view.renderNow()

        // Deliberate choice: compact tool rows (`Read`, `Grep`) align cleanly on the left with each other
        // (regression guard for weirdly indented `Read ...` lines!).
        let readView = try XCTUnwrap(findView(tspId: "t_read", in: view))
        let grepView = try XCTUnwrap(findView(tspId: "t_grep", in: view))
        let readRect = readView.convert(readView.bounds, to: view)
        let grepRect = grepView.convert(grepView.bounds, to: view)
        XCTAssertEqual(readRect.minX, grepRect.minX, accuracy: 1.0, "Compact tool rows must share exact left alignment")

        // Deliberate choice: compaction notice appears ONCE, not duplicated with an extra outline box.
        let compactionLabels = findAllViews(ofType: NSTextField.self, in: view).filter {
            $0.stringValue.contains("Snapcompacted")
        }
        XCTAssertEqual(compactionLabels.count, 1, "Compaction notice must render once (no duplicate bubble)")

        // Deliberate choice: unknown future block kind degrades gracefully to dim text.
        let futureView = try XCTUnwrap(findView(tspId: "fut", in: view) as? NSTextField)
        XCTAssertEqual(futureView.stringValue, "Graceful fallback for future omp block kind")

        try verifyAndSnapshot("suite_09_tools_thinking_compaction_unknown", view: view, window: window)
    }

    // MARK: - 10: Hover Panels Alignment, Color Parity, Margin Symmetry & Full Markdown Copy

    func test10_HoverPanelsAlignmentSpacingAndFullMarkdownCopy() throws {
        let session = makeSession(surfaceId: "s:hover", title: "Hover & Copy")
        let responseMd = """
        ### Root Cause Summary

        - Fixed vertical icon-to-text alignment (`-1.75pt` cap-height offset).
        - Unified hover footer color to `TspPalette.dim` on both prompts and responses.
        """
        let responseMdJson = try jsonEscape(responseMd)
        let frame = #"""
        f;{"sf":"s:hover","s":1,"ops":[
          ["add","main","s:hover",null,{"id":"main","k":"col","c":[
            {"id":"u1","k":"card","p":{"role":"omp.user","tone":"user"},"c":[
              {"id":"u1/m","k":"md","p":{"text":"Fix hover alignment and response markdown copy."}},
              {"id":"u1/tools","k":"row","p":{"role":"omp.user.tools"},"c":[
                {"id":"u1/tools/copy","k":"icon","p":{"name":"copy","actions":{"click":"copy-message"}}},
                {"id":"u1/tools/edit","k":"icon","p":{"name":"edit","actions":{"click":"edit-message"}}},
                {"id":"u1/tools/dot","k":"text","p":{"text":"·"}},
                {"id":"u1/tools/time","k":"text","p":{"text":"14:22"}}
              ]}
            ]},
            {"id":"a1","k":"col","p":{"role":"omp.assistant"},"c":[
              {"id":"a1/th","k":"section","p":{"role":"omp.thinking","head":[{"t":"Thought for 1.4s","s":"muted"}]},"c":[
                {"id":"a1/th/m","k":"md","p":{"text":"Internal reasoning must NOT be copied."}}
              ]},
              {"id":"a1/m","k":"md","p":{"text":\#(responseMdJson)}},
              {"id":"a1/code","k":"code","p":{"lang":"swift","text":"let offset: CGFloat = -1.75"}},
              {"id":"a1/tbl","k":"table","p":{"headers":["Surface","Color"],"rows":[["Prompt meta","dim"],["Response meta","dim"]]}},
              {"id":"a1/usage","k":"row","p":{"role":"omp.turn.usage"},"c":[
                {"id":"a1/usage/copy","k":"icon","p":{"name":"copy","actions":{"click":"copy-answer"}}},
                {"id":"a1/usage/dot","k":"text","p":{"text":"·"}},
                {"id":"a1/usage/text","k":"text","p":{"text":"4.2s · 1.8K tok · $0.02 this turn"}}
              ]}
            ]},
            {"id":"u2","k":"card","p":{"role":"omp.user","tone":"user"},"c":[
              {"id":"u2/m","k":"md","p":{"text":"Interrupted single-line turn test"}},
              {"id":"u2/tools","k":"row","p":{"role":"omp.user.tools"},"c":[{"id":"u2/tools/t","k":"text","p":{"text":"14:23"}}]}
            ]},
            {"id":"a2","k":"col","p":{"role":"omp.assistant"},"c":[
              {"id":"a2/m","k":"md","p":{"text":"Single-line reply without usage row."}}
            ]},
            {"id":"u3","k":"card","p":{"role":"omp.user","tone":"user"},"c":[
              {"id":"u3/m","k":"md","p":{"text":"Follow-up prompt immediately after."}},
              {"id":"u3/tools","k":"row","p":{"role":"omp.user.tools"},"c":[{"id":"u3/tools/t","k":"text","p":{"text":"14:24"}}]}
            ]}
          ]}]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))
        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        let window = makeOffscreenWindow(width: 760, height: 640, contentView: view)
        view.renderNow()
        view.layoutSubtreeIfNeeded()

        // 1. Prompt & response meta panels: always visible (no hover), right-aligned, dim gray, 11pt base (+1pt bump).
        let pTools = try XCTUnwrap(findView(tspId: "u1/tools", in: view))
        let rUsage = try XCTUnwrap(findView(tspId: "a1/usage", in: view))
        XCTAssertNil(TspHoverRevealContainer.findContainer(containing: pTools), "Prompt meta panel must not use hover reveal")
        XCTAssertNil(TspHoverRevealContainer.findContainer(containing: rUsage), "Response meta panel must not use hover reveal")
        XCTAssertEqual(pTools.superview?.alphaValue, 1, "Prompt meta panel must be always visible")
        XCTAssertEqual(rUsage.superview?.alphaValue, 1, "Response meta panel must be always visible")

        let pCopy = try XCTUnwrap(findView(tspId: "u1/tools/copy", in: view))
        let pTime = try XCTUnwrap(findView(tspId: "u1/tools/time", in: view) as? NSTextField)
        let pBody = try XCTUnwrap(findView(tspId: "u1/m", in: view))
        let rCopy = try XCTUnwrap(findView(tspId: "a1/usage/copy", in: view))
        let rText = try XCTUnwrap(findView(tspId: "a1/usage/text", in: view) as? NSTextField)
        let rBody = try XCTUnwrap(findView(tspId: "a1/m", in: view))

        XCTAssertEqual((pTime.attributedStringValue.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)?.pointSize ?? 0,
                       12.0, accuracy: 0.1, "Prompt metadata font must be 11pt base (+1pt main bump)")
        XCTAssertEqual((rText.attributedStringValue.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)?.pointSize ?? 0,
                       12.0, accuracy: 0.1, "Response metadata font must be 11pt base (+1pt main bump)")

        assertColorEqual(pTime.attributedStringValue.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor,
                         TspPalette.dim, "Prompt metadata must be TspPalette.dim")
        assertColorEqual(rText.attributedStringValue.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor,
                         TspPalette.dim, "Response metadata must match prompt metadata (TspPalette.dim, never white)")

        _ = try XCTUnwrap(findAllViews(ofType: NSImageView.self, in: pCopy).first)
        let rCopyImg = try XCTUnwrap(findAllViews(ofType: NSImageView.self, in: rCopy).first)
        XCTAssertEqual(pTime.convert(pTime.bounds, to: nil).maxX, pBody.convert(pBody.bounds, to: nil).maxX, accuracy: 2.5,
                       "Prompt meta row must be right-aligned with prompt body")
        XCTAssertEqual(rText.convert(rText.bounds, to: nil).maxX, rBody.convert(rBody.bounds, to: nil).maxX, accuracy: 2.5,
                       "Response meta row must be right-aligned with response body")
        XCTAssertLessThan(rText.convert(rText.bounds, to: nil).minX - rCopyImg.convert(rCopyImg.bounds, to: nil).maxX, 24.0,
                          "Response metadata must stay adjacent beside copy icon")

        // 2. Single-line usageless assistant turn maintains balanced top/bottom spacing between prompt cards.
        let u2Card = try XCTUnwrap(findView(tspId: "u2/m", in: view)?.superview?.superview)
        let a2Reply = try XCTUnwrap(findView(tspId: "a2/m", in: view))
        let u3Card = try XCTUnwrap(findView(tspId: "u3/m", in: view)?.superview?.superview)
        let gapAboveA2 = u2Card.convert(u2Card.bounds, to: nil).minY - a2Reply.convert(a2Reply.bounds, to: nil).maxY
        let gapBelowA2 = a2Reply.convert(a2Reply.bounds, to: nil).minY - u3Card.convert(u3Card.bounds, to: nil).maxY
        XCTAssertGreaterThan(gapBelowA2, 12.0, "Usageless assistant turn must keep breathing room before follow-up prompt")
        XCTAssertEqual(gapAboveA2, gapBelowA2, accuracy: 2.0, "Usageless single-line response must have equal top/bottom card margins")

        // 3. Response Copy Button extracts FULL markdown (prose + code + table) and excludes thinking & usage!
        let doc = try XCTUnwrap(session.activeSurface?.document)
        let copyNode = try XCTUnwrap(doc.node("a1/usage/copy"))
        let extracted = try XCTUnwrap(TspTextFormatter.copyMarkdown(forAction: "copy-answer", node: copyNode, in: doc))
        XCTAssertTrue(extracted.contains("### Root Cause Summary"), "Copied markdown missing heading: \(extracted)")
        XCTAssertTrue(extracted.contains("```swift\nlet offset: CGFloat = -1.75\n```"), "Copied markdown missing code fence: \(extracted)")
        XCTAssertTrue(extracted.contains("| Surface | Color |"), "Copied markdown missing table: \(extracted)")
        XCTAssertFalse(extracted.contains("Internal reasoning must NOT be copied"), "Copied markdown leaked thinking text!")
        XCTAssertFalse(extracted.contains("$0.02 this turn"), "Copied markdown leaked usage footer!")

        try verifyAndSnapshot("suite_10_hover_panels_and_symmetry", view: view, window: window)
    }

    // MARK: - 11: Working Row Alignment (Spinner, Timer, Label, Esc Keycap) & Streaming Stability

    func test11_WorkingRowAlignmentAndStreamingMarkdownStability() throws {
        let session = makeSession(surfaceId: "s:work", title: "Working & Streaming")
        let initialFrame = #"""
        f;{"sf":"s:work","s":1,"ops":[
          ["add","main","s:work",null,{"id":"main","k":"col","c":[
            {"id":"u1","k":"card","p":{"role":"omp.user","tone":"user"},"c":[
              {"id":"u1/m","k":"md","p":{"text":"Stream a multi-block markdown response while working."}}
            ]},
            {"id":"a1","k":"col","p":{"role":"omp.assistant"},"c":[
              {"id":"a1/m","k":"md","p":{"stream":true,"text":"Streaming paragraph one..."}}
            ]}
          ]}],
          ["add","dock","s:work",null,{"id":"dock","k":"col","c":[
            {"id":"wk","k":"row","p":{"role":"omp.working","align":"center","gap":"sm"},"c":[
              {"id":"wk/spin","k":"spinner","p":{"style":"starburst","tone":"accent"}},
              {"id":"wk/age","k":"elapsed","p":{"age":23400,"format":"short","stopped":23400}},
              {"id":"wk/sep","k":"text","p":{"text":"·","role":"omp.working.sep"}},
              {"id":"wk/lbl","k":"shimmer","p":{"spans":[{"t":"Verifying layout invariants"}],"role":"omp.working.label"}},
              {"id":"wk/fill","k":"row","p":{"grow":1}},
              {"id":"wk/stop","k":"row","p":{"role":"omp.working.stop","gap":"xs","align":"center"},"c":[
                {"id":"wk/stop/k","k":"kbd","p":{"keys":["esc"]}},
                {"id":"wk/stop/t","k":"text","p":{"text":"Stop"}}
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
        session.handleApcPayload(Data(initialFrame.utf8))
        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        let window = makeOffscreenWindow(width: 740, height: 420, contentView: view)
        view.renderNow()

        // Vertical alignment invariant on working row: spinner, elapsed timer, label, and esc keycap must align!
        let spinRect = try XCTUnwrap(findView(tspId: "wk/spin", in: view)).convert(try XCTUnwrap(findView(tspId: "wk/spin", in: view)).bounds, to: nil)
        let ageRect = try XCTUnwrap(findView(tspId: "wk/age", in: view)).convert(try XCTUnwrap(findView(tspId: "wk/age", in: view)).bounds, to: nil)
        let lblRect = try XCTUnwrap(findView(tspId: "wk/lbl", in: view)).convert(try XCTUnwrap(findView(tspId: "wk/lbl", in: view)).bounds, to: nil)
        let escRect = try XCTUnwrap(findView(tspId: "wk/stop/k", in: view)).convert(try XCTUnwrap(findView(tspId: "wk/stop/k", in: view)).bounds, to: nil)
        let stopRect = try XCTUnwrap(findView(tspId: "wk/stop/t", in: view)).convert(try XCTUnwrap(findView(tspId: "wk/stop/t", in: view)).bounds, to: nil)

        XCTAssertEqual(spinRect.midY, ageRect.midY, accuracy: 2.5, "Spinner must align vertically with elapsed time")
        XCTAssertEqual(ageRect.midY, lblRect.midY, accuracy: 2.5, "Elapsed time must align vertically with working label")
        XCTAssertEqual(escRect.midY, stopRect.midY, accuracy: 2.5, "esc keycap must align vertically with Stop label")
        XCTAssertEqual(ageRect.midY, stopRect.midY, accuracy: 2.5, "Left working text and right Stop control must share row center")

        // Incremental streaming updates: heading + list + code fence + table must never blank or violate layout!
        let streamSteps = [
            "Streaming paragraph one.\n\n## Live Section\n\n- First streamed bullet",
            "Streaming paragraph one.\n\n## Live Section\n\n- First streamed bullet\n- Second bullet with `code`\n\n```swift\nlet x = 1\n```",
            "Streaming paragraph one.\n\n## Live Section\n\n- First streamed bullet\n- Second bullet with `code`\n\n```swift\nlet x = 1\n```\n\n| Key | Val |\n| --- | --- |\n| ok | true |",
        ]
        for (i, text) in streamSteps.enumerated() {
            let escaped = try jsonEscape(text)
            let isFinal = (i == streamSteps.count - 1)
            let streamFlag = isFinal ? "false" : "true"
            let delta = #"f;{"sf":"s:work","s":\#(i + 2),"ops":[["set","a1/m",{"stream":\#(streamFlag),"text":\#(escaped)}]]}"#
            session.handleApcPayload(Data(delta.utf8))
            view.renderNow()
            let audit = ViewLayoutAudit.audit(view)
            XCTAssertTrue(audit.isClean, "Streaming step \(i) broke layout: \(audit.toDictionary())")
            XCTAssertGreaterThan(countInkPixels(in: view).inkPixels, 100, "Streaming step \(i) blanked body text!")
        }
        let finalTexts = findAllViews(ofType: NSTextField.self, in: view).map(\.stringValue).joined(separator: " ")
        XCTAssertTrue(finalTexts.contains("Live Section") && finalTexts.contains("First streamed bullet") && finalTexts.contains("true"),
                      "Finalized streamed markdown must display heading, bullets, and table: \(finalTexts)")

        try verifyAndSnapshot("suite_11_working_row_and_streaming", view: view, window: window)
    }

    // MARK: - 12: Ask Forms (Radio, Checkboxes, Free-Text, Short Pane) & Swipe Deck Words

    func test12_AskFormsAndWordedSwipeDeck() throws {
        // Part A: Docked Ask Form in a short 500pt pane (options scroll, footer stays visible, input keeps focus).
        let askSession = makeSession(surfaceId: "s:ask", title: "Ask Form")
        let options = (0..<6).map { i in
            let rec = i == 0 ? #","value":[{"t":"Recommended"}]"# : ""
            return #"{"id":"q1/opt:\#(i)","k":"item","p":{"role":"omp.ask.radio","label":[{"t":"Approach \#(i + 1) using "},{"t":"option_\#(i)","s":"code"}],"detail":[{"t":"Tradeoff summary for option \#(i + 1)."}]\#(rec)}}"#
        }.joined(separator: ",")
        let askFrame = #"""
        f;{"sf":"s:ask","s":1,"ops":[
          ["add","main","s:ask",null,{"id":"main","k":"col","c":[
            {"id":"u1","k":"card","p":{"role":"omp.user","tone":"user"},"c":[
              {"id":"u1/m","k":"md","p":{"text":"Pick an implementation tradeoff."}}
            ]}
          ]}],
          ["add","dock","s:ask",null,{"id":"dock","k":"col","c":[
            {"id":"ask","k":"col","p":{"role":"omp.editor.ask","gap":"md"},"c":[
              {"id":"ask.head","k":"row","p":{"role":"omp.ask.head","align":"center"},"c":[
                {"id":"ask.tabs","k":"tabs","p":{"role":"omp.ask.questions","active":"0","items":[
                  {"id":"0","label":[{"t":"Storage backend"}]},
                  {"id":"1","label":[{"t":"Retry policy"}]}
                ]}}
              ]},
              {"id":"ask.q","k":"md","p":{"role":"omp.ask.question","text":"Which storage backend should we use?"}},
              {"id":"ask.opts","k":"list","p":{"role":"omp.ask.options","selected":"q1/opt:0"},"c":[\#(options)]},
              {"id":"ask.act","k":"row","p":{"role":"omp.actions","gap":"sm","align":"center"},"c":[
                {"id":"ask.act/t","k":"meter","p":{"value":0.7,"style":"ring","size":"sm","label":"21s"}},
                {"id":"ask.act/sp","k":"spacer","p":{"grow":1}},
                {"id":"ask.act/c","k":"button","p":{"role":"omp.btn","text":"Skip"}},
                {"id":"ask.act/n","k":"button","p":{"role":"omp.btn","text":"Next","tone":"accent"}}
              ]}
            ]}
          ]}]
        ]}
        """#
        askSession.handleApcPayload(Data(askFrame.utf8))
        let askView = TspSurfaceView(session: askSession)
        askView.isActivePaneProvider = { true }
        let pane = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 500))
        askView.translatesAutoresizingMaskIntoConstraints = true
        askView.autoresizingMask = [.width, .height]
        askView.frame = pane.bounds
        pane.addSubview(askView)
        let askWin = makeOffscreenWindow(width: 640, height: 500, contentView: pane)
        NSLayoutConstraint.activate([
            pane.widthAnchor.constraint(equalToConstant: 640),
            pane.heightAnchor.constraint(equalToConstant: 500),
        ])
        askView.renderNow()
        let footer = try XCTUnwrap(findView(tspId: "ask.act", in: askView))
        XCTAssertTrue(askView.bounds.contains(footer.convert(footer.bounds, to: askView)), "Ask footer must stay inside short pane")
        try verifyAndSnapshot("suite_12_ask_form_short_pane", view: askView, window: askWin)

        // Part B: Swipe Deck renders worded answer buttons (NOT cryptic icons!).
        let deckSession = makeSession(surfaceId: "s:deck", title: "Swipe Deck")
        let deckFrame = #"""
        f;{"sf":"s:deck","s":1,"ops":[
          ["add","main","s:deck",null,{"id":"main","k":"col","c":[
            {"id":"t","k":"col","p":{"role":"omp.ask.card","gap":"md"},"c":[
              {"id":"t.h","k":"row","p":{"role":"omp.ask.card.head","gap":"sm"},"c":[
                {"id":"t.h/0","k":"text","p":{"role":"omp.ask.card.tag","spans":[{"t":"ask","s":"accent"}]}},
                {"id":"t.h/1","k":"text","p":{"role":"omp.ask.card.progress","spans":[{"t":"1 of 3","s":"muted"}]}}
              ]},
              {"id":"t.b","k":"col","p":{"role":"omp.ask.card.body","gap":"lg"},"c":[
                {"id":"t.d","k":"col","p":{"role":"omp.swipe.deck"},"c":[
                  {"id":"t.d/0","k":"col","p":{"role":"omp.swipe.card"},"c":[
                    {"id":"t.d/0/c","k":"col","p":{"role":"omp.swipe.copy","gap":"xs"},"c":[
                      {"id":"t.d/0/t","k":"text","p":{"role":"omp.swipe.title","wrap":"word","text":"Fix N+1 query in /orders"}},
                      {"id":"t.d/0/d","k":"text","p":{"role":"omp.ask.text","wrap":"word","text":"Adds 140ms p95 latency on checkout."}}
                    ]}
                  ]}
                ]},
                {"id":"t.buttons","k":"row","p":{"role":"omp.swipe.buttons","align":"center","gap":"md"},"c":[
                  {"id":"t.buttons/undo","k":"button","p":{"label":"↺","tone":"warning","title":"Back  ↓","actions":{"click":"undo"}}},
                  {"id":"t.buttons/no","k":"button","p":{"label":"✕","tone":"error","title":"Ignore  ←","actions":{"click":"no"}}},
                  {"id":"t.buttons/note","k":"button","p":{"label":"✎","tone":"accent","title":"Note  ↑","actions":{"click":"note"}}},
                  {"id":"t.buttons/yes","k":"button","p":{"label":"♥","tone":"success","title":"Fix  →","actions":{"click":"yes"}}},
                  {"id":"t.buttons/skip","k":"button","p":{"label":"","icon":"frame-next","tone":"info","title":"Skip  s","actions":{"click":"skip"}}}
                ]}
              ]}
            ]}
          ]}]
        ]}
        """#
        deckSession.handleApcPayload(Data(deckFrame.utf8))
        let deckView = TspSurfaceView(session: deckSession)
        deckView.isActivePaneProvider = { true }
        let deckWin = makeOffscreenWindow(width: 680, height: 480, contentView: deckView)
        deckView.renderNow()
        let deckTexts = findAllViews(ofType: NSTextField.self, in: deckView).map(\.stringValue).joined(separator: " ")
        XCTAssertTrue(deckTexts.contains("Fix") && deckTexts.contains("Ignore") && deckTexts.contains("Back"),
                      "Swipe deck must display worded answer labels: \(deckTexts)")
        try verifyAndSnapshot("suite_12_swipe_deck_worded", view: deckView, window: deckWin)
    }

    // MARK: - 13: Agents/Jobs HUD & Usage Dashboard Overlay (Zero Overlap + Non-Blank Charts)

    func test13_AgentsJobsHudAndUsageDashboardOverlay() throws {
        // Usage dashboard overlay with truncating stat labels, sparkline, quotas, and activity heatmap.
        let session = makeSession(surfaceId: "s:usage", title: "Usage")
        let sparkSeries = [40, 120, 80, 15, 220, 180, 95, 310, 440, 278].enumerated().map { idx, v in
            #"{"value":\#(v),"title":"Day \#(idx + 1) · $\#(v)"}"#
        }.joined(separator: ",")
        let heatRow = "[0,0.25,0.5,0.75,1.0,0.5,0.25,0,0.5,1.0,0.75,0.25,0,0.5,0.75,1.0]"
        let heatCells = "[" + Array(repeating: heatRow, count: 7).joined(separator: ",") + "]"
        let frame = #"""
        f;{"sf":"s:usage","s":1,"ops":[
          ["add","main","s:usage",null,{"id":"main","k":"col","c":[{"id":"m0","k":"text","p":{"text":"Background transcript"}}]}],
          ["add","layer","s:usage",null,{"id":"layer","k":"col","c":[
            {"id":"ov","k":"overlay","p":{"role":"omp.overlay.usage","modal":true,"anchor":"center","size":"lg","head":"Usage"},"c":[
              {"id":"u/col","k":"col","p":{"gap":"lg"},"c":[
                {"id":"u/body","k":"col","p":{"role":"omp.usage.body","gap":"lg"},"c":[
                {"id":"u/stats","k":"row","p":{"role":"omp.usage.stats","wrap":true},"c":[
                  {"id":"u/s1","k":"col","p":{"role":"omp.usage.stat","gap":"xs"},"c":[
                    {"id":"u/s1/l","k":"text","p":{"role":"omp.usage.stat.label","truncate":"end","spans":[{"t":"Tightest quota"}]}},
                    {"id":"u/s1/f","k":"row","p":{"align":"end","gap":"md"},"c":[
                      {"id":"u/s1/v","k":"text","p":{"role":"omp.usage.stat.value","truncate":"end","spans":[{"t":"72%","s":"mono"},{"t":" left","s":"dim"}]}}
                    ]},
                    {"id":"u/s1/sub","k":"text","p":{"role":"omp.usage.stat.sub","truncate":"end","spans":[{"t":"Spend cap · OpenAI Codex","s":"dim"}]}}
                  ]},
                  {"id":"u/s2","k":"col","p":{"role":"omp.usage.stat","gap":"xs"},"c":[
                    {"id":"u/s2/l","k":"text","p":{"role":"omp.usage.stat.label","truncate":"end","spans":[{"t":"Last 30 days"}]}},
                    {"id":"u/s2/f","k":"row","p":{"align":"end","gap":"md"},"c":[
                      {"id":"u/s2/v","k":"text","p":{"role":"omp.usage.stat.value","truncate":"end","spans":[{"t":"$6,384"}]}},
                      {"id":"u/s2/sp","k":"chart","p":{"kind":"spark","token":"accent","series":[\#(sparkSeries)]}}
                    ]},
                    {"id":"u/s2/sub","k":"text","p":{"role":"omp.usage.stat.sub","truncate":"end","spans":[{"t":"92.7K requests","s":"dim"}]}}
                  ]},
                  {"id":"u/s3","k":"col","p":{"role":"omp.usage.stat","gap":"xs"},"c":[
                    {"id":"u/s3/l","k":"text","p":{"role":"omp.usage.stat.label","truncate":"end","spans":[{"t":"Busiest day"}]}},
                    {"id":"u/s3/f","k":"row","p":{"align":"end","gap":"md"},"c":[
                      {"id":"u/s3/v","k":"text","p":{"role":"omp.usage.stat.value","truncate":"end","spans":[{"t":"$1,706"}]}}
                    ]},
                    {"id":"u/s3/sub","k":"text","p":{"role":"omp.usage.stat.sub","truncate":"end","spans":[{"t":"Sat 19 Dec · 30.6K requests","s":"dim"}]}}
                  ]}
                ]},
                {"id":"u/q","k":"col","p":{"role":"omp.usage.quotas"},"c":[
                  {"id":"u/q/p1","k":"row","p":{"role":"omp.usage.provider","gap":"lg","align":"start"},"c":[
                    {"id":"u/q/p1/w","k":"col","p":{"role":"omp.usage.provider.head","gap":"xs"},"c":[
                      {"id":"u/q/p1/n","k":"text","p":{"role":"omp.usage.provider.name","truncate":"end","spans":[{"t":"OpenAI Codex"}]}},
                      {"id":"u/q/p1/m","k":"text","p":{"role":"omp.usage.provider.meta","truncate":"middle","spans":[{"t":"Daybreak · chris@fal.ai","s":"success"}]}}
                    ]},
                    {"id":"u/q/p1/ws","k":"col","p":{"role":"omp.usage.windows","grow":1},"c":[
                      {"id":"u/q/p1/w0","k":"row","p":{"role":"omp.usage.window","gap":"md","align":"center"},"c":[
                        {"id":"u/q/p1/w0/l","k":"text","p":{"role":"omp.usage.label","truncate":"end","spans":[{"t":"Spend cap (credits)"}]}},
                        {"id":"u/q/p1/w0/m","k":"meter","p":{"value":0.28,"style":"bar","tone":"accent"}},
                        {"id":"u/q/p1/w0/p","k":"text","p":{"role":"omp.usage.pct","spans":[{"t":"72%","s":"mono"},{"t":" left","s":"dim"}]}}
                      ]}
                    ]}
                  ]}
                ]},
                {"id":"u/heat","k":"chart","p":{"kind":"heatmap","token":"accent","rows":["Mon","Tue","Wed","Thu","Fri","Sat","Sun"],"cols":[{"at":0,"label":"Q1"},{"at":8,"label":"Q3"}],"cells":\#(heatCells)}}
                ]}
              ]}
            ]}
          ]}]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))
        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        let window = makeOffscreenWindow(width: 900, height: 640, contentView: view)
        view.renderNow()

        // Verify stat label, value, and subtitle frames NEVER vertically overlap (historical status-popup overlap bug!).
        let usageLabels = findAllViews(ofType: NSTextField.self, in: view)
        let statTriples = [
            ("Tightest quota", "72% left", "Spend cap · OpenAI Codex"),
            ("Last 30 days", "$6,384", "92.7K requests"),
            ("Busiest day", "$1,706", "Sat 19 Dec · 30.6K requests"),
        ]
        for (lText, vText, sText) in statTriples {
            let lbl = try XCTUnwrap(usageLabels.first { $0.stringValue == lText }, "Missing stat label '\(lText)'")
            let val = try XCTUnwrap(usageLabels.first { $0.stringValue == vText }, "Missing stat value '\(vText)'")
            let sub = try XCTUnwrap(usageLabels.first { $0.stringValue == sText }, "Missing stat sub '\(sText)'")
            let lr = lbl.convert(lbl.bounds, to: nil)
            let vr = val.convert(val.bounds, to: nil)
            let sr = sub.convert(sub.bounds, to: nil)
            XCTAssertFalse(lr.intersects(vr), "Usage stat '\(lText)' label overlaps value: \(lr) vs \(vr)")
            XCTAssertFalse(vr.intersects(sr), "Usage stat '\(lText)' value overlaps subtitle: \(vr) vs \(sr)")
        }

        // Verify both charts inside usage popup drew real ink.
        XCTAssertGreaterThan(countInkPixels(in: try XCTUnwrap(findView(tspId: "u/s2/sp", in: view))).inkPixels, 15, "Usage sparkline missing!")
        XCTAssertGreaterThan(countInkPixels(in: try XCTUnwrap(findView(tspId: "u/heat", in: view))).inkPixels, 30, "Usage heatmap missing!")

        try verifyAndSnapshot("suite_13_usage_dashboard_overlay", view: view, window: window)
    }

    // MARK: - 14: Pickers — /model Roles, Thinking Strip, Scopes, Pareto Chart & List Margin Parity

    func test14_ModelPickerRolesThinkingStripAndListMargins() throws {
        let session = makeSession(surfaceId: "s:model", title: "Model Picker")
        let frame = #"""
        f;{"sf":"s:model","s":1,"ops":[
          ["add","main","s:model",null,{"id":"main","k":"col"}],
          ["add","layer","s:model",null,{"id":"layer","k":"col","c":[
            {"id":"p1","k":"picker","p":{
              "title":"Models",
              "icon":"cpu",
              "size":"lg",
              "layout":"rows",
              "preview":"side",
              "focus":"strip",
              "scope":"all",
              "tab":"all",
              "noun":"models",
              "total":4,
              "query":"",
              "placeholder":"Search models…",
              "selected":"google-vertex/gemini-4-neon",
              "current":["google-vertex/gemini-4-neon"],
              "columns":[
                {"id":"int","head":"Int","format":"num","priority":4},
                {"id":"speed","head":"t/s","format":"num","priority":3},
                {"id":"price","head":"$/M","format":"price","priority":2}
              ],
              "scopes":[
                {"id":"roles","label":"Roles","icon":"sparkles","count":8},
                {"id":"all","label":"All models","icon":"list","count":4}
              ],
              "items":[
                {"id":"google-vertex/gemini-4-neon","label":"Gemini 4 Neon","mono":true,"facts":{"int":"59","speed":"73","price":"$3·15"},"chips":[{"text":"default","on":true,"dot":"thinkingMedium"},{"text":"advisor","on":true,"dot":"thinkingHigh"}]},
                {"id":"openai-codex/gpt-6.2-sol","label":"GPT-6.2 Sol","mono":true,"facts":{"int":"54","speed":"62","price":"$2·10"},"chips":[{"text":"slow","on":true,"dot":"thinkingHigh"},{"text":"task","on":true,"dot":"thinkingMedium"}]}
              ],
              "strip":{
                "label":[{"t":"Assign ","s":"muted"},{"t":"gemini-4-neon","s":"mono"},{"t":" to","s":"muted"}],
                "selected":"0",
                "items":[
                  {"id":"0","label":"default","on":true,"dot":"thinkingMedium"},
                  {"id":"1","label":"smol"},
                  {"id":"2","label":"slow"},
                  {"id":"3","label":"task"},
                  {"id":"4","label":"vision"}
                ]
              }
            },"c":[
              {"id":"p1/pv","k":"col","p":{"gap":"sm"},"c":[
                {"id":"p1/pv/t","k":"text","p":{"text":"Gemini 4 Neon"}},
                {"id":"p1/pv/r","k":"row","p":{"gap":"xs","wrap":true},"c":[
                  {"id":"p1/pv/b0","k":"badge","p":{"text":"default","tone":"success"}},
                  {"id":"p1/pv/b1","k":"badge","p":{"text":"advisor","tone":"muted"}},
                  {"id":"p1/pv/b2","k":"badge","p":{"text":"reasoning","tone":"info"}}
                ]}
              ]}
            ]}
          ]}]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))
        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        let window = makeOffscreenWindow(width: 1020, height: 640, contentView: view)
        view.renderNow()

        // Deliberate choice: side preview role badges must NOT collapse into clipped square abbreviations!
        for bid in ["p1/pv/b0", "p1/pv/b1", "p1/pv/b2"] {
            let badge = try XCTUnwrap(findView(tspId: bid, in: view))
            XCTAssertGreaterThan(badge.frame.width, 40, "Model picker role badge '\(bid)' collapsed/clipped: \(badge.frame)")
        }

        // Deliberate choice: role assignment strip renders visibly!
        let allTexts = findAllViews(ofType: NSTextField.self, in: view).map(\.stringValue).joined(separator: " ")
        XCTAssertTrue(allTexts.contains("Assign gemini-4-neon to"), "Role assignment strip did not render! Got: \(allTexts)")

        // Transition to thinking level strip and verify it renders cleanly too!
        let thinkingFrame = #"""
        f;{"sf":"s:model","s":2,"ops":[["set","p1",{"focus":"strip","strip":{
          "label":[{"t":"Thinking for ","s":"muted"},{"t":"default","s":"strong"},{"t":" · ","s":"muted"},{"t":"gemini-4-neon","s":"mono"}],
          "selected":"3",
          "items":[
            {"id":"0","label":"inherit"},
            {"id":"1","label":"auto"},
            {"id":"2","label":"low","dot":"thinkingLow"},
            {"id":"3","label":"medium","on":true,"dot":"thinkingMedium"},
            {"id":"4","label":"high","dot":"thinkingHigh"},
            {"id":"5","label":"xhigh","dot":"thinkingXhigh"}
          ]
        }}]]}
        """#
        session.handleApcPayload(Data(thinkingFrame.utf8))
        view.renderNow()
        let thinkingTexts = findAllViews(ofType: NSTextField.self, in: view).map(\.stringValue).joined(separator: " ")
        XCTAssertTrue(thinkingTexts.contains("Thinking for default"), "Thinking level strip did not render!")
        try verifyAndSnapshot("suite_14_model_picker_thinking_strip", view: view, window: window)

        // Incremental `itemsAdd` delta merges cleanly in TspDocument without losing existing items!
        let delta = #"f;{"sf":"s:model","s":3,"ops":[["set","p1",{"itemsAdd":[{"id":"anthropic/claude-opus-5-5","label":"Claude Opus 5.5","mono":true,"facts":{"int":"55","speed":"100","price":"$4·20"}}]}]]}"#
        session.handleApcPayload(Data(delta.utf8))
        view.renderNow()
        let mergedItems = session.activeSurface?.document.node("p1")?.props["items"]?.arrayValue ?? []
        XCTAssertEqual(mergedItems.count, 3, "itemsAdd must merge into picker items instead of overwriting or dropping")

        try verifyAndSnapshot("suite_14_model_picker_with_role_strip", view: view, window: window)
    }

    // MARK: - 15: Autocomplete Popovers (/, @) & Standardized Option Menu

    func test15_AutocompletePopoversAndOptionMenu() throws {
        let session = makeSession(surfaceId: "s:auto", title: "Autocomplete")
        let frame = #"""
        f;{"sf":"s:auto","s":1,"ops":[
          ["add","main","s:auto",null,{"id":"main","k":"col"}],
          ["add","dock","s:auto",null,{"id":"dock","k":"col","c":[
            {"id":"ed","k":"col","p":{"role":"omp.editor"},"c":[
              {"id":"line","k":"row","p":{"role":"omp.composer.line"},"c":[
                {"id":"input","k":"editor","p":{"text":"/rev","cursor":4}}
              ]}
            ]}
          ]}],
          ["add","layer","s:auto",null,{"id":"layer","k":"col","c":[
            {"id":"ac","k":"overlay","p":{"role":"omp.autocomplete","anchor":{"caret":"input"}},"c":[
              {"id":"sel","k":"col","p":{"role":"omp.select"},"c":[
                {"id":"list","k":"list","p":{"selected":"list/review"},"c":[
                  {"id":"list/review","k":"item","p":{"icon":"skill","label":[{"t":"skill:review"}],"detail":[{"t":"Iterative branch review"}]}},
                  {"id":"list/pr","k":"item","p":{"icon":"skill","label":[{"t":"skill:pr-green"}],"detail":[{"t":"Drive PR checks to green"}]}},
                  {"id":"list/dir","k":"item","p":{"icon":"folder","label":[{"t":"cterm/Tsp/"}],"detail":[{"t":"23 files"}]}}
                ]}
              ]}
            ]}
          ]}],
          ["focus","input"]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))
        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { true }
        let window = makeOffscreenWindow(width: 760, height: 420, contentView: view)
        view.renderNow()

        try verifyAndSnapshot("suite_15_autocomplete_popover", view: view, window: window)

        // Standardized TspOptionMenuPopover (effort/thinking selector) has even padding & zero clipping.
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.black.cgColor
        let pop = TspOptionMenuPopover(
            options: [
                .init(id: "auto", label: "Auto", detail: "Model default", isCurrent: false),
                .init(id: "low", label: "Low", detail: "Quick answers", isCurrent: false),
                .init(id: "medium", label: "Medium", detail: "Balanced reasoning", isCurrent: true),
                .init(id: "high", label: "High", detail: "Deep analysis", isCurrent: false),
            ],
            sans: true
        )
        host.addSubview(pop)
        NSLayoutConstraint.activate([
            pop.centerXAnchor.constraint(equalTo: host.centerXAnchor),
            pop.centerYAnchor.constraint(equalTo: host.centerYAnchor),
            pop.widthAnchor.constraint(equalToConstant: 260),
        ])
        let popWin = makeOffscreenWindow(width: 320, height: 240, contentView: host)
        try verifyAndSnapshot("suite_15_option_menu_popover", view: host, window: popWin)
    }

    // MARK: - 16: Click-Shift Stability, Active/Inactive Toggle & Multi-Width Matrix

    func test16_ClickShiftStabilityActiveInactiveAndWidthMatrix() throws {
        let richMd = """
        ## Interactive Stability & Width Matrix

        Clicking any paragraph, **bold phrase**, *italic note*, `inline_code`, \
        `cterm/Tsp/TspSurfaceView.swift:2450`, or [link](https://example.com) must NEVER shift text vertically, \
        re-wrap a word to the next line, double-draw text, or jump scroll.

        - First bullet with enough prose to wrap across multiple lines at narrow widths.
          - Nested bullet staying cleanly aligned on click and focus transitions.

        > Blockquote text stays rock-solid when clicked or when switching pane active state.

        :::warning Stability Gate
        Switching active/inactive pane focus must never blank or hide any line.
        :::
        """
        let session = makeSession(surfaceId: "s:stab", title: "Stability Matrix")
        let mdJson = try jsonEscape(richMd)
        let frame = #"""
        f;{"sf":"s:stab","s":1,"ops":[
          ["add","main","s:stab",null,{"id":"main","k":"col","c":[
            {"id":"u1","k":"card","p":{"role":"omp.user","tone":"user"},"c":[
              {"id":"u1/m","k":"md","p":{"text":"Click every text block and toggle pane focus."}}
            ]},
            {"id":"a1","k":"col","p":{"role":"omp.assistant"},"c":[
              {"id":"a1/m","k":"md","p":{"text":\#(mdJson),"cwd":"/Users/chris/src/cterm"}},
              {"id":"a1/code","k":"code","p":{"lang":"swift","text":"let stable = true\nassert(shiftPx <= 0.75)"}}
            ]}
          ]}],
          ["add","dock","s:stab",null,{"id":"dock","k":"col","c":[
            {"id":"ed","k":"col","p":{"role":"omp.editor"},"c":[
              {"id":"line","k":"row","p":{"role":"omp.composer.line"},"c":[
                {"id":"input","k":"editor","p":{"text":"draft","cursor":5}}
              ]}
            ]}
          ]}],
          ["focus","input"]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))

        var isActive = true
        let view = TspSurfaceView(session: session)
        view.isActivePaneProvider = { isActive }
        let window = makeOffscreenWindow(width: 780, height: 680, contentView: view)
        view.renderNow()

        // 1. ClickShiftProbe: zero vertical ink shift, zero line re-wrap, zero text doubling on click!
        let probe = ClickShiftProbe.run(view: view, window: window, name: "suite_16")
        XCTAssertGreaterThan(probe.clicked, 0, "Expected clickable labels in stability fixture")
        XCTAssertTrue(
            probe.failures.isEmpty,
            "Text shifted or re-wrapped on click:\n\(probe.failures.joined(separator: "\n"))"
        )

        // 2. Active -> Inactive -> Active toggle: ZERO disappearing lines, ZERO blanking!
        let visibleBefore = ViewLayoutAudit.audit(view).visibleViews
        let inkActive = countInkPixels(in: view).inkPixels
        isActive = false
        view.renderNow()
        view.layoutSubtreeIfNeeded()
        let visibleInactive = ViewLayoutAudit.audit(view).visibleViews
        let inkInactive = countInkPixels(in: view).inkPixels
        XCTAssertEqual(visibleInactive, visibleBefore, "Views disappeared when pane became inactive!")
        XCTAssertGreaterThan(inkInactive, inkActive / 4, "Body text went blank when pane became inactive!")
        try verifyAndSnapshot("suite_16_inactive_pane", view: view, window: window)

        isActive = true
        view.renderNow()
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(ViewLayoutAudit.audit(view).visibleViews, visibleBefore, "Views changed count on return to active")

        // 3. Width matrix: narrow (420pt), compact (580pt), standard (860pt), wide (1180pt) all pass cleanly!
        for width in [CGFloat(420), 580, 860, 1180] {
            let w = makeOffscreenWindow(width: width, height: 760, contentView: view)
            view.renderNow()
            try verifyAndSnapshot("suite_16_width_\(Int(width))", view: view, window: w)
        }
    }

    // MARK: - 17: Shared Cross-Platform (macOS + iOS) Formatting Contracts

    func test17_SharedCrossPlatformFormattingContracts() throws {
        // 1. CRLF / CR normalization: pasted prompts with `\r\n` or `\r` must NOT produce doubled blank lines.
        let crlf = "Line one\r\nLine two\rLine three"
        let session = makeSession(surfaceId: "s:crlf", title: "CRLF")
        let escaped = try jsonEscape(crlf)
        session.handleApcPayload(Data(#"f;{"sf":"s:crlf","s":1,"ops":[["add","main","s:crlf",null,{"id":"main","k":"col","c":[{"id":"m","k":"md","p":{"text":\#(escaped)}}]}]]}"#.utf8))
        let view = TspSurfaceView(session: session)
        let window = makeOffscreenWindow(width: 600, height: 220, contentView: view)
        view.renderNow()
        let lbl = try XCTUnwrap(findView(tspId: "m", in: view) as? NSTextField)
        XCTAssertFalse(lbl.stringValue.contains("\r"), "Raw CR leaked into rendered label")
        XCTAssertEqual(lbl.stringValue, "Line one\nLine two\nLine three")
        try verifyAndSnapshot("suite_17_crlf_normalization", view: view, window: window)

        // 2. Nested `◦` bullet uses system font (not Geist, which lacks U+25E6 and caused empty bullets on iOS!).
        let nested = TspTextFormatter.attributedString(forMarkdown: "- outer\n  - inner", sans: true)
        let nestedStr = nested.string as NSString
        let hollowIdx = nestedStr.range(of: "◦").location
        XCTAssertNotEqual(hollowIdx, NSNotFound)
        let hollowFont = try XCTUnwrap(nested.attribute(.font, at: hollowIdx, effectiveRange: nil) as? NSFont)
        XCTAssertFalse(hollowFont.fontName.lowercased().contains("geist"),
                       "Nested ◦ bullet must use system font (not Geist): \(hollowFont.fontName)")

        // 3. CommonMark prose leading-space normalization (up to 3 spaces stripped so wrapped lines align).
        let indentedProse = TspTextFormatter.attributedString(forMarkdown: "   Aligned prose line", sans: true)
        XCTAssertEqual(indentedProse.string, "Aligned prose line")
    }

    // MARK: - Helper: Deterministic Real PNG Temp File for Image/Media Tests

    private func makeTestPngFile(width: Int = 96, height: Int = 64) throws -> URL {
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            throw XCTSkip("Could not allocate NSBitmapImageRep for PNG fixture")
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor(calibratedRed: 0.14, green: 0.28, blue: 0.56, alpha: 1).setFill()
        NSBezierPath(rect: NSRect(x: 0, y: 0, width: width, height: height)).fill()
        NSColor(calibratedRed: 0.28, green: 0.78, blue: 0.52, alpha: 1).setFill()
        NSBezierPath(roundedRect: NSRect(x: 12, y: 12, width: width - 24, height: height - 24), xRadius: 8, yRadius: 8).fill()
        NSColor.white.setFill()
        NSBezierPath(ovalIn: NSRect(x: width / 2 - 10, y: height / 2 - 10, width: 20, height: 20)).fill()
        NSGraphicsContext.restoreGraphicsState()
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("cterm-suite-img-\(UUID().uuidString).png")
        try png.write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    // MARK: - 18: Diffs (Unified, Split/Git-App, Multi-Hunk Fold, Empty, & Markdown ```diff Fence)

    func test18_DiffsUnifiedSplitGitAppAndMarkdownDiffFence() throws {
        let session = makeSession(surfaceId: "s:diff", title: "Diffs")
        let mdDiff = #"""
        ### Markdown Fenced Diff

        ```diff cterm/Tsp/TspPalette.swift
        @@ -40,4 +40,5 @@
         static let code = NSColor(srgbRed: 0.52, green: 0.80, blue: 0.58, alpha: 1)
        -static let link = NSColor(srgbRed: 0.50, green: 0.65, blue: 0.85, alpha: 1)
        +static let link = NSColor(srgbRed: 0.56, green: 0.74, blue: 0.96, alpha: 1)
        +static let hyperlink = NSColor(srgbRed: 0.36, green: 0.66, blue: 1.0, alpha: 1)
        ```
        """#
        let escapedMd = try jsonEscape(mdDiff)
        let frame = #"""
        f;{"sf":"s:diff","s":1,"ops":[
          ["add","main","s:diff",null,{"id":"main","k":"col","p":{"gap":"md"},"c":[
            {"id":"d_multi","k":"diff","p":{"path":"cterm/Tsp/TspSurfaceView+Renderers.swift","lang":"swift","hunks":[
              {"oldStart":120,"newStart":120,"lines":[
                " func singleLineWidth(_ label: NSTextField) -> CGFloat {",
                "-    return ceil(label.attributedStringValue.size().width) + 4",
                "+    let w = label.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: 100_000, height: 100_000)).width ?? 0",
                "+    return ceil(w) + 1",
                " }"
              ]},
              {"oldStart":210,"newStart":211,"lines":[
                " func layoutRows() {",
                "-    var y: CGFloat = 0",
                "+    var y: CGFloat = headerInset",
                " }"
              ]}
            ]}},
            {"id":"d_empty","k":"diff","p":{"path":"unchanged.swift","hunks":[]}},
            {"id":"d_git","k":"diff","p":{"role":"omp.app.git.diff","path":"cterm/Tsp/TspTextFormatter.swift","lang":"swift","hunks":[
              {"oldStart":12,"newStart":12,"lines":[
                " let bullet = depth == 0 ? \"•\" : \"◦\"",
                "-let font = TspPalette.bodyFont(sans: sans, size: size)",
                "+let font = depth == 0 ? TspPalette.bodyFont(sans: sans, size: size) : NSFont.systemFont(ofSize: size)"
              ]}
            ]}},
            {"id":"d_md","k":"md","p":{"text":\#(escapedMd)}}
          ]}]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))
        let view = TspSurfaceView(session: session)

        // Wide render (split-capable for git-app / unified with fold gap):
        let wideWin = makeOffscreenWindow(width: 1040, height: 740, contentView: view)
        view.renderNow()
        let diffTexts = findAllViews(ofType: NSTextField.self, in: view).map(\.stringValue).joined(separator: " ")
        XCTAssertTrue(diffTexts.contains("No changes"), "Empty diff must show 'No changes' fallback")
        XCTAssertGreaterThan(countInkPixels(in: try XCTUnwrap(findView(tspId: "d_multi", in: view))).inkPixels, 200)
        XCTAssertGreaterThan(countInkPixels(in: try XCTUnwrap(findView(tspId: "d_git", in: view))).inkPixels, 120)
        XCTAssertGreaterThan(countInkPixels(in: try XCTUnwrap(findView(tspId: "d_md", in: view))).inkPixels, 150)
        try verifyAndSnapshot("suite_18_diffs_unified_split_md", view: view, window: wideWin)

        // Narrow render (480pt unified wrap):
        let narrowWin = makeOffscreenWindow(width: 480, height: 740, contentView: view)
        view.renderNow()
        try verifyAndSnapshot("suite_18_diffs_narrow", view: view, window: narrowWin)
    }

    // MARK: - 19: System Messages, All Notice Tones, Markers, Welcome, Synthetic, Rewound, /btw & Error Actions

    func test19_SystemMessagesNoticesMarkersWelcomeRewoundSyntheticBtwAndErrorActions() throws {
        let session = makeSession(surfaceId: "s:sys", title: "System Messages")
        let frame = #"""
        f;{"sf":"s:sys","s":1,"ops":[
          ["add","main","s:sys",null,{"id":"main","k":"col","p":{"gap":"sm"},"c":[
            {"id":"wel","k":"col","p":{"role":"omp.welcome"},"c":[
              {"id":"wel/w","k":"text","p":{"role":"omp.welcome.wordmark","text":"omp"}},
              {"id":"wel/v","k":"text","p":{"role":"omp.welcome.version","text":"v19.5.0"}},
              {"id":"wel/t","k":"text","p":{"role":"omp.welcome.tip-text","text":"Type `/` to browse commands or `@` to reference files"}}
            ]},
            {"id":"n_info","k":"row","p":{"role":"omp.notice.info"},"c":[
              {"id":"n_info/i","k":"icon","p":{"name":"info","tone":"info"}},
              {"id":"n_info/t","k":"text","p":{"spans":[{"t":"Update available"},{"t":" · Run "},{"t":"brew upgrade omp","s":"code"}]}}
            ]},
            {"id":"n_warn","k":"row","p":{"role":"omp.notice.warning"},"c":[
              {"id":"n_warn/i","k":"icon","p":{"name":"warning","tone":"warning"}},
              {"id":"n_warn/t","k":"text","p":{"spans":[{"t":"Context at 84%"},{"t":" · Auto-compaction triggers at 90%"}]}}
            ]},
            {"id":"n_err","k":"row","p":{"role":"omp.notice.error"},"c":[
              {"id":"n_err/i","k":"icon","p":{"name":"error","tone":"error"}},
              {"id":"n_err/t","k":"text","p":{"spans":[{"t":"MCP disconnected"},{"t":" · "},{"t":"victorialogs","s":"code"},{"t":" timed out after 10s"}]}}
            ]},
            {"id":"n_ok","k":"row","p":{"role":"omp.notice.success"},"c":[
              {"id":"n_ok/i","k":"icon","p":{"name":"check","tone":"success"}},
              {"id":"n_ok/t","k":"text","p":{"spans":[{"t":"Reconnected"},{"t":" · Resumed remote mux session"}]}}
            ]},
            {"id":"n_muted","k":"row","p":{"role":"omp.notice.muted"},"c":[
              {"id":"n_muted/i","k":"icon","p":{"name":"doc","tone":"muted"}},
              {"id":"n_muted/t","k":"text","p":{"spans":[{"t":"Read "},{"t":"cterm/Tsp/TspPalette.swift","s":"path"},{"t":" · 542 lines"}]}}
            ]},
            {"id":"recap","k":"row","p":{"role":"omp.recap"},"c":[
              {"id":"recap/t","k":"text","p":{"text":"Recap: audited 50 visual complaint sessions and built the 26-test invariant suite."}}
            ]},
            {"id":"mk_req","k":"row","p":{"role":"omp.marker.request"},"c":[
              {"id":"mk_req/t","k":"text","p":{"text":"stream silent 1m1s · retried"}}
            ]},
            {"id":"mk_srv","k":"row","p":{"role":"omp.marker.served-model"},"c":[
              {"id":"mk_srv/t","k":"text","p":{"text":"served by fallback-route (gemini-4-neon)"}}
            ]},
            {"id":"mk_note","k":"row","p":{"role":"omp.marker.note"},"c":[
              {"id":"mk_note/t","k":"text","p":{"text":"Session branched from checkpoint #4"}}
            ]},
            {"id":"u_syn","k":"card","p":{"role":"omp.user.synthetic","tone":"user"},"c":[
              {"id":"u_syn/m","k":"md","p":{"text":"[System reminder] Verify every changed snapshot visually before yielding."}}
            ]},
            {"id":"a_rew","k":"col","p":{"role":"omp.assistant.rewound"},"c":[
              {"id":"a_rew/tag","k":"badge","p":{"role":"omp.assistant.rewound-tag","text":"↺ rewound","tone":"warning"}},
              {"id":"a_rew/m","k":"md","p":{"text":"This earlier draft response was rewound by TTSR and must visually recede while keeping its badge crisp."}}
            ]},
            {"id":"btw","k":"card","p":{"role":"omp.btw","head":[{"t":"/btw · side question","s":"muted"}]},"c":[
              {"id":"btw/m","k":"md","p":{"text":"Side-channel `/btw` answer renders inside its own compact card without disturbing the main turn."}}
            ]},
            {"id":"err","k":"card","p":{"role":"omp.error","tone":"error","head":[{"t":"Upstream Provider Error","s":"error"}]},"c":[
              {"id":"err/msg","k":"text","p":{"role":"omp.error.message","text":"HTTP 529 Overloaded — primary region temporarily unavailable."}},
              {"id":"err/acts","k":"row","p":{"role":"omp.error.actions"},"c":[
                {"id":"err/a1","k":"row","p":{"role":"omp.error.action","actions":{"click":"retry"}},"c":[
                  {"id":"err/a1/t","k":"text","p":{"text":"Retry now"}}
                ]},
                {"id":"err/a2","k":"row","p":{"role":"omp.error.action","actions":{"click":"dismiss"}},"c":[
                  {"id":"err/a2/t","k":"text","p":{"text":"Dismiss"}}
                ]}
              ]}
            ]}
          ]}]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))
        let view = TspSurfaceView(session: session)
        let window = makeOffscreenWindow(width: 860, height: 960, contentView: view)
        view.renderNow()

        let labels = findAllViews(ofType: NSTextField.self, in: view)
        let joined = labels.map(\.stringValue).joined(separator: " ")
        XCTAssertTrue(joined.contains("omp v19.5.0"), "Rich welcome header must include version")
        XCTAssertTrue(joined.contains("! stream silent 1m1s"), "omp.marker.request must prepend amber '! '")
        XCTAssertTrue(joined.contains("! served by fallback-route"), "omp.marker.served-model must prepend amber '! '")
        XCTAssertTrue(joined.contains("Retry now") && joined.contains("Dismiss"), "omp.error.actions buttons must render")

        // Deliberate choice: rewound prose recedes to 0.45 alpha while its `↺ rewound` badge stays 1.0!
        let rewoundBadge = try XCTUnwrap(findView(tspId: "a_rew/tag", in: view))
        let rewoundProse = try XCTUnwrap(findView(tspId: "a_rew/m", in: view))
        XCTAssertEqual(rewoundBadge.alphaValue, 1.0, accuracy: 0.01)
        XCTAssertEqual(rewoundProse.alphaValue, 0.45, accuracy: 0.01)

        try verifyAndSnapshot("suite_19_system_messages_and_turns", view: view, window: window)
    }

    // MARK: - 20: Agents Hierarchy (All 5 Statuses), Subagent Runs (`omp.run`), & Eval/Tool Rich Rows

    func test20_AgentsHierarchySubagentRunsAndEvalStatuses() throws {
        let session = makeSession(surfaceId: "s:agents", title: "Agents & Runs")
        let frame = #"""
        f;{"sf":"s:agents","s":1,"ops":[
          ["add","main","s:agents",null,{"id":"main","k":"col","p":{"gap":"sm"},"c":[
            {"id":"ag1","k":"agent","p":{"name":"LayoutScout","agent":"scout","status":"running","task":"Scanning TspSurfaceView renderers","badges":[{"text":"gemini-helium","tone":"info"}],"elapsed":14200,"tokens":"18.4K","cost":"$0.03","now":"Reading cterm/Tsp/TspSurfaceView+Renderers.swift","collapsible":true,"collapsed":false},"c":[
              {"id":"ag1/c","k":"text","p":{"text":"Found 38 active kind branches and 42 omp.* role dispatchers.","tone":"muted"}}
            ]},
            {"id":"ag2","k":"agent","p":{"name":"TableWorker","agent":"worker","status":"done","depth":1,"task":"Fixing phantom double-height table rows","badges":[{"text":"verified","tone":"success"}],"elapsed":32800,"tokens":"41.2K","cost":"$0.14"}},
            {"id":"ag3","k":"agent","p":{"name":"SecurityAudit","agent":"reviewer","status":"failed","task":"Inspecting socket permissions","badges":[{"text":"exit 1","tone":"error"}],"elapsed":9100}},
            {"id":"ag4","k":"agent","p":{"name":"SpeculativeCheck","agent":"task","status":"aborted","task":"Cancelled after parent superseded"}},
            {"id":"ag5","k":"agent","p":{"name":"SnapshotDiff","agent":"sonic","status":"pending","task":"Queued to compare 2x Retina PNGs"}},
            {"id":"run1","k":"col","p":{"role":"omp.run","gap":"none"},"c":[
              {"id":"run1/cap","k":"text","p":{"role":"omp.run.caption","text":"xcodebuild -scheme ctermTests test"}},
              {"id":"run1/code","k":"code","p":{"text":"Test Suite 'RequestResponseVerificationSuiteTests' passed.\nExecuted 26 tests, with 0 failures."}},
              {"id":"run1/foot","k":"row","p":{"role":"omp.run.foot"},"c":[
                {"id":"run1/state","k":"text","p":{"role":"omp.run.state","tone":"success","spans":[{"t":"Done"}]}},
                {"id":"run1/facts","k":"text","p":{"role":"omp.run.facts","text":"26 passed · 0 failed"}},
                {"id":"run1/time","k":"elapsed","p":{"role":"omp.run.time","age":5300,"stopped":5300,"format":"short"}}
              ]}
            ]},
            {"id":"ev_phase","k":"row","p":{"role":"omp.tool.eval.status.phase"},"c":[
              {"id":"ev_phase/v","k":"text","p":{"role":"omp.tool.eval.status.verb","text":"Phase 2 · Audit Archive"}}
            ]},
            {"id":"ev_row","k":"row","p":{"role":"omp.tool.eval.status"},"c":[
              {"id":"ev_row/v","k":"text","p":{"role":"omp.tool.eval.status.verb","text":"Scan"}},
              {"id":"ev_row/t","k":"text","p":{"role":"omp.tool.eval.status.target","text":"150 omp sessions"}},
              {"id":"ev_row/f","k":"text","p":{"role":"omp.tool.eval.status.facts","text":"50 visual hits · 1.2s"}}
            ]},
            {"id":"ev_items","k":"text","p":{"role":"omp.tool.eval.status.items","text":"margins, alignment, tofu glyphs, tables, charts"}},
            {"id":"ev_err","k":"row","p":{"role":"omp.tool.eval.status"},"c":[
              {"id":"ev_err/v","k":"text","p":{"role":"omp.tool.eval.status.verb","text":"Retry"}},
              {"id":"ev_err/e","k":"text","p":{"role":"omp.tool.eval.status.error","text":"timeout after 5s"}}
            ]},
            {"id":"tf","k":"col","p":{"role":"omp.tool.files"},"c":[
              {"id":"tf/1","k":"row","p":{"role":"omp.tool.file"},"c":[
                {"id":"tf/1/c","k":"text","p":{"role":"omp.tool.chip","text":"MOD"}},
                {"id":"tf/1/p","k":"text","p":{"spans":[{"t":"cterm/Tsp/TspSurfaceView+Renderers.swift","s":"path"}]}}
              ]}
            ]},
            {"id":"diag","k":"section","p":{"role":"omp.tool.diagnostics","head":[{"t":"Diagnostics (1 warning)","s":"warning"}],"open":true},"c":[
              {"id":"diag/1","k":"row","p":{"role":"omp.tool.diagnostic"},"c":[
                {"id":"diag/1/l","k":"text","p":{"spans":[{"t":"TspPalette.swift:42","s":"path"}]}},
                {"id":"diag/1/m","k":"text","p":{"text":"unused local variable","tone":"warning"}}
              ]}
            ]},
            {"id":"t_notice","k":"text","p":{"role":"omp.tool.notice","text":"Output truncated at 200 lines"}},
            {"id":"t_stats","k":"text","p":{"role":"omp.tool.stats","text":"14 files · 312 lines scanned"}},
            {"id":"t_err","k":"text","p":{"role":"omp.tool.error","text":"warning: fallback path exercised"}}
          ]}]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))
        let view = TspSurfaceView(session: session)
        let window = makeOffscreenWindow(width: 900, height: 900, contentView: view)
        view.renderNow()

        let texts = findAllViews(ofType: NSTextField.self, in: view).map(\.stringValue).joined(separator: " ")
        for expected in ["LayoutScout", "TableWorker", "SecurityAudit", "SpeculativeCheck", "SnapshotDiff", "Done", "Phase 2 · Audit Archive", "150 omp sessions"] {
            XCTAssertTrue(texts.contains(expected), "Missing expected agent/run/eval text '\(expected)'")
        }
        try verifyAndSnapshot("suite_20_agents_runs_and_eval", view: view, window: window)
    }

    // MARK: - 21: Jobs Tree HUD, Activity HUD, HUD Seg Pill, & Multi-Phase Tasks / Todo Reminder

    func test21_JobsActivityAndMultiPhaseTasksHud() throws {
        let session = makeSession(surfaceId: "s:hud", title: "HUDs & Tasks")
        let frame = #"""
        f;{"sf":"s:hud","s":1,"ops":[
          ["add","main","s:hud",null,{"id":"main","k":"col","p":{"gap":"md"},"c":[
            {"id":"todo_full","k":"checklist","p":{"phases":[
              {"id":"p1","title":"Phase 1 · Audit History","collapsed":true,"items":[
                {"id":"1","text":"Scan all 150 sessions","status":"done"},
                {"id":"2","text":"Cluster visual defect classes","status":"done"}
              ]},
              {"id":"p2","title":"Phase 2 · Invariant Suite","collapsed":false,"items":[
                {"id":"3","text":"Fix phantom double-height table rows","status":"done"},
                {"id":"4","text":"Cover 100% of TSP cell types","status":"active"},
                {"id":"5","text":"Wait for external relay host","status":"blocked","note":"Needs Tailscale peer online"},
                {"id":"6","text":"Legacy shim cleanup","status":"dropped"},
                {"id":"7","text":"Visually inspect every snapshot","status":"pending"}
              ]}
            ]}},
            {"id":"todo_rem","k":"checklist","p":{"mode":"reminder","note":"Finish before yielding","phases":[
              {"id":"pr","title":"Open","items":[
                {"id":"r1","text":"Verify diffs","status":"active"},
                {"id":"r2","text":"Verify toasts","status":"pending"},
                {"id":"r3","text":"Verify agents","status":"pending"}
              ]}
            ]}}
          ]}],
          ["add","dock","s:hud",null,{"id":"dock","k":"col","p":{"gap":"xs"},"c":[
            {"id":"hud_seg_row","k":"row","p":{"gap":"sm"},"c":[
              {"id":"hud_seg","k":"row","p":{"role":"omp.hud.seg","aria":"2 jobs running","title":"2 jobs running · passed 248","actions":{"click":"jobs.open"}},"c":[
                {"id":"hud_seg/i","k":"icon","p":{"name":"job","tone":"warning"}},
                {"id":"hud_seg/c","k":"text","p":{"spans":[{"t":"2","s":"num"}]}},
                {"id":"hud_seg/glance","k":"text","p":{"role":"omp.hud.glance","spans":[{"t":"248","s":"num strong"}]}}
              ]}
            ]},
            {"id":"act","k":"row","p":{"role":"omp.hud.activity","align":"center","gap":"sm"},"c":[
              {"id":"act/st","k":"row","p":{"role":"omp.hud.status","align":"center","gap":"xs"},"c":[
                {"id":"act/sp","k":"spinner","p":{"frame":2}},
                {"id":"act/el","k":"elapsed","p":{"age":18400,"format":"short"}},
                {"id":"act/sh","k":"shimmer","p":{"text":"Running verification suite"}}
              ]},
              {"id":"act/todo","k":"checklist","p":{"mode":"hud","role":"omp.hud.todo","phases":[
                {"id":"p1","title":"Suite","items":[
                  {"id":"a","text":"Audit","status":"done"},
                  {"id":"b","text":"Fix tables","status":"done"},
                  {"id":"c","text":"Cover 100% of TSP cell types","status":"active"},
                  {"id":"d","text":"Inspect PNGs","status":"pending"},
                  {"id":"e","text":"Report","status":"pending"}
                ]}
              ]}}
            ]},
            {"id":"jobs","k":"col","p":{"role":"omp.hud.jobs"},"c":[
              {"id":"jobs/j1","k":"row","p":{"role":"omp.hud.job","status":"running","aria":"xcodebuild test"},"c":[
                {"id":"jobs/j1/h","k":"text","p":{"role":"omp.hud.job.hook","spans":[]}},
                {"id":"jobs/j1/d","k":"text","p":{"role":"omp.hud.job.dot","spans":[]}},
                {"id":"jobs/j1/n","k":"text","p":{"role":"omp.hud.job.name","text":"xcodebuild","wrap":"none"}},
                {"id":"jobs/j1/t","k":"text","p":{"role":"omp.hud.job.tail","spans":[{"t":"ctermTests/RequestResponseVerificationSuiteTests","s":"dim"}],"grow":1}},
                {"id":"jobs/j1/e","k":"elapsed","p":{"role":"omp.hud.job.time","age":65000,"format":"short"}}
              ]},
              {"id":"jobs/j2","k":"row","p":{"role":"omp.hud.job","status":"queued"},"c":[
                {"id":"jobs/j2/h","k":"text","p":{"role":"omp.hud.job.hook","spans":[]}},
                {"id":"jobs/j2/d","k":"text","p":{"role":"omp.hud.job.dot.queued","spans":[]}},
                {"id":"jobs/j2/n","k":"text","p":{"role":"omp.hud.job.name","text":"swiftlint"}},
                {"id":"jobs/j2/t","k":"text","p":{"role":"omp.hud.job.tail","spans":[{"t":"queued behind xcodebuild","s":"dim"}],"grow":1}},
                {"id":"jobs/j2/e","k":"elapsed","p":{"role":"omp.hud.job.time","age":2000,"format":"short"}}
              ]},
              {"id":"jobs/more","k":"row","p":{"role":"omp.hud.job.more"},"c":[
                {"id":"jobs/more/h","k":"text","p":{"role":"omp.hud.job.hook","spans":[]}},
                {"id":"jobs/more/t","k":"text","p":{"spans":[{"t":"+3 more","s":"dim"}]}}
              ]}
            ]},
            {"id":"ed","k":"editor","p":{"text":"","placeholder":"Ask"}}
          ]}]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))
        let view = TspSurfaceView(session: session)
        let window = makeOffscreenWindow(width: 820, height: 640, contentView: view)
        view.renderNow()

        // Jobs HUD invariants: 3 lines at exact 20pt height, hooks [false, false, true], dots [running, queued].
        let dock = view.dockContainer
        let hooks = findAllViews(ofType: TspJobHookView.self, in: dock)
        let dots = findAllViews(ofType: TspJobDotView.self, in: dock)
        let jobLines = findAllViews(ofType: TspJobLineView.self, in: dock)
        XCTAssertEqual(hooks.map(\.last), [false, false, true], "Final job line must bend into an elbow")
        XCTAssertEqual(dots.map(\.queued), [false, true], "Running vs queued dot state mismatch")
        XCTAssertEqual(jobLines.count, 3)
        XCTAssertTrue(jobLines.allSatisfy { abs($0.frame.height - TspSurfaceView.hudJobLineHeight) < 0.5 })

        // HUD jobs pill must omit unlabelled `omp.hud.glance` counters (e.g. `248`) while preserving tooltip.
        let hudSeg = try XCTUnwrap(findView(tspId: "hud_seg", in: dock), "hud_seg pill missing")
        let hudSegTexts = findAllViews(ofType: NSTextField.self, in: hudSeg).map(\.stringValue)
        XCTAssertEqual(hudSegTexts, ["2 jobs running"], "HUD jobs pill must not render unlabelled glance counters")
        let hudSegToolTip = hudSeg.toolTip ?? hudSeg.subviews.first?.toolTip
        XCTAssertEqual(hudSegToolTip, "2 jobs running · passed 248", "HUD jobs pill must preserve title tooltip")

        // Tasks full + reminder + HUD todo pill all rendered cleanly (`done` + `dropped` = 2/5).
        let allTexts = findAllViews(ofType: NSTextField.self, in: view).map(\.stringValue).joined(separator: " ")
        XCTAssertFalse(allTexts.contains("248"), "Unlabelled omp.hud.glance counter must not leak into HUD text")
        XCTAssertTrue(allTexts.contains("2/2") && allTexts.contains("2/5"),
                      "Multi-phase and HUD todo counts missing: \(allTexts)")
        XCTAssertTrue(allTexts.contains("3 todos still open"), "Reminder checklist must show open count")

        try verifyAndSnapshot("suite_21_jobs_activity_tasks_hud", view: view, window: window)
    }

    // MARK: - 22: Pending / Queued Prompts & Tool Confirmation Approval Card

    func test22_PendingQueuedPromptsAndToolConfirmApproval() throws {
        var sentEvents: [String] = []
        let session = makeSession(surfaceId: "s:pending", title: "Pending & Confirm") { data in
            sentEvents.append(String(decoding: data, as: UTF8.self))
        }
        let frame = #"""
        f;{"sf":"s:pending","s":1,"ops":[
          ["add","main","s:pending",null,{"id":"main","k":"col","p":{"gap":"sm"},"c":[
            {"id":"u1","k":"card","p":{"role":"omp.user","tone":"user"},"c":[
              {"id":"u1/m","k":"md","p":{"text":"Run the database migration on staging."}},
              {"id":"u1/t","k":"row","p":{"role":"omp.user.tools"},"c":[{"id":"u1/t/time","k":"text","p":{"text":"14:40"}}]}
            ]},
            {"id":"t_confirm","k":"tool","p":{"name":"bash","title":"Bash","target":"kubectl apply -f staging-migration.yaml","targetKind":"command","status":"ask","confirm":{"title":"Approve command"}},"c":[
              {"id":"t_confirm/c","k":"code","p":{"lang":"bash","text":"kubectl --context=staging apply -f staging-migration.yaml"}}
            ]},
            {"id":"u_steer","k":"card","p":{"role":"omp.user","tone":"pending"},"c":[
              {"id":"u_steer/b","k":"row","p":{"gap":"xs","align":"center"},"c":[
                {"id":"u_steer/badge","k":"badge","p":{"text":"QUEUED STEER","tone":"warning"}},
                {"id":"u_steer/hint","k":"text","p":{"text":"Delivered after current tool finishes","tone":"dim"}}
              ]},
              {"id":"u_steer/m","k":"md","p":{"text":"Also dump the dry-run diff before applying."}}
            ]},
            {"id":"u_follow","k":"card","p":{"role":"omp.user","tone":"pending"},"c":[
              {"id":"u_follow/b","k":"row","p":{"gap":"xs","align":"center"},"c":[
                {"id":"u_follow/badge","k":"badge","p":{"text":"FOLLOW-UP #2","tone":"info"}},
                {"id":"u_follow/hint","k":"text","p":{"text":"Queued for next turn","tone":"dim"}}
              ]},
              {"id":"u_follow/m","k":"md","p":{"text":"After staging succeeds, summarize the schema changes in a table."}}
            ]}
          ]}],
          ["add","dock","s:pending",null,{"id":"dock","k":"col","p":{"gap":"xs"},"c":[
            {"id":"q_chip_row","k":"row","p":{"gap":"sm"},"c":[
              {"id":"q_chip","k":"card","p":{"role":"omp.composer.chip","tone":"pending"},"c":[
                {"id":"q_chip/h","k":"text","p":{"text":"2 queued prompts · Alt+Up to edit","tone":"muted"}}
              ]}
            ]},
            {"id":"line","k":"row","p":{"role":"omp.composer.line","gap":"sm"},"c":[
              {"id":"ed","k":"editor","p":{"text":"","placeholder":"Queue another follow-up…","grow":1}},
              {"id":"mic","k":"row","p":{"role":"omp.composer.dictation","tone":"pending","title":"Transcribing audio"}}
            ]}
          ]}],
          ["focus","ed"]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))
        let view = TspSurfaceView(session: session)
        let window = makeOffscreenWindow(width: 820, height: 640, contentView: view)
        view.renderNow()

        // Tool confirmation card MUST show Allow, Always, and Deny buttons!
        let texts = findAllViews(ofType: NSTextField.self, in: view).map(\.stringValue)
        for btn in ["Allow", "Always", "Deny"] {
            XCTAssertTrue(texts.contains(btn), "Tool confirmation card missing '\(btn)' button")
        }
        let joined = texts.joined(separator: " ")
        XCTAssertTrue(joined.contains("QUEUED STEER") && joined.contains("FOLLOW-UP #2"),
                      "Pending/queued prompt cards did not render")
        XCTAssertTrue(joined.contains("2 queued prompts"), "Queued prompt chip did not render")
        let editorBox = try XCTUnwrap(view.nativeEditorView.enclosingScrollView?.superview)
        XCTAssertGreaterThan(editorBox.frame.width, 500, "Composer editor collapsed to sliver (width=\(editorBox.frame.width))")

        try verifyAndSnapshot("suite_22_pending_prompts_and_tool_confirm", view: view, window: window)
    }

    // MARK: - 23: ANSI SGR Output, Rows, Images (Builtin, Real PNG Data URI, Missing Fallback) & LaTeX/Math Text

    func test23_AnsiRowsImagesAndInlineMedia() throws {
        let pngFile = try makeTestPngFile(width: 112, height: 72)
        let ansiText = "\u{1B}[1;32mPASS\u{1B}[0m \u{1B}[36mctermTests/RequestResponseVerificationSuiteTests\u{1B}[0m\n\u{1B}[38;5;214mWARN\u{1B}[0m \u{1B}[4m1 deprecation\u{1B}[0m · \u{1B}[38;2;120;210;255mtruecolor RGB\u{1B}[0m\n\u{1B}[1;31mFAIL\u{1B}[0m simulated error line"
        let escapedAnsi = try jsonEscape(ansiText)
        let row1 = try jsonEscape("\u{1B}[32m●\u{1B}[0m gb200-va11-001   4x GB200   \u{1B}[36mhealthy\u{1B}[0m")
        let row2 = try jsonEscape("\u{1B}[33m●\u{1B}[0m gb200-va11-002   4x GB200   \u{1B}[33mdraining\u{1B}[0m")
        let mathMd = #"""
        ### Inline Math & Styled Formulas

        Inline formula $E = mc^2$ and throughput $\text{tok/s} = \frac{N}{\Delta t}$ alongside block math:

        $$\sum_{i=1}^{n} w_i x_i \le \tau$$
        """#
        let escapedMath = try jsonEscape(mathMd)
        let escapedPath = try jsonEscape(pngFile.path)

        let session = makeSession(surfaceId: "s:media", title: "ANSI, Rows & Images")
        let frame = #"""
        f;{"sf":"s:media","s":1,"ops":[
          ["add","main","s:media",null,{"id":"main","k":"col","p":{"gap":"md"},"c":[
            {"id":"a1","k":"ansi","p":{"text":\#(escapedAnsi)}},
            {"id":"r1","k":"rows","p":{"lines":[\#(row1),\#(row2)]}},
            {"id":"img_row","k":"row","p":{"gap":"md","align":"center"},"c":[
              {"id":"img_omp","k":"image","p":{"builtin":"omp"}},
              {"id":"img_png","k":"image","p":{"path":\#(escapedPath),"w":112,"h":72,"alt":"Generated test badge"}},
              {"id":"img_missing","k":"image","p":{"path":"/nonexistent/path/missing-preview.png","alt":"Missing screenshot"}}
            ]},
            {"id":"m1","k":"md","p":{"text":\#(escapedMath)}}
          ]}]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))
        let view = TspSurfaceView(session: session)
        let window = makeOffscreenWindow(width: 820, height: 640, contentView: view)
        view.renderNow()

        // ANSI must strip raw ESC sequences and apply real SGR foreground colors!
        let ansiLabels = findAllViews(ofType: NSTextField.self, in: try XCTUnwrap(findView(tspId: "a1", in: view)))
        let ansiJoined = ansiLabels.map(\.stringValue).joined(separator: "\n")
        XCTAssertFalse(ansiJoined.contains("\u{1B}["), "Raw ANSI escape codes leaked into rendered label!")
        XCTAssertTrue(ansiJoined.contains("PASS") && ansiJoined.contains("truecolor RGB"))

        // Real PNG file must decode into an NSImageView with real pixel ink!
        let pngBox = try XCTUnwrap(findView(tspId: "img_png", in: view))
        XCTAssertFalse(findAllViews(ofType: NSImageView.self, in: pngBox).isEmpty, "PNG file did not build NSImageView")
        XCTAssertGreaterThan(countInkPixels(in: pngBox).inkPixels, 200, "PNG image rendered blank!")

        try verifyAndSnapshot("suite_23_ansi_rows_images_media", view: view, window: window)
    }

    // MARK: - 24: Floating Toasts (Success, Info, Warning, Error & Actionable Toast)

    func test24_FloatingToastsAllLevelsAndLifecycle() throws {
        let session = makeSession(surfaceId: "s:toast", title: "Toasts")
        let frame1 = #"""
        f;{"sf":"s:toast","s":1,"ops":[
          ["add","main","s:toast",null,{"id":"main","k":"col","p":{"gap":"sm"},"c":[
            {"id":"bg","k":"md","p":{"text":"Background transcript below floating toast."}},
            {"id":"old_t","k":"toast","p":{"text":"Historical reconnect toast stays quiet","tone":"info"}}
          ]}],
          ["add","dock","s:toast",null,{"id":"dock","k":"col","c":[
            {"id":"ed","k":"editor","p":{"text":"","placeholder":"Ask"}}
          ]}],
          ["add","layer","s:toast",null,{"id":"layer","k":"col","c":[]}]
        ]}
        """#
        session.handleApcPayload(Data(frame1.utf8))
        let view = TspSurfaceView(session: session)
        let window = makeOffscreenWindow(width: 760, height: 420, contentView: view)
        view.renderNow()

        // Deliberate choice: toasts already present in initial snapshot stay quiet & consume zero transcript space.
        XCTAssertNil(findView(tspId: "old_t", in: view), "Floating toast must not take inline space in main")
        XCTAssertTrue(findAllViews(ofType: TspToastView.self, in: view).isEmpty,
                      "Initial snapshot toast must not replay on reconnect")

        // Live toasts arriving in subsequent frames float cleanly above the dock across all 4 levels!
        let liveCases: [(seq: Int, id: String, json: String, expectedText: String, expectedStay: Double)] = [
            (2, "t_ok", #"{"id":"t_ok","k":"toast","p":{"text":"Snapshot suite saved","sub":"26/26 scenarios green","tone":"success"}}"#, "Snapshot suite saved", 2200),
            (3, "t_info", #"{"id":"t_info","k":"toast","p":{"text":"Connected to remote mux host","tone":"info"}}"#, "Connected to remote mux host", 5200),
            (4, "t_warn", #"{"id":"t_warn","k":"toast","p":{"text":"Rate limit nearing threshold","tone":"warning"}}"#, "Rate limit nearing threshold", 5200),
            (5, "t_err", #"{"id":"t_err","k":"toast","p":{"text":"Command failed · exit 1","sub":"xcodebuild exited with code 65","tone":"error","action":"undo"}}"#, "Command failed", 6000),
        ]
        for c in liveCases {
            let liveFrame = #"f;{"sf":"s:toast","s":\#(c.seq),"ops":[["add","\#(c.id)","layer",null,\#(c.json)]]}"#
            session.handleApcPayload(Data(liveFrame.utf8))
            view.renderNow()
            let toast = try XCTUnwrap(view.subviews.compactMap { $0 as? TspToastView }.first,
                                      "Live toast '\(c.id)' did not float above dock")
            let tText = findAllViews(ofType: NSTextField.self, in: toast).map(\.stringValue).joined(separator: " ")
            XCTAssertTrue(tText.contains(c.expectedText), "Toast '\(c.id)' text mismatch: \(tText)")
            let doc = try XCTUnwrap(session.activeSurface?.document)
            XCTAssertEqual(TspSurfaceView.toastStayMs(try XCTUnwrap(doc.node(c.id))), c.expectedStay)
        }

        try verifyAndSnapshot("suite_24_floating_toasts", view: view, window: window)
    }

    // MARK: - 25: Complete Sweep of Remaining Native UI Primitives (Zero Untested Switch Cases!)

    func test25_NativeUiPrimitivesCompleteSweep() throws {
        let session = makeSession(surfaceId: "s:prim", title: "UI Primitives")
        let frame = #"""
        f;{"sf":"s:prim","s":1,"ops":[
          ["add","main","s:prim",null,{"id":"main","k":"col","p":{"gap":"md"},"c":[
            {"id":"tabs1","k":"tabs","p":{"active":"metrics","items":[
              {"id":"overview","label":"Overview"},
              {"id":"metrics","label":"Metrics"},
              {"id":"logs","label":[{"t":"Logs ","s":"strong"},{"t":"12","s":"muted"}]}
            ]}},
            {"id":"badges","k":"row","p":{"gap":"sm","align":"center"},"c":[
              {"id":"b1","k":"badge","p":{"text":"accent","tone":"accent"}},
              {"id":"b2","k":"badge","p":{"text":"success","tone":"success"}},
              {"id":"b3","k":"badge","p":{"text":"warning","tone":"warning"}},
              {"id":"b4","k":"badge","p":{"text":"error","tone":"error"}},
              {"id":"b5","k":"badge","p":{"text":"info","tone":"info"}},
              {"id":"b6","k":"badge","p":{"text":"muted","tone":"muted"}}
            ]},
            {"id":"efforts","k":"row","p":{"gap":"md","align":"center"},"c":[
              {"id":"ef1","k":"effort","p":{"level":"minimal"}},
              {"id":"ef2","k":"effort","p":{"level":"low"}},
              {"id":"ef3","k":"effort","p":{"level":"medium"}},
              {"id":"ef4","k":"effort","p":{"level":"high"}},
              {"id":"ef5","k":"effort","p":{"level":"xhigh"}},
              {"id":"rt1","k":"rate","p":{"value":84.6,"unit":"tok/s"}}
            ]},
            {"id":"meters","k":"row","p":{"gap":"md","align":"center"},"c":[
              {"id":"m_ring","k":"meter","p":{"style":"ring","value":0.62,"label":"19s","size":"sm"}},
              {"id":"m_wave_a","k":"meter","p":{"style":"wave","value":0.75,"tone":"accent"}},
              {"id":"m_wave_e","k":"meter","p":{"style":"wave","value":0.85,"tone":"error"}}
            ]},
            {"id":"kbds","k":"row","p":{"gap":"sm","align":"center"},"c":[
              {"id":"k1","k":"kbd","p":{"keys":["cmd","shift","P"]}},
              {"id":"k2","k":"kbd","p":{"keys":["esc"]}},
              {"id":"k3","k":"kbd","p":{"keys":["enter"]}},
              {"id":"k4","k":"kbd","p":{"keys":["tab"]}}
            ]},
            {"id":"icons","k":"row","p":{"gap":"md","align":"center"},"c":[
              {"id":"ic1","k":"icon","p":{"name":"terminal","tone":"accent"}},
              {"id":"ic2","k":"icon","p":{"name":"search","tone":"info"}},
              {"id":"ic3","k":"icon","p":{"name":"pen","tone":"warning"}},
              {"id":"ic4","k":"icon","p":{"name":"globe","tone":"success"}},
              {"id":"ic5","k":"icon","p":{"name":"sparkles","tone":"skill"}},
              {"id":"ic6","k":"icon","p":{"name":"branch","tone":"muted"}}
            ]},
            {"id":"btns","k":"buttons","p":{"gap":"sm"},"c":[
              {"id":"bt1","k":"button","p":{"label":"Apply","tone":"accent","primary":true}},
              {"id":"bt2","k":"button","p":{"label":"Verify","tone":"success"}},
              {"id":"bt3","k":"button","p":{"label":"Delete","tone":"error"}},
              {"id":"bt4","k":"button","p":{"label":"Disabled","disabled":true}},
              {"id":"bt5","k":"row","p":{"role":"omp.btn"},"c":[
                {"id":"bt5/i","k":"icon","p":{"name":"check"}},
                {"id":"bt5/t","k":"text","p":{"text":"Omp Button"}},
                {"id":"bt5/k","k":"kbd","p":{"keys":["enter"]}}
              ]}
            ]},
            {"id":"r_div","k":"rule"},
            {"id":"sp_div","k":"spacer","p":{"size":"sm"}},
            {"id":"emp","k":"empty","p":{"text":"No matching results for current filter."}},
            {"id":"scr","k":"scroll","p":{"maxH":110},"c":[
              {"id":"lst","k":"list","c":[
                {"id":"li1","k":"item","p":{"label":"First list item","detail":"selected","selected":true}},
                {"id":"li2","k":"item","p":{"label":"Second list item","detail":"normal"}},
                {"id":"li3","k":"item","p":{"label":"Third list item","detail":"muted"}}
              ]}
            ]},
            {"id":"st_bar","k":"status","p":{"gap":"md"},"c":[
              {"id":"seg_git","k":"seg","p":{"spans":[{"t":"main","s":"accent"},{"t":" +3 ~1 ?2","s":"muted"}]}},
              {"id":"seg_ctx","k":"seg","p":{"spans":[{"t":"ctx 31%","s":"dim"}]}}
            ]}
          ]}]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))
        let view = TspSurfaceView(session: session)
        let window = makeOffscreenWindow(width: 820, height: 680, contentView: view)
        view.renderNow()

        let texts = findAllViews(ofType: NSTextField.self, in: view).map(\.stringValue).joined(separator: " ")
        for expected in ["Overview", "Metrics", "accent", "success", "19s", "Apply", "Omp Button", "No matching results", "First list item", "main"] {
            XCTAssertTrue(texts.contains(expected), "Primitive sweep missing '\(expected)'")
        }
        try verifyAndSnapshot("suite_25_native_ui_primitives", view: view, window: window)
    }

    // MARK: - 26: Kitchen-Sink End-to-End Session Stress Test (All Request/Response Cells Combined)

    func test26_KitchenSinkFullSessionStressTest() throws {
        let pngFile = try makeTestPngFile(width: 96, height: 56)
        let responseMd = #"""
        ## Root Cause & Verification

        Fixed `TspGridTableView` column width mismatch in `cterm/Tsp/TspSurfaceView+Renderers.swift:5297`[^1].

        > [!TIP] Single Measurement Source
        > Measure both `natural[c]` and `labelHeight` via `NSTextFieldCell.cellSize(forBounds:)`.

        - Eliminated phantom 2-line wrapping on `"macOS + iOS"`
          - Verified across `420pt`, `580pt`, `860pt`, and `1180pt`

        | Check | Cases | Result |
        | --- | ---: | --- |
        | `RequestResponseVerificationSuiteTests` | 26 | PASS |
        | `UiSnapshotTests` | 36 | PASS |

        ```diff cterm/Tsp/TspSurfaceView+Renderers.swift
        @@ -5298,1 +5298,2 @@
        -natural[c] = max(natural[c], ceil(text.size().width) + 4)
        +natural[c] = max(natural[c], singleLineWidth(label, fallback: text))
        ```

        [^1]: Verified visually on 2x Retina offscreen snapshots.
        """#
        let escapedMd = try jsonEscape(responseMd)
        let escapedPath = try jsonEscape(pngFile.path)
        let ansiLine = try jsonEscape("\u{1B}[32m✓\u{1B}[0m 26/26 scenarios green")

        let session = makeSession(surfaceId: "s:sink", title: "Full Session")
        let frame = #"""
        f;{"sf":"s:sink","s":1,"ops":[
          ["add","main","s:sink",null,{"id":"main","k":"col","p":{"gap":"sm"},"c":[
            {"id":"wel","k":"col","p":{"role":"omp.welcome"},"c":[
              {"id":"wel/w","k":"text","p":{"role":"omp.welcome.wordmark","text":"omp"}},
              {"id":"wel/v","k":"text","p":{"role":"omp.welcome.version","text":"v19.5.0"}}
            ]},
            {"id":"not","k":"row","p":{"role":"omp.notice.info"},"c":[
              {"id":"not/i","k":"icon","p":{"name":"info","tone":"info"}},
              {"id":"not/t","k":"text","p":{"spans":[{"t":"Session restored"},{"t":" · Local mux attached"}]}}
            ]},
            {"id":"rec","k":"row","p":{"role":"omp.recap"},"c":[
              {"id":"rec/t","k":"text","p":{"text":"Recap: full request/response visual verification harness active."}}
            ]},
            {"id":"u1","k":"card","p":{"role":"omp.user","tone":"user"},"c":[
              {"id":"u1/m","k":"md","p":{"text":"Audit every visual artifact and verify every cell type."}},
              {"id":"u1/t","k":"row","p":{"role":"omp.user.tools"},"c":[{"id":"u1/t/tm","k":"text","p":{"text":"15:02"}}]}
            ]},
            {"id":"a1","k":"col","p":{"role":"omp.assistant"},"c":[
              {"id":"a1/th","k":"section","p":{"role":"omp.thinking","head":[{"t":"Thought for 2.1s","s":"muted"}],"open":true},"c":[
                {"id":"a1/th/m","k":"md","p":{"text":"Running full cell sweep across markdown, diffs, agents, charts, images, and HUDs."}}
              ]},
              {"id":"a1/t1","k":"tool","p":{"name":"read","title":"Read","target":"cterm/Tsp/TspSurfaceView+Renderers.swift","targetKind":"path","meta":"5508 lines","status":"done","tone":"success"}},
              {"id":"a1/ag","k":"agent","p":{"name":"VisualAudit","agent":"worker","status":"done","task":"Verifying 26 scenarios","elapsed":5400,"tokens":"12.1K","cost":"$0.04"}},
              {"id":"a1/ansi","k":"ansi","p":{"text":\#(ansiLine)}},
              {"id":"a1/img","k":"image","p":{"path":\#(escapedPath),"w":96,"h":56}},
              {"id":"a1/spark","k":"chart","p":{"kind":"spark","token":"success","series":[{"value":2},{"value":4},{"value":6},{"value":8},{"value":10},{"value":14},{"value":17},{"value":26}]}},
              {"id":"a1/m","k":"md","p":{"text":\#(escapedMd)}},
              {"id":"a1/u","k":"row","p":{"role":"omp.turn.usage","gap":"xs"},"c":[
                {"id":"a1/u/cp","k":"button","p":{"role":"omp.turn.copy","icon":"copy"}},
                {"id":"a1/u/tx","k":"text","p":{"text":"· 5.4s · 12.1K tok · $0.04"}}
              ]}
            ]},
            {"id":"mk","k":"row","p":{"role":"omp.marker.request"},"c":[
              {"id":"mk/t","k":"text","p":{"text":"stream recovered after 12s"}}
            ]},
            {"id":"u_pend","k":"card","p":{"role":"omp.user","tone":"pending"},"c":[
              {"id":"u_pend/b","k":"badge","p":{"text":"QUEUED","tone":"warning"}},
              {"id":"u_pend/m","k":"md","p":{"text":"Ship once every snapshot passes inspection."}}
            ]}
          ]}],
          ["add","dock","s:sink",null,{"id":"dock","k":"col","p":{"gap":"xs"},"c":[
            {"id":"act","k":"row","p":{"role":"omp.hud.activity","align":"center","gap":"sm"},"c":[
              {"id":"act/s","k":"row","p":{"role":"omp.hud.status","align":"center","gap":"xs"},"c":[
                {"id":"act/sp","k":"spinner","p":{"frame":1}},
                {"id":"act/el","k":"elapsed","p":{"age":5400,"format":"short"}},
                {"id":"act/sh","k":"shimmer","p":{"text":"Finalizing checks"}}
              ]},
              {"id":"act/td","k":"checklist","p":{"mode":"hud","role":"omp.hud.todo","phases":[
                {"id":"p1","title":"All","items":[
                  {"id":"1","text":"History audit","status":"done"},
                  {"id":"2","text":"26-scenario suite","status":"active"}
                ]}
              ]}}
            ]},
            {"id":"jobs","k":"col","p":{"role":"omp.hud.jobs"},"c":[
              {"id":"jobs/j1","k":"row","p":{"role":"omp.hud.job","status":"running"},"c":[
                {"id":"jobs/j1/h","k":"text","p":{"role":"omp.hud.job.hook","spans":[]}},
                {"id":"jobs/j1/d","k":"text","p":{"role":"omp.hud.job.dot","spans":[]}},
                {"id":"jobs/j1/n","k":"text","p":{"role":"omp.hud.job.name","text":"xcodebuild"}},
                {"id":"jobs/j1/t","k":"text","p":{"role":"omp.hud.job.tail","spans":[{"t":"running 26 scenarios","s":"dim"}],"grow":1}},
                {"id":"jobs/j1/e","k":"elapsed","p":{"role":"omp.hud.job.time","age":5400,"format":"short"}}
              ]}
            ]},
            {"id":"ed","k":"editor","p":{"text":"","placeholder":"Ask"}}
          ]}],
          ["add","layer","s:sink",null,{"id":"layer","k":"col","c":[]}]
        ]}
        """#
        session.handleApcPayload(Data(frame.utf8))
        let view = TspSurfaceView(session: session)
        let window = makeOffscreenWindow(width: 960, height: 1180, contentView: view)
        view.renderNow()
        let liveToast = #"f;{"sf":"s:sink","s":2,"ops":[["add","toast_ok","layer",null,{"id":"toast_ok","k":"toast","p":{"text":"All 26 verification scenarios green","sub":"0 layout violations · 0 tofu glyphs","tone":"success"}}]]}"#
        session.handleApcPayload(Data(liveToast.utf8))
        view.renderNow()

        let ink = countInkPixels(in: view)
        XCTAssertGreaterThan(ink.inkPixels, 2000, "Kitchen-sink session rendered insufficient ink")
        // Deliberate invariant: an inline sparkline/image inside an assistant turn must NEVER crush markdown width!
        let mdView = try XCTUnwrap(findView(tspId: "a1/m", in: view))
        XCTAssertGreaterThan(mdView.frame.width, 820,
                             "Assistant markdown was crushed by sibling intrinsic leaf (width=\(mdView.frame.width))")
        try verifyAndSnapshot("suite_26_kitchen_sink_session", view: view, window: window)
    }
}
