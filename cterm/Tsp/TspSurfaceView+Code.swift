import AppKit

// MARK: - Diff model

/// A parsed `diff` node: hunks of context/added/removed lines with old/new line numbers.
struct TspDiffModel: Equatable {
    enum Kind: Equatable { case ctx, add, del }

    struct Line: Equatable {
        var kind: Kind
        var text: String
        var old: Int?
        var new: Int?
    }

    struct Hunk: Equatable {
        var oldStart: Int
        var newStart: Int
        /// Function context after the closing `@@` (trimmed), drawn on the fold row.
        var head: String
        var lines: [Line]

        /// First old line after this hunk.
        var oldEnd: Int { oldStart + lines.reduce(0) { $0 + ($1.kind == .add ? 0 : 1) } }
    }

    var hunks: [Hunk]

    var isEmpty: Bool { hunks.allSatisfy(\.lines.isEmpty) }

    var maxLineNumber: Int {
        hunks.reduce(0) { acc, hunk in
            hunk.lines.reduce(acc) { max($0, $1.old ?? 0, $1.new ?? 0) }
        }
    }

    /// `hunks` (when an array) wins over `text`.
    init(props: [String: TspValue]) {
        if let hunks = props["hunks"]?.arrayValue {
            self.hunks = hunks.map { value in
                let obj = value.objectValue ?? [:]
                let lines = obj["lines"]?.arrayValue?.compactMap(\.stringValue) ?? []
                return Self.makeHunk(
                    oldStart: Int(obj["oldStart"]?.numberValue ?? 1),
                    newStart: Int(obj["newStart"]?.numberValue ?? 1),
                    head: "",
                    raw: lines[...]
                )
            }
        } else {
            self = Self.parse(props["text"]?.stringValue ?? props["patch"]?.stringValue ?? "")
        }
    }

    init(hunks: [Hunk]) { self.hunks = hunks }

    private static func makeHunk(oldStart: Int, newStart: Int, head: String, raw: ArraySlice<String>) -> Hunk {
        var old = oldStart
        var new = newStart
        var lines: [Line] = []
        lines.reserveCapacity(raw.count)
        for line in raw {
            guard let first = line.first else {
                lines.append(Line(kind: .ctx, text: "", old: old, new: new))
                old += 1
                new += 1
                continue
            }
            switch first {
            case "\\":
                continue
            case "+":
                lines.append(Line(kind: .add, text: String(line.dropFirst()), old: nil, new: new))
                new += 1
            case "-":
                lines.append(Line(kind: .del, text: String(line.dropFirst()), old: old, new: nil))
                old += 1
            case " ":
                lines.append(Line(kind: .ctx, text: String(line.dropFirst()), old: old, new: new))
                old += 1
                new += 1
            default:
                lines.append(Line(kind: .ctx, text: line, old: old, new: new))
                old += 1
                new += 1
            }
        }
        return Hunk(oldStart: oldStart, newStart: newStart, head: head, lines: lines)
    }

    private static let headerPrefixes = [
        "diff --git ", "index ", "--- a/", "+++ b/", "--- /dev/null", "+++ /dev/null",
        "new file mode", "deleted file mode", "similarity index", "rename from", "rename to", "old mode", "new mode",
    ]

    /// `@@ -a,b +c,d @@ head` → (a, b, c, d, head).
    static func parseHunkHeader(_ line: String) -> (Int, Int, Int, Int, String)? {
        guard line.hasPrefix("@@") else { return nil }
        let body = line.dropFirst(2)
        guard let close = body.range(of: "@@") else { return nil }
        let ranges = body[..<close.lowerBound].split(separator: " ")
        guard ranges.count >= 2, ranges[0].hasPrefix("-"), ranges[1].hasPrefix("+") else { return nil }
        func pair(_ s: Substring) -> (Int, Int)? {
            let parts = s.dropFirst().split(separator: ",", omittingEmptySubsequences: false)
            guard let a = Int(parts[0]) else { return nil }
            return (a, parts.count > 1 ? Int(parts[1]) ?? 1 : 1)
        }
        guard let (a, b) = pair(ranges[0]), let (c, d) = pair(ranges[1]) else { return nil }
        let head = body[close.upperBound...].trimmingCharacters(in: .whitespaces)
        return (a, b, c, d, head)
    }

    static func parse(_ text: String) -> TspDiffModel {
        var lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        if text.hasSuffix("\n") { lines.removeLast() }
        guard !lines.isEmpty, !(lines.count == 1 && lines[0].isEmpty) else { return TspDiffModel(hunks: []) }

        if !lines.contains(where: { parseHunkHeader($0) != nil }) {
            let body = lines.drop { line in headerPrefixes.contains { line.hasPrefix($0) } }
            return TspDiffModel(hunks: [makeHunk(oldStart: 1, newStart: 1, head: "", raw: body)])
        }

        var hunks: [Hunk] = []
        var current: (Int, Int, String, Int, Int)? // oldStart, newStart, head, oldLeft, newLeft
        var raw: [String] = []
        func flush() {
            if let cur = current {
                hunks.append(makeHunk(oldStart: cur.0, newStart: cur.1, head: cur.2, raw: raw[...]))
            }
            raw.removeAll(keepingCapacity: true)
            current = nil
        }
        for line in lines {
            if let (a, b, c, d, head) = parseHunkHeader(line) {
                flush()
                current = (a, c, head, b, d)
                continue
            }
            guard var cur = current else { continue }
            // A counted hunk that is complete ends at the next header line (another file's `diff --git`).
            if cur.3 <= 0 && cur.4 <= 0 {
                if line.hasPrefix("\\") { continue }
                flush()
                continue
            }
            raw.append(line)
            switch line.first {
            case "+": cur.4 -= 1
            case "-": cur.3 -= 1
            case "\\": break
            default:
                cur.3 -= 1
                cur.4 -= 1
            }
            current = cur
        }
        flush()
        return TspDiffModel(hunks: hunks)
    }
}

// MARK: - Word-level emphasis

enum TspWordDiff {
    static let maxBytes = 1000

    private enum TokenClass { case word, space, other }

    private static func tokenize(_ units: [UInt16]) -> [Range<Int>] {
        var out: [Range<Int>] = []
        var i = 0
        func cls(_ c: UInt16) -> TokenClass {
            if c == 32 || c == 9 { return .space }
            if TspSyntaxHighlighter.isIdentPart(c) { return .word }
            return .other
        }
        while i < units.count {
            let k = cls(units[i])
            var j = i + 1
            if k != .other {
                while j < units.count, cls(units[j]) == k { j += 1 }
            }
            out.append(i ..< j)
            i = j
        }
        return out
    }

    /// UTF-16 ranges changed on each side of a paired removed/added line, or nil when the pair is
    /// too long, blank, or changed nearly everywhere (whole-line tint suffices).
    static func changes(old: String, new: String) -> (old: [NSRange], new: [NSRange])? {
        guard old.utf8.count <= maxBytes, new.utf8.count <= maxBytes else { return nil }
        let oldTrim = old.trimmingCharacters(in: .whitespaces)
        let newTrim = new.trimmingCharacters(in: .whitespaces)
        guard !oldTrim.isEmpty, !newTrim.isEmpty, old != new else { return nil }
        let a = Array(old.utf16)
        let b = Array(new.utf16)
        let ta = tokenize(a)
        let tb = tokenize(b)
        guard ta.count <= 600, tb.count <= 600 else { return nil }
        var ids: [ArraySlice<UInt16>: Int] = [:]
        let ia = ta.map { r -> Int in
            let key = a[r]
            if let id = ids[key] { return id }
            ids[key] = ids.count
            return ids.count - 1
        }
        let ib = tb.map { r -> Int in
            let key = b[r]
            if let id = ids[key] { return id }
            ids[key] = ids.count
            return ids.count - 1
        }
        // LCS table (suffix lengths).
        let n = ia.count, m = ib.count
        var dp = [Int32](repeating: 0, count: (n + 1) * (m + 1))
        let w = m + 1
        if n > 0 && m > 0 {
            for i in stride(from: n - 1, through: 0, by: -1) {
                for j in stride(from: m - 1, through: 0, by: -1) {
                    dp[i * w + j] = ia[i] == ib[j] ? dp[(i + 1) * w + j + 1] + 1 : max(dp[(i + 1) * w + j], dp[i * w + j + 1])
                }
            }
        }
        var keepA = [Bool](repeating: false, count: n)
        var keepB = [Bool](repeating: false, count: m)
        var i = 0, j = 0
        while i < n && j < m {
            if ia[i] == ib[j] {
                keepA[i] = true
                keepB[j] = true
                i += 1
                j += 1
            } else if dp[(i + 1) * w + j] >= dp[i * w + j + 1] {
                i += 1
            } else {
                j += 1
            }
        }
        func marks(_ units: [UInt16], _ tokens: [Range<Int>], _ keep: [Bool]) -> [NSRange] {
            var out: [NSRange] = []
            for (k, r) in tokens.enumerated() where !keep[k] {
                if units[r].allSatisfy({ $0 == 32 || $0 == 9 }) { continue }
                if let last = out.last {
                    let gapStart = last.location + last.length
                    if units[gapStart ..< r.lowerBound].allSatisfy({ $0 == 32 || $0 == 9 }) {
                        out[out.count - 1].length = r.upperBound - last.location
                        continue
                    }
                }
                out.append(NSRange(location: r.lowerBound, length: r.count))
            }
            return out
        }
        let ma = marks(a, ta, keepA)
        let mb = marks(b, tb, keepB)
        let sumA = ma.reduce(0) { $0 + $1.length }
        let sumB = mb.reduce(0) { $0 + $1.length }
        if sumA * 10 > oldTrim.utf16.count * 7 && sumB * 10 > newTrim.utf16.count * 7 { return nil }
        if ma.isEmpty && mb.isEmpty { return nil }
        return (ma, mb)
    }
}

// MARK: - Line rows view (gutter + markers + tints around one selectable label)

struct TspCodeRow {
    enum Gap {
        /// A `…` in the gutter (non-consecutive `nums`).
        case ellipsis
        /// `⋯ N unchanged lines  fn …` with a hairline (between diff hunks).
        case fold(NSAttributedString)
    }

    var text: NSAttributedString
    var gutter: String?
    var gutterColor: NSColor = TspPalette.dim
    var marker: String?
    var markerColor: NSColor = TspPalette.dim
    var tint: NSColor?
    var wash: [NSColor] = []
    var bar: NSColor?
    var gapBefore: Gap?
}

/// Draws gutters, markers, row tints (spanning every wrapped line of a row) and gap rows around a
/// single selectable label holding the rows' text, so selection/copy yields only code.
final class TspCodeLinesView: NSView {
    struct Metrics {
        var font: NSFont
        var lineHeight: CGFloat
        var cellWidth: CGFloat
    }

    static let codeMetrics: Metrics = {
        let font = TspPalette.monoFont(size: 11.5, weight: .regular)
        let cw = ("0" as NSString).size(withAttributes: [.font: font]).width
        return Metrics(font: font, lineHeight: 17, cellWidth: cw)
    }()

    let rows: [TspCodeRow]
    let metrics: Metrics
    let gutterWidth: CGFloat
    let markerWidth: CGFloat
    let textInsetLeft: CGFloat
    let textInsetRight: CGFloat
    let verticalPadding: CGFloat
    let wraps: Bool
    /// Draw fold-row labels (split diffs draw them on the left half only).
    var drawsFoldLabels = true
    /// Background of rows that only pad the other split half.
    var shadedRows: Set<Int> = []

    let label: NSTextField
    private let clip = FlippedView()
    private var rowPadding: [CGFloat]
    private var attributed: NSAttributedString?
    private var rowRanges: [NSRange] = []
    private var geometry: [(top: CGFloat, bottom: CGFloat, lineTop: CGFloat)] = []
    private var measuredWidth: CGFloat = -1
    private var contentHeight: CGFloat = 0
    private var contentWidth: CGFloat = 0
    private var panX: CGFloat = 0
    private var lastLayoutSize: NSSize = .zero
    private var scrollLatch = TspScrollAxisLatch()

    static let gapHeight: CGFloat = 23

    override var isFlipped: Bool { true }

    init(
        rows: [TspCodeRow],
        label: NSTextField,
        metrics: Metrics = TspCodeLinesView.codeMetrics,
        gutterDigits: Int,
        gutterPadding: CGFloat,
        showsMarkers: Bool,
        textInsetLeft: CGFloat,
        textInsetRight: CGFloat = 9,
        verticalPadding: CGFloat = 3,
        wraps: Bool
    ) {
        self.rows = rows
        self.label = label
        self.metrics = metrics
        gutterWidth = gutterDigits > 0 ? CGFloat(gutterDigits) * metrics.cellWidth + gutterPadding : 0
        markerWidth = showsMarkers ? 2 * metrics.cellWidth : 0
        self.textInsetLeft = textInsetLeft
        self.textInsetRight = textInsetRight
        self.verticalPadding = verticalPadding
        self.wraps = wraps
        rowPadding = Array(repeating: 0, count: rows.count)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.init(1), for: .horizontal)
        clip.wantsLayer = true
        clip.layer?.masksToBounds = true
        addSubview(clip)
        label.translatesAutoresizingMaskIntoConstraints = true
        label.usesSingleLineMode = false
        label.maximumNumberOfLines = 0
        if !wraps {
            label.cell?.wraps = false
            label.cell?.isScrollable = false
            label.lineBreakMode = .byClipping
        }
        clip.addSubview(label)
        rebuildText()
        contentHeight = CGFloat(rows.count) * metrics.lineHeight
            + CGFloat(rows.filter { $0.gapBefore != nil }.count) * Self.gapHeight
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    var textX: CGFloat { gutterWidth + markerWidth + textInsetLeft }

    private func paragraphStyle(spacingBefore: CGFloat, spacingAfter: CGFloat) -> NSParagraphStyle {
        let p = NSMutableParagraphStyle()
        p.minimumLineHeight = metrics.lineHeight
        p.maximumLineHeight = metrics.lineHeight
        p.paragraphSpacingBefore = spacingBefore
        p.paragraphSpacing = spacingAfter
        p.lineBreakMode = wraps ? .byWordWrapping : .byClipping
        p.tabStops = []
        p.defaultTabInterval = 3 * metrics.cellWidth
        return p
    }

    private var baselineOffset: CGFloat {
        // Center glyphs in the fixed line box (TextKit puts the slack above the text).
        let natural = metrics.font.ascender - metrics.font.descender
        return -max(0, metrics.lineHeight - natural) / 2 + 0.5
    }

    private func rebuildText() {
        let out = NSMutableAttributedString()
        rowRanges.removeAll(keepingCapacity: true)
        let offset = baselineOffset
        for (i, row) in rows.enumerated() {
            let start = out.length
            out.append(row.text)
            let textLen = out.length - start
            if i < rows.count - 1 { out.append(NSAttributedString(string: "\n")) }
            let full = NSRange(location: start, length: out.length - start)
            rowRanges.append(NSRange(location: start, length: textLen))
            let before: CGFloat = (i > 0 && row.gapBefore != nil) ? Self.gapHeight : 0
            out.addAttribute(.paragraphStyle, value: paragraphStyle(spacingBefore: before, spacingAfter: rowPadding[i]), range: full)
            if offset != 0 { out.addAttribute(.baselineOffset, value: offset, range: full) }
            if full.length > textLen {
                out.addAttribute(.font, value: metrics.font, range: NSRange(location: start + textLen, length: full.length - textLen))
            }
        }
        attributed = out
        label.attributedStringValue = out
        measuredWidth = -1
    }

    // MARK: Measurement

    private static let storage = NSTextStorage()
    private static let container: NSTextContainer = {
        let tc = NSTextContainer(containerSize: NSSize(width: 100, height: CGFloat.greatestFiniteMagnitude))
        tc.lineFragmentPadding = 2
        return tc
    }()
    private static let layoutManager: NSLayoutManager = {
        let lm = NSLayoutManager()
        lm.addTextContainer(container)
        storage.addLayoutManager(lm)
        return lm
    }()

    private func textWidth(forWidth width: CGFloat) -> CGFloat {
        max(20, width - textX - textInsetRight)
    }

    /// Lays the rows out at `width` with the shared TextKit stack the label's cell mirrors.
    private func measure(width: CGFloat) {
        guard let attributed else { return }
        let lm = Self.layoutManager
        Self.container.containerSize = NSSize(
            width: wraps ? textWidth(forWidth: width) + 4 : 1_000_000,
            height: .greatestFiniteMagnitude
        )
        Self.storage.setAttributedString(attributed)
        lm.ensureLayout(for: Self.container)
        geometry.removeAll(keepingCapacity: true)
        var maxBottom: CGFloat = 0
        for (i, range) in rowRanges.enumerated() {
            let charLen = i < rowRanges.count - 1 ? range.length + 1 : range.length
            let first: NSRect
            let last: NSRect
            if charLen == 0 {
                let extra = lm.extraLineFragmentRect
                first = extra
                last = extra
            } else {
                let glyphs = lm.glyphRange(forCharacterRange: NSRange(location: range.location, length: charLen), actualCharacterRange: nil)
                first = lm.lineFragmentRect(forGlyphAt: glyphs.location, effectiveRange: nil)
                last = lm.lineFragmentRect(forGlyphAt: max(glyphs.location, NSMaxRange(glyphs) - 1), effectiveRange: nil)
            }
            let before: CGFloat = (i > 0 && rows[i].gapBefore != nil) ? Self.gapHeight : 0
            let lineTop = first.minY + before
            let bottom = max(last.maxY, lineTop + metrics.lineHeight)
            geometry.append((top: lineTop, bottom: bottom, lineTop: lineTop))
            maxBottom = max(maxBottom, bottom)
        }
        contentHeight = ceil(maxBottom)
        contentWidth = ceil(lm.usedRect(for: Self.container).width)
        measuredWidth = width
    }

    /// Natural row heights (without split padding) at `width`.
    func naturalRowHeights(forWidth width: CGFloat) -> [CGFloat] {
        if measuredWidth != width { measure(width: width) }
        return geometry.enumerated().map { i, g in g.bottom - g.top - rowPadding[i] }
    }

    func setRowPadding(_ padding: [CGFloat]) {
        guard padding != rowPadding else { return }
        rowPadding = padding
        rebuildText()
        needsLayout = true
        needsDisplay = true
    }

    func height(forWidth width: CGFloat) -> CGFloat {
        if abs(measuredWidth - width) > 0.25 { measure(width: width) }
        return contentHeight + 2 * verticalPadding
    }

    override var intrinsicContentSize: NSSize {
        let height = bounds.width > 0
            ? height(forWidth: bounds.width)
            : contentHeight + 2 * verticalPadding
        return NSSize(width: NSView.noIntrinsicMetric, height: height)
    }

    override func layout() {
        super.layout()
        let width = bounds.width
        guard width > 0 else { return }
        let oldHeight = contentHeight
        let remeasured = abs(measuredWidth - width) > 0.25
        if remeasured { measure(width: width) }
        if abs(oldHeight - contentHeight) > 0.25 { invalidateIntrinsicContentSize() }
        let clipWidth = max(0, width - textX + 2)
        clip.frame = NSRect(x: textX - 2, y: verticalPadding, width: clipWidth, height: contentHeight + 4)
        let labelWidth = wraps ? textWidth(forWidth: width) + 4 : max(contentWidth + 4, clipWidth)
        panX = min(panX, max(0, labelWidth - clipWidth))
        label.frame = NSRect(x: -panX, y: 0, width: labelWidth, height: contentHeight + 4)
        // Layout passes reach every code view in an item; repaint only when the drawn geometry moved.
        if remeasured || bounds.size != lastLayoutSize { needsDisplay = true }
        lastLayoutSize = bounds.size
    }

    override func scrollWheel(with event: NSEvent) {
        let maxPan = max(0, label.frame.width - clip.bounds.width)
        let route = scrollLatch.route(event, canPan: !wraps && maxPan > 0.5)
        if let dx = route.panX {
            panX = min(max(0, panX - dx), maxPan)
            label.frame.origin.x = -panX
        }
        if route.forward { super.scrollWheel(with: event) }
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        if abs(measuredWidth - bounds.width) > 0.25, bounds.width > 0 { measure(width: bounds.width) }
        let width = bounds.width
        let lh = metrics.lineHeight
        let gutterStyle = NSMutableParagraphStyle()
        gutterStyle.alignment = .right
        gutterStyle.minimumLineHeight = lh
        gutterStyle.maximumLineHeight = lh
        let offset = baselineOffset
        for (i, row) in rows.enumerated() where i < geometry.count {
            let g = geometry[i]
            let rect = NSRect(x: 0, y: g.top + verticalPadding, width: width, height: g.bottom - g.top)
            guard rect.maxY >= dirtyRect.minY - Self.gapHeight, rect.minY <= dirtyRect.maxY else { continue }
            if shadedRows.contains(i) {
                TspAskStyle.fill.withAlphaComponent(0.035).setFill()
                rect.fill()
            }
            if row.wash.count == 1 {
                row.wash[0].setFill()
                rect.fill()
            } else if row.wash.count > 1, let gradient = NSGradient(colors: row.wash) {
                gradient.draw(in: rect, angle: 0)
            } else if let tint = row.tint {
                tint.setFill()
                rect.fill()
            }
            if let bar = row.bar {
                bar.setFill()
                NSRect(x: 0, y: rect.minY, width: 2, height: rect.height).fill()
            }
            let lineRect = NSRect(x: 0, y: g.lineTop + verticalPadding, width: 0, height: lh)
            if let gutter = row.gutter, gutterWidth > 0 {
                let gutterRight = markerWidth > 0 ? 6 : 10
                NSAttributedString(string: gutter, attributes: [
                    .font: metrics.font,
                    .foregroundColor: row.gutterColor,
                    .paragraphStyle: gutterStyle,
                    .baselineOffset: offset,
                ]).draw(with: NSRect(x: 0, y: lineRect.minY, width: gutterWidth - CGFloat(gutterRight), height: lh),
                        options: [.usesLineFragmentOrigin])
            }
            if let marker = row.marker, markerWidth > 0 {
                let center = NSMutableParagraphStyle()
                center.alignment = .center
                center.minimumLineHeight = lh
                center.maximumLineHeight = lh
                NSAttributedString(string: marker, attributes: [
                    .font: metrics.font,
                    .foregroundColor: row.markerColor,
                    .paragraphStyle: center,
                    .baselineOffset: offset,
                ]).draw(with: NSRect(x: gutterWidth, y: lineRect.minY, width: markerWidth, height: lh),
                        options: [.usesLineFragmentOrigin])
            }
            if i > 0, let gap = row.gapBefore {
                let gapTop = rect.minY - Self.gapHeight
                switch gap {
                case .ellipsis:
                    let gw = gutterWidth > 0 ? gutterWidth - 10 : 10 + metrics.cellWidth
                    NSAttributedString(string: "…", attributes: [
                        .font: metrics.font,
                        .foregroundColor: TspPalette.dim,
                        .paragraphStyle: gutterStyle,
                        .baselineOffset: offset,
                    ]).draw(with: NSRect(x: 0, y: gapTop + (Self.gapHeight - lh) / 2, width: gw, height: lh),
                            options: [.usesLineFragmentOrigin])
                case let .fold(text):
                    let midY = gapTop + Self.gapHeight / 2
                    var ruleX: CGFloat = 0
                    if drawsFoldLabels {
                        let size = text.size()
                        text.draw(at: NSPoint(x: gutterWidth + 2, y: midY - size.height / 2))
                        ruleX = gutterWidth + 2 + size.width + 8
                    }
                    TspAskStyle.hairline.setFill()
                    NSRect(x: ruleX, y: floor(midY), width: max(0, width - ruleX - 8), height: 1).fill()
                }
            }
        }
    }
}

// MARK: - Split diff (two halves with equalized row heights)

final class TspSplitDiffView: NSView {
    let left: TspCodeLinesView
    let right: TspCodeLinesView
    private var measuredWidth: CGFloat = -1
    private var contentHeight: CGFloat = 0

    override var isFlipped: Bool { true }

    init(left: TspCodeLinesView, right: TspCodeLinesView) {
        self.left = left
        self.right = right
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        left.translatesAutoresizingMaskIntoConstraints = true
        right.translatesAutoresizingMaskIntoConstraints = true
        right.drawsFoldLabels = false
        addSubview(left)
        addSubview(right)
        contentHeight = left.height(forWidth: 400)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func height(forWidth width: CGFloat) -> CGFloat {
        if abs(measuredWidth - width) > 0.25 { equalize(width: width) }
        return contentHeight
    }

    private func halves(_ width: CGFloat) -> (CGFloat, CGFloat) {
        let lw = floor((width - 1) / 2)
        return (lw, width - lw - 1)
    }

    private func equalize(width: CGFloat) {
        let (lw, rw) = halves(width)
        let lh = left.naturalRowHeights(forWidth: lw)
        let rh = right.naturalRowHeights(forWidth: rw)
        var lp: [CGFloat] = []
        var rp: [CGFloat] = []
        for i in 0 ..< min(lh.count, rh.count) {
            let m = max(lh[i], rh[i])
            lp.append(m - lh[i])
            rp.append(m - rh[i])
        }
        left.setRowPadding(lp)
        right.setRowPadding(rp)
        contentHeight = max(left.height(forWidth: lw), right.height(forWidth: rw))
        measuredWidth = width
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: bounds.width > 0 ? height(forWidth: bounds.width) : contentHeight)
    }

    override func layout() {
        super.layout()
        guard bounds.width > 0 else { return }
        let old = contentHeight
        if abs(measuredWidth - bounds.width) > 0.25 { equalize(width: bounds.width) }
        if abs(old - contentHeight) > 0.25 { invalidateIntrinsicContentSize() }
        let (lw, rw) = halves(bounds.width)
        left.frame = NSRect(x: 0, y: 0, width: lw, height: contentHeight)
        right.frame = NSRect(x: lw + 1, y: 0, width: rw, height: contentHeight)
    }

    override func draw(_ dirtyRect: NSRect) {
        TspAskStyle.hairline.setFill()
        NSRect(x: floor((bounds.width - 1) / 2), y: 0, width: 1, height: bounds.height).fill()
    }
}

/// A diff drawn unified or side by side (`mode:"split"`). `auto` and an absent `mode` stay
/// unified; omp asks for `split` explicitly when it wants columns.
final class TspDiffContainerView: NSView {
    private let unified: TspCodeLinesView?
    private let split: TspSplitDiffView?
    private var contentHeight: CGFloat = 0
    private var measuredWidth: CGFloat = -1

    override var isFlipped: Bool { true }

    init(split isSplit: Bool, makeUnified: @MainActor () -> TspCodeLinesView, makeSplit: @MainActor () -> TspSplitDiffView) {
        unified = isSplit ? nil : makeUnified()
        split = isSplit ? makeSplit() : nil
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.init(1), for: .horizontal)
        let child: NSView = split ?? unified!
        contentHeight = childHeight(width: 400)
        child.translatesAutoresizingMaskIntoConstraints = true
        addSubview(child)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    var isShowingSplit: Bool { split != nil }

    private func childHeight(width: CGFloat) -> CGFloat {
        split?.height(forWidth: width) ?? unified?.height(forWidth: width) ?? 0
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: bounds.width > 0 ? childHeight(width: bounds.width) : contentHeight)
    }

    override func layout() {
        super.layout()
        let width = bounds.width
        guard width > 0 else { return }
        let old = contentHeight
        contentHeight = childHeight(width: width)
        if abs(old - contentHeight) > 0.25 || measuredWidth < 0 { invalidateIntrinsicContentSize() }
        measuredWidth = width
        subviews.first?.frame = NSRect(x: 0, y: 0, width: width, height: contentHeight)
    }
}

// MARK: - Renderers

extension TspSurfaceView {
    static let codeLineByteCap = 4096

    /// Command text of a `shell` node, drawn as tern's plain renderer does: each presentation row's
    /// segments joined, failures marked `×`; Pseudo rows indent by `depth` and append `meta`. Output
    /// is not part of it: the run box's sibling `ansi` segment shows that.
    static func shellCommandText(_ node: TspNode) -> (text: String, raw: Bool) {
        let presentation = node.props["presentation"]
        let raw = presentation?["preferences"]?["view"]?.stringValue == "raw"
        var lines: [String] = []
        for row in presentation?["rows"]?.arrayValue ?? [] {
            let own = row["node"]?.stringValue
            let rowFailed = row["state"]?.stringValue == "fail"
            var command = ""
            var failed = Set<String>()
            var marked = false
            var gutter = false
            for segment in row["segments"]?.arrayValue ?? [] {
                let execution = segment["executionNode"]?.stringValue ?? segment["node"]?.stringValue ?? own
                if segment["state"]?.stringValue == "fail", !(execution.map(failed.contains) ?? false) {
                    marked = true
                    if command.isEmpty && rowFailed { gutter = true } else { command += "× " }
                    if let execution { failed.insert(execution) }
                }
                command += segment["text"]?.stringValue ?? ""
            }
            if command.hasSuffix("\n") { command.removeLast() }
            if command.hasSuffix("\r") { command.removeLast() }
            for watch in row["annotations"]?.arrayValue ?? [] {
                command += "  ‹\(watch["name"]?.stringValue ?? "") = \(watch["value"]?.stringValue ?? "")›"
            }
            let glyph = gutter || (rowFailed && !marked) ? "× " : ""
            if raw {
                lines.append(glyph + command)
            } else {
                let depth = max(0, row["depth"]?.intValue ?? 0)
                let meta = row["meta"]?.stringValue.flatMap { $0.isEmpty ? nil : "  \($0)" } ?? ""
                lines.append(glyph + String(repeating: "  ", count: depth) + command + meta)
            }
        }
        return (lines.joined(separator: "\n"), raw)
    }

    /// A `code` stand-in for a `shell` node: same id and parent, so preview clamps, folds and
    /// run-box flushing resolve exactly as for a plain command.
    static func shellCodeNode(_ node: TspNode) -> TspNode {
        let (text, raw) = shellCommandText(node)
        var props: [String: TspValue] = ["text": .string(text), "wrap": .bool(true)]
        props["lang"] = raw ? node.props["lang"] ?? .string("bash") : .string("python")
        for key in ["role", "preview", "hidden"] {
            if let value = node.props[key] { props[key] = value }
        }
        return TspNode(id: node.id, kind: "code", props: props, parentId: node.parentId, version: node.version, nowMs: 0)
    }

    /// Nearest ancestor that flattens a diff (tool body, card or section).
    func diffIsFlush(_ node: TspNode, in doc: TspDocument?) -> Bool {
        guard let doc else { return false }
        var cursor = node.parentId.flatMap { doc.node($0) }
        while let current = cursor {
            if ["tool", "card", "section"].contains(current.kind) || current.role?.hasPrefix("omp.run") == true {
                return true
            }
            cursor = current.parentId.flatMap { doc.node($0) }
        }
        return false
    }

    /// Splits `text` into lines and returns each line's attributed text with syntax colors.
    /// Lines longer than `codeLineByteCap` bytes are cut with a dim `… N more characters`.
    static func highlightedLines(
        _ lines: [String],
        language: TspSyntaxLanguage?,
        font: NSFont,
        color: NSColor,
        detectURLs: Bool = true
    ) -> [NSAttributedString] {
        let joined = lines.joined(separator: "\n")
        let full = NSMutableAttributedString(string: joined, attributes: [.font: font, .foregroundColor: color])
        if let language {
            TspSyntaxHighlighter.apply(TspSyntaxHighlighter.spans(for: joined, language: language), to: full)
        }
        if detectURLs {
            TspTextFormatter.applyDetectedURLs(to: full)
        }
        var out: [NSAttributedString] = []
        out.reserveCapacity(lines.count)
        var loc = 0
        for line in lines {
            let len = line.utf16.count
            let piece = full.attributedSubstring(from: NSRange(location: loc, length: len))
            loc += len + 1
            if line.utf8.count > codeLineByteCap {
                var cut = line.utf8.index(line.utf8.startIndex, offsetBy: codeLineByteCap)
                while cut > line.startIndex, String.Index(cut, within: line) == nil { cut = line.utf8.index(before: cut) }
                let keepLen = line[..<cut].utf16.count
                let m = NSMutableAttributedString(attributedString: piece.attributedSubstring(from: NSRange(location: 0, length: keepLen)))
                let rest = line.utf8.count - line[..<cut].utf8.count
                m.append(NSAttributedString(string: "  … \(rest) more characters", attributes: [
                    .font: font,
                    .foregroundColor: TspPalette.dim,
                ]))
                out.append(m)
            } else {
                out.append(piece)
            }
        }
        return out
    }

    private static func splitLines(_ text: String) -> [String] {
        var lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        if lines.count > 1, lines.last == "" { lines.removeLast() }
        return lines
    }

    // MARK: code

    struct CodeMark {
        var tone: String?
        var heat: Double?
        var wash: [Double]
        var ranges: [(Int, Int)]
    }

    private static func parseMarks(_ value: TspValue?) -> [Int: CodeMark] {
        var out: [Int: CodeMark] = [:]
        for item in value?.arrayValue ?? [] {
            guard let obj = item.objectValue, let line = obj["line"]?.numberValue else { continue }
            let heat = obj["heat"]?.numberValue
            let wash = obj["wash"]?.arrayValue?.map { $0.numberValue ?? 0 } ?? []
            var tone = obj["tone"]?.stringValue
            if tone == nil, heat == nil, wash.isEmpty { tone = "accent" }
            let ranges = obj["ranges"]?.arrayValue?.compactMap { r -> (Int, Int)? in
                guard let pair = r.arrayValue, pair.count == 2,
                      let a = pair[0].numberValue, let b = pair[1].numberValue else { return nil }
                return (Int(a), Int(b))
            } ?? []
            out[Int(line)] = CodeMark(tone: tone, heat: heat, wash: wash, ranges: ranges)
        }
        return out
    }

    /// Ten-step amber→red wash (level 0 draws nothing).
    static func washColor(level: Int) -> NSColor {
        let alphas: [CGFloat] = [0, 0.05, 0.07, 0.09, 0.11, 0.14, 0.17, 0.20, 0.23, 0.27, 0.32]
        let l = min(max(level, 0), 10)
        let base = TspPalette.warning.blended(withFraction: CGFloat(l) / 10, of: TspPalette.error) ?? TspPalette.warning
        return base.withAlphaComponent(alphas[l])
    }

    private static func heatLevel(_ v: Double) -> Int {
        guard v.isFinite else { return 0 }
        return Int((min(max(v, 0), 1) * 10).rounded())
    }

    /// Rows for a `code` node: numbering (`numbers`/`start`/`nums`), gap rows, marks, highlighting.
    func codeRows(_ node: TspNode, lines: [String]) -> (rows: [TspCodeRow], digits: Int, numbered: Bool) {
        let p = node.props
        let metrics = TspCodeLinesView.codeMetrics
        let language = TspSyntaxHighlighter.language(lang: p["lang"]?.stringValue, path: p["path"]?.stringValue)
        let texts = Self.highlightedLines(lines, language: language, font: metrics.font, color: TspPalette.fg)
        let numbered = p["numbers"]?.boolValue == true
        let start = Int(p["start"]?.numberValue ?? 1)
        var numbers = (0 ..< lines.count).map { start + $0 }
        var usesNums = false
        if let nums = p["nums"]?.arrayValue?.compactMap(\.numberValue).map({ Int($0) }),
           !lines.isEmpty, nums.count == lines.count, zip(nums, nums.dropFirst()).allSatisfy({ $0 < $1 }) {
            numbers = nums
            usesNums = true
        }
        let marks = Self.parseMarks(p["marks"])
        let anyAccent = marks.values.contains { $0.tone == "accent" }
        let accentBar = TspPalette.accent.withAlphaComponent(0.7)
        var rows: [TspCodeRow] = []
        rows.reserveCapacity(lines.count)
        for (i, text) in texts.enumerated() {
            let num = numbers[i]
            let mark = marks[num]
            var row = TspCodeRow(text: text)
            if numbered { row.gutter = String(num) }
            if usesNums, i > 0, num != numbers[i - 1] + 1,
               !(marks[numbers[i - 1]]?.tone == "accent" && mark?.tone == "accent") {
                row.gapBefore = .ellipsis
            }
            let washed: Bool
            if let mark {
                let washValues = mark.wash.isEmpty ? (mark.heat.map { [$0] } ?? []) : mark.wash
                let levels = washValues.map(Self.heatLevel)
                washed = levels.contains { $0 > 0 }
                if washed { row.wash = levels.map(Self.washColor(level:)) }
                if let tone = mark.tone {
                    if tone == "accent" {
                        row.bar = accentBar
                        row.gutterColor = TspPalette.accent
                    } else {
                        let c = TspPalette.color(forTone: tone)
                        row.bar = c.withAlphaComponent(0.7)
                        row.gutterColor = c
                        if !washed { row.tint = c.withAlphaComponent(0.11) }
                    }
                }
                if !mark.ranges.isEmpty {
                    let m = NSMutableAttributedString(attributedString: text)
                    let line = lines[i]
                    let utf8 = Array(line.utf8)
                    let emColor = (mark.tone.map { $0 == "accent" ? TspPalette.accent : TspPalette.color(forTone: $0) } ?? TspPalette.accent)
                        .withAlphaComponent(0.30)
                    for (a, b) in mark.ranges {
                        let lo = min(max(a, 0), utf8.count)
                        let hi = min(max(b, lo), utf8.count)
                        guard hi > lo else { continue }
                        let pre = String(decoding: utf8[..<lo], as: UTF8.self).utf16.count
                        let mid = String(decoding: utf8[lo ..< hi], as: UTF8.self).utf16.count
                        let r = NSRange(location: pre, length: min(mid, m.length - pre))
                        if r.length > 0 { m.addAttribute(.backgroundColor, value: emColor, range: r) }
                    }
                    row.text = m
                }
            } else {
                washed = false
            }
            if anyAccent, mark?.tone != "accent" {
                // Search hits: the other lines step back.
                let m = NSMutableAttributedString(attributedString: row.text)
                m.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: m.length)) { value, range, _ in
                    if let c = value as? NSColor { m.addAttribute(.foregroundColor, value: c.withAlphaComponent(0.5), range: range) }
                }
                row.text = m
                if !washed { row.gutterColor = TspPalette.dim.withAlphaComponent(0.5) }
            }
            rows.append(row)
        }
        let digits = String(numbers.max() ?? 1).count
        return (rows, digits, numbered)
    }

    func buildCode(
        _ node: TspNode,
        doc: TspDocument? = nil,
        surface: TspSurface? = nil,
        allowRichDiagram: Bool = true,
        fence: Bool = false
    ) -> NSView {
        let rawCode = node.props["text"]?.stringValue ?? ""
        let langProp = node.props["lang"]?.stringValue
        if allowRichDiagram {
            if TspSvgRenderer.isSvg(lang: langProp, text: rawCode),
               let rendered = TspSvgRenderer.renderImage(svgSource: rawCode) {
                return TspSvgContainerView(svgSource: rawCode, image: rendered.image, intrinsicSize: rendered.size)
            }
            if TspMermaidRenderer.isMermaid(lang: langProp, text: rawCode) {
                let fallback = buildCode(node, doc: doc, surface: surface, allowRichDiagram: false)
                return TspMermaidContainerView(mermaidSource: rawCode, fallbackView: fallback) { [weak self] in
                    self?.handleAsyncDiagramRendered()
                }
            }
        }
        let lines = Self.splitLines(rawCode)
        let (rows, digits, numbered) = codeRows(node, lines: lines)
        let wraps = node.props["wrap"]?.boolValue ?? true
        let label = makeLabel(NSAttributedString(), selectable: true)
        let hasGapGutter = rows.contains { if case .ellipsis = $0.gapBefore { return true } else { return false } }
        // Inside a tool body / run box the host pads each segment; the code adds none of its own.
        let flush = !fence && doc.map { isFlushInToolBody(node, in: $0) } == true
        let path = node.props["path"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        let lang = langProp.flatMap { $0.isEmpty ? nil : $0.lowercased() }
        let hasHeader = path != nil || lang != nil || fence
        let linesView = TspCodeLinesView(
            rows: rows,
            label: label,
            gutterDigits: numbered ? digits : 0,
            gutterPadding: 20,
            showsMarkers: false,
            textInsetLeft: numbered ? 2 : (hasGapGutter ? 20 : (flush ? 0 : 9)),
            textInsetRight: flush ? 0 : (hasHeader ? 9 : 4),
            verticalPadding: flush ? 0 : 3,
            wraps: wraps
        )
        var body: NSView = linesView
        if let doc, let surface, node.props["preview"]?.objectValue?["lines"]?.numberValue != nil {
            body = buildPreviewClamp(
                linesView,
                node: node,
                totalLines: rows.count,
                lineHeight: TspCodeLinesView.codeMetrics.lineHeight,
                tail: false,
                doc: doc,
                surface: surface
            )
        }

        if flush { return body }

        let box = FlippedView()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.wantsLayer = true
        box.layer?.backgroundColor = TspPalette.codeBg.cgColor
        box.layer?.cornerRadius = 8
        box.layer?.borderWidth = 1
        box.layer?.borderColor = TspPalette.borderMuted.cgColor
        box.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        let copyButton = TspCodeCopyButton(codeText: rawCode)
        copyButton.onFocusTerminal = { [weak self] in self?.restoreAppropriateFirstResponder() }

        let headerText: NSAttributedString?
        if let path {
            let dir = (path as NSString).deletingLastPathComponent
            let name = (path as NSString).lastPathComponent
            let m = NSMutableAttributedString()
            if !dir.isEmpty {
                m.append(NSAttributedString(string: dir + "/", attributes: [
                    .font: TspPalette.bodyFont(size: 11.5, weight: .medium), .foregroundColor: TspPalette.dim,
                ]))
            }
            m.append(NSAttributedString(string: name, attributes: [
                .font: TspPalette.bodyFont(size: 11.5, weight: .medium), .foregroundColor: TspPalette.fg,
            ]))
            headerText = m
        } else if let lang = lang ?? (fence ? "text" : nil) {
            headerText = NSAttributedString(string: lang, attributes: [
                .font: TspPalette.bodyFont(size: 11.5, weight: .medium), .foregroundColor: TspPalette.dim,
            ])
        } else {
            headerText = nil
        }

        body.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(body)
        if let headerText {
            let header = FlippedView()
            header.translatesAutoresizingMaskIntoConstraints = false
            let title = makeLabel(headerText, selectable: false, wraps: false)
            if let path { title.tspDynamicToolTip = path }
            let rule = NSView()
            rule.translatesAutoresizingMaskIntoConstraints = false
            rule.wantsLayer = true
            rule.layer?.backgroundColor = TspAskStyle.hairline.cgColor
            header.addSubview(title)
            header.addSubview(copyButton)
            header.addSubview(rule)
            box.addSubview(header)
            NSLayoutConstraint.activate([
                header.topAnchor.constraint(equalTo: box.topAnchor),
                header.leadingAnchor.constraint(equalTo: box.leadingAnchor),
                header.trailingAnchor.constraint(equalTo: box.trailingAnchor),
                header.heightAnchor.constraint(equalToConstant: 24),
                title.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 10),
                title.centerYAnchor.constraint(equalTo: header.centerYAnchor),
                title.trailingAnchor.constraint(lessThanOrEqualTo: copyButton.leadingAnchor, constant: -8),
                copyButton.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -6),
                copyButton.centerYAnchor.constraint(equalTo: header.centerYAnchor),
                rule.leadingAnchor.constraint(equalTo: header.leadingAnchor),
                rule.trailingAnchor.constraint(equalTo: header.trailingAnchor),
                rule.bottomAnchor.constraint(equalTo: header.bottomAnchor),
                rule.heightAnchor.constraint(equalToConstant: 1),
                body.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 2),
            ])
        } else {
            box.addSubview(copyButton)
            NSLayoutConstraint.activate([
                body.topAnchor.constraint(equalTo: box.topAnchor, constant: 2),
                copyButton.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -6),
                copyButton.topAnchor.constraint(equalTo: box.topAnchor, constant: 4),
            ])
        }
        NSLayoutConstraint.activate([
            body.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            body.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: headerText == nil ? -26 : 0),
            body.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -2),
        ])
        return box
    }

    // MARK: diff

    /// Per-hunk syntax-colored text for each diff line, highlighting the old (ctx+del) and new
    /// (ctx+add) sides of every hunk as separate streams.
    static func diffLineTexts(_ model: TspDiffModel, language: TspSyntaxLanguage?, font: NSFont) -> [[NSAttributedString]] {
        model.hunks.map { hunk in
            var oldLines: [String] = []
            var newLines: [String] = []
            for line in hunk.lines {
                if line.kind != .add { oldLines.append(line.text) }
                if line.kind != .del { newLines.append(line.text) }
            }
            let oldTexts = highlightedLines(oldLines, language: language, font: font, color: TspPalette.fg, detectURLs: false)
            let newTexts = highlightedLines(newLines, language: language, font: font, color: TspPalette.fg, detectURLs: false)
            var oi = 0, ni = 0
            var out: [NSAttributedString] = []
            out.reserveCapacity(hunk.lines.count)
            for line in hunk.lines {
                switch line.kind {
                case .del:
                    out.append(oldTexts[oi]); oi += 1
                case .add:
                    out.append(newTexts[ni]); ni += 1
                case .ctx:
                    out.append(newTexts[ni]); oi += 1; ni += 1
                }
            }
            return out
        }
    }

    /// Word emphasis for paired removed/added lines of each change block: line index → ranges.
    static func diffEmphasis(_ hunk: TspDiffModel.Hunk) -> [Int: [NSRange]] {
        var out: [Int: [NSRange]] = [:]
        var i = 0
        let lines = hunk.lines
        while i < lines.count {
            guard lines[i].kind != .ctx else { i += 1; continue }
            var dels: [Int] = []
            var adds: [Int] = []
            while i < lines.count, lines[i].kind != .ctx {
                if lines[i].kind == .del { dels.append(i) } else { adds.append(i) }
                i += 1
            }
            for k in 0 ..< min(dels.count, adds.count) {
                if let (a, b) = TspWordDiff.changes(old: lines[dels[k]].text, new: lines[adds[k]].text) {
                    if !a.isEmpty { out[dels[k]] = a }
                    if !b.isEmpty { out[adds[k]] = b }
                }
            }
        }
        return out
    }

    static func foldLabel(gap: Int, head: String) -> NSAttributedString {
        let font = TspPalette.monoFont(size: 10.5)
        let text: String
        switch gap {
        case ...0: text = "⋯"
        case 1: text = "⋯ 1 unchanged line"
        default: text = "⋯ \(gap) unchanged lines"
        }
        let m = NSMutableAttributedString(string: text, attributes: [.font: font, .foregroundColor: TspPalette.dim])
        if !head.isEmpty {
            m.append(NSAttributedString(string: "  " + head, attributes: [.font: font, .foregroundColor: TspPalette.muted]))
        }
        return m
    }

    private static let addTint = TspPalette.success.withAlphaComponent(0.08)
    private static let delTint = TspPalette.error.withAlphaComponent(0.09)
    private static let addBar = TspPalette.success.withAlphaComponent(0.6)
    private static let delBar = TspPalette.error.withAlphaComponent(0.6)
    private static let addEm = TspPalette.success.withAlphaComponent(0.22)
    private static let delEm = TspPalette.error.withAlphaComponent(0.24)

    private static func diffRow(_ line: TspDiffModel.Line, text: NSAttributedString, emphasis: [NSRange]?) -> TspCodeRow {
        var t = text
        if let emphasis, !emphasis.isEmpty {
            let m = NSMutableAttributedString(attributedString: text)
            let color = line.kind == .add ? addEm : delEm
            for r in emphasis where NSMaxRange(r) <= m.length {
                m.addAttribute(.backgroundColor, value: color, range: r)
            }
            t = m
        }
        var row = TspCodeRow(text: t)
        switch line.kind {
        case .ctx:
            row.gutter = line.new.map(String.init)
            row.marker = " "
        case .add:
            row.gutter = line.new.map(String.init)
            row.marker = "+"
            row.markerColor = TspPalette.success
            row.tint = addTint
            row.bar = addBar
        case .del:
            row.gutter = line.old.map(String.init)
            row.marker = "\u{2212}"
            row.markerColor = TspPalette.error
            row.tint = delTint
            row.bar = delBar
        }
        return row
    }

    func buildDiff(_ node: TspNode, doc: TspDocument?) -> NSView {
        let model = TspDiffModel(props: node.props)
        let flush = diffIsFlush(node, in: doc)
        let isGitApp = node.role == "omp.app.git.diff"

        let content: NSView
        if model.isEmpty {
            let label = makeLabel(NSAttributedString(string: "No changes", attributes: [
                .font: TspPalette.bodyFont(size: 12), .foregroundColor: TspPalette.dim,
            ]), selectable: false)
            let pad = FlippedView()
            pad.translatesAutoresizingMaskIntoConstraints = false
            pad.addSubview(label)
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: pad.leadingAnchor, constant: 10),
                label.trailingAnchor.constraint(lessThanOrEqualTo: pad.trailingAnchor, constant: -10),
                label.topAnchor.constraint(equalTo: pad.topAnchor, constant: 4),
                label.bottomAnchor.constraint(equalTo: pad.bottomAnchor, constant: -4),
            ])
            content = pad
        } else {
            let metrics = TspCodeLinesView.codeMetrics
            let language = TspSyntaxHighlighter.language(lang: node.props["lang"]?.stringValue, path: node.props["path"]?.stringValue)
            let texts = Self.diffLineTexts(model, language: language, font: metrics.font)
            let emphasis = model.hunks.map(Self.diffEmphasis)
            let digits = String(max(model.maxLineNumber, 1)).count
            let wraps = node.props["wrap"]?.boolValue ?? true
            let foldLabels: [NSAttributedString?] = model.hunks.indices.map { k in
                k == 0 ? nil : Self.foldLabel(gap: model.hunks[k].oldStart - model.hunks[k - 1].oldEnd, head: model.hunks[k].head)
            }
            let makeLines: @MainActor ([TspCodeRow]) -> TspCodeLinesView = { [unowned self] rows in
                TspCodeLinesView(
                    rows: rows,
                    label: self.makeLabel(NSAttributedString(), selectable: true),
                    gutterDigits: digits,
                    gutterPadding: 14,
                    showsMarkers: true,
                    textInsetLeft: 0,
                    textInsetRight: flush ? 0 : 9,
                    verticalPadding: flush ? 0 : 3,
                    wraps: wraps
                )
            }
            let makeUnified: @MainActor () -> TspCodeLinesView = {
                var rows: [TspCodeRow] = []
                for (k, hunk) in model.hunks.enumerated() {
                    for (i, line) in hunk.lines.enumerated() {
                        var row = Self.diffRow(line, text: texts[k][i], emphasis: emphasis[k][i])
                        if i == 0, let fold = foldLabels[k] { row.gapBefore = .fold(fold) }
                        rows.append(row)
                    }
                }
                return makeLines(rows)
            }
            let makeSplit: @MainActor () -> TspSplitDiffView = {
                var left: [TspCodeRow] = []
                var right: [TspCodeRow] = []
                var shadeL: Set<Int> = []
                var shadeR: Set<Int> = []
                let empty = NSAttributedString(string: "", attributes: [.font: metrics.font])
                for (k, hunk) in model.hunks.enumerated() {
                    var first = true
                    @MainActor func push(_ l: TspCodeRow?, _ r: TspCodeRow?) {
                        var lr = l ?? TspCodeRow(text: empty)
                        var rr = r ?? TspCodeRow(text: empty)
                        if l == nil { shadeL.insert(left.count) }
                        if r == nil { shadeR.insert(right.count) }
                        if first, let fold = foldLabels[k] {
                            lr.gapBefore = .fold(fold)
                            rr.gapBefore = .fold(fold)
                        }
                        first = false
                        left.append(lr)
                        right.append(rr)
                    }
                    var i = 0
                    let lines = hunk.lines
                    while i < lines.count {
                        if lines[i].kind == .ctx {
                            var ctxLeft = Self.diffRow(lines[i], text: texts[k][i], emphasis: nil)
                            ctxLeft.gutter = lines[i].old.map(String.init)
                            push(ctxLeft, Self.diffRow(lines[i], text: texts[k][i], emphasis: nil))
                            i += 1
                            continue
                        }
                        var dels: [Int] = []
                        var adds: [Int] = []
                        while i < lines.count, lines[i].kind != .ctx {
                            if lines[i].kind == .del { dels.append(i) } else { adds.append(i) }
                            i += 1
                        }
                        for j in 0 ..< max(dels.count, adds.count) {
                            let l = j < dels.count ? Self.diffRow(lines[dels[j]], text: texts[k][dels[j]], emphasis: emphasis[k][dels[j]]) : nil
                            let r = j < adds.count ? Self.diffRow(lines[adds[j]], text: texts[k][adds[j]], emphasis: emphasis[k][adds[j]]) : nil
                            push(l, r)
                        }
                    }
                }
                let lv = makeLines(left)
                let rv = makeLines(right)
                lv.shadedRows = shadeL
                rv.shadedRows = shadeR
                return TspSplitDiffView(left: lv, right: rv)
            }
            let isStreaming = node.props["stream"]?.boolValue == true
            content = TspDiffContainerView(
                split: !isStreaming && node.props["mode"]?.stringValue == "split",
                makeUnified: makeUnified,
                makeSplit: makeSplit
            )
        }

        if flush && !isGitApp { return content }
        let box = FlippedView()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.wantsLayer = true
        box.layer?.backgroundColor = TspPalette.codeBg.cgColor
        box.layer?.cornerRadius = isGitApp ? 10 : 8
        box.layer?.borderWidth = 1
        box.layer?.borderColor = TspPalette.borderMuted.cgColor
        box.layer?.masksToBounds = true
        box.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        box.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            content.topAnchor.constraint(equalTo: box.topAnchor),
            content.bottomAnchor.constraint(equalTo: box.bottomAnchor),
        ])
        return box
    }
}
