import AppKit
import CoreText
import Foundation
import XCTest

/// Universal pixel- and attribute-level UI invariant auditor invoked automatically by
/// `UiSnapshotTests.renderAndAudit` and `RequestResponseVerificationSuiteTests.verifyAndSnapshot`.
///
/// Catches visual regression classes that frame-only `ViewLayoutAudit` cannot see:
/// 1. Horizontal `.centerY` row icon-to-text & text-to-text vertical ink misalignment (at 2x and 1x).
/// 2. Inline `NSTextAttachment` vertical ink misalignment (both vs surrounding text and icon-vs-text inside pre-rendered pills).
/// 3. Composer footer bar font-size / font-family drift (e.g. accidental `digitFont` or mixed sizes).
/// 4. Duplicate icons in composer paste chips (inline header attachment + separate `NSImageView`).
@MainActor
enum VisualInvariantAudit {
    struct Report {
        var rowInkMisalignments: [String] = []
        var attachmentInkMisalignments: [String] = []
        var pillInternalMisalignments: [String] = []
        var pillLabelBoxMisalignments: [String] = []
        var chromeFontViolations: [String] = []
        var duplicateIconViolations: [String] = []

        var allIssues: [String] {
            rowInkMisalignments
                + attachmentInkMisalignments
                + pillInternalMisalignments
                + pillLabelBoxMisalignments
                + chromeFontViolations
                + duplicateIconViolations
        }

        var isClean: Bool { allIssues.isEmpty }
    }

    static func audit(
        _ root: NSView,
        name: String,
        scales: [CGFloat] = [2.0, 1.0],
        preRendered2x: NSBitmapImageRep? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let report = run(root, scales: scales, preRendered2x: preRendered2x)
        XCTAssertTrue(
            report.rowInkMisalignments.isEmpty,
            "[\(name)] row vertical ink misalignments (\(report.rowInkMisalignments.count)): \(report.rowInkMisalignments.prefix(8).joined(separator: "; "))",
            file: file,
            line: line
        )
        XCTAssertTrue(
            report.attachmentInkMisalignments.isEmpty,
            "[\(name)] inline attachment ink misalignments (\(report.attachmentInkMisalignments.count)): \(report.attachmentInkMisalignments.prefix(8).joined(separator: "; "))",
            file: file,
            line: line
        )
        XCTAssertTrue(
            report.pillInternalMisalignments.isEmpty,
            "[\(name)] pill-internal icon/text ink misalignments (\(report.pillInternalMisalignments.count)): \(report.pillInternalMisalignments.prefix(8).joined(separator: "; "))",
            file: file,
            line: line
        )
        XCTAssertTrue(
            report.pillLabelBoxMisalignments.isEmpty,
            "[\(name)] pill/button label-to-box vertical ink misalignments (\(report.pillLabelBoxMisalignments.count)): \(report.pillLabelBoxMisalignments.prefix(8).joined(separator: "; "))",
            file: file,
            line: line
        )
        XCTAssertTrue(
            report.chromeFontViolations.isEmpty,
            "[\(name)] chrome bar font consistency violations: \(report.chromeFontViolations.prefix(8).joined(separator: "; "))",
            file: file,
            line: line
        )
        XCTAssertTrue(
            report.duplicateIconViolations.isEmpty,
            "[\(name)] duplicate icon violations: \(report.duplicateIconViolations.prefix(8).joined(separator: "; "))",
            file: file,
            line: line
        )
    }

    static func run(
        _ root: NSView,
        scales: [CGFloat] = [2.0, 1.0],
        preRendered2x: NSBitmapImageRep? = nil
    ) -> Report {
        root.layoutSubtreeIfNeeded()
        var report = Report()
        guard root.bounds.width >= 1, root.bounds.height >= 1 else { return report }

        // Pass 5a: Chrome bar font uniformity (`TspComposerBarRow`).
        auditComposerFooterFonts(in: root, report: &report)

        // Pass 5b: Duplicate icons inside paste chips.
        auditDuplicatePasteChipIcons(in: root, report: &report)

        // Pass 2b: Pre-rendered pill internal icon-vs-text ink alignment (scale-independent via the pill NSImage).
        auditInlinePillAttachments(in: root, report: &report)

        // Passes 1 & 2a: Pixel ink alignment at each requested display scale (2x Retina & 1x non-Retina).
        for scale in scales {
            let rep: NSBitmapImageRep? = (scale == 2.0 ? preRendered2x : nil) ?? renderBitmap(of: root, scale: scale)
            guard let rep else { continue }
            let tolerance: CGFloat = scale >= 2.0 ? 1.5 : 1.75
            let pillBoxTolerance: CGFloat = scale >= 2.0 ? 1.25 : 1.5
            auditHorizontalRowInkAlignment(in: root, rep: rep, scale: scale, tolerance: tolerance, report: &report)
            auditTabBarRemoteIconsInkAlignment(in: root, rep: rep, scale: scale, tolerance: tolerance, report: &report)
            auditInlineAttachmentLineAlignment(in: root, rep: rep, scale: scale, tolerance: tolerance, report: &report)
            auditPillLabelBoxCentering(in: root, rep: rep, scale: scale, tolerance: pillBoxTolerance, report: &report)
        }

        return report
    }

    // MARK: - Bitmap Rendering & Ink Measurement

    private static func renderBitmap(of root: NSView, scale: CGFloat) -> NSBitmapImageRep? {
        let bounds = root.bounds
        let pw = max(1, Int(ceil(bounds.width * scale)))
        let ph = max(1, Int(ceil(bounds.height * scale)))
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pw,
            pixelsHigh: ph,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return nil }
        rep.size = bounds.size
        root.cacheDisplay(in: bounds, to: rep)
        return rep
    }

    /// Computes vertical ink band (`minY`, `maxY`, `midY` in root points, top-down) of `rectInRoot` inside `rep`,
    /// measuring foreground pixels that differ from the local background luminance by `> deltaThreshold`.
    private static func inkBand(
        in rectInRoot: NSRect,
        root: NSView,
        rep: NSBitmapImageRep,
        scale: CGFloat,
        deltaThreshold: CGFloat = 0.12
    ) -> (minY: CGFloat, maxY: CGFloat, midY: CGFloat)? {
        let bounds = root.bounds
        let clipped = rectInRoot.intersection(bounds)
        guard clipped.width >= 1, clipped.height >= 1 else { return nil }
        let pw = rep.pixelsWide
        let ph = rep.pixelsHigh
        let x0 = max(0, Int(ceil(clipped.minX * scale)))
        let x1 = min(pw - 1, Int(floor(clipped.maxX * scale)) - 1)
        let topPt = root.isFlipped ? clipped.minY : (bounds.height - clipped.maxY)
        let botPt = root.isFlipped ? clipped.maxY : (bounds.height - clipped.minY)
        let y0 = max(0, Int(ceil(topPt * scale)))
        let y1 = min(ph - 1, Int(floor(botPt * scale)) - 1)
        guard x0 <= x1, y0 <= y1 else { return nil }

        guard rep.bitsPerSample == 8, let base = rep.bitmapData else { return nil }
        let spp = rep.samplesPerPixel
        let bpr = rep.bytesPerRow
        @inline(__always)
        func lumByte(_ px: Int, _ py: Int) -> UInt8 {
            let p = base + py * bpr + px * spp
            return max(p[0], max(p[1], p[2]))
        }
        let bgByte = min(
            min(lumByte(x0, y0), lumByte(x1, y0)),
            min(lumByte(x0, y1), lumByte(x1, y1))
        )
        let threshVal = Double(bgByte) + Double(deltaThreshold) * 255.0
        let threshByte: UInt8 = threshVal >= 255.0 ? 255 : UInt8(threshVal)

        var minY = ph
        var maxY = -1
        for py in y0...y1 {
            let row = base + py * bpr
            var rowHasInk = false
            for px in x0...x1 {
                let p = row + px * spp
                if max(p[0], max(p[1], p[2])) > threshByte {
                    rowHasInk = true
                    break
                }
            }
            if rowHasInk {
                if py < minY { minY = py }
                if py > maxY { maxY = py }
            }
        }
        guard maxY >= minY else { return nil }
        let top = CGFloat(minY) / scale
        let bot = CGFloat(maxY) / scale
        return (top, bot, (top + bot) * 0.5)
    }

    private static func inkMidY(
        in rectInRoot: NSRect,
        root: NSView,
        rep: NSBitmapImageRep,
        scale: CGFloat,
        deltaThreshold: CGFloat = 0.12
    ) -> CGFloat? {
        inkBand(in: rectInRoot, root: root, rep: rep, scale: scale, deltaThreshold: deltaThreshold)?.midY
    }

    /// Measures an icon view's own ink vertical center in `root` coordinates by rendering the
    /// view onto an isolated transparent bitmap (immune to adjacent card borders or backgrounds).
    private static func isolatedIconInkMidY(
        for view: NSView,
        in root: NSView,
        scale: CGFloat
    ) -> CGFloat? {
        let b = view.bounds
        let pw = max(1, Int(ceil(b.width * scale)))
        let ph = max(1, Int(ceil(b.height * scale)))
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pw,
            pixelsHigh: ph,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return nil }
        rep.size = b.size
        view.cacheDisplay(in: b, to: rep)

        guard rep.bitsPerSample == 8, rep.samplesPerPixel >= 4, let base = rep.bitmapData else { return nil }
        let spp = rep.samplesPerPixel
        let bpr = rep.bytesPerRow
        var minY = ph
        var maxY = -1
        for y in 0..<ph {
            let row = base + y * bpr
            var rowHasInk = false
            for x in 0..<pw {
                // Isolated icon bitmaps have alpha == 0 background, so subtle tracks (e.g. 0.11 alpha ring track)
                // still contribute to the icon's true geometric center.
                if row[x * spp + 3] >= 13 {
                    rowHasInk = true
                    break
                }
            }
            if rowHasInk {
                if y < minY { minY = y }
                if y > maxY { maxY = y }
            }
        }
        guard minY <= maxY else { return nil }
        let localMidFromTop = (CGFloat(minY) + CGFloat(maxY) + 1) / (2 * scale)
        let rectInRoot = view.convert(b, to: root)
        let rootTopPt = root.isFlipped ? rectInRoot.minY : (root.bounds.height - rectInRoot.maxY)
        return rootTopPt + localMidFromTop
    }

    /// Cap-height optical center (top-down root points) of a single-line text label, computed from
    /// exact font metrics (`ascender`, `descender`, `capHeight`) so descenders (`p`, `g`, `y`, `$`, `()`)
    /// never skew the baseline comparison.
    private static func textOpticalMidY(
        for tf: NSTextField,
        in root: NSView,
        rep: NSBitmapImageRep,
        scale: CGFloat
    ) -> CGFloat? {
        let rect = tf.convert(tf.bounds, to: root)
        // Confirm the label actually rendered visible ink inside its rect.
        guard let band = inkBand(in: rect, root: root, rep: rep, scale: scale) else { return nil }
        let font = (tf.attributedStringValue.length > 0
            ? tf.attributedStringValue.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
            : nil) ?? tf.font
        guard let font else { return band.midY }
        let textLine = CTLineCreateWithAttributedString(tf.attributedStringValue)
        let capLine = CTLineCreateWithAttributedString(NSAttributedString(string: "H", attributes: [.font: font]))
        let textInk = CTLineGetBoundsWithOptions(textLine, .useGlyphPathBounds)
        let capInk = CTLineGetBoundsWithOptions(capLine, .useGlyphPathBounds)
        guard !textInk.isEmpty, !capInk.isEmpty else { return band.midY }
        // In CoreText (Y-up), descenders make `textInk.midY < capInk.midY`; adding `(textInk.midY - capInk.midY)`
        // to top-down `band.midY` removes descender/overhang skew while keeping real rendered pixel position.
        return band.midY + (textInk.midY - capInk.midY)
    }

    // MARK: - Pass 1: Horizontal .centerY Row Ink Alignment

    private static func isEffectivelyVisible(_ v: NSView, in root: NSView) -> Bool {
        var cur: NSView? = v
        while let view = cur {
            if view.isHidden || view.alphaValue <= 0.001 || view.layer?.isHidden == true { return false }
            if view === root { break }
            cur = view.superview
        }
        return v.bounds.width >= 1 && v.bounds.height >= 1
    }

    private enum RowItemKind {
        case icon(String)
        case text(String, CGFloat) // text snippet, font pointSize
    }

    private static func unwrapSingleChildRowItem(_ view: NSView) -> (NSView, RowItemKind)? {
        if let iv = view as? NSImageView, iv.image != nil, view.bounds.height <= 28 {
            return (iv, .icon(iv.image?.accessibilityDescription ?? String(describing: type(of: iv))))
        }
        if (view is TspGlyphView || view is TspProgressRingView), view.bounds.height <= 28 {
            return (view, .icon(String(describing: type(of: view))))
        }
        if let tf = view as? NSTextField,
           !tf.isEditable,
           !tf.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           (tf.maximumNumberOfLines == 1 || tf.usesSingleLineMode || tf.cell?.wraps == false),
           tf.bounds.height <= 28 {
            let trimmed = tf.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            // Skip pure punctuation / tiny dot separators whose glyph ink is intentionally small/centered differently.
            if trimmed.unicodeScalars.allSatisfy({ !CharacterSet.alphanumerics.contains($0) }) {
                return nil
            }
            let font = (tf.attributedStringValue.length > 0
                ? tf.attributedStringValue.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
                : nil) ?? tf.font
            return (tf, .text(String(trimmed.prefix(20)), font?.pointSize ?? 13))
        }
        // Unwrap single-child wrappers (`inkCenteredWrapper`, `TspInteractiveBox`, `FlippedView`).
        if view.subviews.count == 1, !(view is NSControl), !(view is NSScrollView), view.bounds.height <= 30 {
            return unwrapSingleChildRowItem(view.subviews[0])
        }
        return nil
    }

    private static func auditHorizontalRowInkAlignment(
        in root: NSView,
        rep: NSBitmapImageRep,
        scale: CGFloat,
        tolerance: CGFloat,
        report: inout Report
    ) {
        func walk(_ v: NSView) {
            guard isEffectivelyVisible(v, in: root) else { return }
            if let stack = v as? NSStackView,
               stack.orientation == .horizontal,
               stack.alignment == .centerY {
                let items = stack.arrangedSubviews.compactMap { sub -> (NSView, RowItemKind)? in
                    guard isEffectivelyVisible(sub, in: root) else { return nil }
                    return unwrapSingleChildRowItem(sub)
                }
                if items.count >= 2 {
                    let measured: [(view: NSView, kind: RowItemKind, midY: CGFloat)] = items.compactMap { item in
                        if let tf = item.0 as? NSTextField {
                            guard let mid = textOpticalMidY(for: tf, in: root, rep: rep, scale: scale) else { return nil }
                            return (item.0, item.1, mid)
                        }
                        let mid: CGFloat?
                        if case .icon = item.1 {
                            mid = isolatedIconInkMidY(for: item.0, in: root, scale: scale)
                        } else {
                            let rect = item.0.convert(item.0.bounds, to: root)
                            mid = inkMidY(in: rect, root: root, rep: rep, scale: scale)
                        }
                        guard let mid else { return nil }
                        return (item.0, item.1, mid)
                    }
                    // Compare each icon against the nearest single-line text in the same row.
                    let texts = measured.filter { if case .text = $0.kind { return true }; return false }
                    if let refText = texts.first {
                        for entry in measured {
                            switch entry.kind {
                            case .icon(let iconDesc):
                                let delta = abs(entry.midY - refText.midY)
                                if delta > tolerance {
                                    let textLabel: String
                                    if case .text(let s, _) = refText.kind { textLabel = s } else { textLabel = "" }
                                    report.rowInkMisalignments.append(
                                        "icon '\(iconDesc)' vs '\(textLabel)' off by \(String(format: "%.2f", delta))pt at \(Int(scale))x (iconMidY=\(String(format: "%.1f", entry.midY)) textMidY=\(String(format: "%.1f", refText.midY)))"
                                    )
                                }
                            case .text(let snippet, let ptSize):
                                if case .text(let refSnippet, let refPt) = refText.kind,
                                   entry.view !== refText.view,
                                   abs(ptSize - refPt) <= 0.1 {
                                    let delta = abs(entry.midY - refText.midY)
                                    if delta > tolerance {
                                        report.rowInkMisalignments.append(
                                            "text '\(snippet)' vs '\(refSnippet)' off by \(String(format: "%.2f", delta))pt at \(Int(scale))x"
                                        )
                                    }
                                }
                            }
                        }
                    }
                }
            }
            for sub in v.subviews { walk(sub) }
        }
        walk(root)
    }

    /// Checks `TabBarView`'s remote server label + route/update icons (laid out manually, not in an NSStackView).
    private static func auditTabBarRemoteIconsInkAlignment(
        in root: NSView,
        rep: NSBitmapImageRep,
        scale: CGFloat,
        tolerance: CGFloat,
        report: inout Report
    ) {
        func walk(_ v: NSView) {
            guard isEffectivelyVisible(v, in: root) else { return }
            if let tabBar = v as? TabBarView, let serverName = tabBar.serverName, !serverName.isEmpty {
                let labels = tabBar.subviews.compactMap { $0 as? NSTextField }.filter {
                    isEffectivelyVisible($0, in: root) && $0.stringValue == serverName
                }
                let icons = tabBar.subviews.compactMap { $0 as? NSImageView }.filter {
                    isEffectivelyVisible($0, in: root) && $0.image != nil
                }
                if let serverLbl = labels.first,
                   let lblMid = inkMidY(in: serverLbl.convert(serverLbl.bounds, to: root), root: root, rep: rep, scale: scale) {
                    for icon in icons {
                        if let iconMid = inkMidY(in: icon.convert(icon.bounds, to: root), root: root, rep: rep, scale: scale) {
                            let delta = abs(iconMid - lblMid)
                            if delta > tolerance {
                                report.rowInkMisalignments.append(
                                    "TabBar remote icon '\(icon.toolTip ?? "icon")' vs '\(serverName)' off by \(String(format: "%.2f", delta))pt at \(Int(scale))x"
                                )
                            }
                        }
                    }
                }
            }
            for sub in v.subviews { walk(sub) }
        }
        walk(root)
    }

    // MARK: - Pass 2: Inline NSTextAttachment & Pill-Internal Ink Alignment

    /// Checks pre-rendered inline pill `NSImage`s (like `[photo #1]` or `[INFERENCE]`) for internal
    /// icon-vs-text vertical ink alignment by splitting left icon ink band vs right text ink band.
    private static func auditInlinePillAttachments(in root: NSView, report: inout Report) {
        func walk(_ v: NSView) {
            guard isEffectivelyVisible(v, in: root) else { return }
            if let tf = v as? NSTextField {
                let attr = tf.attributedStringValue
                let full = NSRange(location: 0, length: attr.length)
                attr.enumerateAttribute(.attachment, in: full, options: []) { value, range, _ in
                    guard let att = value as? NSTextAttachment,
                          let img = att.image,
                          img.size.width > img.size.height * 1.4,
                          img.size.height >= 12,
                          img.size.height <= 32 else { return }
                    let tip = (attr.attribute(.tspToolTip, at: range.location, effectiveRange: nil) as? String) ?? "pill"
                    guard let issue = checkPillImageInternalAlignment(img, label: tip) else { return }
                    report.pillInternalMisalignments.append(issue)
                }
            }
            for sub in v.subviews { walk(sub) }
        }
        walk(root)
    }

    private static func checkPillImageInternalAlignment(_ image: NSImage, label: String) -> String? {
        let scale: CGFloat = 2.0
        let pw = max(1, Int(ceil(image.size.width * scale)))
        let ph = max(1, Int(ceil(image.size.height * scale)))
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: pw, pixelsHigh: ph,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) else { return nil }
        rep.size = image.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(origin: .zero, size: image.size))
        NSGraphicsContext.restoreGraphicsState()

        // Find columns with foreground ink (higher alpha/luminance than the translucent pill fill).
        // Interior pill fill is around alpha ~0.13; foreground icon/text glyphs have alpha >= 0.45.
        var colHasInk = [Bool](repeating: false, count: pw)
        var colMinY = [Int](repeating: ph, count: pw)
        var colMaxY = [Int](repeating: -1, count: pw)
        // Skip 2px outer border ring where stroke may live.
        let inset = 4
        guard pw > inset * 2, ph > inset * 2,
              rep.bitsPerSample == 8, rep.samplesPerPixel >= 4,
              let base = rep.bitmapData else { return nil }
        let spp = rep.samplesPerPixel
        let bpr = rep.bytesPerRow
        for py in inset..<(ph - inset) {
            let row = base + py * bpr
            for px in inset..<(pw - inset) {
                if row[px * spp + 3] > 114 {
                    colHasInk[px] = true
                    if py < colMinY[px] { colMinY[px] = py }
                    if py > colMaxY[px] { colMaxY[px] = py }
                }
            }
        }
        // Group contiguous ink columns into horizontal runs (e.g. [icon] gap [text]).
        var runs: [(start: Int, end: Int, minY: Int, maxY: Int)] = []
        var curStart: Int?
        var curMinY = ph
        var curMaxY = -1
        for px in inset..<(pw - inset) {
            if colHasInk[px] {
                if curStart == nil { curStart = px; curMinY = ph; curMaxY = -1 }
                curMinY = min(curMinY, colMinY[px])
                curMaxY = max(curMaxY, colMaxY[px])
            } else if let s = curStart {
                runs.append((s, px - 1, curMinY, curMaxY))
                curStart = nil
            }
        }
        if let s = curStart {
            runs.append((s, pw - inset - 1, curMinY, curMaxY))
        }
        // Need at least 2 distinct bands separated by a clear horizontal gap (>= 2px at 2x = 1pt)
        // where the first band is an icon-sized glyph (width <= height * 1.4).
        guard runs.count >= 2 else { return nil }
        let first = runs[0]
        let firstWidthPt = CGFloat(first.end - first.start + 1) / scale
        guard firstWidthPt <= image.size.height * 1.4 else { return nil }
        let restMinY = runs.dropFirst().map(\.minY).min() ?? ph
        let restMaxY = runs.dropFirst().map(\.maxY).max() ?? -1
        guard restMaxY >= restMinY else { return nil }
        let iconMidY = CGFloat(first.minY + first.maxY) / (2.0 * scale)
        let textMidY = CGFloat(restMinY + restMaxY) / (2.0 * scale)
        let delta = abs(iconMidY - textMidY)
        guard delta > 1.25 else { return nil }
        return "pill '\(label)' internal icon vs text off by \(String(format: "%.2f", delta))pt (iconMidY=\(String(format: "%.1f", iconMidY)) textMidY=\(String(format: "%.1f", textMidY)))"
    }

    /// Checks inline `NSTextAttachment` vertical alignment against adjacent text on the same line.
    private static func auditInlineAttachmentLineAlignment(
        in root: NSView,
        rep: NSBitmapImageRep,
        scale: CGFloat,
        tolerance: CGFloat,
        report: inout Report
    ) {
        func walk(_ v: NSView) {
            guard isEffectivelyVisible(v, in: root) else { return }
            if let tf = v as? NSTextField, !tf.isEditable, tf.bounds.width >= 20, tf.bounds.height >= 10 {
                let attr = tf.attributedStringValue
                let full = NSRange(location: 0, length: attr.length)
                var hasAttachment = false
                attr.enumerateAttribute(.attachment, in: full, options: []) { val, _, stop in
                    if val != nil { hasAttachment = true; stop.pointee = true }
                }
                if hasAttachment {
                    let storage = NSTextStorage(attributedString: attr)
                    let lm = NSLayoutManager()
                    let tc = NSTextContainer(size: NSSize(width: tf.bounds.width, height: CGFloat.greatestFiniteMagnitude))
                    tc.lineFragmentPadding = 0
                    lm.addTextContainer(tc)
                    storage.addLayoutManager(lm)
                    lm.ensureLayout(for: tc)

                    let tfRectInRoot = tf.convert(tf.bounds, to: root)
                    attr.enumerateAttribute(.attachment, in: full, options: []) { val, range, _ in
                        guard val is NSTextAttachment else { return }
                        // Superscript footnote pills (`[^1]`, tooltip "Source …") are intentionally raised.
                        if let tip = attr.attribute(.tspToolTip, at: range.location, effectiveRange: nil) as? String,
                           tip.hasPrefix("Source ") {
                            return
                        }
                        let glyphRange = lm.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
                        guard glyphRange.length > 0 else { return }
                        var lineRange = NSRange(location: 0, length: 0)
                        let lineRect = lm.lineFragmentRect(forGlyphAt: glyphRange.location, effectiveRange: &lineRange)
                        let attRect = lm.boundingRect(forGlyphRange: glyphRange, in: tc)
                        // Find an alphanumeric text run on the same line right after (or before) this attachment.
                        let lineCharRange = lm.characterRange(forGlyphRange: lineRange, actualGlyphRange: nil)
                        let ns = attr.string as NSString
                        var textRunRange: NSRange?
                        let afterStart = NSMaxRange(range)
                        let lineEnd = NSMaxRange(lineCharRange)
                        if afterStart < lineEnd {
                            var cur = afterStart
                            while cur < lineEnd {
                                let ch = ns.character(at: cur)
                                if let scalar = UnicodeScalar(ch), CharacterSet.alphanumerics.contains(scalar) {
                                    let runEnd = min(lineEnd, cur + 8)
                                    textRunRange = NSRange(location: cur, length: runEnd - cur)
                                    break
                                }
                                cur += 1
                            }
                        }
                        guard let textRange = textRunRange else { return }
                        let textGlyphs = lm.glyphRange(forCharacterRange: textRange, actualCharacterRange: nil)
                        guard textGlyphs.length > 0 else { return }
                        let textRect = lm.boundingRect(forGlyphRange: textGlyphs, in: tc)
                        guard textRect.width >= 3, attRect.width >= 3 else { return }
                        // Convert text-container coords (top-down inside `tf`) to `root` coords.
                        let attRootRect = NSRect(
                            x: tfRectInRoot.minX + attRect.minX,
                            y: root.isFlipped ? (tfRectInRoot.minY + lineRect.minY) : (tfRectInRoot.maxY - lineRect.maxY),
                            width: attRect.width,
                            height: lineRect.height
                        )
                        let txtRootRect = NSRect(
                            x: tfRectInRoot.minX + textRect.minX,
                            y: root.isFlipped ? (tfRectInRoot.minY + lineRect.minY) : (tfRectInRoot.maxY - lineRect.maxY),
                            width: textRect.width,
                            height: lineRect.height
                        )
                        if let attMid = inkMidY(in: attRootRect, root: root, rep: rep, scale: scale),
                           let txtMid = inkMidY(in: txtRootRect, root: root, rep: rep, scale: scale) {
                            let delta = abs(attMid - txtMid)
                            if delta > tolerance {
                                let snippet = ns.substring(with: textRange).trimmingCharacters(in: .whitespacesAndNewlines)
                                report.attachmentInkMisalignments.append(
                                    "inline attachment before '\(snippet)' off by \(String(format: "%.2f", delta))pt at \(Int(scale))x (attMidY=\(String(format: "%.1f", attMid)) txtMidY=\(String(format: "%.1f", txtMid)))"
                                )
                            }
                        }
                    }
                }
            }
            for sub in v.subviews { walk(sub) }
        }
        walk(root)
    }

    // MARK: - Pass 5: Chrome Bar Font Uniformity & Duplicate Icons

    private static func auditComposerFooterFonts(in root: NSView, report: inout Report) {
        func collectLabels(in view: NSView) -> [NSTextField] {
            var out: [NSTextField] = []
            if !isEffectivelyVisible(view, in: root) { return out }
            if let tf = view as? NSTextField, !tf.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                out.append(tf)
            }
            for sub in view.subviews { out.append(contentsOf: collectLabels(in: sub)) }
            return out
        }

        func walk(_ v: NSView) {
            guard isEffectivelyVisible(v, in: root) else { return }
            if let barRow = v as? TspComposerBarRow {
                let labels = collectLabels(in: barRow)
                var expectedFontName: String?
                for lbl in labels {
                    let font = (lbl.attributedStringValue.length > 0
                        ? lbl.attributedStringValue.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
                        : nil) ?? lbl.font
                    guard let font else { continue }
                    if abs(font.pointSize - TspSurfaceView.composerFooterFontSize) > 0.05 {
                        report.chromeFontViolations.append(
                            "composer footer '\(lbl.stringValue)' size=\(font.pointSize)pt != \(TspSurfaceView.composerFooterFontSize)pt"
                        )
                    }
                    if let expected = expectedFontName {
                        if font.fontName != expected {
                            report.chromeFontViolations.append(
                                "composer footer '\(lbl.stringValue)' font=\(font.fontName) != \(expected)"
                            )
                        }
                    } else {
                        expectedFontName = font.fontName
                    }
                }
            }
            for sub in v.subviews { walk(sub) }
        }
        walk(root)
    }

    // MARK: - Pass 3: Pill / Button / Badge / Chip Label-to-Box Vertical Ink Centering

    private static func hasVisiblePillChrome(_ view: NSView) -> Bool {
        guard view.wantsLayer, let layer = view.layer else { return false }
        let hasBorder = layer.borderWidth >= 0.5 && (layer.borderColor?.alpha ?? 0) >= 0.05
        let hasRoundedFill = layer.cornerRadius >= 3 && (layer.backgroundColor?.alpha ?? 0) >= 0.04
        return hasBorder || hasRoundedFill
    }

    private static func auditPillLabelBoxCentering(
        in root: NSView,
        rep: NSBitmapImageRep,
        scale: CGFloat,
        tolerance: CGFloat,
        report: inout Report
    ) {
        let ascenderChars = CharacterSet(charactersIn: "bdfhklt")
        let descenderChars = CharacterSet(charactersIn: "gjpqy")

        func collectVisibleTextFields(in view: NSView) -> (labels: [NSTextField], hasEditable: Bool, hasNestedPill: Bool) {
            var labels: [NSTextField] = []
            var hasEditable = false
            var hasNestedPill = false
            func scan(_ v: NSView) {
                guard isEffectivelyVisible(v, in: root) else { return }
                if v !== view && hasVisiblePillChrome(v) && v.bounds.height >= 12 && v.bounds.height <= 36 {
                    hasNestedPill = true
                }
                if v is NSTextView {
                    hasEditable = true
                    return
                }
                if let tf = v as? NSTextField {
                    if tf.isEditable {
                        hasEditable = true
                    } else if !tf.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        labels.append(tf)
                    }
                    return
                }
                for sub in v.subviews { scan(sub) }
            }
            for sub in view.subviews { scan(sub) }
            return (labels, hasEditable, hasNestedPill)
        }

        func walk(_ v: NSView) {
            guard isEffectivelyVisible(v, in: root) else { return }
            let h = v.bounds.height
            let w = v.bounds.width
            if !(v is NSControl),
               !(v is NSScrollView),
               !(v is NSTextView),
               !(v is TabBarView),
               h >= 12 && h <= 36,
               w >= 10 && w <= 340,
               hasVisiblePillChrome(v) {
                let info = collectVisibleTextFields(in: v)
                if !info.hasEditable && !info.hasNestedPill && info.labels.count == 1 {
                    let tf = info.labels[0]
                    let isSingleLine = tf.maximumNumberOfLines == 1 || tf.usesSingleLineMode || tf.cell?.wraps == false
                    let trimmed = tf.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                    if isSingleLine && !trimmed.isEmpty && tf.bounds.height <= 28 {
                        let boxRectInRoot = v.convert(v.bounds, to: root)
                        let boxTop = root.isFlipped ? boxRectInRoot.minY : (root.bounds.height - boxRectInRoot.maxY)
                        let boxMidY = boxTop + boxRectInRoot.height * 0.5

                        let isPureSymbol = trimmed.unicodeScalars.allSatisfy { !CharacterSet.alphanumerics.contains($0) }
                        let isXHeightOnly = !isPureSymbol
                            && !trimmed.unicodeScalars.contains { CharacterSet.uppercaseLetters.contains($0) }
                            && !trimmed.unicodeScalars.contains { CharacterSet.decimalDigits.contains($0) }
                            && !trimmed.unicodeScalars.contains { ascenderChars.contains($0) }
                            && !trimmed.unicodeScalars.contains { descenderChars.contains($0) }

                        let rawMidY = isolatedIconInkMidY(for: tf, in: root, scale: scale)
                        let labelMidY: CGFloat?
                        if isPureSymbol || isXHeightOnly {
                            labelMidY = rawMidY
                        } else if let rawMidY {
                            let font = (tf.attributedStringValue.length > 0
                                ? tf.attributedStringValue.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
                                : nil) ?? tf.font
                            if let font {
                                let textLine = CTLineCreateWithAttributedString(tf.attributedStringValue)
                                let capLine = CTLineCreateWithAttributedString(NSAttributedString(string: "H", attributes: [.font: font]))
                                let textInk = CTLineGetBoundsWithOptions(textLine, .useGlyphPathBounds)
                                let capInk = CTLineGetBoundsWithOptions(capLine, .useGlyphPathBounds)
                                labelMidY = (!textInk.isEmpty && !capInk.isEmpty) ? (rawMidY + (textInk.midY - capInk.midY)) : rawMidY
                            } else {
                                labelMidY = rawMidY
                            }
                        } else {
                            labelMidY = nil
                        }

                        if let labelMidY {
                            let delta = labelMidY - boxMidY
                            if abs(delta) > tolerance {
                                let dir = delta > 0 ? "low" : "high"
                                report.pillLabelBoxMisalignments.append(
                                    "pill '\(String(trimmed.prefix(24)))' ink is \(String(format: "%.2f", abs(delta)))pt \(dir) inside \(String(format: "%.1f", h))pt box at \(Int(scale))x (inkMidY=\(String(format: "%.1f", labelMidY)) boxMidY=\(String(format: "%.1f", boxMidY)))"
                                )
                            }
                        }
                    }
                }
            }
            for sub in v.subviews { walk(sub) }
        }
        walk(root)
    }

    private static func auditDuplicatePasteChipIcons(in root: NSView, report: inout Report) {
        func walk(_ v: NSView) {
            guard isEffectivelyVisible(v, in: root) else { return }
            if let box = v as? TspInteractiveBox,
               let id = box.identifier?.rawValue,
               id.hasPrefix("tsp:"),
               box.toolTip == "Click to preview or edit pasted text" {
                var hasInlineHeaderAttachment = false
                var imageViewCount = 0
                func scan(_ sub: NSView) {
                    if sub is NSImageView { imageViewCount += 1 }
                    if let tf = sub as? NSTextField {
                        let attr = tf.attributedStringValue
                        attr.enumerateAttribute(.attachment, in: NSRange(location: 0, length: attr.length), options: []) { val, _, stop in
                            if val != nil { hasInlineHeaderAttachment = true; stop.pointee = true }
                        }
                    }
                    for c in sub.subviews { scan(c) }
                }
                scan(box)
                if hasInlineHeaderAttachment && imageViewCount > 0 {
                    report.duplicateIconViolations.append(
                        "paste chip [\(id)] has both inline header attachment icon and \(imageViewCount) NSImageView subview(s)"
                    )
                }
            }
            for sub in v.subviews { walk(sub) }
        }
        walk(root)
    }
}
