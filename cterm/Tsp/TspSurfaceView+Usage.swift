import AppKit

// MARK: - Usage Dashboard & Chart Views

/// Vertical bar sparkline (`chart` with `kind: "spark"`).
final class TspSparkChartView: NSView {
    override var isFlipped: Bool { true }

    private let values: [Double]
    private let titles: [String?]
    private let tint: NSColor
    private var hoveredIndex: Int?
    private var trackingArea: NSTrackingArea?

    init(values: [Double], titles: [String?], tint: NSColor) {
        self.values = values
        self.titles = titles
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
        let maxVal = max(values.max() ?? 0, 1e-9)
        let count = CGFloat(values.count)
        let gap: CGFloat = bounds.width / count >= 3.5 ? 1.0 : 0.5
        let barW = max(1.0, (bounds.width - gap * max(0, count - 1)) / count)
        let h = bounds.height - 2

        for (i, raw) in values.enumerated() {
            let v = max(0, raw)
            let x = CGFloat(i) * (barW + gap)
            let barH = v > 0 ? max(2.0, round(h * CGFloat(v / maxVal))) : 1.5
            let rect = NSRect(x: x, y: bounds.height - barH, width: barW, height: barH)
            let isHovered = (hoveredIndex == i)
            let color: NSColor
            if v <= 0 {
                color = NSColor(white: 1, alpha: isHovered ? 0.25 : 0.08)
            } else {
                color = tint.withAlphaComponent(isHovered ? 1.0 : 0.78)
            }
            color.setFill()
            NSBezierPath(roundedRect: rect, xRadius: min(1.0, barW * 0.4), yRadius: min(1.0, barW * 0.4)).fill()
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
        if availW >= 500 {
            cols = min(cards.count, 4)
        } else if availW >= 260 {
            cols = min(cards.count, 2)
        } else {
            cols = 1
        }
        let colW = max(60, floor((availW - hSpacing * CGFloat(max(0, cols - 1))) / CGFloat(cols)))
        let totalRowW = colW * CGFloat(cols) + hSpacing * CGFloat(max(0, cols - 1))
        let extraW = max(0, availW - totalRowW)

        var y: CGFloat = 0
        var idx = 0
        while idx < cards.count {
            let rowEnd = min(cards.count, idx + cols)
            var rowH: CGFloat = 0
            var widths: [CGFloat] = []
            for j in idx..<rowEnd {
                let c = j - idx
                let w = colW + (c == cols - 1 ? extraW : 0)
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
    override var intrinsicContentSize: NSSize {
        guard let doc = documentView else {
            return NSSize(width: NSView.noIntrinsicMetric, height: 0)
        }
        let h = max(1, ceil(doc.fittingSize.height))
        return NSSize(width: NSView.noIntrinsicMetric, height: h)
    }

    override func layout() {
        super.layout()
        invalidateIntrinsicContentSize()
    }
}

// MARK: - Usage Overlay & Chart Builders

extension TspSurfaceView {
    func buildChart(_ node: TspNode, doc: TspDocument, surface: TspSurface, sans: Bool, nowMs: Double) -> NSView {
        let kind = node.props["kind"]?.stringValue ?? ""
        let token = node.props["token"]?.stringValue ?? "accent"
        let tint = TspPalette.color(forTone: token)

        switch kind {
        case "spark":
            let series = node.props["series"]?.arrayValue ?? []
            let values = series.map { $0["value"]?.numberValue ?? 0 }
            let titles = series.map { $0["title"]?.stringValue }
            return TspSparkChartView(values: values, titles: titles, tint: tint)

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
            return TspHeatmapChartView(
                cells: cells,
                rowLabels: rowLabels,
                colLabels: colLabels,
                tips: tips,
                tint: tint
            )

        default:
            return buildUnknownKind(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
        }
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

        let hPad: CGFloat = 16
        let vPad: CGFloat = 14
        let outer = NSStackView()
        outer.translatesAutoresizingMaskIntoConstraints = false
        outer.orientation = .vertical
        outer.alignment = .leading
        outer.spacing = 12
        outer.edgeInsets = NSEdgeInsets(top: vPad, left: hPad, bottom: vPad, right: hPad)

        for item in items {
            if item.role == "omp.usage.body" {
                let bodyView = buildStack(item, orientation: .vertical, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
                if let bodyStack = bodyView as? NSStackView {
                    bodyStack.spacing = 14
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
        let bigFont = NSFont.monospacedDigitSystemFont(ofSize: 17, weight: .semibold)
        let smallFont = TspPalette.bodyFont(sans: sans, size: 11.5, weight: .regular)
        if let spans = node.props["spans"]?.arrayValue, !spans.isEmpty {
            for span in spans {
                guard let t = span["t"]?.stringValue, !t.isEmpty else { continue }
                let style = span["s"]?.stringValue ?? ""
                let tokens = Set(style.split(separator: " ").map(String.init))
                let isSecondary = tokens.contains("dim") || tokens.contains("muted")
                let color: NSColor = isSecondary ? TspPalette.muted : TspPalette.fg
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
        wrap.spacing = 8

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
                row.addArrangedSubview(lbl)
            } else if child.role == "omp.usage.section.meta" {
                let lbl = makeLabel(NSAttributedString(string: plainText(of: child), attributes: [
                    .font: TspPalette.bodyFont(sans: sans, size: 11.5, weight: .regular),
                    .foregroundColor: TspPalette.muted,
                ]), selectable: true, wraps: false)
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
        let row = NSStackView()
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
                headStack.widthAnchor.constraint(equalToConstant: 152).isActive = true
                headStack.setContentHuggingPriority(.required, for: .horizontal)
                headStack.setContentCompressionResistancePriority(.required, for: .horizontal)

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
                lbl.widthAnchor.constraint(equalToConstant: 164).isActive = true
                lbl.setContentHuggingPriority(.required, for: .horizontal)
                lbl.setContentCompressionResistancePriority(.required, for: .horizontal)
                row.addArrangedSubview(lbl)
            } else if child.kind == "meter" || child.kind == "progress" {
                let meter = buildMeter(child, sans: sans)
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
                lbl.widthAnchor.constraint(equalToConstant: 62).isActive = true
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
                if let tip = child.props["title"]?.stringValue, !tip.isEmpty {
                    lbl.tspDynamicToolTip = tip
                }
                lbl.widthAnchor.constraint(equalToConstant: 96).isActive = true
                lbl.setContentHuggingPriority(.required, for: .horizontal)
                lbl.setContentCompressionResistancePriority(.required, for: .horizontal)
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
            placeholder.widthAnchor.constraint(equalToConstant: 96).isActive = true
            placeholder.heightAnchor.constraint(equalToConstant: 1).isActive = true
            placeholder.setContentHuggingPriority(.required, for: .horizontal)
            placeholder.setContentCompressionResistancePriority(.required, for: .horizontal)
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
        row.alignment = .centerY
        row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: 2, left: 0, bottom: 0, right: 0)
        for cid in node.children {
            guard let child = doc.node(cid), hasVisibleContent(child, in: doc) else { continue }
            let cv = buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs)
            row.addArrangedSubview(cv)
        }
        let trailing = NSView()
        trailing.translatesAutoresizingMaskIntoConstraints = false
        trailing.setContentHuggingPriority(.init(1), for: .horizontal)
        trailing.heightAnchor.constraint(equalToConstant: 1).isActive = true
        row.addArrangedSubview(trailing)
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
