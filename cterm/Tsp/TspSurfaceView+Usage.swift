import AppKit

// MARK: - Usage Dashboard & Chart Views

/// Horizontal reference mark on a `spark` or `bars` chart (`TspChartMark`).
struct TspChartMarkItem {
    let value: Double
    let color: NSColor
    let title: String?
}

/// Vertical bar sparkline (`chart` with `kind: "spark"`).
final class TspSparkChartView: NSView {
    override var isFlipped: Bool { true }

    private let values: [Double]
    private let titles: [String?]
    private let tones: [NSColor?]
    private let marks: [TspChartMarkItem]
    private let minValue: Double?
    private let maxValue: Double?
    private let tint: NSColor
    private var hoveredIndex: Int?
    private var trackingArea: NSTrackingArea?

    init(
        values: [Double],
        titles: [String?],
        tint: NSColor,
        tones: [NSColor?] = [],
        marks: [TspChartMarkItem] = [],
        minValue: Double? = nil,
        maxValue: Double? = nil
    ) {
        self.values = values
        self.titles = titles
        self.tones = tones
        self.marks = marks
        self.minValue = minValue
        self.maxValue = maxValue
        self.tint = tint
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .vertical)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var intrinsicContentSize: NSSize {
        NSSize(width: 68, height: 22)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        updateHover(at: pt)
    }

    override func mouseExited(with event: NSEvent) {
        if hoveredIndex != nil {
            hoveredIndex = nil
            tspDynamicToolTip = nil
            needsDisplay = true
        }
    }

    private func updateHover(at point: NSPoint) {
        guard !values.isEmpty, bounds.width > 1 else { return }
        let idx = max(0, min(values.count - 1, Int(floor(point.x / bounds.width * CGFloat(values.count)))))
        if idx != hoveredIndex {
            hoveredIndex = idx
            tspDynamicToolTip = idx < titles.count ? titles[idx] : nil
            needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !values.isEmpty, bounds.width > 1, bounds.height > 1 else { return }
        let lo = minValue ?? 0
        let dataHi = max(values.max() ?? lo, marks.map(\.value).max() ?? lo)
        let hi = max(maxValue ?? dataHi, lo + 1e-9)
        let span = hi - lo
        let count = CGFloat(values.count)
        let gap: CGFloat = bounds.width / count >= 3.5 ? 1.0 : 0.5
        let barW = max(1.0, (bounds.width - gap * max(0, count - 1)) / count)
        let h = bounds.height - 2

        for (i, raw) in values.enumerated() {
            let frac = max(0, min(1, (raw - lo) / span))
            let x = CGFloat(i) * (barW + gap)
            let barH = frac > 0 ? max(2.0, round(h * CGFloat(frac))) : 1.5
            let rect = NSRect(x: x, y: bounds.height - barH, width: barW, height: barH)
            let isHovered = (hoveredIndex == i)
            let baseColor = (i < tones.count ? tones[i] : nil) ?? tint
            let color: NSColor
            if frac <= 0 {
                color = NSColor(white: 1, alpha: isHovered ? 0.25 : 0.08)
            } else {
                color = baseColor.withAlphaComponent(isHovered ? 1.0 : 0.78)
            }
            color.setFill()
            NSBezierPath(roundedRect: rect, xRadius: min(1.0, barW * 0.4), yRadius: min(1.0, barW * 0.4)).fill()
        }

        for mark in marks {
            let frac = (mark.value - lo) / span
            guard frac >= 0, frac <= 1 else { continue }
            let y = bounds.height - max(1, round(h * CGFloat(frac)))
            let path = NSBezierPath()
            path.move(to: NSPoint(x: 0, y: y))
            path.line(to: NSPoint(x: bounds.width, y: y))
            path.lineWidth = 1
            path.setLineDash([3, 2], count: 2, phase: 0)
            mark.color.withAlphaComponent(0.75).setStroke()
            path.stroke()
        }
    }
}

/// Full-width vertical bar chart (`chart` with `kind: "bars"`).
final class TspBarsChartView: NSView {
    override var isFlipped: Bool { true }

    struct Bar {
        let label: String?
        let value: Double
        let title: String?
        let color: NSColor?
    }

    private let bars: [Bar]
    private let marks: [TspChartMarkItem]
    private let minValue: Double?
    private let maxValue: Double?
    private let tint: NSColor
    private let plotHeight: CGFloat
    private let hasLabels: Bool
    private var hoveredIndex: Int?
    private var hoveredMarkIndex: Int?
    private var trackingArea: NSTrackingArea?

    init(
        bars: [Bar],
        marks: [TspChartMarkItem],
        minValue: Double?,
        maxValue: Double?,
        tint: NSColor,
        plotHeight: CGFloat
    ) {
        self.bars = bars
        self.marks = marks
        self.minValue = minValue
        self.maxValue = maxValue
        self.tint = tint
        self.plotHeight = plotHeight
        self.hasLabels = bars.contains { !($0.label ?? "").isEmpty }
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.init(1), for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .vertical)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var intrinsicContentSize: NSSize {
        let labelH: CGFloat = hasLabels ? 16 : 0
        return NSSize(width: NSView.noIntrinsicMetric, height: plotHeight + labelH + 4)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        updateHover(at: pt)
    }

    override func mouseExited(with event: NSEvent) {
        if hoveredIndex != nil || hoveredMarkIndex != nil {
            hoveredIndex = nil
            hoveredMarkIndex = nil
            tspDynamicToolTip = nil
            needsDisplay = true
        }
    }

    private func domain() -> (lo: Double, hi: Double) {
        let lo = minValue ?? 0
        let dataHi = max(bars.map(\.value).max() ?? lo, marks.map(\.value).max() ?? lo)
        let hi = max(maxValue ?? dataHi, lo + 1e-9)
        return (lo, hi)
    }

    private func updateHover(at point: NSPoint) {
        guard !bars.isEmpty, bounds.width > 1 else { return }
        let (lo, hi) = domain()
        let span = hi - lo
        var newMark: Int?
        for (idx, mark) in marks.enumerated() where mark.title != nil {
            let frac = (mark.value - lo) / span
            guard frac >= 0, frac <= 1 else { continue }
            let y = 2 + plotHeight * CGFloat(1 - frac)
            if abs(point.y - y) <= 4 {
                newMark = idx
                break
            }
        }
        let idx = max(0, min(bars.count - 1, Int(floor(point.x / bounds.width * CGFloat(bars.count)))))
        if idx != hoveredIndex || newMark != hoveredMarkIndex {
            hoveredIndex = idx
            hoveredMarkIndex = newMark
            if let m = newMark, let tip = marks[m].title {
                tspDynamicToolTip = tip
            } else {
                let b = bars[idx]
                if let t = b.title, !t.isEmpty {
                    tspDynamicToolTip = t
                } else if let l = b.label, !l.isEmpty {
                    tspDynamicToolTip = "\(l): \(Self.formatValue(b.value))"
                } else {
                    tspDynamicToolTip = Self.formatValue(b.value)
                }
            }
            needsDisplay = true
        }
    }

    private static func formatValue(_ v: Double) -> String {
        if v.isFinite, v.rounded() == v { return String(Int(v)) }
        return String(format: "%.2f", v)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !bars.isEmpty, bounds.width > 1, plotHeight > 1 else { return }
        let (lo, hi) = domain()
        let span = hi - lo
        let topPad: CGFloat = 2
        let count = CGFloat(bars.count)
        let gap: CGFloat = bounds.width / count >= 12 ? 4.0 : (bounds.width / count >= 5 ? 2.0 : 1.0)
        let barW = max(1.5, (bounds.width - gap * max(0, count - 1)) / count)
        let baselineY = topPad + plotHeight

        // Subtle baseline rule
        TspPalette.borderMuted.withAlphaComponent(0.6).setFill()
        NSRect(x: 0, y: baselineY, width: bounds.width, height: 1).fill()

        let labelAttrs: [NSAttributedString.Key: Any] = [
            .font: TspPalette.monoFont(size: 9.5),
            .foregroundColor: TspPalette.dim,
        ]
        var lastLabelRight: CGFloat = -100

        for (i, bar) in bars.enumerated() {
            let frac = max(0, min(1, (bar.value - lo) / span))
            let x = CGFloat(i) * (barW + gap)
            let barH = frac > 0 ? max(2.0, round(plotHeight * CGFloat(frac))) : 1.5
            let rect = NSRect(x: x, y: baselineY - barH, width: barW, height: barH)
            let isHovered = (hoveredIndex == i)
            let baseColor = bar.color ?? tint
            let color: NSColor = frac <= 0
                ? NSColor(white: 1, alpha: isHovered ? 0.25 : 0.08)
                : baseColor.withAlphaComponent(isHovered ? 1.0 : 0.80)
            color.setFill()
            let r = min(2.5, barW * 0.35)
            NSBezierPath(roundedRect: rect, xRadius: r, yRadius: r).fill()

            if hasLabels, let label = bar.label, !label.isEmpty {
                let s = NSAttributedString(string: label, attributes: labelAttrs)
                let sz = s.size()
                let lx = max(0, min(bounds.width - sz.width, x + (barW - sz.width) * 0.5))
                if lx >= lastLabelRight + 4 {
                    s.draw(at: NSPoint(x: lx, y: baselineY + 3))
                    lastLabelRight = lx + sz.width
                }
            }
        }

        for (idx, mark) in marks.enumerated() {
            let frac = (mark.value - lo) / span
            guard frac >= 0, frac <= 1 else { continue }
            let y = topPad + round(plotHeight * CGFloat(1 - frac))
            let path = NSBezierPath()
            path.move(to: NSPoint(x: 0, y: y))
            path.line(to: NSPoint(x: bounds.width, y: y))
            path.lineWidth = (hoveredMarkIndex == idx) ? 1.5 : 1.0
            path.setLineDash([4, 3], count: 2, phase: 0)
            mark.color.withAlphaComponent((hoveredMarkIndex == idx) ? 1.0 : 0.78).setStroke()
            path.stroke()
        }
    }
}

/// 2D activity heatmap or inline legend scale (`chart` with `kind: "heatmap"`).
final class TspHeatmapChartView: NSView {
    override var isFlipped: Bool { true }

    private let cells: [[Double?]]
    private let rowLabels: [String]
    private let colLabels: [(at: Int, label: String)]
    private let tips: [[String?]]
    private let tint: NSColor
    private let isLegend: Bool
    private var lastLayoutWidth: CGFloat = 0
    private var hoveredCell: (row: Int, col: Int)?
    private var trackingArea: NSTrackingArea?

    private var rowCount: Int { cells.count }
    private var colCount: Int { cells.map(\.count).max() ?? 0 }

    init(
        cells: [[Double?]],
        rowLabels: [String],
        colLabels: [(at: Int, label: String)],
        tips: [[String?]],
        tint: NSColor
    ) {
        self.cells = cells
        self.rowLabels = rowLabels
        self.colLabels = colLabels
        self.tips = tips
        self.tint = tint
        self.isLegend = cells.count <= 1 && rowLabels.isEmpty && colLabels.isEmpty
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        if isLegend {
            setContentHuggingPriority(.required, for: .horizontal)
            setContentCompressionResistancePriority(.required, for: .horizontal)
        } else {
            setContentHuggingPriority(.init(1), for: .horizontal)
            setContentCompressionResistancePriority(.init(1), for: .horizontal)
        }
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .vertical)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func metrics(forWidth width: CGFloat) -> (leftGutter: CGFloat, topHeader: CGFloat, cellSize: CGFloat, gap: CGFloat) {
        if isLegend {
            return (0, 0, 10, 3)
        }
        let hasRowLabels = rowLabels.contains { !$0.isEmpty }
        let leftGutter: CGFloat = hasRowLabels ? 16 : 0
        let topHeader: CGFloat = colLabels.isEmpty ? 0 : 15
        let cols = max(1, colCount)
        let avail = max(80, width - leftGutter)
        let baseGap: CGFloat = avail < 380 ? 1.5 : 2.0
        let rawCell = (avail - baseGap * CGFloat(max(0, cols - 1))) / CGFloat(cols)
        let cellSize = max(3.0, min(13.0, floor(rawCell * 2.0) / 2.0))
        // Distribute any leftover horizontal space cleanly into gap so the 53-week grid aligns
        // flush with the section's right edge.
        let gap: CGFloat
        if cols > 1 {
            let exactGap = (avail - cellSize * CGFloat(cols)) / CGFloat(cols - 1)
            gap = min(max(baseGap, exactGap), baseGap + 2.0)
        } else {
            gap = baseGap
        }
        return (leftGutter, topHeader, cellSize, gap)
    }

    override var intrinsicContentSize: NSSize {
        if isLegend {
            let cols = max(1, colCount)
            let w = CGFloat(cols) * 10 + CGFloat(max(0, cols - 1)) * 3
            return NSSize(width: w, height: 10)
        }
        let w = lastLayoutWidth > 1 ? lastLayoutWidth : 640
        let m = metrics(forWidth: w)
        let rows = max(1, rowCount)
        let h = m.topHeader + CGFloat(rows) * m.cellSize + CGFloat(max(0, rows - 1)) * m.gap
        return NSSize(width: NSView.noIntrinsicMetric, height: ceil(h))
    }

    override func layout() {
        super.layout()
        if !isLegend, bounds.width > 1, abs(bounds.width - lastLayoutWidth) > 0.5 {
            lastLayoutWidth = bounds.width
            invalidateIntrinsicContentSize()
            needsDisplay = true
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        guard !isLegend else { return }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        guard !isLegend else { return }
        let pt = convert(event.locationInWindow, from: nil)
        let m = metrics(forWidth: bounds.width)
        let step = m.cellSize + m.gap
        guard step > 0 else { return }
        let c = Int(floor((pt.x - m.leftGutter) / step))
        let r = Int(floor((pt.y - m.topHeader) / step))
        let hit: (Int, Int)?
        if r >= 0, r < cells.count, c >= 0, c < cells[r].count, cells[r][c] != nil {
            hit = (r, c)
        } else {
            hit = nil
        }
        if hit?.0 != hoveredCell?.row || hit?.1 != hoveredCell?.col {
            hoveredCell = hit
            if let hit, hit.0 < tips.count, hit.1 < tips[hit.0].count {
                tspDynamicToolTip = tips[hit.0][hit.1]
            } else {
                tspDynamicToolTip = nil
            }
            needsDisplay = true
        }
    }

    override func mouseExited(with event: NSEvent) {
        if hoveredCell != nil {
            hoveredCell = nil
            tspDynamicToolTip = nil
            needsDisplay = true
        }
    }

    private func fillColor(for intensity: Double) -> NSColor {
        if intensity <= 0.001 {
            return NSColor(white: 1, alpha: 0.055)
        }
        let clamped = min(1.0, max(0.0, intensity))
        return tint.withAlphaComponent(0.24 + clamped * 0.74)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !cells.isEmpty, bounds.width > 1, bounds.height > 1 else { return }
        let m = metrics(forWidth: bounds.width)
        let step = m.cellSize + m.gap
        let radius = min(2.5, max(1.0, m.cellSize * 0.22))

        // Month labels across the top.
        if !colLabels.isEmpty {
            let labelAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 10, weight: .regular),
                .foregroundColor: TspPalette.muted,
            ]
            var lastRightX: CGFloat = -100
            for item in colLabels {
                let x = m.leftGutter + CGFloat(item.at) * step
                let attr = NSAttributedString(string: item.label, attributes: labelAttrs)
                let sz = attr.size()
                guard x >= lastRightX + 4, x + sz.width <= bounds.width + 2 else { continue }
                attr.draw(at: NSPoint(x: x, y: 0))
                lastRightX = x + sz.width
            }
        }

        // Weekday labels down the left gutter.
        if m.leftGutter > 0 {
            let labelAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 9.5, weight: .regular),
                .foregroundColor: TspPalette.dim,
            ]
            for (r, label) in rowLabels.enumerated() where !label.isEmpty && r < cells.count {
                let attr = NSAttributedString(string: label, attributes: labelAttrs)
                let sz = attr.size()
                let y = m.topHeader + CGFloat(r) * step + (m.cellSize - sz.height) * 0.5
                attr.draw(at: NSPoint(x: max(0, m.leftGutter - sz.width - 4), y: y))
            }
        }

        // Cells.
        let emptyStroke = NSColor(white: 1, alpha: 0.04)
        for (r, row) in cells.enumerated() {
            let y = m.topHeader + CGFloat(r) * step
            for (c, val) in row.enumerated() {
                guard let intensity = val else { continue }
                let x = m.leftGutter + CGFloat(c) * step
                let rect = NSRect(x: x, y: y, width: m.cellSize, height: m.cellSize)
                let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
                fillColor(for: intensity).setFill()
                path.fill()
                if intensity <= 0.001 {
                    emptyStroke.setStroke()
                    path.lineWidth = 0.5
                    path.stroke()
                }
                if hoveredCell?.row == r && hoveredCell?.col == c {
                    TspPalette.fg.withAlphaComponent(0.75).setStroke()
                    path.lineWidth = 1.0
                    path.stroke()
                }
            }
        }
    }
}

/// Equal-width responsive grid for `omp.usage.stats` summary cards (4 columns wide, 2×2 narrow).
final class TspUsageStatsGridView: NSView {
    override var isFlipped: Bool { true }

    private let cards: [NSView]
    private let hSpacing: CGFloat = 8
    private let vSpacing: CGFloat = 8
    private var lastLayoutWidth: CGFloat = 0
    private var computedHeight: CGFloat = 0

    init(cards: [NSView]) {
        self.cards = cards
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.init(1), for: .horizontal)
        setContentCompressionResistancePriority(.init(1), for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .vertical)
        for card in cards {
            card.frame = NSRect(x: 0, y: 0, width: 160, height: 80)
            card.translatesAutoresizingMaskIntoConstraints = true
            card.autoresizingMask = []
            addSubview(card)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private static func measuredHeight(of view: NSView, atWidth width: CGFloat) -> CGFloat {
        let wasTranslating = view.translatesAutoresizingMaskIntoConstraints
        view.translatesAutoresizingMaskIntoConstraints = false
        let widthConstraint = view.widthAnchor.constraint(equalToConstant: width)
        widthConstraint.priority = .required
        widthConstraint.isActive = true
        let h = max(ceil(view.fittingSize.height), 1)
        widthConstraint.isActive = false
        view.translatesAutoresizingMaskIntoConstraints = wasTranslating
        return h
    }

    private func layoutCards(forWidth width: CGFloat, applyFrames: Bool) -> CGFloat {
        guard !cards.isEmpty else { return 0 }
        let availW = width > 1 ? width : 680
        let cols: Int
        if availW >= 620 {
            cols = min(cards.count, 4)
        } else if availW >= 260 {
            cols = min(cards.count, 2)
        } else {
            cols = 1
        }
        let colW = max(60, floor((availW - hSpacing * CGFloat(max(0, cols - 1))) / CGFloat(cols)))
        let totalRowW = colW * CGFloat(cols) + hSpacing * CGFloat(max(0, cols - 1))
        let extraW = max(0, availW - totalRowW)
        let extraCount = Int(floor(extraW))
        let remainder = extraW - CGFloat(extraCount)

        var y: CGFloat = 0
        var idx = 0
        while idx < cards.count {
            let rowEnd = min(cards.count, idx + cols)
            var rowH: CGFloat = 0
            var widths: [CGFloat] = []
            for j in idx..<rowEnd {
                let c = j - idx
                let w = colW + (c < extraCount ? 1 : 0) + (c == cols - 1 ? remainder : 0)
                widths.append(w)
                rowH = max(rowH, Self.measuredHeight(of: cards[j], atWidth: w))
            }
            if applyFrames {
                var x: CGFloat = 0
                for (offset, j) in (idx..<rowEnd).enumerated() {
                    let w = widths[offset]
                    cards[j].frame = NSRect(x: x, y: y, width: w, height: rowH)
                    cards[j].layoutSubtreeIfNeeded()
                    x += w + hSpacing
                }
            }
            y += rowH
            idx = rowEnd
            if idx < cards.count { y += vSpacing }
        }
        return y
    }

    override var intrinsicContentSize: NSSize {
        let w = lastLayoutWidth > 1 ? lastLayoutWidth : 680
        let h = computedHeight > 0 ? computedHeight : layoutCards(forWidth: w, applyFrames: false)
        return NSSize(width: NSView.noIntrinsicMetric, height: ceil(h))
    }

    override func layout() {
        super.layout()
        guard bounds.width > 1 else { return }
        let newH = layoutCards(forWidth: bounds.width, applyFrames: true)
        if abs(bounds.width - lastLayoutWidth) > 0.5 || abs(newH - computedHeight) > 0.5 {
            lastLayoutWidth = bounds.width
            computedHeight = newH
            invalidateIntrinsicContentSize()
        }
    }
}

/// Borderless vertical scroll view for `omp.usage.body` that hugs its document height up to the
/// modal's max height so short tabs (Overview) have no scrollbar and tall tabs (Details) scroll.
private final class TspUsageBodyScrollView: NSScrollView {
    private var lastDocumentHeight: CGFloat = -1

    override var intrinsicContentSize: NSSize {
        guard let doc = documentView else {
            return NSSize(width: NSView.noIntrinsicMetric, height: 0)
        }
        let h = max(1, ceil(doc.fittingSize.height))
        return NSSize(width: NSView.noIntrinsicMetric, height: h)
    }

    override func layout() {
        super.layout()
        let h = documentView.map { max(1, ceil($0.fittingSize.height)) } ?? 0
        if abs(h - lastDocumentHeight) > 0.5 {
            lastDocumentHeight = h
            invalidateIntrinsicContentSize()
        }
    }
}

/// Responsive provider row that places the provider heading beside its windows on wide panes
/// and stacks the heading above the windows on narrow panes to avoid horizontal clipping.
private final class TspUsageProviderRowView: NSStackView {
    private weak var headStack: NSView?
    private var headWidthConstraint: NSLayoutConstraint?
    private var headFillConstraint: NSLayoutConstraint?
    private var windowsFillConstraint: NSLayoutConstraint?
    private var isStacked = false

    func configureHead(_ head: NSView, widthConstraint: NSLayoutConstraint, fillConstraint: NSLayoutConstraint) {
        self.headStack = head
        self.headWidthConstraint = widthConstraint
        self.headFillConstraint = fillConstraint
    }

    func configureWindowsFill(_ fillConstraint: NSLayoutConstraint) {
        self.windowsFillConstraint = fillConstraint
    }

    override func layout() {
        super.layout()
        guard bounds.width > 1 else { return }
        let shouldStack = bounds.width < 560
        if shouldStack != isStacked {
            isStacked = shouldStack
            if shouldStack {
                headWidthConstraint?.isActive = false
                orientation = .vertical
                alignment = .leading
                spacing = 6
                headStack?.setContentHuggingPriority(.init(1), for: .horizontal)
                headStack?.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                headFillConstraint?.isActive = true
                windowsFillConstraint?.isActive = true
            } else {
                headFillConstraint?.isActive = false
                windowsFillConstraint?.isActive = false
                orientation = .horizontal
                alignment = .top
                spacing = 14
                headStack?.setContentHuggingPriority(.required, for: .horizontal)
                headStack?.setContentCompressionResistancePriority(.required, for: .horizontal)
                headWidthConstraint?.isActive = true
            }
            invalidateIntrinsicContentSize()
        }
    }
}

/// Interactive scatter plot with optional log-X axis and Pareto frontier curve (`chart` with `kind: "scatter"`).
final class TspScatterChartView: NSView {
    struct Point {
        let id: String
        let x: Double
        let y: Double
        let size: Double?
        let label: String
        let title: String?
        let group: String?
    }

    override var isFlipped: Bool { true }

    private let points: [Point]
    private let selectedId: String?
    private let frontierMode: String?
    private let xLog: Bool
    private let xUnit: String
    private let xLabel: String
    private let yLabel: String
    private let preferredHeight: CGFloat
    private let tint: NSColor
    private let onSelect: ((String) -> Void)?

    private var hoveredIndex: Int?
    private var trackingArea: NSTrackingArea?
    private var plottedPoints: [(index: Int, pt: NSPoint, radius: CGFloat)] = []
    private var frontierIndices: Set<Int> = []
    private var frontierOrder: [Int] = []

    init(
        points: [Point],
        selectedId: String?,
        frontierMode: String?,
        xLog: Bool,
        xUnit: String,
        xLabel: String,
        yLabel: String,
        preferredHeight: CGFloat,
        tint: NSColor,
        onSelect: ((String) -> Void)?
    ) {
        self.points = points.filter { pt in
            pt.x.isFinite && pt.y.isFinite && (!xLog || pt.x > 0)
        }
        self.selectedId = selectedId
        self.frontierMode = frontierMode
        self.xLog = xLog
        self.xUnit = xUnit
        self.xLabel = xLabel
        self.yLabel = yLabel
        self.preferredHeight = preferredHeight
        self.tint = tint
        self.onSelect = onSelect
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.init(1), for: .horizontal)
        setContentCompressionResistancePriority(.init(1), for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .vertical)
        computeFrontier()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: preferredHeight)
    }

    private func computeFrontier() {
        guard let mode = frontierMode, !points.isEmpty else { return }
        let minimizeX = mode.contains("left")
        let maximizeY = mode.contains("up")
        let sorted = points.indices.sorted { lhs, rhs in
            let a = points[lhs]
            let b = points[rhs]
            if a.x != b.x { return minimizeX ? (a.x < b.x) : (a.x > b.x) }
            return maximizeY ? (a.y > b.y) : (a.y < b.y)
        }
        var bestY = maximizeY ? -Double.infinity : Double.infinity
        var chain: [Int] = []
        for idx in sorted {
            let y = points[idx].y
            let improves = maximizeY ? (y > bestY) : (y < bestY)
            if improves {
                bestY = y
                chain.append(idx)
            }
        }
        frontierOrder = chain
        frontierIndices = Set(chain)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let hit = nearestPointIndex(to: pt, maxDistance: 12)
        if hit != hoveredIndex {
            hoveredIndex = hit
            if let hit, points.indices.contains(hit) {
                tspDynamicToolTip = points[hit].title ?? points[hit].label
            } else {
                tspDynamicToolTip = nil
            }
            needsDisplay = true
        }
    }

    override func mouseExited(with event: NSEvent) {
        if hoveredIndex != nil {
            hoveredIndex = nil
            tspDynamicToolTip = nil
            needsDisplay = true
        }
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if let hit = nearestPointIndex(to: pt, maxDistance: 14), points.indices.contains(hit) {
            onSelect?(points[hit].id)
            return
        }
        super.mouseDown(with: event)
    }

    private func nearestPointIndex(to cursor: NSPoint, maxDistance: CGFloat) -> Int? {
        var bestIdx: Int?
        var bestDistSq = maxDistance * maxDistance
        for entry in plottedPoints {
            let dx = entry.pt.x - cursor.x
            let dy = entry.pt.y - cursor.y
            let dSq = dx * dx + dy * dy
            if dSq <= bestDistSq {
                bestDistSq = dSq
                bestIdx = entry.index
            }
        }
        return bestIdx
    }

    private func transformX(_ x: Double) -> Double {
        xLog ? log10(max(x, 1e-6)) : x
    }

    private func formatTickX(_ raw: Double) -> String {
        let formatted: String
        if raw >= 100 {
            formatted = String(format: "%.0f", raw)
        } else if raw >= 10 {
            formatted = raw.truncatingRemainder(dividingBy: 1) == 0 ? String(format: "%.0f", raw) : String(format: "%.1f", raw)
        } else if raw >= 1 {
            formatted = raw.truncatingRemainder(dividingBy: 1) == 0 ? String(format: "%.0f", raw) : String(format: "%.1f", raw)
        } else if raw >= 0.1 {
            formatted = String(format: "%.1f", raw)
        } else {
            formatted = String(format: "%.2f", raw)
        }
        return xUnit.isEmpty ? formatted : "\(xUnit)\(formatted)"
    }

    private func formatTickY(_ raw: Double, integerMode: Bool) -> String {
        if integerMode || abs(raw - raw.rounded()) < 0.05 {
            return String(format: "%.0f", raw.rounded())
        }
        return String(format: "%.1f", raw)
    }

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds
        guard rect.width > 40, rect.height > 40 else { return }

        // Background card well
        let well = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 7, yRadius: 7)
        TspPalette.editorBg.setFill()
        well.fill()
        TspPalette.borderMuted.setStroke()
        well.lineWidth = 1
        well.stroke()

        guard !points.isEmpty else { return }

        let leftMargin: CGFloat = 32
        let rightMargin: CGFloat = 12
        let topMargin: CGFloat = 22
        let bottomMargin: CGFloat = 24
        let plotRect = NSRect(
            x: leftMargin,
            y: topMargin,
            width: max(1, rect.width - leftMargin - rightMargin),
            height: max(1, rect.height - topMargin - bottomMargin)
        )

        let xs = points.map { transformX($0.x) }
        let ys = points.map(\.y)
        var minX = xs.min() ?? 0
        var maxX = xs.max() ?? 1
        var minY = ys.min() ?? 0
        var maxY = ys.max() ?? 1
        if abs(maxX - minX) < 1e-6 { minX -= 0.5; maxX += 0.5 }
        if abs(maxY - minY) < 1e-6 { minY -= 5; maxY += 5 }
        let padX = (maxX - minX) * 0.07
        let padY = (maxY - minY) * 0.10
        minX -= padX
        maxX += padX
        minY = max(0, minY - padY)
        maxY += padY

        func mapPoint(_ xRaw: Double, _ yRaw: Double) -> NSPoint {
            let tx = transformX(xRaw)
            let nx = CGFloat((tx - minX) / (maxX - minX))
            let ny = CGFloat((yRaw - minY) / (maxY - minY))
            return NSPoint(
                x: plotRect.minX + nx * plotRect.width,
                y: plotRect.maxY - ny * plotRect.height
            )
        }

        let tickFont = TspPalette.monoFont(size: 9.5)
        let axisFont = TspPalette.bodyFont(sans: true, size: 9.5, weight: .medium)
        let tickAttrs: [NSAttributedString.Key: Any] = [.font: tickFont, .foregroundColor: TspPalette.dim]
        let axisAttrs: [NSAttributedString.Key: Any] = [.font: axisFont, .foregroundColor: TspPalette.muted]

        // Grid & Y ticks (3 clean ticks: min, mid, max)
        let yIntMode = (maxY - minY) >= 4
        let yTicks: [Double] = [minY, (minY + maxY) * 0.5, maxY]
        NSColor(white: 1, alpha: 0.06).setStroke()
        for yVal in yTicks {
            let py = plotRect.maxY - CGFloat((yVal - minY) / (maxY - minY)) * plotRect.height
            let line = NSBezierPath()
            line.move(to: NSPoint(x: plotRect.minX, y: py))
            line.line(to: NSPoint(x: plotRect.maxX, y: py))
            line.lineWidth = 0.75
            line.stroke()

            let label = formatTickY(yVal, integerMode: yIntMode) as NSString
            let sz = label.size(withAttributes: tickAttrs)
            label.draw(at: NSPoint(x: plotRect.minX - sz.width - 5, y: py - sz.height / 2), withAttributes: tickAttrs)
        }

        // Axis labels (positioned in dedicated header/footer gutters so they never collide with ticks)
        var xLabelReserveRight: CGFloat = 0
        if !yLabel.isEmpty {
            let ns = yLabel as NSString
            ns.draw(at: NSPoint(x: 8, y: 4), withAttributes: axisAttrs)
        }
        if !xLabel.isEmpty {
            let ns = xLabel as NSString
            let sz = ns.size(withAttributes: axisAttrs)
            let lx = rect.width - sz.width - 8
            ns.draw(at: NSPoint(x: lx, y: plotRect.maxY + 5), withAttributes: axisAttrs)
            xLabelReserveRight = sz.width + 14
        }

        // X ticks (powers of 10 for log scale, 3 evenly spaced for linear)
        let xTickValues: [Double]
        if xLog {
            let loExp = Int(floor(minX))
            let hiExp = Int(ceil(maxX))
            let candidates = (loExp...hiExp).map { pow(10.0, Double($0)) }
            let visible = candidates.filter { let t = log10($0); return t >= minX && t <= maxX }
            xTickValues = visible.isEmpty ? [pow(10.0, minX), pow(10.0, maxX)] : visible
        } else {
            xTickValues = [minX, (minX + maxX) * 0.5, maxX]
        }
        let maxTickRight = rect.width - xLabelReserveRight
        var lastTickRight: CGFloat = -100
        for xVal in xTickValues {
            let px = plotRect.minX + CGFloat((transformX(xVal) - minX) / (maxX - minX)) * plotRect.width
            NSColor(white: 1, alpha: 0.06).setStroke()
            let line = NSBezierPath()
            line.move(to: NSPoint(x: px, y: plotRect.minY))
            line.line(to: NSPoint(x: px, y: plotRect.maxY))
            line.lineWidth = 0.75
            line.stroke()

            let label = formatTickX(xVal) as NSString
            let sz = label.size(withAttributes: tickAttrs)
            let drawX = max(plotRect.minX, min(plotRect.maxX - sz.width, px - sz.width / 2))
            if drawX >= lastTickRight + 6 && drawX + sz.width <= maxTickRight {
                label.draw(at: NSPoint(x: drawX, y: plotRect.maxY + 5), withAttributes: tickAttrs)
                lastTickRight = drawX + sz.width
            }
        }

        // Plot coordinate cache for hit-testing
        plottedPoints.removeAll(keepingCapacity: true)
        var selectedEntry: (index: Int, pt: NSPoint, radius: CGFloat)?
        var hoveredEntry: (index: Int, pt: NSPoint, radius: CGFloat)?

        for (i, p) in points.enumerated() {
            let pos = mapPoint(p.x, p.y)
            let r: CGFloat = if let s = p.size, s > 0 {
                min(5.5, max(2.4, 2.2 + CGFloat(sqrt(s)) * 0.14))
            } else {
                3.0
            }
            let entry = (i, pos, r)
            plottedPoints.append(entry)
            if let selectedId, p.id == selectedId { selectedEntry = entry }
            if hoveredIndex == i { hoveredEntry = entry }
        }

        // Pareto frontier curve
        if frontierOrder.count >= 2 {
            let path = NSBezierPath()
            for (step, idx) in frontierOrder.enumerated() {
                let pt = plottedPoints[idx].pt
                if step == 0 { path.move(to: pt) } else { path.line(to: pt) }
            }
            tint.withAlphaComponent(0.42).setStroke()
            path.lineWidth = 1.4
            path.lineJoinStyle = .round
            path.stroke()
        }

        // Base & frontier dots
        for entry in plottedPoints {
            if entry.index == selectedEntry?.index || entry.index == hoveredEntry?.index { continue }
            let isFrontier = frontierIndices.contains(entry.index)
            let r = entry.radius
            let dotRect = NSRect(x: entry.pt.x - r, y: entry.pt.y - r, width: r * 2, height: r * 2)
            let color = isFrontier ? tint.withAlphaComponent(0.75) : TspPalette.muted.withAlphaComponent(0.36)
            color.setFill()
            NSBezierPath(ovalIn: dotRect).fill()
        }

        // Selected dot + subtle crosshairs + callout pill
        if let sel = selectedEntry {
            tint.withAlphaComponent(0.24).setStroke()
            let ch = NSBezierPath()
            ch.move(to: NSPoint(x: plotRect.minX, y: sel.pt.y))
            ch.line(to: NSPoint(x: plotRect.maxX, y: sel.pt.y))
            ch.move(to: NSPoint(x: sel.pt.x, y: plotRect.minY))
            ch.line(to: NSPoint(x: sel.pt.x, y: plotRect.maxY))
            ch.lineWidth = 0.75
            let dash: [CGFloat] = [2.5, 2.5]
            ch.setLineDash(dash, count: 2, phase: 0)
            ch.stroke()

            let haloR: CGFloat = max(8.5, sel.radius + 4)
            tint.withAlphaComponent(0.22).setFill()
            NSBezierPath(ovalIn: NSRect(x: sel.pt.x - haloR, y: sel.pt.y - haloR, width: haloR * 2, height: haloR * 2)).fill()

            let dotR: CGFloat = max(4.2, sel.radius + 0.6)
            let dotPath = NSBezierPath(ovalIn: NSRect(x: sel.pt.x - dotR, y: sel.pt.y - dotR, width: dotR * 2, height: dotR * 2))
            tint.setFill()
            dotPath.fill()
            TspPalette.fg.setStroke()
            dotPath.lineWidth = 1.4
            dotPath.stroke()

            drawCallout(label: points[sel.index].label, anchor: sel.pt, plotRect: plotRect, accent: true)
        }

        // Hovered dot (if distinct from selected)
        if let hov = hoveredEntry, hov.index != selectedEntry?.index {
            let dotR = max(4.0, hov.radius + 1.0)
            let dotPath = NSBezierPath(ovalIn: NSRect(x: hov.pt.x - dotR, y: hov.pt.y - dotR, width: dotR * 2, height: dotR * 2))
            TspPalette.fg.setFill()
            dotPath.fill()
            tint.setStroke()
            dotPath.lineWidth = 1.2
            dotPath.stroke()
            drawCallout(label: points[hov.index].label, anchor: hov.pt, plotRect: plotRect, accent: false)
        }
    }

    private func drawCallout(label: String, anchor: NSPoint, plotRect: NSRect, accent: Bool) {
        guard !label.isEmpty else { return }
        let font = TspPalette.bodyFont(sans: true, size: 10, weight: accent ? .medium : .regular)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: TspPalette.fg,
        ]
        let ns = label as NSString
        let textSz = ns.size(withAttributes: attrs)
        let padX: CGFloat = 5
        let padY: CGFloat = 2
        let pillW = min(plotRect.width - 8, ceil(textSz.width) + padX * 2)
        let pillH = ceil(textSz.height) + padY * 2

        var px = anchor.x + 8
        if px + pillW > plotRect.maxX - 2 {
            px = anchor.x - pillW - 8
        }
        px = max(plotRect.minX + 2, min(plotRect.maxX - pillW - 2, px))

        var py = anchor.y - pillH - 4
        if py < plotRect.minY + 2 {
            py = anchor.y + 8
        }
        py = max(plotRect.minY + 2, min(plotRect.maxY - pillH - 2, py))

        let pillRect = NSRect(x: px, y: py, width: pillW, height: pillH)
        let pillPath = NSBezierPath(roundedRect: pillRect, xRadius: 4, yRadius: 4)
        TspPalette.overlayBg.withAlphaComponent(0.92).setFill()
        pillPath.fill()
        (accent ? tint.withAlphaComponent(0.7) : TspPalette.border).setStroke()
        pillPath.lineWidth = 1
        pillPath.stroke()

        let textRect = NSRect(x: px + padX, y: py + padY, width: max(0, pillW - padX * 2), height: textSz.height)
        ns.draw(in: textRect, withAttributes: attrs)
    }
}

// MARK: - Usage Overlay & Chart Builders

extension TspSurfaceView {
    func buildChart(_ node: TspNode, doc: TspDocument, surface: TspSurface, sans: Bool, nowMs: Double) -> NSView {
        let kind = node.props["kind"]?.stringValue ?? ""
        let token = node.props["token"]?.stringValue ?? "accent"
        let tint = TspPalette.tokenColor(token) ?? TspPalette.color(forTone: token)

        let marks: [TspChartMarkItem] = (node.props["marks"]?.arrayValue ?? []).compactMap { entry in
            guard let value = entry["value"]?.numberValue else { return nil }
            let tone = entry["tone"]?.stringValue ?? "muted"
            return TspChartMarkItem(
                value: value,
                color: TspPalette.color(forTone: tone),
                title: entry["title"]?.stringValue
            )
        }
        let minVal = node.props["min"]?.numberValue
        let maxVal = node.props["max"]?.numberValue

        let chartView: NSView
        switch kind {
        case "spark":
            let series = node.props["series"]?.arrayValue ?? []
            let values = series.map { $0["value"]?.numberValue ?? 0 }
            let titles = series.map { $0["title"]?.stringValue }
            let tones: [NSColor?] = series.map { entry in
                entry["tone"]?.stringValue.map { TspPalette.color(forTone: $0) }
            }
            chartView = TspSparkChartView(
                values: values,
                titles: titles,
                tint: tint,
                tones: tones,
                marks: marks,
                minValue: minVal,
                maxValue: maxVal
            )

        case "bars":
            let series = node.props["series"]?.arrayValue ?? []
            let bars: [TspBarsChartView.Bar] = series.map { entry in
                TspBarsChartView.Bar(
                    label: entry["label"]?.stringValue,
                    value: entry["value"]?.numberValue ?? 0,
                    title: entry["title"]?.stringValue,
                    color: entry["tone"]?.stringValue.map { TspPalette.color(forTone: $0) }
                )
            }
            let sizeStr = node.props["size"]?.stringValue ?? "md"
            let plotH: CGFloat = sizeStr == "sm" ? 56 : (sizeStr == "lg" ? 128 : 88)
            chartView = TspBarsChartView(
                bars: bars,
                marks: marks,
                minValue: minVal,
                maxValue: maxVal,
                tint: tint,
                plotHeight: plotH
            )

        case "heatmap":
            let rawCells = node.props["cells"]?.arrayValue ?? []
            let cells: [[Double?]] = rawCells.map { row in
                (row.arrayValue ?? []).map { cell in
                    if case .null = cell { return nil }
                    return cell.numberValue
                }
            }
            let rowLabels = (node.props["rows"]?.arrayValue ?? []).map { $0.stringValue ?? "" }
            let colLabels: [(at: Int, label: String)] = (node.props["cols"]?.arrayValue ?? []).compactMap { col in
                guard let at = col["at"]?.intValue, let label = col["label"]?.stringValue else { return nil }
                return (at, label)
            }
            let tips: [[String?]] = (node.props["tips"]?.arrayValue ?? []).map { row in
                (row.arrayValue ?? []).map { $0.stringValue }
            }
            chartView = TspHeatmapChartView(
                cells: cells,
                rowLabels: rowLabels,
                colLabels: colLabels,
                tips: tips,
                tint: tint
            )

        case "scatter":
            let rawPoints = node.props["points"]?.arrayValue ?? []
            let points: [TspScatterChartView.Point] = rawPoints.compactMap { entry in
                guard let id = entry["id"]?.stringValue,
                      let x = entry["x"]?.numberValue,
                      let y = entry["y"]?.numberValue else { return nil }
                return TspScatterChartView.Point(
                    id: id,
                    x: x,
                    y: y,
                    size: entry["size"]?.numberValue,
                    label: entry["label"]?.stringValue ?? id,
                    title: entry["title"]?.stringValue,
                    group: entry["group"]?.stringValue
                )
            }
            let sizeStr = node.props["size"]?.stringValue
            let preferredH: CGFloat = (sizeStr == "lg") ? 176 : 150
            let scatterTint = node.props["token"]?.stringValue != nil ? tint : TspPalette.link
            chartView = TspScatterChartView(
                points: points,
                selectedId: node.props["selected"]?.stringValue,
                frontierMode: node.props["frontier"]?.stringValue,
                xLog: node.props["xLog"]?.boolValue == true,
                xUnit: node.props["xUnit"]?.stringValue ?? "",
                xLabel: node.props["xLabel"]?.stringValue ?? "",
                yLabel: node.props["yLabel"]?.stringValue ?? "",
                preferredHeight: preferredH,
                tint: scatterTint,
                onSelect: { [weak self] itemId in
                    self?.onRequestTerminalFirstResponder?()
                    self?.session.sendSelect(surfaceId: surface.id, nodeId: node.id, item: .string(itemId))
                }
            )

        default:
            return buildUnknownKind(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
        }

        if let summary = node.props["summary"] {
            let summaryAttr: NSAttributedString
            if let spans = summary.arrayValue, !spans.isEmpty {
                summaryAttr = TspTextFormatter.attributedString(
                    forSpans: spans, sans: sans, baseSize: 11.5, baseColor: TspPalette.muted
                )
            } else if let str = summary.stringValue, !str.isEmpty {
                summaryAttr = NSAttributedString(string: str, attributes: [
                    .font: TspPalette.bodyFont(sans: sans, size: 11.5),
                    .foregroundColor: TspPalette.muted,
                ])
            } else {
                summaryAttr = NSAttributedString()
            }
            if summaryAttr.length > 0 {
                let stack = NSStackView()
                stack.translatesAutoresizingMaskIntoConstraints = false
                stack.orientation = .vertical
                stack.alignment = .leading
                stack.spacing = 4
                stack.addArrangedSubview(chartView)
                let lbl = makeLabel(summaryAttr)
                stack.addArrangedSubview(lbl)
                chartView.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
                return stack
            }
        }
        return chartView
    }

    func buildUsageRole(
        _ node: TspNode,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double
    ) -> NSView? {
        guard let role = node.role, role.hasPrefix("omp.usage.") || role == "omp.overlay.usage" else {
            return nil
        }
        switch role {
        case "omp.overlay.usage":
            return buildUsageOverlay(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
        case "omp.usage.stats":
            return buildUsageStats(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
        case "omp.usage.section":
            return buildUsageSectionHeader(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
        case "omp.usage.quotas":
            return buildUsageQuotas(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
        case "omp.usage.provider":
            return buildUsageProviderRow(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
        case "omp.usage.window":
            return buildUsageWindowRow(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
        case "omp.usage.footnote":
            return buildUsageFootnote(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
        case "omp.usage.report":
            return buildUsageReport(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
        default:
            return nil
        }
    }

    private func buildUsageOverlay(
        _ node: TspNode,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double
    ) -> NSView {
        let container = FlippedView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.wantsLayer = true
        container.layer?.backgroundColor = TspPalette.overlayBg.cgColor
        container.layer?.cornerRadius = 12
        container.layer?.masksToBounds = true
        container.layer?.borderWidth = 1
        container.layer?.borderColor = TspPalette.borderAccent.cgColor

        // Flatten the single wrapper `col` inside `omp.overlay.usage` so header/body/footer can be
        // pinned cleanly while only `omp.usage.body` scrolls if tall.
        let topChildren = node.children.compactMap { doc.node($0) }.filter { hasVisibleContent($0, in: doc) }
        let items: [TspNode]
        if topChildren.count == 1 && topChildren[0].kind == "col" {
            items = topChildren[0].children.compactMap { doc.node($0) }.filter { hasVisibleContent($0, in: doc) }
        } else {
            items = topChildren
        }

        let hPad: CGFloat = 12
        let vPad: CGFloat = 10
        let outer = NSStackView()
        outer.translatesAutoresizingMaskIntoConstraints = false
        outer.orientation = .vertical
        outer.alignment = .leading
        outer.spacing = 8
        outer.edgeInsets = NSEdgeInsets(top: vPad, left: hPad, bottom: vPad, right: hPad)

        for item in items {
            if item.role == "omp.usage.body" {
                let bodyView = buildStack(item, orientation: .vertical, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
                if let bodyStack = bodyView as? NSStackView {
                    bodyStack.spacing = 10
                }
                let scroll = TspUsageBodyScrollView()
                scroll.translatesAutoresizingMaskIntoConstraints = false
                scroll.drawsBackground = false
                scroll.hasVerticalScroller = true
                scroll.hasHorizontalScroller = false
                scroll.autohidesScrollers = true
                scroll.scrollerStyle = .overlay
                scroll.borderType = .noBorder
                scroll.documentView = bodyView
                bodyView.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor).isActive = true
                // Allow shrinking when the modal hits its maxHeight while preferring full content height.
                scroll.setContentHuggingPriority(.defaultHigh, for: .vertical)
                scroll.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
                outer.addArrangedSubview(scroll)
                let fill = scroll.widthAnchor.constraint(equalTo: outer.widthAnchor, constant: -(hPad * 2))
                fill.priority = .init(998)
                fill.isActive = true
            } else {
                let v = buildView(for: item, in: doc, surface: surface, sans: sans, nowMs: nowMs)
                outer.addArrangedSubview(v)
                pinVerticalChildWidth(v, node: item, to: outer, inset: hPad * 2)
            }
        }

        container.addSubview(outer)
        NSLayoutConstraint.activate([
            outer.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            outer.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            outer.topAnchor.constraint(equalTo: container.topAnchor),
            outer.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        return container
    }

    private func buildUsageStats(
        _ node: TspNode,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double
    ) -> NSView {
        let statNodes = node.children.compactMap { doc.node($0) }.filter { hasVisibleContent($0, in: doc) }
        let cards = statNodes.map { buildUsageStatCard($0, doc: doc, surface: surface, sans: sans, nowMs: nowMs) }
        return TspUsageStatsGridView(cards: cards)
    }

    private func buildUsageStatCard(
        _ node: TspNode,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double
    ) -> NSView {
        let box = FlippedView()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.wantsLayer = true
        box.layer?.backgroundColor = NSColor(white: 1, alpha: 0.035).cgColor
        box.layer?.cornerRadius = 8
        box.layer?.borderWidth = 1
        box.layer?.borderColor = NSColor(white: 1, alpha: 0.075).cgColor
        if let tip = node.props["title"]?.stringValue, !tip.isEmpty {
            box.tspDynamicToolTip = tip
        }

        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.edgeInsets = NSEdgeInsets(top: 9, left: 10, bottom: 9, right: 10)

        for cid in node.children {
            guard let child = doc.node(cid), hasVisibleContent(child, in: doc) else { continue }
            let view: NSView
            if child.role == "omp.usage.stat.label" {
                let text = plainText(of: child)
                let lbl = makeLabel(NSAttributedString(string: text, attributes: [
                    .font: TspPalette.bodyFont(sans: sans, size: 11, weight: .medium),
                    .foregroundColor: TspPalette.muted,
                ]), selectable: true, wraps: false)
                lbl.lineBreakMode = .byTruncatingTail
                view = lbl
            } else if child.role == "omp.usage.stat.sub" {
                let text = plainText(of: child)
                let lbl = makeLabel(NSAttributedString(string: text, attributes: [
                    .font: TspPalette.bodyFont(sans: sans, size: 10.5, weight: .regular),
                    .foregroundColor: TspPalette.dim,
                ]), selectable: true, wraps: false)
                lbl.lineBreakMode = .byTruncatingTail
                view = lbl
            } else if child.kind == "row" {
                // Figure row: prominent value + optional spark chart on the right.
                let figRow = NSStackView()
                figRow.translatesAutoresizingMaskIntoConstraints = false
                figRow.orientation = .horizontal
                figRow.alignment = .bottom
                figRow.spacing = 8
                figRow.setClippingResistancePriority(.init(1), for: .horizontal)
                for fcid in child.children {
                    guard let fchild = doc.node(fcid), hasVisibleContent(fchild, in: doc) else { continue }
                    if fchild.role == "omp.usage.stat.value" {
                        let attr = Self.usageStatValueString(fchild, sans: sans)
                        let lbl = makeLabel(attr, selectable: true, wraps: false)
                        lbl.lineBreakMode = .byTruncatingTail
                        lbl.setContentHuggingPriority(.defaultLow, for: .horizontal)
                        lbl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                        figRow.addArrangedSubview(lbl)
                    } else {
                        let fv = buildView(for: fchild, in: doc, surface: surface, sans: sans, nowMs: nowMs)
                        figRow.addArrangedSubview(fv)
                    }
                }
                view = figRow
            } else {
                view = buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs)
            }
            stack.addArrangedSubview(view)
            let fill = view.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -20)
            fill.priority = .init(998)
            fill.isActive = true
        }

        box.addSubview(stack)
        let stackBottom = stack.bottomAnchor.constraint(equalTo: box.bottomAnchor)
        stackBottom.priority = .init(999)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            stack.topAnchor.constraint(equalTo: box.topAnchor),
            stackBottom,
        ])
        return box
    }

    private static func usageStatValueString(_ node: TspNode, sans: Bool) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let bigFont = TspPalette.digitFont(size: 17, weight: .semibold)
        let smallFont = TspPalette.bodyFont(sans: sans, size: 11.5, weight: .regular)
        if let spans = node.props["spans"]?.arrayValue, !spans.isEmpty {
            for span in spans {
                guard let t = span["t"]?.stringValue, !t.isEmpty else { continue }
                let style = span["s"]?.stringValue ?? ""
                let styleTokens = style.split(separator: " ").map(String.init)
                let tokens = Set(styleTokens)
                let isSecondary = tokens.contains("dim") || tokens.contains("muted")
                let color: NSColor = styleTokens.compactMap { TspPalette.tokenColor($0) }.first
                    ?? (isSecondary ? TspPalette.muted : TspPalette.fg)
                let font = isSecondary ? smallFont : bigFont
                out.append(NSAttributedString(string: t, attributes: [
                    .font: font,
                    .foregroundColor: color,
                ]))
            }
        } else {
            out.append(NSAttributedString(string: node.props["text"]?.stringValue ?? "", attributes: [
                .font: bigFont,
                .foregroundColor: TspPalette.fg,
            ]))
        }
        return out
    }

    private func buildUsageSectionHeader(
        _ node: TspNode,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double
    ) -> NSView {
        let wrap = NSStackView()
        wrap.translatesAutoresizingMaskIntoConstraints = false
        wrap.orientation = .vertical
        wrap.alignment = .leading
        wrap.spacing = 5

        let rule = NSView()
        rule.translatesAutoresizingMaskIntoConstraints = false
        rule.wantsLayer = true
        rule.layer?.backgroundColor = TspPalette.borderMuted.cgColor
        rule.heightAnchor.constraint(equalToConstant: 1).isActive = true
        wrap.addArrangedSubview(rule)
        rule.widthAnchor.constraint(equalTo: wrap.widthAnchor).isActive = true

        let row = NSStackView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.setClippingResistancePriority(.init(1), for: .horizontal)

        for cid in node.children {
            guard let child = doc.node(cid), hasVisibleContent(child, in: doc) else { continue }
            if child.role == "omp.usage.section.title" {
                let lbl = makeLabel(NSAttributedString(string: plainText(of: child), attributes: [
                    .font: TspPalette.bodyFont(sans: sans, size: 12.5, weight: .semibold),
                    .foregroundColor: TspPalette.fg,
                ]), selectable: true, wraps: false)
                lbl.lineBreakMode = .byTruncatingTail
                lbl.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
                row.addArrangedSubview(lbl)
            } else if child.role == "omp.usage.section.meta" {
                let lbl = makeLabel(NSAttributedString(string: plainText(of: child), attributes: [
                    .font: TspPalette.bodyFont(sans: sans, size: 11.5, weight: .regular),
                    .foregroundColor: TspPalette.muted,
                ]), selectable: true, wraps: false)
                lbl.lineBreakMode = .byTruncatingTail
                lbl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                if let tip = child.props["title"]?.stringValue, !tip.isEmpty {
                    lbl.tspDynamicToolTip = tip
                }
                row.addArrangedSubview(lbl)
            } else {
                let cv = buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs)
                if (child.props["grow"]?.numberValue ?? 0) > 0 {
                    cv.setContentHuggingPriority(.init(1), for: .horizontal)
                    cv.setContentCompressionResistancePriority(.init(1), for: .horizontal)
                }
                row.addArrangedSubview(cv)
            }
        }
        wrap.addArrangedSubview(row)
        row.widthAnchor.constraint(equalTo: wrap.widthAnchor).isActive = true
        return wrap
    }

    private func buildUsageQuotas(
        _ node: TspNode,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double
    ) -> NSView {
        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10

        for cid in node.children {
            guard let child = doc.node(cid), hasVisibleContent(child, in: doc) else { continue }
            let v = buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs)
            stack.addArrangedSubview(v)
            pinVerticalChildWidth(v, node: child, to: stack)
        }
        return stack
    }

    private func buildUsageProviderRow(
        _ node: TspNode,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double
    ) -> NSView {
        let row = TspUsageProviderRowView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .horizontal
        row.alignment = .top
        row.spacing = 14
        row.setClippingResistancePriority(.init(1), for: .horizontal)

        for cid in node.children {
            guard let child = doc.node(cid), hasVisibleContent(child, in: doc) else { continue }
            if child.role == "omp.usage.provider.head" {
                let headStack = NSStackView()
                headStack.translatesAutoresizingMaskIntoConstraints = false
                headStack.orientation = .vertical
                headStack.alignment = .leading
                headStack.spacing = 2
                let headWidth = headStack.widthAnchor.constraint(equalToConstant: 152)
                headWidth.priority = .init(999)
                headWidth.isActive = true
                headStack.setContentHuggingPriority(.required, for: .horizontal)
                headStack.setContentCompressionResistancePriority(.required, for: .horizontal)
                let headFill = headStack.widthAnchor.constraint(equalTo: row.widthAnchor)
                headFill.priority = .init(998)
                row.configureHead(headStack, widthConstraint: headWidth, fillConstraint: headFill)

                for hcid in child.children {
                    guard let hchild = doc.node(hcid), hasVisibleContent(hchild, in: doc) else { continue }
                    let hv: NSView
                    if hchild.role == "omp.usage.provider.meta" {
                        let attr: NSAttributedString
                        if let spans = hchild.props["spans"]?.arrayValue, !spans.isEmpty {
                            attr = TspTextFormatter.attributedString(forSpans: spans, sans: sans, baseSize: 11, baseColor: TspPalette.muted)
                        } else {
                            attr = NSAttributedString(string: plainText(of: hchild), attributes: [
                                .font: TspPalette.bodyFont(sans: sans, size: 11),
                                .foregroundColor: TspPalette.muted,
                            ])
                        }
                        let lbl = makeLabel(attr, selectable: true, wraps: false)
                        switch hchild.props["truncate"]?.stringValue {
                        case "middle": lbl.lineBreakMode = .byTruncatingMiddle
                        case "start": lbl.lineBreakMode = .byTruncatingHead
                        default: lbl.lineBreakMode = .byTruncatingTail
                        }
                        if let tip = hchild.props["title"]?.stringValue, !tip.isEmpty {
                            lbl.tspDynamicToolTip = tip
                        }
                        hv = lbl
                    } else {
                        hv = buildView(for: hchild, in: doc, surface: surface, sans: sans, nowMs: nowMs)
                    }
                    headStack.addArrangedSubview(hv)
                    let fill = hv.widthAnchor.constraint(equalTo: headStack.widthAnchor)
                    fill.priority = .init(998)
                    fill.isActive = true
                }
                row.addArrangedSubview(headStack)
            } else {
                let cv = buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs)
                if let winStack = cv as? NSStackView {
                    winStack.spacing = 6
                }
                cv.setContentHuggingPriority(.init(1), for: .horizontal)
                cv.setContentCompressionResistancePriority(.init(1), for: .horizontal)
                row.addArrangedSubview(cv)
                let winFill = cv.widthAnchor.constraint(equalTo: row.widthAnchor)
                winFill.priority = .init(998)
                row.configureWindowsFill(winFill)
            }
        }
        return row
    }

    private func buildUsageWindowRow(
        _ node: TspNode,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double
    ) -> NSView {
        let row = NSStackView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        row.setClippingResistancePriority(.init(1), for: .horizontal)

        let children = node.children.compactMap { doc.node($0) }.filter { hasVisibleContent($0, in: doc) }
        var hasReset = false

        for child in children {
            if child.role == "omp.usage.label" {
                let attr = NSAttributedString(string: plainText(of: child), attributes: [
                    .font: TspPalette.bodyFont(sans: sans, size: 12),
                    .foregroundColor: TspPalette.fg,
                ])
                let lbl = makeLabel(attr, selectable: true, wraps: false)
                lbl.lineBreakMode = .byTruncatingTail
                if let tip = child.props["title"]?.stringValue, !tip.isEmpty {
                    lbl.tspDynamicToolTip = tip
                }
                let preferredLabelW = lbl.widthAnchor.constraint(equalToConstant: 164)
                preferredLabelW.priority = .init(600)
                preferredLabelW.isActive = true
                let minLabelW = lbl.widthAnchor.constraint(greaterThanOrEqualToConstant: 64)
                minLabelW.priority = .init(500)
                minLabelW.isActive = true
                lbl.setContentHuggingPriority(.init(600), for: .horizontal)
                lbl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                row.addArrangedSubview(lbl)
            } else if child.kind == "meter" || child.kind == "progress" {
                let meter = buildMeter(child, sans: sans)
                let minMeterW = meter.widthAnchor.constraint(greaterThanOrEqualToConstant: 48)
                minMeterW.priority = .init(700)
                minMeterW.isActive = true
                meter.setContentHuggingPriority(.init(1), for: .horizontal)
                meter.setContentCompressionResistancePriority(.init(1), for: .horizontal)
                row.addArrangedSubview(meter)
            } else if child.role == "omp.usage.pct" {
                let attr: NSAttributedString
                if let spans = child.props["spans"]?.arrayValue, !spans.isEmpty {
                    attr = TspTextFormatter.attributedString(forSpans: spans, sans: sans, baseSize: 12, baseColor: TspPalette.fg)
                } else {
                    attr = NSAttributedString(string: plainText(of: child), attributes: [
                        .font: TspPalette.monoFont(size: 12),
                        .foregroundColor: TspPalette.fg,
                    ])
                }
                let lbl = makeLabel(attr, selectable: true, wraps: false)
                lbl.alignment = .right
                lbl.widthAnchor.constraint(equalToConstant: 72).isActive = true
                lbl.setContentHuggingPriority(.required, for: .horizontal)
                lbl.setContentCompressionResistancePriority(.required, for: .horizontal)
                row.addArrangedSubview(lbl)
            } else if child.role == "omp.usage.reset" {
                hasReset = true
                let lbl = makeLabel(NSAttributedString(string: plainText(of: child), attributes: [
                    .font: TspPalette.bodyFont(sans: sans, size: 11.5),
                    .foregroundColor: TspPalette.dim,
                ]), selectable: true, wraps: false)
                lbl.alignment = .right
                lbl.lineBreakMode = .byTruncatingTail
                if let tip = child.props["title"]?.stringValue, !tip.isEmpty {
                    lbl.tspDynamicToolTip = tip
                }
                let resetW = lbl.widthAnchor.constraint(equalToConstant: 96)
                resetW.priority = .init(800)
                resetW.isActive = true
                lbl.setContentHuggingPriority(.required, for: .horizontal)
                lbl.setContentCompressionResistancePriority(.init(740), for: .horizontal)
                row.addArrangedSubview(lbl)
            } else {
                let cv = buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs)
                row.addArrangedSubview(cv)
            }
        }

        // Keep bar + percentage columns aligned even when a provider window has no reset timestamp.
        if !hasReset {
            let placeholder = NSView()
            placeholder.translatesAutoresizingMaskIntoConstraints = false
            let placeholderW = placeholder.widthAnchor.constraint(equalToConstant: 96)
            placeholderW.priority = .init(800)
            placeholderW.isActive = true
            placeholder.heightAnchor.constraint(equalToConstant: 1).isActive = true
            placeholder.setContentHuggingPriority(.required, for: .horizontal)
            placeholder.setContentCompressionResistancePriority(.init(740), for: .horizontal)
            row.addArrangedSubview(placeholder)
        }
        return row
    }

    private func buildUsageFootnote(
        _ node: TspNode,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double
    ) -> NSView {
        let row = NSStackView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .horizontal
        row.alignment = .top
        row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: 2, left: 0, bottom: 0, right: 0)
        row.setClippingResistancePriority(.init(1), for: .horizontal)
        var hasFlexibleChild = false
        for cid in node.children {
            guard let child = doc.node(cid), hasVisibleContent(child, in: doc) else { continue }
            let cv = buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs)
            let isFlexible = (child.kind == "text" && child.props["wrap"]?.stringValue == "word")
                || (child.kind == "row" && child.props["wrap"]?.boolValue == true)
                || (child.props["grow"]?.numberValue ?? 0) > 0
            if isFlexible {
                cv.setContentHuggingPriority(.init(1), for: .horizontal)
                cv.setContentCompressionResistancePriority(.init(1), for: .horizontal)
                hasFlexibleChild = true
            } else {
                cv.setContentHuggingPriority(.required, for: .horizontal)
                cv.setContentCompressionResistancePriority(.required, for: .horizontal)
            }
            row.addArrangedSubview(cv)
        }
        if !hasFlexibleChild {
            let trailing = NSView()
            trailing.translatesAutoresizingMaskIntoConstraints = false
            trailing.setContentHuggingPriority(.init(1), for: .horizontal)
            trailing.setContentCompressionResistancePriority(.init(1), for: .horizontal)
            trailing.heightAnchor.constraint(equalToConstant: 1).isActive = true
            row.addArrangedSubview(trailing)
        }
        return row
    }

    private func buildUsageReport(
        _ node: TspNode,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double
    ) -> NSView {
        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8

        for cid in node.children {
            guard let child = doc.node(cid), hasVisibleContent(child, in: doc) else { continue }
            let v = buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs)
            stack.addArrangedSubview(v)
            pinVerticalChildWidth(v, node: child, to: stack)
        }
        return stack
    }
}
