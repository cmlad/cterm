import AppKit

// MARK: - Work Tape (`omp.overlay.tape` / `omp.tape`)

struct TspTapeModel: Equatable {
    struct Cmd: Equatable {
        let t0: Double
        let t1: Double?
        let state: String
        let label: String
    }

    struct Span: Equatable {
        let t0: Double
        let t1: Double?
        let state: String
        let label: String
        let target: String?
        let tool: String?
        let cmds: [Cmd]
    }

    struct Lane: Equatable {
        let id: String
        let ref: String
        let name: String
        let kind: String
        let status: String
        let meta: String?
        let spans: [Span]
    }

    let startMs: Double
    let nowMs: Double
    let lanes: [Lane]

    static let maxSafeDurationMs: Double = 365.0 * 24.0 * 3600.0 * 1000.0 * 100.0

    static func safeDurationText(_ rawMs: Double) -> String {
        guard rawMs.isFinite, rawMs > 0 else {
            return TspTextFormatter.formatDuration(0, clock: false)
        }
        return TspTextFormatter.formatDuration(min(rawMs, maxSafeDurationMs), clock: false)
    }

    private static func finiteNumber(_ raw: Double?, fallback: Double) -> Double {
        guard let raw, raw.isFinite else { return fallback }
        return raw
    }

    static func parse(tapeNode: TspNode, in doc: TspDocument) -> TspTapeModel {
        let startMs = finiteNumber(tapeNode.props["start"]?.numberValue, fallback: 0)
        let rawNowMs = finiteNumber(tapeNode.props["now"]?.numberValue, fallback: startMs)
        let nowMs = max(startMs, rawNowMs)

        let laneNodes = tapeNode.children
            .compactMap { doc.node($0) }
            .filter { !$0.isHidden && $0.role == "omp.tape.lane" }

        let lanes: [Lane] = laneNodes.map { laneNode in
            let ref = laneNode.props["ref"]?.stringValue ?? laneNode.id
            let name = laneNode.props["name"]?.stringValue ?? ref
            let kind = laneNode.props["kind"]?.stringValue ?? "agent"
            let status = laneNode.props["status"]?.stringValue ?? "running"
            let meta = laneNode.props["meta"]?.stringValue

            let spanNodes = laneNode.children
                .compactMap { doc.node($0) }
                .filter { !$0.isHidden && $0.role == "omp.tape.span" }

            let spans: [Span] = spanNodes.map { spanNode in
                let t0 = finiteNumber(spanNode.props["t0"]?.numberValue, fallback: startMs)
                let rawT1 = spanNode.props["t1"]?.numberValue
                let t1 = (rawT1?.isFinite == true) ? rawT1 : nil
                let state = spanNode.props["state"]?.stringValue ?? (t1 == nil ? "run" : "ok")
                let label = spanNode.props["label"]?.stringValue
                    ?? spanNode.props["tool"]?.stringValue
                    ?? spanNode.props["text"]?.stringValue
                    ?? ""
                let target = spanNode.props["target"]?.stringValue
                let tool = spanNode.props["tool"]?.stringValue

                let cmdNodes = spanNode.children
                    .compactMap { doc.node($0) }
                    .filter { !$0.isHidden && $0.role == "omp.tape.cmd" }

                let cmds: [Cmd] = cmdNodes.map { cmdNode in
                    let ct0 = finiteNumber(cmdNode.props["t0"]?.numberValue, fallback: t0)
                    let rawCt1 = cmdNode.props["t1"]?.numberValue
                    let ct1 = (rawCt1?.isFinite == true) ? rawCt1 : nil
                    let cstate = cmdNode.props["state"]?.stringValue ?? (ct1 == nil ? "run" : "ok")
                    let clabel = cmdNode.props["label"]?.stringValue
                        ?? cmdNode.props["text"]?.stringValue
                        ?? ""
                    return Cmd(t0: ct0, t1: ct1, state: cstate, label: clabel)
                }

                return Span(
                    t0: t0,
                    t1: t1,
                    state: state,
                    label: label,
                    target: target,
                    tool: tool,
                    cmds: cmds
                )
            }

            return Lane(
                id: laneNode.id,
                ref: ref,
                name: name,
                kind: kind,
                status: status,
                meta: meta,
                spans: spans
            )
        }

        return TspTapeModel(startMs: startMs, nowMs: nowMs, lanes: lanes)
    }
}

/// Retained modal Work Tape timeline overlay (`omp.overlay.tape` -> `omp.tape`).
/// Updates in place across `omp`'s periodic refresh ticks without tearing down or resetting scroll.
final class TspTapeView: NSView {
    var onOpenRef: ((_ surfaceId: String, _ nodeId: String, _ ref: String) -> Void)?
    var onClose: ((_ surfaceId: String, _ nodeId: String) -> Void)?

    private var surfaceId: String = ""
    private var overlayNodeId: String = ""
    private var tapeNodeId: String = ""
    private(set) var model: TspTapeModel = TspTapeModel(startMs: 0, nowMs: 0, lanes: [])

    private let headerBar = FlippedView()
    private let titleLabel = NSTextField(labelWithString: "Work Tape")
    private let summaryLabel = NSTextField(labelWithString: "")
    private let closeButton = TspInteractiveBox()
    private let closeLabel = NSTextField(labelWithString: "Close")
    private var closeLabelCenterY: NSLayoutConstraint?
    private var closeButtonHeight: NSLayoutConstraint?
    private let divider = NSView()
    let scrollView = NSScrollView()
    let canvasView = TspTapeCanvasView()

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.backgroundColor = TspPalette.overlayBg.cgColor
        layer?.borderColor = TspPalette.borderAccent.cgColor
        layer?.borderWidth = 1
        layer?.masksToBounds = true
        setupSubviews()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    private func setupSubviews() {
        headerBar.translatesAutoresizingMaskIntoConstraints = false
        headerBar.wantsLayer = true
        headerBar.layer?.backgroundColor = TspPalette.srgb(0.075, 0.078, 0.085, 1).cgColor

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.isEditable = false
        titleLabel.isSelectable = false
        titleLabel.isBezeled = false
        titleLabel.drawsBackground = false
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.init(400), for: .horizontal)

        summaryLabel.translatesAutoresizingMaskIntoConstraints = false
        summaryLabel.isEditable = false
        summaryLabel.isSelectable = false
        summaryLabel.isBezeled = false
        summaryLabel.drawsBackground = false
        summaryLabel.lineBreakMode = .byTruncatingTail
        summaryLabel.setContentHuggingPriority(.init(1), for: .horizontal)
        summaryLabel.setContentCompressionResistancePriority(.init(150), for: .horizontal)

        closeButton.translatesAutoresizingMaskIntoConstraints = false
        closeButton.wantsLayer = true
        closeButton.layer?.cornerRadius = 5
        closeButton.layer?.backgroundColor = TspPalette.pillBg.cgColor
        closeButton.layer?.borderColor = TspPalette.border.cgColor
        closeButton.layer?.borderWidth = 1
        closeButton.setAccessibilityRole(.button)
        closeButton.setAccessibilityLabel("Close")
        closeButton.onClick = { [weak self] _ in
            guard let self else { return }
            self.onClose?(self.surfaceId, self.overlayNodeId)
        }

        closeLabel.translatesAutoresizingMaskIntoConstraints = false
        closeLabel.isEditable = false
        closeLabel.isSelectable = false
        closeLabel.isBezeled = false
        closeLabel.drawsBackground = false
        closeLabel.setContentHuggingPriority(.required, for: .horizontal)
        closeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        closeButton.addSubview(closeLabel)
        let closePinned = TspLabelAlignment.pinInkCentered(
            closeLabel,
            in: closeButton,
            leading: 9,
            trailing: 9,
            verticalPadding: 3
        )
        closeLabelCenterY = closePinned.centerY
        closeButtonHeight = closePinned.height

        closeButton.setContentHuggingPriority(.required, for: .horizontal)
        closeButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        headerBar.addSubview(titleLabel)
        headerBar.addSubview(summaryLabel)
        headerBar.addSubview(closeButton)
        let titleLead = titleLabel.leadingAnchor.constraint(equalTo: headerBar.leadingAnchor, constant: 12)
        titleLead.priority = .init(900)
        let summaryGap = summaryLabel.leadingAnchor.constraint(equalTo: titleLabel.trailingAnchor, constant: 8)
        summaryGap.priority = .init(800)
        let closeGap = closeButton.leadingAnchor.constraint(greaterThanOrEqualTo: summaryLabel.trailingAnchor, constant: 6)
        closeGap.priority = .init(900)
        let closeTitleGap = closeButton.leadingAnchor.constraint(greaterThanOrEqualTo: titleLabel.trailingAnchor, constant: 6)
        closeTitleGap.priority = .init(999)
        NSLayoutConstraint.activate([
            headerBar.heightAnchor.constraint(equalToConstant: 40),
            titleLead,
            titleLabel.leadingAnchor.constraint(greaterThanOrEqualTo: headerBar.leadingAnchor, constant: 6),
            titleLabel.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),
            summaryGap,
            summaryLabel.leadingAnchor.constraint(greaterThanOrEqualTo: titleLabel.trailingAnchor),
            summaryLabel.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),
            closeGap,
            closeTitleGap,
            closeButton.trailingAnchor.constraint(equalTo: headerBar.trailingAnchor, constant: -8),
            closeButton.centerYAnchor.constraint(equalTo: headerBar.centerYAnchor),
        ])

        divider.translatesAutoresizingMaskIntoConstraints = false
        divider.wantsLayer = true
        divider.layer?.backgroundColor = TspPalette.border.cgColor

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsetsZero

        canvasView.onLaneClick = { [weak self] ref in
            guard let self else { return }
            self.onOpenRef?(self.surfaceId, self.tapeNodeId, ref)
        }
        scrollView.documentView = canvasView

        addSubview(headerBar)
        addSubview(divider)
        addSubview(scrollView)
        NSLayoutConstraint.activate([
            headerBar.leadingAnchor.constraint(equalTo: leadingAnchor),
            headerBar.trailingAnchor.constraint(equalTo: trailingAnchor),
            headerBar.topAnchor.constraint(equalTo: topAnchor),

            divider.leadingAnchor.constraint(equalTo: leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: trailingAnchor),
            divider.topAnchor.constraint(equalTo: headerBar.bottomAnchor),
            divider.heightAnchor.constraint(equalToConstant: 1),

            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: divider.bottomAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    func update(
        overlayNode: TspNode,
        tapeNode: TspNode,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool
    ) {
        self.surfaceId = surface.id
        self.overlayNodeId = overlayNode.id
        self.tapeNodeId = tapeNode.id
        self.identifier = NSUserInterfaceItemIdentifier("tsp:\(overlayNode.id)")

        let parsed = TspTapeModel.parse(tapeNode: tapeNode, in: doc)
        self.model = parsed

        titleLabel.font = TspPalette.bodyFont(sans: sans, size: 13.5, weight: .semibold)
        titleLabel.textColor = TspPalette.fg

        let elapsedMs = max(0, parsed.nowMs - parsed.startMs)
        let laneWord = parsed.lanes.count == 1 ? "lane" : "lanes"
        let activeCount = parsed.lanes.filter { $0.status == "running" || $0.status == "queued" }.count
        let activePart = activeCount > 0 ? " · \(activeCount) active" : ""
        summaryLabel.stringValue = "\(parsed.lanes.count) \(laneWord)\(activePart) · \(TspTapeModel.safeDurationText(elapsedMs))"
        summaryLabel.font = TspPalette.bodyFont(sans: sans, size: 11.5, weight: .regular)
        summaryLabel.textColor = TspPalette.muted

        closeLabel.font = TspPalette.bodyFont(sans: sans, size: 11.5, weight: .medium)
        closeLabel.textColor = TspPalette.footerFg
        if let cy = closeLabelCenterY, let h = closeButtonHeight {
            TspLabelAlignment.updateInkCenteredConstraints(for: closeLabel, centerY: cy, height: h, verticalPadding: 3)
        }

        canvasView.setModel(parsed, sans: sans)
        syncCanvasSizeAndClampScroll(forceRebuild: true)
    }

    override func layout() {
        super.layout()
        syncCanvasSizeAndClampScroll(forceRebuild: false)
    }

    private func syncCanvasSizeAndClampScroll(forceRebuild: Bool) {
        let clipSize = scrollView.contentSize
        guard clipSize.width > 1 else {
            if forceRebuild {
                canvasView.rebuildLayout(forWidth: max(1, canvasView.bounds.width))
            }
            return
        }
        let savedY = scrollView.contentView.bounds.origin.y
        let targetHeight = max(clipSize.height, canvasView.requiredHeight(forLaneCount: model.lanes.count))
        let newSize = NSSize(width: clipSize.width, height: targetHeight)
        let sizeChanged = abs(canvasView.frame.width - newSize.width) > 0.5
            || abs(canvasView.frame.height - newSize.height) > 0.5
        if sizeChanged {
            canvasView.frame = NSRect(origin: .zero, size: newSize)
        }
        if sizeChanged || forceRebuild {
            canvasView.rebuildLayout(forWidth: newSize.width)
        }
        let maxY = max(0, targetHeight - clipSize.height)
        let clampedY = min(max(0, savedY), maxY)
        if abs(scrollView.contentView.bounds.origin.y - clampedY) > 0.5 {
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: clampedY))
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
    }
}

/// Unified single-scroll flipped canvas drawing both the left lane header column and the right
/// timeline track (ruler, lane bands, spans, nested commands, and wire-`now` playhead).
final class TspTapeCanvasView: NSView, NSViewToolTipOwner {
    struct CmdLayout {
        let cmdIndex: Int
        let cmd: TspTapeModel.Cmd
        let rect: NSRect
    }

    struct SpanLayout {
        let spanIndex: Int
        let span: TspTapeModel.Span
        let rect: NSRect
        let cmds: [CmdLayout]
    }

    struct LaneLayout {
        let laneIndex: Int
        let lane: TspTapeModel.Lane
        let rowRect: NSRect
        let headerRect: NSRect
        let spans: [SpanLayout]
    }

    private struct ToolTipTarget: Equatable {
        let laneIndex: Int
        let spanIndex: Int
        let cmdIndex: Int // -1 for span itself
        let rect: NSRect
    }

    static let rulerHeight: CGFloat = 28
    static let rowHeight: CGFloat = 48
    static let bottomPad: CGFloat = 16
    private static let minBarWidth: CGFloat = 4

    var onLaneClick: ((String) -> Void)?

    private var model = TspTapeModel(startMs: 0, nowMs: 0, lanes: [])
    private var useSans: Bool = true
    private(set) var laneLayouts: [LaneLayout] = []
    private(set) var laneHeaderWidth: CGFloat = 160
    private(set) var trackLeft: CGFloat = 172
    private(set) var trackWidth: CGFloat = 200
    private(set) var playheadX: CGFloat = 173
    private var toolTipTargets: [ToolTipTarget] = []

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func requiredHeight(forLaneCount count: Int) -> CGFloat {
        Self.rulerHeight + CGFloat(max(1, count)) * Self.rowHeight + Self.bottomPad
    }

    func setModel(_ model: TspTapeModel, sans: Bool) {
        self.model = model
        self.useSans = sans
    }

    func xPosition(for timeMs: Double) -> CGFloat {
        let spanMs = max(0, model.nowMs - model.startMs)
        guard spanMs > 0 else { return trackLeft }
        let clamped = min(max(timeMs, model.startMs), model.nowMs)
        let frac = CGFloat((clamped - model.startMs) / spanMs)
        return trackLeft + frac * trackWidth
    }

    func rebuildLayout(forWidth width: CGFloat) {
        let w = max(1, width)
        let rightMargin: CGFloat = w < 260 ? 6 : 16
        let gap: CGFloat = w < 260 ? 6 : 12
        if w >= 320 {
            laneHeaderWidth = min(190, max(144, floor(w * 0.26)))
        } else {
            let usable = max(1, w - rightMargin - gap)
            laneHeaderWidth = min(144, max(0, floor(usable * 0.38)))
        }
        trackLeft = min(w, laneHeaderWidth + gap)
        trackWidth = max(1, w - trackLeft - rightMargin)

        let spanMs = max(0, model.nowMs - model.startMs)
        playheadX = min(w - 1, spanMs > 0 ? (trackLeft + trackWidth) : (trackLeft + 1))

        var builtLanes: [LaneLayout] = []
        builtLanes.reserveCapacity(model.lanes.count)

        for (laneIndex, lane) in model.lanes.enumerated() {
            let y = Self.rulerHeight + CGFloat(laneIndex) * Self.rowHeight
            let rowRect = NSRect(x: 0, y: y, width: w, height: Self.rowHeight)
            let headerRect = NSRect(x: 0, y: y, width: laneHeaderWidth, height: Self.rowHeight)

            let barTop = y + 9
            let barHeight: CGFloat = 24
            let cmdHeight: CGFloat = 5

            let builtSpans: [SpanLayout] = lane.spans.enumerated().map { spanIndex, span in
                let rect = barRect(t0: span.t0, t1: span.t1, y: barTop, height: barHeight, spanMs: spanMs)
                let builtCmds: [CmdLayout] = span.cmds.enumerated().map { cmdIndex, cmd in
                    let cRect = barRect(
                        t0: cmd.t0,
                        t1: cmd.t1,
                        y: barTop + barHeight - cmdHeight,
                        height: cmdHeight,
                        spanMs: spanMs
                    )
                    return CmdLayout(cmdIndex: cmdIndex, cmd: cmd, rect: cRect)
                }
                return SpanLayout(spanIndex: spanIndex, span: span, rect: rect, cmds: builtCmds)
            }

            builtLanes.append(LaneLayout(
                laneIndex: laneIndex,
                lane: lane,
                rowRect: rowRect,
                headerRect: headerRect,
                spans: builtSpans
            ))
        }

        laneLayouts = builtLanes
        rebuildToolTips()
        needsDisplay = true
    }

    private func barRect(t0: Double, t1: Double?, y: CGFloat, height: CGFloat, spanMs: Double) -> NSRect {
        let trackRight = trackLeft + trackWidth
        let minW = min(Self.minBarWidth, trackWidth)
        guard spanMs > 0 else {
            return NSRect(x: trackLeft, y: y, width: minW, height: height)
        }
        let x0 = xPosition(for: t0)
        let x1 = t1.map { xPosition(for: $0) } ?? trackRight
        let rawW = max(minW, x1 - x0)
        let clampedX = min(max(trackLeft, x0), max(trackLeft, trackRight - minW))
        let clampedW = min(rawW, trackRight - clampedX)
        return NSRect(x: clampedX, y: y, width: max(minW, clampedW), height: height)
    }

    private func rebuildToolTips() {
        var nextTargets: [ToolTipTarget] = []
        for lane in laneLayouts {
            for span in lane.spans {
                nextTargets.append(ToolTipTarget(
                    laneIndex: lane.laneIndex,
                    spanIndex: span.spanIndex,
                    cmdIndex: -1,
                    rect: span.rect
                ))
                for cmd in span.cmds {
                    nextTargets.append(ToolTipTarget(
                        laneIndex: lane.laneIndex,
                        spanIndex: span.spanIndex,
                        cmdIndex: cmd.cmdIndex,
                        rect: cmd.rect
                    ))
                }
            }
        }
        // Only re-register AppKit tooltip rects when geometry or target identity changed;
        // tooltip text is formatted lazily on hover so live duration ticks skip teardown.
        let unchanged = nextTargets.count == toolTipTargets.count && zip(nextTargets, toolTipTargets).allSatisfy { a, b in
            a.laneIndex == b.laneIndex
                && a.spanIndex == b.spanIndex
                && a.cmdIndex == b.cmdIndex
                && abs(a.rect.minX - b.rect.minX) < 0.5
                && abs(a.rect.minY - b.rect.minY) < 0.5
                && abs(a.rect.width - b.rect.width) < 0.5
                && abs(a.rect.height - b.rect.height) < 0.5
        }
        guard !unchanged else { return }

        toolTipTargets = nextTargets
        removeAllToolTips()
        for (idx, target) in nextTargets.enumerated() {
            addToolTip(target.rect, owner: self, userData: UnsafeMutableRawPointer(bitPattern: idx + 1))
        }
    }

    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData data: UnsafeMutableRawPointer?) -> String {
        guard let data else { return "" }
        let idx = Int(bitPattern: data) - 1
        guard idx >= 0 && idx < toolTipTargets.count else { return "" }
        let target = toolTipTargets[idx]
        guard target.laneIndex < model.lanes.count else { return "" }
        let lane = model.lanes[target.laneIndex]
        guard target.spanIndex < lane.spans.count else { return "" }
        let span = lane.spans[target.spanIndex]
        if target.cmdIndex >= 0 {
            guard target.cmdIndex < span.cmds.count else { return "" }
            let cmd = span.cmds[target.cmdIndex]
            let dur = TspTapeModel.safeDurationText(max(0, (cmd.t1 ?? model.nowMs) - cmd.t0))
            return cmd.label.isEmpty ? "\(cmd.state) (\(dur))" : "\(cmd.label) · \(cmd.state) (\(dur))"
        }
        let dur = TspTapeModel.safeDurationText(max(0, (span.t1 ?? model.nowMs) - span.t0))
        var parts: [String] = []
        if !span.label.isEmpty { parts.append(span.label) }
        if let t = span.target, !t.isEmpty { parts.append(t) }
        parts.append("\(span.state) · \(dur)")
        return parts.joined(separator: " — ")
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if let hit = laneLayouts.first(where: { $0.rowRect.contains(pt) }) {
            onLaneClick?(hit.lane.ref)
            return
        }
        super.mouseDown(with: event)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)

        // Background
        TspPalette.overlayBg.setFill()
        dirtyRect.fill()

        // Ruler band
        let rulerRect = NSRect(x: 0, y: 0, width: bounds.width, height: Self.rulerHeight)
        TspPalette.srgb(0.065, 0.068, 0.074, 1).setFill()
        rulerRect.fill()

        // Header column divider
        TspPalette.border.setFill()
        NSRect(x: laneHeaderWidth, y: 0, width: 1, height: bounds.height).fill()
        NSRect(x: 0, y: Self.rulerHeight - 1, width: bounds.width, height: 1).fill()

        // Column heading in ruler (omitted when lane header column is too narrow to fit it cleanly).
        if laneHeaderWidth >= 56 {
            let colHeadingStyle = NSMutableParagraphStyle()
            colHeadingStyle.lineBreakMode = .byTruncatingTail
            let colHeadingAttrs: [NSAttributedString.Key: Any] = [
                .font: TspPalette.bodyFont(sans: useSans, size: 10.5, weight: .medium),
                .foregroundColor: TspPalette.dim,
                .paragraphStyle: colHeadingStyle,
            ]
            ("LANES" as NSString).draw(
                in: NSRect(x: 12, y: 7, width: laneHeaderWidth - 16, height: 15),
                withAttributes: colHeadingAttrs
            )
        }

        // Time-axis ticks and subtle vertical gridlines (adaptive density based on measured label widths).
        let spanMs = max(0, model.nowMs - model.startMs)
        let tickFont = TspPalette.monoFont(size: 10)
        let tickAttrs: [NSAttributedString.Key: Any] = [
            .font: tickFont,
            .foregroundColor: TspPalette.dim,
        ]
        let sampleMaxW = max(
            (TspTapeModel.safeDurationText(0) as NSString).size(withAttributes: tickAttrs).width,
            (TspTapeModel.safeDurationText(spanMs) as NSString).size(withAttributes: tickAttrs).width
        )
        let minTickSpacing = sampleMaxW + 14
        let tickCount = max(1, min(4, Int(floor(trackWidth / max(1, minTickSpacing)))))
        let gridColor = TspPalette.srgb(1, 1, 1, 0.045)
        var lastLabelMaxX: CGFloat = -.greatestFiniteMagnitude

        for i in 0...tickCount {
            let frac = CGFloat(i) / CGFloat(tickCount)
            let x = trackLeft + frac * trackWidth
            gridColor.setFill()
            NSRect(x: floor(x), y: Self.rulerHeight, width: 1, height: max(0, bounds.height - Self.rulerHeight)).fill()

            TspPalette.borderAccent.setFill()
            NSRect(x: floor(x), y: Self.rulerHeight - 5, width: 1, height: 5).fill()

            let tMs = spanMs * Double(frac)
            let label = TspTapeModel.safeDurationText(tMs) as NSString
            let sz = label.size(withAttributes: tickAttrs)
            let lx: CGFloat
            if i == 0 {
                lx = x + 2
            } else if i == tickCount {
                lx = max(trackLeft, x - sz.width - 2)
            } else {
                lx = x - sz.width / 2
            }
            if lx >= lastLabelMaxX + 6 && lx + sz.width <= bounds.width - 2 {
                label.draw(at: NSPoint(x: lx, y: 7), withAttributes: tickAttrs)
                lastLabelMaxX = lx + sz.width
            }
        }

        // Empty state
        if laneLayouts.isEmpty {
            let emptyAttrs: [NSAttributedString.Key: Any] = [
                .font: TspPalette.bodyFont(sans: useSans, size: 12, weight: .regular),
                .foregroundColor: TspPalette.muted,
            ]
            ("No active or recent agent/job lanes yet." as NSString).draw(
                at: NSPoint(x: trackLeft, y: Self.rulerHeight + 16),
                withAttributes: emptyAttrs
            )
            return
        }

        // Lane rows
        let nameStyle = NSMutableParagraphStyle()
        nameStyle.lineBreakMode = .byTruncatingTail
        let nameAttrs: [NSAttributedString.Key: Any] = [
            .font: TspPalette.bodyFont(sans: useSans, size: 12, weight: .medium),
            .foregroundColor: TspPalette.fg,
            .paragraphStyle: nameStyle,
        ]
        let metaAttrs: [NSAttributedString.Key: Any] = [
            .font: TspPalette.bodyFont(sans: useSans, size: 10.5, weight: .regular),
            .foregroundColor: TspPalette.dim,
            .paragraphStyle: nameStyle,
        ]
        let spanLabelAttrs: [NSAttributedString.Key: Any] = [
            .font: TspPalette.bodyFont(sans: useSans, size: 10.5, weight: .medium),
            .foregroundColor: TspPalette.srgb(0.95, 0.96, 0.98, 0.95),
            .paragraphStyle: nameStyle,
        ]

        for (idx, laneLayout) in laneLayouts.enumerated() {
            guard laneLayout.rowRect.intersects(dirtyRect) else { continue }
            if idx % 2 == 1 {
                TspPalette.srgb(1, 1, 1, 0.02).setFill()
                laneLayout.rowRect.fill()
            }

            // Bottom lane hairline
            TspPalette.borderMuted.setFill()
            NSRect(x: 0, y: laneLayout.rowRect.maxY - 1, width: bounds.width, height: 1).fill()

            // Status dot (centered inside header column when ultra-narrow).
            let dotColor = Self.statusColor(laneLayout.lane.status)
            let dotX: CGFloat = laneHeaderWidth < 34 ? max(2, floor((laneHeaderWidth - 7) / 2)) : 12
            if dotX + 7 <= laneHeaderWidth {
                let dotRect = NSRect(x: dotX, y: laneLayout.headerRect.minY + 13, width: 7, height: 7)
                dotColor.setFill()
                NSBezierPath(ovalIn: dotRect).fill()
            }

            let nameX: CGFloat = 25
            var nameMaxX = laneHeaderWidth - 6
            // Kind badge (`agent` / `job`) when lane header has room.
            if laneHeaderWidth >= 104 {
                let kindText = laneLayout.lane.kind == "job" ? "job" : "agent"
                let kindAttrs: [NSAttributedString.Key: Any] = [
                    .font: TspPalette.monoFont(size: 9.5),
                    .foregroundColor: laneLayout.lane.kind == "job" ? TspPalette.warning : TspPalette.muted,
                ]
                let kindSize = (kindText as NSString).size(withAttributes: kindAttrs)
                let kindW = kindSize.width + 8
                let kindRect = NSRect(
                    x: laneHeaderWidth - kindW - 8,
                    y: laneLayout.headerRect.minY + 9,
                    width: kindW,
                    height: 15
                )
                TspPalette.pillBg.setFill()
                NSBezierPath(roundedRect: kindRect, xRadius: 3.5, yRadius: 3.5).fill()
                (kindText as NSString).draw(
                    at: NSPoint(x: kindRect.minX + 4, y: kindRect.minY + 1.5),
                    withAttributes: kindAttrs
                )
                nameMaxX = kindRect.minX - 6
            }

            // Lane name (drawn strictly within the header column; omitted if too narrow to fit).
            let availNameW = nameMaxX - nameX
            if availNameW >= 8 {
                let nameRect = NSRect(x: nameX, y: laneLayout.headerRect.minY + 8, width: availNameW, height: 17)
                (laneLayout.lane.name as NSString).draw(in: nameRect, withAttributes: nameAttrs)
            }

            // Optional lane meta (drawn strictly within the header column).
            let availMetaW = (laneHeaderWidth - 8) - nameX
            if let meta = laneLayout.lane.meta, !meta.isEmpty, availMetaW >= 8 {
                let metaRect = NSRect(x: nameX, y: laneLayout.headerRect.minY + 26, width: availMetaW, height: 15)
                (meta as NSString).draw(in: metaRect, withAttributes: metaAttrs)
            }

            // Spans
            for spanLayout in laneLayout.spans {
                let (fill, stroke) = Self.spanColors(state: spanLayout.span.state)
                let path = NSBezierPath(roundedRect: spanLayout.rect, xRadius: 4.5, yRadius: 4.5)
                fill.setFill()
                path.fill()
                stroke.setStroke()
                path.lineWidth = 1
                path.stroke()

                if spanLayout.rect.width >= 34 && !spanLayout.span.label.isEmpty {
                    let textRect = NSRect(
                        x: spanLayout.rect.minX + 6,
                        y: spanLayout.rect.minY + 4,
                        width: spanLayout.rect.width - 12,
                        height: 15
                    )
                    (spanLayout.span.label as NSString).draw(in: textRect, withAttributes: spanLabelAttrs)
                }

                // Nested `omp.tape.cmd` sub-bars along bottom edge of parent span
                for cmdLayout in spanLayout.cmds {
                    let cmdColor = Self.cmdColor(state: cmdLayout.cmd.state)
                    cmdColor.setFill()
                    NSBezierPath(roundedRect: cmdLayout.rect, xRadius: 2, yRadius: 2).fill()
                }
            }
        }

        // Vertical wire-`now` playhead
        let playheadColor = TspPalette.srgb(0.46, 0.74, 0.98, 0.9)
        playheadColor.setFill()
        NSRect(x: floor(playheadX), y: Self.rulerHeight - 4, width: 1.5, height: max(0, bounds.height - Self.rulerHeight + 4)).fill()

        let cap = NSBezierPath()
        cap.move(to: NSPoint(x: floor(playheadX) + 0.75, y: Self.rulerHeight - 1))
        cap.line(to: NSPoint(x: floor(playheadX) - 3.5, y: Self.rulerHeight - 7))
        cap.line(to: NSPoint(x: floor(playheadX) + 5.0, y: Self.rulerHeight - 7))
        cap.close()
        cap.fill()
    }

    private static func statusColor(_ status: String) -> NSColor {
        switch status {
        case "running": return TspPalette.link
        case "queued": return TspPalette.pending
        case "done": return TspPalette.success
        case "failed": return TspPalette.error
        default: return TspPalette.muted
        }
    }

    private static func spanColors(state: String) -> (fill: NSColor, stroke: NSColor) {
        switch state {
        case "run":
            return (TspPalette.link.withAlphaComponent(0.28), TspPalette.link.withAlphaComponent(0.75))
        case "err":
            return (TspPalette.error.withAlphaComponent(0.30), TspPalette.error.withAlphaComponent(0.80))
        default:
            return (TspPalette.success.withAlphaComponent(0.24), TspPalette.success.withAlphaComponent(0.68))
        }
    }

    private static func cmdColor(state: String) -> NSColor {
        switch state {
        case "run": return TspPalette.link.withAlphaComponent(0.85)
        case "err": return TspPalette.error.withAlphaComponent(0.85)
        default: return TspPalette.success.withAlphaComponent(0.85)
        }
    }
}
