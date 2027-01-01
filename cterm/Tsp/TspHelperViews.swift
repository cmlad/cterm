import AppKit

// MARK: - Helper Views

final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// Single source of truth for optical vertical ink centering of single-line `NSTextField` labels
/// inside bordered/filled pills, buttons, badges, chips, keycaps, and `.centerY` rows.
///
/// Bundled `Geist` fonts have `hhea.ascent` vs `OS/2.sTypoAscender` discrepancies (>1pt), causing
/// borderless `NSTextFieldCell` to draw single-line glyph ink below `bounds.midY`. Measuring the
/// actual drawn ink band once per `(fontName, pointSize, height, sample)` guarantees identical
/// optical centering across every TSP surface, tray, picker, and tape view.
@MainActor
enum TspLabelAlignment {
    private struct InkDeltaKey: Hashable {
        let fontName: String
        let pointSize: CGFloat
        let height: CGFloat
        let sample: String
    }

    private static var inkDeltaCache: [InkDeltaKey: CGFloat] = [:]
    private static let ascenderChars = CharacterSet(charactersIn: "bdfhklt")
    private static let descenderChars = CharacterSet(charactersIn: "gjpqy")

    /// Chooses the canonical optical sample glyph(s) for a single-line label so neighboring buttons
    /// (e.g. `Retry`, `Log`, `Result`) share an identical cap-height baseline while pure symbols
    /// (`⋯`, `·`) and x-height-only keycaps (`esc`) center on their own visible ink band.
    static func sampleString(for label: NSTextField, kind: String? = nil) -> String {
        switch kind {
        case "spinner":
            return "⠿"
        case "elapsed":
            return "0"
        default:
            break
        }
        let text = (label.attributedStringValue.length > 0 ? label.attributedStringValue.string : label.stringValue)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "H" }
        if text.unicodeScalars.allSatisfy({ !CharacterSet.alphanumerics.contains($0) }) {
            return text
        }
        if text.unicodeScalars.contains(where: { CharacterSet.decimalDigits.contains($0) })
            && !text.unicodeScalars.contains(where: { CharacterSet.letters.contains($0) }) {
            return "0"
        }
        let hasUpper = text.unicodeScalars.contains { CharacterSet.uppercaseLetters.contains($0) }
        let hasDigit = text.unicodeScalars.contains { CharacterSet.decimalDigits.contains($0) }
        let hasAscender = text.unicodeScalars.contains { ascenderChars.contains($0) }
        let hasDescender = text.unicodeScalars.contains { descenderChars.contains($0) }
        if !hasUpper && !hasDigit && !hasAscender && !hasDescender {
            return "x"
        }
        return "H"
    }

    /// Returns how far the drawn ink center of `sample` sits below `height / 2` (in points, top-down)
    /// inside a single-line borderless `NSTextFieldCell`.
    static func measuredInkCenterDelta(font: NSFont, height: CGFloat, sample: String) -> CGFloat {
        let key = InkDeltaKey(fontName: font.fontName, pointSize: font.pointSize, height: height, sample: sample)
        if let cached = inkDeltaCache[key] { return cached }

        let attr = NSAttributedString(string: sample, attributes: [
            .font: font,
            .foregroundColor: NSColor.white,
        ])
        let probe = NSTextField(labelWithAttributedString: attr)
        probe.font = font
        probe.attributedStringValue = attr
        probe.drawsBackground = false
        probe.isBordered = false
        probe.usesSingleLineMode = true
        probe.cell?.wraps = false
        probe.cell?.isScrollable = false

        let probeFit = probe.fittingSize
        let drawSize = NSSize(width: max(ceil(probeFit.width), 4), height: max(ceil(height), 4))
        let scale: CGFloat = 2
        let pw = Int(drawSize.width * scale)
        let ph = Int(drawSize.height * scale)

        var delta: CGFloat = 0
        if pw > 0, ph > 0,
           let ctx = CGContext(
               data: nil,
               width: pw,
               height: ph,
               bitsPerComponent: 8,
               bytesPerRow: pw,
               space: CGColorSpaceCreateDeviceGray(),
               bitmapInfo: CGImageAlphaInfo.none.rawValue
           ) {
            ctx.setFillColor(gray: 0, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: pw, height: ph))
            ctx.translateBy(x: 0, y: CGFloat(ph))
            ctx.scaleBy(x: scale, y: -scale)

            let host = FlippedView(frame: NSRect(origin: .zero, size: drawSize))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
            probe.cell?.drawInterior(withFrame: NSRect(origin: .zero, size: drawSize), in: host)
            NSGraphicsContext.restoreGraphicsState()

            if let data = ctx.data {
                let bytes = data.assumingMemoryBound(to: UInt8.self)
                var minY = ph
                var maxY = -1
                for py in 0..<ph {
                    let row = py * pw
                    for px in 0..<pw where bytes[row + px] > 38 {
                        if py < minY { minY = py }
                        if py > maxY { maxY = py }
                        break
                    }
                }
                if maxY >= minY {
                    let inkCenterFromTop = CGFloat(minY + maxY + 1) / (2 * scale)
                    delta = inkCenterFromTop - height / 2
                }
            }
        }
        inkDeltaCache[key] = delta
        return delta
    }

    static func inkCenterDelta(for label: NSTextField, sample: String? = nil, kind: String? = nil) -> CGFloat {
        let attr = label.attributedStringValue
        guard let font = (attr.length > 0 ? attr.attribute(.font, at: 0, effectiveRange: nil) as? NSFont : nil)
            ?? label.font
        else { return 0 }
        let fit = label.fittingSize
        guard fit.height > 0 else { return 0 }
        let resolvedSample = sample ?? sampleString(for: label, kind: kind)
        return measuredInkCenterDelta(font: font, height: fit.height, sample: resolvedSample)
    }

    /// Wraps a single-line label so its optical ink band sits at the wrapper's `centerY`
    /// while preserving horizontal hugging/compression priorities.
    static func inkCenteredWrapper(for label: NSTextField, sample: String? = nil, kind: String? = nil) -> NSView {
        let delta = inkCenterDelta(for: label, sample: sample, kind: kind)
        guard abs(delta) >= 0.25 else { return label }
        let wrapper = FlippedView()
        wrapper.translatesAutoresizingMaskIntoConstraints = false
        wrapper.setContentHuggingPriority(label.contentHuggingPriority(for: .horizontal), for: .horizontal)
        wrapper.setContentCompressionResistancePriority(label.contentCompressionResistancePriority(for: .horizontal), for: .horizontal)
        wrapper.setContentHuggingPriority(.required, for: .vertical)
        wrapper.setContentCompressionResistancePriority(.required, for: .vertical)
        wrapper.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor),
            label.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor),
            label.centerYAnchor.constraint(equalTo: wrapper.centerYAnchor, constant: -delta),
            wrapper.heightAnchor.constraint(equalTo: label.heightAnchor, constant: 2 * abs(delta)),
        ])
        return wrapper
    }

    /// Pins a single-line label inside `container` with its optical ink band centered at `container.centerY`,
    /// guaranteeing `container` is tall enough that `label`'s frame never clips or overflows.
    @discardableResult
    static func pinInkCentered(
        _ label: NSTextField,
        in container: NSView,
        leading: CGFloat,
        trailing: CGFloat,
        verticalPadding: CGFloat,
        fixedHeight: CGFloat? = nil,
        minSquare: Bool = false,
        sample: String? = nil
    ) -> (centerY: NSLayoutConstraint, height: NSLayoutConstraint) {
        let delta = inkCenterDelta(for: label, sample: sample)
        let centerY = label.centerYAnchor.constraint(equalTo: container.centerYAnchor, constant: -delta)
        let height: NSLayoutConstraint
        if let fixedHeight {
            height = container.heightAnchor.constraint(equalToConstant: fixedHeight)
        } else {
            let effectiveVPad = max(verticalPadding, ceil(abs(delta)))
            height = container.heightAnchor.constraint(equalTo: label.heightAnchor, constant: 2 * effectiveVPad)
        }
        var constraints: [NSLayoutConstraint] = [centerY, height]
        if minSquare {
            let hugWidth = container.widthAnchor.constraint(equalToConstant: 0)
            hugWidth.priority = .init(500)
            constraints += [
                label.leadingAnchor.constraint(greaterThanOrEqualTo: container.leadingAnchor, constant: leading),
                label.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -trailing),
                label.centerXAnchor.constraint(equalTo: container.centerXAnchor),
                container.widthAnchor.constraint(greaterThanOrEqualTo: container.heightAnchor),
                hugWidth,
            ]
        } else {
            constraints += [
                label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: leading),
                label.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -trailing),
            ]
        }
        NSLayoutConstraint.activate(constraints)
        return (centerY, height)
    }

    /// Updates a previously pinned label's optical centering constraints after its font or text changes.
    static func updateInkCenteredConstraints(
        for label: NSTextField,
        centerY: NSLayoutConstraint,
        height: NSLayoutConstraint,
        verticalPadding: CGFloat,
        sample: String? = nil
    ) {
        let delta = inkCenterDelta(for: label, sample: sample)
        centerY.constant = -delta
        height.constant = 2 * max(verticalPadding, ceil(abs(delta)))
    }

    /// Standardized factory for single-label pills, badges, keycaps, and rail/card action buttons.
    static func makePill(
        label: NSTextField,
        background: NSColor,
        border: NSColor? = nil,
        borderWidth: CGFloat = 1,
        cornerRadius: CGFloat = 5,
        horizontalPadding: CGFloat = 7,
        verticalPadding: CGFloat = 2.5,
        fixedHeight: CGFloat? = nil,
        minSquare: Bool = false,
        interactive: Bool = false,
        accessibilityLabel: String? = nil,
        compression: Float = 750,
        sample: String? = nil
    ) -> NSView {
        let box: NSView = interactive ? TspInteractiveBox() : FlippedView()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.wantsLayer = true
        box.layer?.cornerRadius = cornerRadius
        box.layer?.backgroundColor = background.cgColor
        if let border {
            box.layer?.borderColor = border.cgColor
            box.layer?.borderWidth = borderWidth
        }
        if interactive {
            box.setAccessibilityRole(.button)
        }
        if let accessibilityLabel {
            box.setAccessibilityLabel(accessibilityLabel)
        }
        box.addSubview(label)
        pinInkCentered(
            label,
            in: box,
            leading: horizontalPadding,
            trailing: horizontalPadding,
            verticalPadding: verticalPadding,
            fixedHeight: fixedHeight,
            minSquare: minSquare,
            sample: sample
        )
        box.setContentHuggingPriority(.required, for: .horizontal)
        box.setContentCompressionResistancePriority(.init(compression), for: .horizontal)
        box.setContentHuggingPriority(.required, for: .vertical)
        box.setContentCompressionResistancePriority(.required, for: .vertical)
        return box
    }
}

/// `NSImageView` for SF Symbols sitting beside labels in a `.centerY`-aligned row.
/// Defaults to `verticalNudge = 0.5` so SF Symbols center optically on single-line Geist cap-height
/// without pushing full-height boxed symbols (like `terminal`) visibly high.
final class TspAlignedIconView: NSImageView {
    var verticalNudge: CGFloat = 0.75
    var strikethrough: Bool = false {
        didSet {
            if strikethrough != oldValue { needsDisplay = true }
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .vertical)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .vertical)
    }

    override var alignmentRectInsets: NSEdgeInsets {
        var r = super.alignmentRectInsets
        r.top += verticalNudge
        r.bottom -= verticalNudge
        return r
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard strikethrough, bounds.width > 4, bounds.height > 4 else { return }
        let side = min(bounds.width, bounds.height)
        let inset = max(1.5, (side - 10) * 0.5)
        let cx = bounds.midX
        let cy = bounds.midY
        let half = max(2, side * 0.5 - inset)
        let path = NSBezierPath()
        // Top-left to bottom-right slash (unflipped coordinates: maxY is top, minY is bottom).
        path.move(to: NSPoint(x: cx - half, y: cy + half))
        path.line(to: NSPoint(x: cx + half, y: cy - half))
        path.lineWidth = 1.25
        path.lineCapStyle = .round
        (contentTintColor ?? TspPalette.dim).setStroke()
        path.stroke()
    }
}

/// Horizontal wrapping flow container for `row` nodes with `wrap: true` and `omp.tool.files` rows.
/// Places each child at its natural `fittingSize` (clamped to available width) and wraps to new
/// lines instead of squeezing or overlapping items on one line.
final class TspFlowView: NSView {
    override var isFlipped: Bool { true }

    /// Priority above `fittingSizeCompression` (50) so Auto Layout's `fittingSize` probe measures
    /// each item's natural size instead of collapsing `NSStackView`s whose clipping/compression
    /// resistance was lowered below 50 for non-wrapping rows, while staying far below `.required`
    /// so clamping an item wider than `availWidth` still truncates cleanly.
    private static let flowItemMinPriority = NSLayoutConstraint.Priority(
        rawValue: NSLayoutConstraint.Priority.fittingSizeCompression.rawValue + 10
    )

    private struct Item {
        let view: NSView
        let naturalSize: NSSize
        let widthFraction: CGFloat?
        var measuredWidth: CGFloat = 0
        var measuredHeight: CGFloat = 0
    }

    enum VerticalAlignment {
        case top
        case center
    }

    let hSpacing: CGFloat
    let vSpacing: CGFloat
    let verticalAlignment: VerticalAlignment
    private var items: [Item] = []
    private var lastLayoutWidth: CGFloat = 0
    private var computedHeight: CGFloat = 0

    init(hSpacing: CGFloat = 10, vSpacing: CGFloat = 4, verticalAlignment: VerticalAlignment = .center) {
        self.hSpacing = hSpacing
        self.vSpacing = vSpacing
        self.verticalAlignment = verticalAlignment
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .vertical)
        setContentHuggingPriority(.init(1), for: .horizontal)
        setContentCompressionResistancePriority(.init(1), for: .horizontal)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private static func raiseFittingPriorities(in view: NSView) {
        if let stack = view as? NSStackView {
            if stack.clippingResistancePriority(for: .horizontal) <= .fittingSizeCompression {
                stack.setClippingResistancePriority(flowItemMinPriority, for: .horizontal)
            }
            if stack.clippingResistancePriority(for: .vertical) <= .fittingSizeCompression {
                stack.setClippingResistancePriority(flowItemMinPriority, for: .vertical)
            }
        }
        if view.contentCompressionResistancePriority(for: .horizontal) <= .fittingSizeCompression {
            view.setContentCompressionResistancePriority(flowItemMinPriority, for: .horizontal)
        }
        if view.contentCompressionResistancePriority(for: .vertical) <= .fittingSizeCompression {
            view.setContentCompressionResistancePriority(flowItemMinPriority, for: .vertical)
        }
        for sub in view.subviews {
            raiseFittingPriorities(in: sub)
        }
    }

    func addItem(_ view: NSView, widthFraction: CGFloat? = nil) {
        Self.raiseFittingPriorities(in: view)
        let fit = view.fittingSize
        let natural = NSSize(width: max(ceil(fit.width), 1), height: max(ceil(fit.height), 1))
        view.frame = NSRect(origin: .zero, size: natural)
        view.translatesAutoresizingMaskIntoConstraints = true
        view.autoresizingMask = []
        addSubview(view)
        items.append(Item(view: view, naturalSize: natural, widthFraction: widthFraction))
    }

    func clear() {
        for item in items {
            item.view.removeFromSuperview()
        }
        items.removeAll(keepingCapacity: true)
        lastLayoutWidth = 0
        computedHeight = 0
        invalidateIntrinsicContentSize()
    }

    func height(forWidth width: CGFloat) -> CGFloat {
        layoutItems(forWidth: width, applyFrames: false)
    }

    private static func measuredHeight(of view: NSView, atWidth width: CGFloat) -> CGFloat {
        let wasTranslating = view.translatesAutoresizingMaskIntoConstraints
        view.translatesAutoresizingMaskIntoConstraints = false
        let widthConstraint = view.widthAnchor.constraint(equalToConstant: width)
        widthConstraint.priority = .required
        widthConstraint.isActive = true
        let height = max(ceil(view.fittingSize.height), 1)
        widthConstraint.isActive = false
        view.translatesAutoresizingMaskIntoConstraints = wasTranslating
        return height
    }

    private func layoutItems(forWidth width: CGFloat, applyFrames: Bool) -> CGFloat {
        guard !items.isEmpty else { return 0 }
        let availWidth = width > 1 ? width : 600
        var x: CGFloat = 0
        var y: CGFloat = 0
        var lineHeight: CGFloat = 0
        var line: [(view: NSView, x: CGFloat, width: CGFloat, height: CGFloat)] = []

        func flushLine() {
            guard !line.isEmpty else { return }
            if applyFrames {
                for entry in line {
                    let iy: CGFloat
                    switch verticalAlignment {
                    case .top: iy = y
                    case .center: iy = y + floor((lineHeight - entry.height) / 2)
                    }
                    entry.view.frame = NSRect(x: entry.x, y: iy, width: entry.width, height: entry.height)
                    entry.view.layoutSubtreeIfNeeded()
                }
            }
            line.removeAll(keepingCapacity: true)
        }

        for i in items.indices {
            let itemW: CGFloat
            let itemH: CGFloat
            if let fraction = items[i].widthFraction, fraction > 0 {
                let gapsPerRow = max(0, (1 / fraction) - 1)
                let targetW = floor((availWidth - hSpacing * gapsPerRow) * fraction)
                itemW = min(availWidth, max(items[i].naturalSize.width, targetW))
                if abs(itemW - items[i].measuredWidth) > 0.5 || items[i].measuredHeight <= 0 {
                    items[i].measuredWidth = itemW
                    items[i].measuredHeight = Self.measuredHeight(of: items[i].view, atWidth: itemW)
                }
                itemH = items[i].measuredHeight
            } else {
                itemW = min(items[i].naturalSize.width, availWidth)
                itemH = items[i].naturalSize.height
            }
            if x > 0 && x + itemW > availWidth + 0.5 {
                flushLine()
                y += lineHeight + vSpacing
                x = 0
                lineHeight = 0
            }
            line.append((items[i].view, x, itemW, itemH))
            lineHeight = max(lineHeight, itemH)
            x += itemW + hSpacing
        }
        flushLine()
        return y + lineHeight
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = layoutItems(forWidth: w, applyFrames: true)
        if abs(w - lastLayoutWidth) > 0.5 || abs(h - computedHeight) > 0.5 {
            lastLayoutWidth = w
            computedHeight = h
            invalidateIntrinsicContentSize()
        }
    }

    override var intrinsicContentSize: NSSize {
        let h = computedHeight > 0
            ? computedHeight
            : layoutItems(forWidth: bounds.width > 1 ? bounds.width : 600, applyFrames: false)
        return NSSize(width: NSView.noIntrinsicMetric, height: h)
    }
}

/// Flipped document view for `mainScrollView` that ignores AppKit's implicit `scrollToVisible`
/// requests triggered by clicking `NSTextField` labels, activating/resigning field editors, or
/// switching pane focus, while still permitting explicit TSP `reveal` ops.
final class TspMainDocumentView: NSView {
    override var isFlipped: Bool { true }
    var allowProgrammaticScrollToVisible = false

    override func scrollToVisible(_ rect: NSRect) -> Bool {
        guard allowProgrammaticScrollToVisible else { return false }
        return super.scrollToVisible(rect)
    }
}

/// The `mainStack` arranged view holding one top-level `main` item. Far from the viewport the item's
/// view is detached and the slot keeps its last height, so AppKit's per-scroll-frame work (tracking
/// areas, safe-area layout, display traversal) covers the items near the viewport, not the whole
/// transcript.
final class TspMainItemSlot: NSView {
    let content: NSView
    private var pins: [NSLayoutConstraint] = []
    private var placeholderHeight: NSLayoutConstraint!
    private(set) var isContentAttached = true

    override var isFlipped: Bool { true }

    /// `hugsWidth`: the item keeps its intrinsic width (leading-aligned) instead of filling the slot.
    init(content: NSView, hugsWidth: Bool) {
        self.content = content
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        let trailing = hugsWidth
            ? content.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor)
            : content.trailingAnchor.constraint(equalTo: trailingAnchor)
        trailing.priority = hugsWidth ? .defaultHigh : .init(998)
        pins = [
            content.leadingAnchor.constraint(equalTo: leadingAnchor),
            trailing,
            content.topAnchor.constraint(equalTo: topAnchor),
            content.bottomAnchor.constraint(equalTo: bottomAnchor),
        ]
        placeholderHeight = heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate(pins)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Replaces the item with a spacer of its current height.
    func detachContent() {
        guard isContentAttached, bounds.height > 0 else { return }
        placeholderHeight.constant = bounds.height
        placeholderHeight.isActive = true
        content.removeFromSuperview()
        isContentAttached = false
    }

    /// Puts the item back; the slot takes the item's height again on the next layout pass.
    func attachContent() {
        guard !isContentAttached else { return }
        addSubview(content)
        NSLayoutConstraint.activate(pins)
        placeholderHeight.isActive = false
        isContentAttached = true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        if let hit = super.hitTest(point) { return hit }
        guard isContentAttached,
              let hover = content as? TspHoverRevealContainer,
              (hover.revealedView?.alphaValue ?? 0) > 0.01
        else { return nil }
        let local = convert(point, from: superview)
        return hover.hitTest(local)
    }
}

/// Solid-background hover overlay pill that passes clicks through to underlying text while hidden (`alphaValue == 0`).
final class TspHoverOverlayPill: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? {
        alphaValue > 0.01 ? super.hitTest(point) : nil
    }
}

@MainActor
final class TspHoverRevealContainer: NSView {
    private static weak var activeHovered: TspHoverRevealContainer?
    private static weak var pendingHover: TspHoverRevealContainer?
    private static var pendingTimer: Timer?
    private static var hideTimer: Timer?
    private static var watchdogTimer: Timer?
    private static var resignObservers: [NSObjectProtocol] = []
    private static var scrollSuppressUntil: TimeInterval = 0
    private static var isSimulatedHoverActive = false
    private static let hoverDelaySeconds: TimeInterval = 0.5
    private static let hideDelaySeconds: TimeInterval = 0.25
    private static let pillHoverPadding: CGFloat = 6

    weak var revealedView: NSView?
    private(set) var isHovered = false

    static var currentHovered: TspHoverRevealContainer? { activeHovered }

    /// Triggers hover reveal deterministically for headless/offscreen/`--no-activate` automation.
    @discardableResult
    static func simulateHover(on target: TspHoverRevealContainer) -> Bool {
        cancelPendingHover()
        cancelPendingHide()
        isSimulatedHoverActive = true
        target.setHovered(true)
        return target.isHovered
    }

    static func clearSimulatedHover() {
        isSimulatedHoverActive = false
        cancelPendingHover()
        cancelPendingHide()
        activeHovered?.setHovered(false)
    }

    /// Reveals `target` without locking `isSimulatedHoverActive`, so unit tests can exercise real pointer hover transitions.
    static func revealForTesting(_ target: TspHoverRevealContainer) {
        isSimulatedHoverActive = false
        cancelPendingHover()
        cancelPendingHide()
        target.setHovered(true)
    }

    static func findContainer(containing view: NSView) -> TspHoverRevealContainer? {
        var cur: NSView? = view
        while let v = cur {
            if let container = v as? TspHoverRevealContainer {
                return container
            }
            cur = v.superview
        }
        return nil
    }

    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        if let revealed = revealedView, revealed.alphaValue > 0.01 {
            let local = convert(point, from: superview)
            if let hit = revealed.hitTest(local) {
                return hit
            }
        }
        return super.hitTest(point)
    }

    static func suppressForScroll() {
        scrollSuppressUntil = ProcessInfo.processInfo.systemUptime + 0.22
        cancelPendingHover()
        cancelPendingHide()
        activeHovered?.setHovered(false)
    }

    private static func cancelPendingHover(for target: TspHoverRevealContainer? = nil) {
        guard target == nil || pendingHover === target else { return }
        pendingTimer?.invalidate()
        pendingTimer = nil
        pendingHover = nil
    }

    private static func cancelPendingHide() {
        hideTimer?.invalidate()
        hideTimer = nil
    }

    private static func scheduleHoverHide(for target: TspHoverRevealContainer) {
        guard hideTimer == nil else { return }
        hideTimer = Timer.scheduledTimer(withTimeInterval: hideDelaySeconds, repeats: false) { [weak target] _ in
            MainActor.assumeIsolated {
                hideTimer = nil
                guard let target, activeHovered === target else { return }
                target.setHovered(false)
            }
        }
    }

    private func scheduleHoverReveal() {
        guard !isHovered, Self.pendingHover !== self else { return }
        Self.cancelPendingHover()
        Self.pendingHover = self
        Self.pendingTimer = Timer.scheduledTimer(withTimeInterval: Self.hoverDelaySeconds, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                Self.pendingTimer = nil
                guard let self, Self.pendingHover === self else { return }
                Self.pendingHover = nil
                guard ProcessInfo.processInfo.systemUptime >= Self.scrollSuppressUntil,
                      self.isPointerInsideVisibleRect() else {
                    return
                }
                self.setHovered(true)
            }
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            Self.cancelPendingHover(for: self)
            if Self.activeHovered === self {
                Self.cancelPendingHide()
            }
            if isHovered {
                setHovered(false)
            }
        }
        super.viewWillMove(toWindow: newWindow)
    }

    /// Bounding rect in local coordinates covering the hovered box, its revealed pill,
    /// and the corridor between them when the pill floats outside `bounds`.
    func activeHoverZoneRect() -> NSRect {
        let baseRect = visibleRect.isEmpty ? bounds : bounds.intersection(visibleRect)
        guard !baseRect.isNull, !baseRect.isEmpty else { return .zero }
        guard let revealed = revealedView, revealed.alphaValue > 0.01 else {
            return baseRect
        }
        let pillRect = convert(revealed.bounds, from: revealed)
        if !baseRect.contains(pillRect) {
            return baseRect.union(pillRect.insetBy(dx: -Self.pillHoverPadding, dy: -Self.pillHoverPadding))
        }
        return baseRect
    }

    func containsInActiveHoverZone(windowPoint: NSPoint) -> Bool {
        guard window != nil else { return false }
        if let clip = enclosingScrollView?.contentView {
            let clipPt = clip.convert(windowPoint, from: nil)
            if !clip.bounds.contains(clipPt) {
                return false
            }
        }
        let localPt = convert(windowPoint, from: nil)
        return activeHoverZoneRect().contains(localPt)
    }

    /// Centralized hover dispatch driven by `TspSurfaceView`'s single shared tracking area
    /// (avoids registering hundreds of per-turn WindowServer `NSTrackingArea`s).
    static func handlePointerHover(container: TspHoverRevealContainer?, windowPoint: NSPoint? = nil) {
        guard !isSimulatedHoverActive else { return }
        guard ProcessInfo.processInfo.systemUptime >= scrollSuppressUntil else {
            cancelPendingHover()
            cancelPendingHide()
            activeHovered?.setHovered(false)
            return
        }
        if let active = activeHovered {
            let insideActive = (active === container)
                || (windowPoint.map { active.containsInActiveHoverZone(windowPoint: $0) } ?? false)
            if insideActive {
                cancelPendingHide()
                cancelPendingHover()
                return
            }
            scheduleHoverHide(for: active)
        }
        guard let container else {
            cancelPendingHover()
            return
        }
        if !container.isHovered {
            container.scheduleHoverReveal()
        }
    }

    static func handlePointerExit(from rootView: NSView) {
        guard !isSimulatedHoverActive else { return }
        if let pending = pendingHover, pending.isDescendant(of: rootView) {
            cancelPendingHover(for: pending)
        }
        if let active = activeHovered, active.isDescendant(of: rootView) {
            cancelPendingHide()
            active.setHovered(false)
        }
    }

    private func isPointerInsideVisibleRect() -> Bool {
        if Self.isSimulatedHoverActive && Self.activeHovered === self {
            return true
        }
        guard let window, window.isKeyWindow, NSApp.isActive else { return false }
        let windowPt = window.convertPoint(fromScreen: NSEvent.mouseLocation)
        if isHovered {
            return containsInActiveHoverZone(windowPoint: windowPt)
        }
        let clipped = visibleRect.isEmpty ? bounds : bounds.intersection(visibleRect)
        if !clipped.isNull, !clipped.isEmpty {
            let localPt = convert(windowPt, from: nil)
            if clipped.contains(localPt) {
                return true
            }
        }
        return false
    }

    private func setHovered(_ hovered: Bool) {
        if hovered {
            Self.cancelPendingHide()
            if let prev = Self.activeHovered, prev !== self {
                prev.setHovered(false)
            }
            Self.activeHovered = self
            if window?.isKeyWindow == true && NSApp.isActive {
                Self.installWatchdogIfNeeded()
            }
        } else if Self.activeHovered === self {
            Self.cancelPendingHide()
            Self.activeHovered = nil
            Self.removeWatchdog()
        }

        guard isHovered != hovered else { return }
        isHovered = hovered
        revealedView?.alphaValue = hovered ? 1 : 0
    }

    private static func installWatchdogIfNeeded() {
        guard watchdogTimer == nil else { return }
        // Lightweight global screen-space check active ONLY while one hover bar is visible.
        watchdogTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard let active = activeHovered else {
                    removeWatchdog()
                    return
                }
                guard ProcessInfo.processInfo.systemUptime >= scrollSuppressUntil,
                      let window = active.window, window.isKeyWindow, NSApp.isActive else {
                    cancelPendingHide()
                    active.setHovered(false)
                    return
                }
                if !active.isPointerInsideVisibleRect() {
                    if !window.frame.contains(NSEvent.mouseLocation) {
                        cancelPendingHide()
                        active.setHovered(false)
                    } else {
                        scheduleHoverHide(for: active)
                    }
                }
            }
        }
        let nc = NotificationCenter.default
        let appObs = nc.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                cancelPendingHover()
                cancelPendingHide()
                activeHovered?.setHovered(false)
            }
        }
        let winObs = nc.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                cancelPendingHover()
                cancelPendingHide()
                activeHovered?.setHovered(false)
            }
        }
        resignObservers = [appObs, winObs]
    }

    private static func removeWatchdog() {
        watchdogTimer?.invalidate()
        watchdogTimer = nil
        for obs in resignObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        resignObservers.removeAll()
    }
}

final class TspInteractiveBox: NSView {
    var onClick: ((NSEvent) -> Void)?
    var onDoubleClick: ((NSEvent) -> Void)?
    var contextMenuItems: [(id: String, label: String, isSeparator: Bool, isDanger: Bool)] = []
    var onMenuAction: ((String) -> Void)?
    var onFocusTerminal: (() -> Void)?
    /// A text field's static face: clicking focuses it, so the pointer is the I-beam, not the hand.
    var isTextEntry = false

    override var isFlipped: Bool { true }

    /// Clicking a HUD pill / button in a background cterm window acts immediately, like the terminal.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { onClick != nil || onDoubleClick != nil }

    /// A clickable box owns clicks on its passive content (selectable labels, icons, images);
    /// otherwise the label's field editor swallows `mouseDown` and the action never fires.
    /// Nested interactive views (inner boxes, buttons, copy buttons) keep their own clicks.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        guard onClick != nil || onDoubleClick != nil else { return hit }
        var cursor: NSView? = hit
        while let view = cursor, view !== self {
            if view is TspInteractiveBox || view is TspCodeCopyButton
                || view is NSTextView
                || (view as? NSScrollView)?.documentView is NSTextView
                || (view is NSControl && !(view is NSTextField) && !(view is NSImageView)) {
                return hit
            }
            cursor = view.superview
        }
        return self
    }

    override func mouseDown(with event: NSEvent) {
        onFocusTerminal?()
        if event.clickCount >= 2, let onDoubleClick {
            onDoubleClick(event)
            return
        }
        if let onClick {
            onClick(event)
            return
        }
        super.mouseDown(with: event)
    }

    private func buildContextMenu() -> NSMenu? {
        guard !contextMenuItems.isEmpty else { return nil }
        let menu = NSMenu()
        for entry in contextMenuItems {
            if entry.isSeparator {
                menu.addItem(.separator())
            } else {
                let item = NSMenuItem(title: entry.label, action: #selector(handleMenuItem(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = entry.id
                if entry.isDanger {
                    item.attributedTitle = NSAttributedString(string: entry.label, attributes: [
                        .font: NSFont.menuFont(ofSize: 0),
                        .foregroundColor: TspPalette.error,
                    ])
                }
                menu.addItem(item)
            }
        }
        return menu
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        buildContextMenu() ?? super.menu(for: event)
    }

    func popUpContextMenu(anchoredTo view: NSView) {
        guard let menu = buildContextMenu() else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: view.bounds.height + 2), in: view)
    }

    @objc private func handleMenuItem(_ sender: NSMenuItem) {
        guard let actId = sender.representedObject as? String else { return }
        onMenuAction?(actId)
    }
}

/// Click-to-enlarge lightbox over the whole TSP surface: the image fit to the view (never past
/// its own size) on a dim backdrop. Any click dismisses it; scrolling stays inside it.
final class TspImageViewerView: NSView {
    let image: NSImage
    var onDismiss: (() -> Void)?
    private let imageLayer = CALayer()
    private static let inset: CGFloat = 24

    init(image: NSImage) {
        self.image = image
        super.init(frame: .zero)
        identifier = NSUserInterfaceItemIdentifier("tsp:image-viewer")
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.82).cgColor
        imageLayer.contents = image
        imageLayer.contentsGravity = .resizeAspect
        imageLayer.cornerRadius = 6
        imageLayer.masksToBounds = true
        layer?.addSublayer(imageLayer)
        setAccessibilityRole(.image)
        setAccessibilityLabel("Enlarged image")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { onDismiss?() }
    override func rightMouseDown(with event: NSEvent) { onDismiss?() }
    override func scrollWheel(with event: NSEvent) {}

    /// Where the image draws: centered, scaled down to fit inside the inset bounds.
    var imageFrame: NSRect {
        let available = bounds.insetBy(dx: Self.inset, dy: Self.inset)
        let size = image.size
        guard size.width > 0, size.height > 0, available.width > 0, available.height > 0 else { return .zero }
        let scale = min(1, min(available.width / size.width, available.height / size.height))
        let width = floor(size.width * scale)
        let height = floor(size.height * scale)
        return NSRect(x: floor(bounds.midX - width / 2), y: floor(bounds.midY - height / 2), width: width, height: height)
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.frame = imageFrame
        imageLayer.contentsScale = window?.backingScaleFactor ?? 2
        CATransaction.commit()
    }
}

final class TspLayerHostView: NSView {
    var hasInteractiveLayerContent = false
    var isModal = false
    var onOutsideClick: (() -> Void)?

    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard hasInteractiveLayerContent else { return nil }
        let hit = super.hitTest(point)
        if !isModal && hit === self {
            return nil
        }
        return hit
    }

    override func mouseDown(with event: NSEvent) {
        guard hasInteractiveLayerContent && isModal else { return }
        let local = convert(event.locationInWindow, from: nil)
        guard !subviews.contains(where: { !$0.isHidden && $0.frame.contains(local) }) else { return }
        onOutsideClick?()
    }
}
/// Compact top-right copy button for fenced code blocks with hover tint and checkmark feedback.
final class TspCodeCopyButton: NSView {
    let codeText: String
    var onFocusTerminal: (() -> Void)?

    private let iconView = NSImageView()
    private var isHovered = false
    private var isCopied = false
    private var resetWorkItem: DispatchWorkItem?

    init(codeText: String) {
        self.codeText = codeText
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 4
        tspDynamicToolTip = "Copy code"
        setAccessibilityIdentifier("tsp.code.copy")

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.imageScaling = .scaleProportionallyDown
        addSubview(iconView)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 20),
            heightAnchor.constraint(equalToConstant: 20),
            iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 12),
            iconView.heightAnchor.constraint(equalToConstant: 12),
        ])
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var isFlipped: Bool { true }

    func setPointerHovered(_ hovered: Bool) {
        guard isHovered != hovered else { return }
        isHovered = hovered
        updateAppearance()
    }

    override func mouseDown(with event: NSEvent) {
        onFocusTerminal?()
        copyCode(to: .general)
    }

    func copyCode(to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        pasteboard.setString(codeText, forType: .string)
        isCopied = true
        updateAppearance()
        resetWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.isCopied = false
            self?.updateAppearance()
        }
        resetWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: work)
    }

    private func updateAppearance() {
        let symbolName = isCopied ? "checkmark" : "doc.on.doc"
        let cfg = NSImage.SymbolConfiguration(pointSize: 10.5, weight: isCopied ? .semibold : .regular)
        let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: "Copy code")?
            .withSymbolConfiguration(cfg)
        img?.isTemplate = true
        iconView.image = img
        iconView.contentTintColor = isCopied ? TspPalette.success : (isHovered ? TspPalette.fg : TspPalette.dim)
        layer?.backgroundColor = isHovered ? TspPalette.pillBg.cgColor : NSColor.clear.cgColor
    }
}

/// Selectable read-only text field tagged so `TspSurfaceView` can auto-copy its selection
/// to the clipboard and hand keyboard focus back to the terminal when the user resumes typing.
final class TspTableContainerView: NSView {
    let tableMarkdown: String
    let rowCount: Int
    let columnCount: Int

    init(tableMarkdown: String, rowCount: Int, columnCount: Int) {
        self.tableMarkdown = tableMarkdown
        self.rowCount = rowCount
        self.columnCount = columnCount
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var isFlipped: Bool { true }

    override func menu(for event: NSEvent) -> NSMenu? {
        makeCopyTableMenu()
    }

    func makeCopyTableMenu() -> NSMenu {
        let menu = NSMenu()
        let item = NSMenuItem(title: "Copy table", action: #selector(copyTable(_:)), keyEquivalent: "")
        item.target = self
        menu.addItem(item)
        return menu
    }

    @objc func copyTable(_ sender: Any?) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(tableMarkdown, forType: .string)
        let origBorder = layer?.borderColor
        layer?.borderColor = TspPalette.success.cgColor
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            self?.layer?.borderColor = origBorder
        }
    }
}

final class TspSvgContainerView: NSView {
    let svgSource: String
    let intrinsicSvgSize: NSSize
    let imageView: NSImageView

    init(svgSource: String, image: NSImage, intrinsicSize: NSSize) {
        self.svgSource = svgSource
        self.intrinsicSvgSize = intrinsicSize
        self.imageView = NSImageView(image: image)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.cornerRadius = 8
        layer?.borderWidth = 0

        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.imageAlignment = .alignTopLeft
        imageView.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        imageView.setContentHuggingPriority(.init(1), for: .horizontal)
        addSubview(imageView)

        let maxWidth = imageView.widthAnchor.constraint(lessThanOrEqualToConstant: max(1, intrinsicSize.width))
        let preferredWidth = imageView.widthAnchor.constraint(equalTo: widthAnchor)
        preferredWidth.priority = .defaultHigh
        let ratio = intrinsicSize.width > 0 ? (intrinsicSize.height / intrinsicSize.width) : 0.5
        let aspect = imageView.heightAnchor.constraint(equalTo: imageView.widthAnchor, multiplier: ratio)

        NSLayoutConstraint.activate([
            imageView.leadingAnchor.constraint(equalTo: leadingAnchor),
            imageView.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            imageView.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            imageView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
            maxWidth,
            preferredWidth,
            aspect,
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue > 0 else { return nil }
        let local = superview.map { convert(point, from: $0) } ?? point
        return bounds.contains(local) ? self : nil
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        makeCopySvgMenu()
    }

    func makeCopySvgMenu() -> NSMenu {
        let menu = NSMenu()
        let copyImg = NSMenuItem(title: "Copy", action: #selector(copyImage(_:)), keyEquivalent: "")
        copyImg.target = self
        menu.addItem(copyImg)
        let copySrc = NSMenuItem(title: "Copy SVG", action: #selector(copySvg(_:)), keyEquivalent: "")
        copySrc.target = self
        menu.addItem(copySrc)
        return menu
    }

    @objc func copyImage(_ sender: Any?) {
        if copyImage(to: .general) {
            flashCopyFeedback()
        }
    }

    @discardableResult
    func copyImage(to pasteboard: NSPasteboard) -> Bool {
        guard let image = imageView.image else { return false }
        let scale = max(window?.backingScaleFactor ?? 2.0, 2.0)
        guard let (pngData, tiffData) = TspSvgRenderer.rasterizeImage(
            image: image,
            size: intrinsicSvgSize,
            scale: scale,
            backgroundColor: TspPalette.cardBg
        ) else {
            return false
        }
        pasteboard.clearContents()
        var types: [NSPasteboard.PasteboardType] = [.png]
        if tiffData != nil { types.append(.tiff) }
        pasteboard.declareTypes(types, owner: nil)
        pasteboard.setData(pngData, forType: .png)
        if let tiffData {
            pasteboard.setData(tiffData, forType: .tiff)
        }
        return true
    }

    @objc func copySvg(_ sender: Any?) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(svgSource, forType: .string)
        flashCopyFeedback()
    }

    private func flashCopyFeedback() {
        layer?.borderWidth = 1
        layer?.borderColor = TspPalette.success.cgColor
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            self?.layer?.borderWidth = 0
            self?.layer?.borderColor = nil
        }
    }
}

enum TspSvgRenderer {
    private static let themeColors: [String: String] = [
        "fg": "#e0e0e0",
        "muted": "#8f96a3",
        "border": "#383d47",
        "surface": "#1c1e24",
        "accent": "#7aa2f7",
        "success": "#4ecb71",
        "warning": "#e5a93c",
        "error": "#e05a5a",
        "c1": "#6b9df2",
        "c2": "#5ec98f",
        "c3": "#e5a93c",
        "c4": "#c084fc",
        "c5": "#f07178",
        "c6": "#56d4dd",
    ]

    static func isSvg(lang: String?, text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.contains("<svg") && trimmed.contains("</svg>") else { return false }
        if let lang = lang?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           lang == "svg" || lang == "image/svg+xml" {
            return true
        }
        return trimmed.hasPrefix("<svg")
    }

    static func resolveThemeVariables(in svg: String) -> String {
        var result = svg.trimmingCharacters(in: .whitespacesAndNewlines)
        if !result.contains("xmlns=") {
            result = result.replacingOccurrences(
                of: "<svg",
                with: #"<svg xmlns="http://www.w3.org/2000/svg""#,
                options: [],
                range: result.range(of: "<svg")
            )
        }
        if let regex = try? NSRegularExpression(pattern: #"var\(\s*--([A-Za-z0-9_-]+)\s*(?:,\s*([^)]+))?\)"#) {
            let ns = result as NSString
            let matches = regex.matches(in: result, range: NSRange(location: 0, length: ns.length))
            for match in matches.reversed() {
                let name = ns.substring(with: match.range(at: 1))
                let fallback = match.range(at: 2).location != NSNotFound
                    ? ns.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines)
                    : nil
                let replacement = themeColors[name] ?? fallback ?? "#e0e0e0"
                if let swiftRange = Range(match.range, in: result) {
                    result.replaceSubrange(swiftRange, with: replacement)
                }
            }
        }
        result = result.replacingOccurrences(of: "currentColor", with: "#e0e0e0")
        return result
    }

    static func parseIntrinsicSize(from svg: String) -> NSSize? {
        if let vbRegex = try? NSRegularExpression(pattern: #"viewBox\s*=\s*["']([^"']+)["']"#),
           let m = vbRegex.firstMatch(in: svg, range: NSRange(location: 0, length: (svg as NSString).length)),
           m.range(at: 1).location != NSNotFound {
            let raw = (svg as NSString).substring(with: m.range(at: 1))
            let nums = raw.split(whereSeparator: { $0 == "," || $0.isWhitespace }).compactMap { Double($0) }
            if nums.count == 4, nums[2] > 0, nums[3] > 0 {
                return NSSize(width: nums[2], height: nums[3])
            }
        }
        func attrNumber(_ attr: String) -> Double? {
            guard let rx = try? NSRegularExpression(pattern: #"\b"# + attr + #"\s*=\s*["']([0-9]+(?:\.[0-9]+)?)"#),
                  let m = rx.firstMatch(in: svg, range: NSRange(location: 0, length: (svg as NSString).length)),
                  m.range(at: 1).location != NSNotFound else { return nil }
            return Double((svg as NSString).substring(with: m.range(at: 1)))
        }
        if let w = attrNumber("width"), let h = attrNumber("height"), w > 0, h > 0 {
            return NSSize(width: w, height: h)
        }
        return nil
    }

    static func renderImage(svgSource: String) -> (image: NSImage, size: NSSize)? {
        let resolved = resolveThemeVariables(in: svgSource)
        guard let data = resolved.data(using: .utf8),
              let image = NSImage(data: data),
              image.isValid else {
            return nil
        }
        let parsed = parseIntrinsicSize(from: resolved)
        let imgSize = parsed ?? (image.size.width > 0 && image.size.height > 0 ? image.size : NSSize(width: 600, height: 240))
        image.size = imgSize
        return (image, imgSize)
    }

    static func rasterizeImage(
        image: NSImage,
        size: NSSize,
        scale: CGFloat = 2.0,
        padding: CGFloat = 12,
        backgroundColor: NSColor
    ) -> (png: Data, tiff: Data?)? {
        let baseW = max(1, size.width)
        let baseH = max(1, size.height)
        let totalW = baseW + padding * 2
        let totalH = baseH + padding * 2
        let maxDim: CGFloat = 4096
        let effScale = min(max(1.0, scale), maxDim / max(totalW, totalH))
        let pxW = max(1, Int(round(totalW * effScale)))
        let pxH = max(1, Int(round(totalH * effScale)))

        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pxW,
            pixelsHigh: pxH,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            return nil
        }
        rep.size = NSSize(width: totalW, height: totalH)

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.current = ctx
        ctx.imageInterpolation = .high

        backgroundColor.setFill()
        NSRect(x: 0, y: 0, width: totalW, height: totalH).fill()
        image.draw(
            in: NSRect(x: padding, y: padding, width: baseW, height: baseH),
            from: .zero,
            operation: .sourceOver,
            fraction: 1.0
        )

        guard let png = rep.representation(using: .png, properties: [:]) else { return nil }
        return (png, rep.tiffRepresentation)
    }
}


/// Field editor of selectable labels: copies and drags leave out the invisible joiners that keep a
/// file path on one line (`TspTextFormatter.locationChip`).
final class TspSelectableFieldEditor: NSTextView {
    private var enclosingTspSurface: TspSurfaceView? {
        var v: NSView? = superview
        while let cur = v {
            if let surface = cur as? TspSurfaceView { return surface }
            v = cur.superview
        }
        return nil
    }

    override func resetCursorRects() {
        if enclosingTspSurface != nil {
            discardCursorRects()
            return
        }
        super.resetCursorRects()
    }

    override func cursorUpdate(with event: NSEvent) {
        if let surface = enclosingTspSurface {
            surface.cursorUpdate(with: event)
            return
        }
        super.cursorUpdate(with: event)
    }

    override func mouseMoved(with event: NSEvent) {
        if let surface = enclosingTspSurface {
            surface.mouseMoved(with: event)
            return
        }
        super.mouseMoved(with: event)
    }

    override func writeSelection(to pboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
        guard super.writeSelection(to: pboard, types: types) else { return false }
        if let text = pboard.string(forType: .string), text.contains(TspTextFormatter.wordJoiner) {
            pboard.setString(TspTextFormatter.removingJoiners(text), forType: .string)
        }
        return true
    }
}

/// TextKit 2 stand-ins for `NSLayoutManager` calls. Reading `layoutManager` on a TextKit 2 text view
/// switches it to TextKit 1 for good; a selectable label's field editor then wraps lines and places
/// line spacing unlike the label's own TextKit 2 drawing, so text shifts and re-wraps on every click.
/// Each helper falls back to TextKit 1 only for a view already on it.
extension NSTextView {
    func tspTextRange(_ range: NSRange) -> NSTextRange? {
        guard let manager = textLayoutManager?.textContentManager,
              let start = manager.location(manager.documentRange.location, offsetBy: range.location),
              let end = manager.location(start, offsetBy: range.length) else { return nil }
        return NSTextRange(location: start, end: end)
    }

    /// Draw-only attributes over `range` (`addTemporaryAttributes` / rendering attributes).
    func tspAddDrawingAttributes(_ attributes: [NSAttributedString.Key: Any], for range: NSRange) {
        if let tlm = textLayoutManager {
            guard let textRange = tspTextRange(range) else { return }
            for (key, value) in attributes { tlm.addRenderingAttribute(key, value: value, for: textRange) }
        } else {
            layoutManager?.addTemporaryAttributes(attributes, forCharacterRange: range)
        }
    }

    func tspRemoveDrawingAttribute(_ key: NSAttributedString.Key, for range: NSRange) {
        if let tlm = textLayoutManager {
            guard let textRange = tspTextRange(range) else { return }
            tlm.removeRenderingAttribute(key, for: textRange)
        } else {
            layoutManager?.removeTemporaryAttribute(key, forCharacterRange: range)
        }
    }

    /// The draw-only value of `key` at character `index`, if any.
    func tspDrawingAttribute(_ key: NSAttributedString.Key, at index: Int) -> Any? {
        guard let tlm = textLayoutManager else {
            return layoutManager?.temporaryAttribute(key, atCharacterIndex: index, effectiveRange: nil)
        }
        guard let location = tspTextRange(NSRange(location: index, length: 0))?.location else { return nil }
        var value: Any?
        tlm.enumerateRenderingAttributes(from: location, reverse: false) { _, attributes, range in
            if range.contains(location) { value = attributes[key] }
            return false
        }
        return value
    }

    /// Bounding rect of the glyphs of `range`, in this view's coordinates.
    func tspRect(forCharacterRange range: NSRange) -> NSRect? {
        let origin = textContainerOrigin
        if let tlm = textLayoutManager {
            guard let textRange = tspTextRange(range) else { return nil }
            tlm.ensureLayout(for: textRange)
            var rect = NSRect.null
            tlm.enumerateTextSegments(in: textRange, type: .standard, options: []) { _, frame, _, _ in
                rect = rect.union(frame)
                return true
            }
            return rect.isNull ? nil : rect.offsetBy(dx: origin.x, dy: origin.y)
        }
        guard let lm = layoutManager, let container = textContainer else { return nil }
        let glyphs = lm.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        return lm.boundingRect(forGlyphRange: glyphs, in: container).offsetBy(dx: origin.x, dy: origin.y)
    }

    /// The character whose glyph lies under `point` (this view's coordinates), if any.
    func tspCharacterIndex(at point: NSPoint) -> Int? {
        let length = (string as NSString).length
        guard length > 0 else { return nil }
        let nearest: Int
        if let tlm = textLayoutManager, let content = tlm.textContentManager {
            let p = NSPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
            tlm.ensureLayout(for: NSRect(x: 0, y: p.y - 1, width: 1, height: 2))
            guard let fragment = tlm.textLayoutFragment(for: p) else { return nil }
            let frame = fragment.layoutFragmentFrame
            let local = NSPoint(x: p.x - frame.minX, y: p.y - frame.minY)
            guard let line = fragment.textLineFragments.first(where: {
                local.y >= $0.typographicBounds.minY && local.y < $0.typographicBounds.maxY
            }) else { return nil }
            let inLine = NSPoint(x: local.x - line.typographicBounds.minX, y: local.y - line.typographicBounds.minY)
            let paragraph = content.offset(from: content.documentRange.location, to: fragment.rangeInElement.location)
            // Either lookup reports NSNotFound (Int.max) for a point outside the text; adding it traps.
            let inLineIndex = line.characterIndex(for: inLine)
            guard paragraph != NSNotFound, inLineIndex != NSNotFound else { return nil }
            nearest = paragraph + inLineIndex
        } else {
            guard let lm = layoutManager, let container = textContainer else { return nil }
            let p = NSPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
            nearest = lm.characterIndexForGlyph(at: lm.glyphIndex(for: p, in: container))
        }
        guard nearest != NSNotFound else { return nil }
        // `nearest` is the closest caret position: the hit glyph is the one before or after it.
        for index in [nearest, nearest - 1] where index >= 0 && index < length {
            if let rect = tspRect(forCharacterRange: NSRange(location: index, length: 1)), rect.contains(point) {
                return index
            }
        }
        return nil
    }
}

private nonisolated(unsafe) var tspSelectableFieldEditorKey: UInt8 = 0

private final class TspSelectableLabelCell: NSTextFieldCell {
    /// Set while the cell draws itself: AppKit paints `.link` runs in the system link color, which
    /// would cover a link's own styling until a click hands drawing to the field editor.
    private var isDrawingInterior = false

    /// One TextKit 1 `TspSelectableFieldEditor` per window, shared by its selectable labels.
    /// TextKit 2's mouse-tracking loop (`_bellerophonTrackMouseWithMouseDownEvent:`) can spin at
    /// 100% CPU forever on macOS when clicking/dragging selectable labels; TextKit 1 avoids it.
    override func fieldEditor(for controlView: NSView) -> NSTextView? {
        guard let window = controlView.window else { return super.fieldEditor(for: controlView) }
        if let editor = objc_getAssociatedObject(window, &tspSelectableFieldEditorKey) as? TspSelectableFieldEditor,
           editor.textLayoutManager == nil {
            return editor
        }
        let editor = TspSelectableFieldEditor(usingTextLayoutManager: false)
        editor.isFieldEditor = true
        // Like the cell's drawing: no font leading, so lines stay put on click.
        editor.layoutManager?.usesFontLeading = false
        objc_setAssociatedObject(window, &tspSelectableFieldEditorKey, editor, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return editor
    }

    override var attributedStringValue: NSAttributedString {
        get {
            let value = super.attributedStringValue
            guard isDrawingInterior else { return value }
            let full = NSRange(location: 0, length: value.length)
            var hasLink = false
            value.enumerateAttribute(.link, in: full) { link, _, stop in
                if link != nil {
                    hasLink = true
                    stop.pointee = true
                }
            }
            guard hasLink else { return value }
            let plain = NSMutableAttributedString(attributedString: value)
            plain.removeAttribute(.link, range: full)
            return plain
        }
        set { super.attributedStringValue = newValue }
    }

    override func drawInterior(withFrame cellFrame: NSRect, in controlView: NSView) {
        // While selected, the field editor draws the text; drawing it here too doubles it, offset by
        // the editor's own frame and wrap width.
        if (controlView as? NSTextField)?.currentEditor() != nil { return }
        isDrawingInterior = true
        defer { isDrawingInterior = false }
        if drawCachedLayout(withFrame: cellFrame, in: controlView) { return }
        if let label = controlView as? TspSelectableLabel,
           let selRange = label.transcriptSelectionRange, selRange.length > 0 {
            drawSingleLineSelection(selRange, color: label.transcriptSelectionColor, cellFrame: cellFrame, in: label)
        }
        super.drawInterior(withFrame: cellFrame, in: controlView)
    }

    private func drawSelectionHighlight(
        _ selRange: NSRange,
        color: NSColor?,
        length: Int,
        manager: NSLayoutManager,
        container: NSTextContainer,
        origin: NSPoint
    ) {
        guard length > 0 else { return }
        let loc = max(0, min(selRange.location, length))
        let end = max(loc, min(NSMaxRange(selRange), length))
        guard end > loc else { return }
        let clamped = NSRange(location: loc, length: end - loc)
        let glyphs = manager.glyphRange(forCharacterRange: clamped, actualCharacterRange: nil)
        guard glyphs.length > 0 else { return }
        (color ?? NSColor.selectedTextBackgroundColor).setFill()
        manager.enumerateEnclosingRects(
            forGlyphRange: glyphs,
            withinSelectedGlyphRange: glyphs,
            in: container
        ) { rect, _ in
            rect.offsetBy(dx: origin.x, dy: origin.y).fill()
        }
    }

    private func drawSingleLineSelection(
        _ selRange: NSRange,
        color: NSColor?,
        cellFrame: NSRect,
        in label: TspSelectableLabel
    ) {
        let rect = titleRect(forBounds: cellFrame)
        guard rect.width > 0 else { return }
        let rawValue = super.attributedStringValue
        guard rawValue.length > 0 else { return }
        let storage = NSTextStorage(attributedString: rawValue)
        let manager = NSLayoutManager()
        manager.usesFontLeading = false
        let container = NSTextContainer(containerSize: NSSize(width: wraps ? rect.width : CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 2
        container.maximumNumberOfLines = label.maximumNumberOfLines
        container.lineBreakMode = label.lineBreakMode
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        manager.ensureLayout(for: container)
        drawSelectionHighlight(selRange, color: color, length: storage.length, manager: manager, container: container, origin: rect.origin)
    }

    /// Multi-line text laid out once per (text, width) and drawn glyph range by glyph range.
    /// `NSTextFieldCell` typesets its whole string on every draw, and AppKit draws a tall label in
    /// strips as it scrolls in, so long replies, code and tool output re-typeset for every strip.
    private var textLayout: (source: NSAttributedString, width: CGFloat, storage: NSTextStorage, manager: NSLayoutManager, container: NSTextContainer)?

    func cachedLayout(for rawValue: NSAttributedString, width: CGFloat) -> (manager: NSLayoutManager, container: NSTextContainer)? {
        guard let cached = textLayout, cached.width == width,
              cached.source === rawValue || cached.source.isEqual(to: rawValue) else { return nil }
        return (cached.manager, cached.container)
    }

    private func drawCachedLayout(withFrame cellFrame: NSRect, in controlView: NSView) -> Bool {
        guard let field = controlView as? NSTextField,
              field.maximumNumberOfLines == 0,
              controlView.isFlipped,
              backgroundStyle == .normal,
              isEnabled,
              let context = NSGraphicsContext.current else { return false }
        let rect = titleRect(forBounds: cellFrame)
        guard rect.width > 0 else { return false }
        let rawValue = super.attributedStringValue
        let width = wraps ? rect.width : CGFloat.greatestFiniteMagnitude
        let manager: NSLayoutManager
        let container: NSTextContainer
        if let cached = cachedLayout(for: rawValue, width: width) {
            manager = cached.manager
            container = cached.container
        } else {
            let text = NSMutableAttributedString(attributedString: rawValue)
            let full = NSRange(location: 0, length: text.length)
            text.removeAttribute(.link, range: full)
            // Runs without a color draw in the cell's, as `NSTextFieldCell` draws them.
            text.enumerateAttribute(.foregroundColor, in: full) { color, range, _ in
                if color == nil { text.addAttribute(.foregroundColor, value: textColor ?? .labelColor, range: range) }
            }
            // TextKit 1, like the field editor that takes over on click, so text never shifts.
            let storage = NSTextStorage(attributedString: text)
            manager = NSLayoutManager()
            // `NSTextFieldCell` (string drawing) ignores font leading; lines must land where it drew them.
            manager.usesFontLeading = false
            container = NSTextContainer(containerSize: NSSize(width: width, height: .greatestFiniteMagnitude))
            container.lineFragmentPadding = 2
            manager.addTextContainer(container)
            storage.addLayoutManager(manager)
            textLayout = (rawValue, width, storage, manager, container)
        }
        let clip = context.cgContext.boundingBoxOfClipPath
        let visible = clip.isNull || clip.isInfinite ? rect : rect.intersection(clip)
        guard !visible.isEmpty else { return true }
        let visibleInContainer = NSRect(
            x: 0,
            y: visible.minY - rect.minY,
            width: container.containerSize.width,
            height: visible.height
        )
        let glyphRange = manager.glyphRange(forBoundingRect: visibleInContainer, in: container)
        guard glyphRange.length > 0 else { return true }
        manager.drawBackground(forGlyphRange: glyphRange, at: rect.origin)
        if let label = field as? TspSelectableLabel,
           let selRange = label.transcriptSelectionRange, selRange.length > 0 {
            drawSelectionHighlight(selRange, color: label.transcriptSelectionColor, length: rawValue.length, manager: manager, container: container, origin: rect.origin)
        }
        manager.drawGlyphs(forGlyphRange: glyphRange, at: rect.origin)
        return true
    }

    private static func configureFieldEditor(_ textObj: NSText) {
        guard let editor = textObj as? NSTextView else { return }
        editor.textContainer?.lineFragmentPadding = 2
        editor.textContainerInset = .zero
        // Links keep their own styling (no system blue + underline) while selected.
        editor.linkTextAttributes = [:]
        editor.layoutManager?.usesFontLeading = false
    }

    private static func resetFieldEditorScroll(_ textObj: NSText) {
        if let clip = textObj.superview as? NSClipView, abs(clip.bounds.origin.y) > 0.5 {
            clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: 0))
        }
    }

    override func select(
        withFrame rect: NSRect,
        in controlView: NSView,
        editor textObj: NSText,
        delegate: Any?,
        start selStart: Int,
        length selLength: Int
    ) {
        Self.configureFieldEditor(textObj)
        super.select(
            withFrame: rect,
            in: controlView,
            editor: textObj,
            delegate: delegate,
            start: selStart,
            length: selLength
        )
        Self.configureFieldEditor(textObj)
        Self.resetFieldEditorScroll(textObj)
    }

    override func edit(
        withFrame rect: NSRect,
        in controlView: NSView,
        editor textObj: NSText,
        delegate: Any?,
        event: NSEvent?
    ) {
        Self.configureFieldEditor(textObj)
        super.edit(withFrame: rect, in: controlView, editor: textObj, delegate: delegate, event: event)
        Self.configureFieldEditor(textObj)
        Self.resetFieldEditorScroll(textObj)
    }
}

final class TspSelectableLabel: NSTextField, NSTextViewDelegate {
    override class var cellClass: AnyClass? {
        get { TspSelectableLabelCell.self }
        set { super.cellClass = newValue }
    }

    override var attributedStringValue: NSAttributedString {
        didSet {
            guard !isApplyingHoverUnderline else { return }
            cachedMeasuredHeight = nil
            hoverUnderlineRange = nil
        }
    }

    override var stringValue: String {
        didSet {
            cachedMeasuredHeight = nil
            hoverUnderlineRange = nil
        }
    }

    /// The hovered link run currently underlined: baked into `attributedStringValue` when idle,
    /// a temporary layout attribute of the field editor while selecting.
    private var hoverUnderlineRange: NSRange?
    private var isApplyingHoverUnderline = false

    /// Active cross-block transcript selection range (UTF-16 offsets) drawn directly by the cell
    /// without activating a field editor.
    var transcriptSelectionRange: NSRange? {
        didSet {
            if oldValue != transcriptSelectionRange {
                needsDisplay = true
            }
        }
    }

    /// Optional override fill color for `transcriptSelectionRange` (e.g. green flash on copy).
    var transcriptSelectionColor: NSColor? {
        didSet {
            if oldValue != transcriptSelectionColor {
                needsDisplay = true
            }
        }
    }

    private var enclosingTspSurface: TspSurfaceView? {
        var cursor: NSView? = superview
        while let v = cursor {
            if let tsp = v as? TspSurfaceView { return tsp }
            cursor = v.superview
        }
        return nil
    }

    override func becomeFirstResponder() -> Bool {
        // The field editor copies `attributedStringValue`; never let a baked hover underline leak into it.
        clearLinkHover()
        return super.becomeFirstResponder()
    }

    enum PointerHit: Equatable {
        case none
        case text
        case link
    }

    override func resetCursorRects() {
        var v: NSView? = superview
        while let cur = v {
            if cur is TspSurfaceView {
                discardCursorRects()
                return
            }
            v = cur.superview
        }
        super.resetCursorRects()
    }

    /// Classifies `point` (label coordinates) as empty space, regular text, or a link,
    /// updating the `.tspHoverUnderline` run when over a link.
    func updatePointerHover(at point: NSPoint) -> PointerHit {
        guard let hit = characterHit(at: point) else {
            clearLinkHover()
            return .none
        }
        guard hit.storage.attribute(.link, at: hit.index, effectiveRange: nil) != nil else {
            clearLinkHover()
            return .text
        }
        var range = NSRange(location: NSNotFound, length: 0)
        let marked = hit.storage.attribute(
            .tspHoverUnderline,
            at: hit.index,
            longestEffectiveRange: &range,
            in: NSRange(location: 0, length: hit.storage.length)
        ) != nil
        setHoverUnderline(marked ? range : nil)
        return .link
    }

    /// Underlines the `.tspHoverUnderline` run under `point` (label coordinates), clearing any other;
    /// returns whether any link lies under `point`.
    func updateLinkHover(at point: NSPoint) -> Bool {
        updatePointerHover(at: point) == .link
    }

    func clearLinkHover() {
        setHoverUnderline(nil)
    }

    /// Editing starts and ends with the underline cleared (`becomeFirstResponder`, `textDidEndEditing`),
    /// so the current mode always owns `hoverUnderlineRange`.
    private func setHoverUnderline(_ range: NSRange?) {
        guard range != hoverUnderlineRange else { return }
        let underline = NSUnderlineStyle.single.rawValue
        if let editor = currentEditor() as? NSTextView {
            let length = (editor.string as NSString).length
            editor.tspRemoveDrawingAttribute(.underlineStyle, for: NSRange(location: 0, length: length))
            if let range, NSMaxRange(range) <= length {
                editor.tspAddDrawingAttributes([.underlineStyle: underline], for: range)
            }
        } else {
            let attr = NSMutableAttributedString(attributedString: attributedStringValue)
            if let old = hoverUnderlineRange, NSMaxRange(old) <= attr.length {
                attr.removeAttribute(.underlineStyle, range: old)
            }
            if let range, NSMaxRange(range) <= attr.length {
                attr.addAttribute(.underlineStyle, value: underline, range: range)
            }
            isApplyingHoverUnderline = true
            attributedStringValue = attr
            isApplyingHoverUnderline = false
        }
        hoverUnderlineRange = range
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard isSelectable else { return nil }
        return super.hitTest(point)
    }

    override func mouseDown(with event: NSEvent) {
        if let tsp = enclosingTspSurface,
           isSelectable,
           event.clickCount == 1,
           isDescendant(of: tsp.mainScrollView) {
            tsp.onEditorDidFocus?()
            tsp.beginTranscriptSelectionDrag(from: event, initialLabel: self)
            return
        }
        enclosingTspSurface?.clearTranscriptSelection()
        let scrollView = enclosingScrollView
        let savedOrigin = scrollView?.contentView.bounds.origin
        enclosingTspSurface?.onEditorDidFocus?()
        super.mouseDown(with: event)
        if let editor = currentEditor() as? NSTextView {
            editor.textContainer?.lineFragmentPadding = 2
            editor.textContainerInset = .zero
            if let clip = editor.superview as? NSClipView, abs(clip.bounds.origin.y) > 0.5 {
                clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: 0))
            }
        }
        if let scrollView, let savedOrigin,
           abs(scrollView.contentView.bounds.origin.y - savedOrigin.y) > 0.5 {
            scrollView.contentView.scroll(to: savedOrigin)
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
        if UserDefaults.standard.bool(forKey: "TspDebugClickWrap") {
            logClickWrap("click")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.logClickWrap("+300ms") }
        }
    }

    /// Opt-in (`defaults write <bundle-id> TspDebugClickWrap -bool true`): logs how the idle label and
    /// the field editor that took over wrap, to ~/Library/Logs/cterm-click-wrap.log.
    private func logClickWrap(_ phase: String) {
        guard let editor = currentEditor() as? NSTextView, let cell else { return }
        func tk2Lines(_ m: NSTextLayoutManager) -> [String] {
            var out: [String] = []
            m.enumerateTextLayoutFragments(from: m.documentRange.location, options: [.ensuresLayout]) { f in
                for l in f.textLineFragments { out.append(l.attributedString.attributedSubstring(from: l.characterRange).string) }
                return true
            }
            return out
        }
        let title = cell.titleRect(forBounds: bounds)
        let content = NSTextContentStorage()
        let idleManager = NSTextLayoutManager()
        idleManager.usesFontLeading = false
        content.addTextLayoutManager(idleManager)
        let container = NSTextContainer(size: NSSize(width: title.width, height: 0))
        container.lineFragmentPadding = 2
        idleManager.textContainer = container
        content.attributedString = attributedStringValue
        let idle = tk2Lines(idleManager)
        var edited: [String] = []
        if let m = editor.textLayoutManager {
            edited = tk2Lines(m)
        } else if let lm = editor.layoutManager, let tc = editor.textContainer {
            lm.enumerateLineFragments(forGlyphRange: lm.glyphRange(for: tc)) { _, _, _, glyphs, _ in
                edited.append((editor.string as NSString).substring(with: lm.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)))
            }
        }
        let tc = editor.textContainer
        var report = """
        [\(Date())] \(phase) key=\(window?.isKeyWindow ?? false) scale=\(window?.backingScaleFactor ?? 0) bounds=\(bounds) title=\(title)
          editor=\(type(of: editor)) tk2=\(editor.textLayoutManager != nil) frame=\(editor.frame) superview=\(editor.superview.map { "\(type(of: $0)) \($0.frame)" } ?? "nil")
          container=\(tc?.size ?? .zero) pad=\(tc?.lineFragmentPadding ?? -1) tracksWidth=\(tc?.widthTracksTextView ?? false) inset=\(editor.textContainerInset) hResizable=\(editor.isHorizontallyResizable) leading=\(editor.textLayoutManager?.usesFontLeading ?? false)
          same=\(idle.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) } == edited.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) })

        """
        for (i, line) in idle.enumerated() where i >= edited.count || line.trimmingCharacters(in: .whitespacesAndNewlines) != edited[i].trimmingCharacters(in: .whitespacesAndNewlines) {
            report += "  line \(i): idle=\(line.debugDescription)\n          edit=\((i < edited.count ? edited[i] : "<none>").debugDescription)\n"
        }
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/cterm-click-wrap.log")
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(Data(report.utf8))
            try? handle.close()
        } else {
            try? Data(report.utf8).write(to: url)
        }
    }

    override func textDidEndEditing(_ notification: Notification) {
        clearLinkHover()
        let scrollView = enclosingScrollView
        let savedOrigin = scrollView?.contentView.bounds.origin
        super.textDidEndEditing(notification)
        if let scrollView, let savedOrigin,
           abs(scrollView.contentView.bounds.origin.y - savedOrigin.y) > 0.5 {
            scrollView.contentView.scroll(to: savedOrigin)
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
    }

    private var cachedMeasuredHeight: (width: CGFloat, length: Int, height: CGFloat)?

    override func layout() {
        super.layout()
        guard currentEditor() == nil else { return }
        if maximumNumberOfLines == 0, bounds.width > 0, abs(preferredMaxLayoutWidth - bounds.width) > 0.5 {
            preferredMaxLayoutWidth = bounds.width
            cachedMeasuredHeight = nil
            invalidateIntrinsicContentSize()
        }
    }

    private static let sharedMeasureStorage = NSTextStorage()
    private static let sharedMeasureContainer: NSTextContainer = {
        let tc = NSTextContainer(containerSize: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        tc.lineFragmentPadding = 2
        return tc
    }()
    private static let sharedMeasureLayoutManager: NSLayoutManager = {
        let lm = NSLayoutManager()
        lm.addTextContainer(sharedMeasureContainer)
        sharedMeasureStorage.addLayoutManager(lm)
        return lm
    }()

    /// Measures exact multiline height using both `NSTextFieldCell` and `NSLayoutManager`
    /// (`lineFragmentPadding = 2`, matching `TspSelectableLabelCell` and the field editor) so
    /// mixed sans/mono lines with `lineSpacing` never undermeasure and drop the last line when inactive.
    private func measureMultilineHeight(forWidth width: CGFloat) -> CGFloat {
        let cellH = cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: .greatestFiniteMagnitude)).height ?? 0
        let attr = attributedStringValue
        guard attr.length > 0 else { return ceil(cellH) + 4 }
        let storage = Self.sharedMeasureStorage
        let container = Self.sharedMeasureContainer
        let layoutManager = Self.sharedMeasureLayoutManager
        container.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        storage.setAttributedString(attr)
        layoutManager.ensureLayout(for: container)
        let lmH = layoutManager.usedRect(for: container).height
        return ceil(max(cellH, lmH)) + 4
    }


    override var intrinsicContentSize: NSSize {
        guard maximumNumberOfLines == 0 else { return super.intrinsicContentSize }
        let width = preferredMaxLayoutWidth > 0 ? preferredMaxLayoutWidth : bounds.width
        guard width > 0 else { return super.intrinsicContentSize }
        let len = attributedStringValue.length
        if let cached = cachedMeasuredHeight,
           abs(cached.width - width) < 0.5,
           cached.length == len {
            return NSSize(width: NSView.noIntrinsicMetric, height: cached.height)
        }
        let height = measureMultilineHeight(forWidth: width)
        cachedMeasuredHeight = (width: width, length: len, height: height)
        return NSSize(width: NSView.noIntrinsicMetric, height: height)
    }

    private static let sharedHitTestStorage = NSTextStorage()
    private static let sharedHitTestContainer: NSTextContainer = {
        let tc = NSTextContainer(containerSize: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        tc.lineFragmentPadding = 2
        return tc
    }()
    private static let sharedHitTestLayoutManager: NSLayoutManager = {
        let lm = NSLayoutManager()
        lm.usesFontLeading = false
        lm.addTextContainer(sharedHitTestContainer)
        sharedHitTestStorage.addLayoutManager(lm)
        return lm
    }()

    /// Whether a `.link` run lies under `point` (label coordinates): the live field editor's layout
    /// when editing, else the cell's title rect laid out with `usesFontLeading = false`.
    func hasLink(at point: NSPoint) -> Bool {
        guard let hit = characterHit(at: point) else { return false }
        return hit.storage.attribute(.link, at: hit.index, effectiveRange: nil) != nil
    }

    /// The character whose glyph lies under `point` (label coordinates), if any.
    private func characterHit(at point: NSPoint) -> (storage: NSAttributedString, index: Int)? {
        if let editor = currentEditor() as? NSTextView, let storage = editor.textStorage {
            guard let index = editor.tspCharacterIndex(at: editor.convert(point, from: self)),
                  index < storage.length else { return nil }
            return (storage, index)
        }
        let attr = attributedStringValue
        guard attr.length > 0, let cell else { return nil }
        let rect = cell.titleRect(forBounds: bounds)
        guard rect.width > 0, rect.contains(point) else { return nil }
        let local = NSPoint(x: point.x - rect.minX, y: isFlipped ? point.y - rect.minY : rect.maxY - point.y)
        let width = cell.wraps ? rect.width : CGFloat.greatestFiniteMagnitude
        if let labelCell = cell as? TspSelectableLabelCell,
           let cached = labelCell.cachedLayout(for: attr, width: width) {
            return Self.characterIndex(
                length: attr.length,
                layoutManager: cached.manager,
                container: cached.container,
                at: local
            ).map { (attr, $0) }
        }
        let storage = Self.sharedHitTestStorage
        let container = Self.sharedHitTestContainer
        let layoutManager = Self.sharedHitTestLayoutManager
        container.containerSize = NSSize(width: rect.width, height: .greatestFiniteMagnitude)
        container.maximumNumberOfLines = maximumNumberOfLines
        container.lineBreakMode = lineBreakMode
        storage.setAttributedString(attr)
        return Self.characterIndex(
            length: attr.length,
            layoutManager: layoutManager,
            container: container,
            at: local
        ).map { (attr, $0) }
    }

    private static func characterIndex(
        length: Int,
        layoutManager: NSLayoutManager,
        container: NSTextContainer,
        at point: NSPoint
    ) -> Int? {
        guard length > 0 else { return nil }
        layoutManager.ensureLayout(for: container)
        let glyphCount = layoutManager.numberOfGlyphs
        guard glyphCount > 0 else { return nil }
        let glyph = layoutManager.glyphIndex(for: point, in: container, fractionOfDistanceThroughGlyph: nil)
        guard glyph < glyphCount else { return nil }
        let glyphRect = layoutManager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
        guard glyphRect.contains(point) else { return nil }
        let char = layoutManager.characterIndexForGlyph(at: glyph)
        guard char < length else { return nil }
        return char
    }

    override func mouseDragged(with event: NSEvent) {
        if let tsp = enclosingTspSurface, tsp.isDraggingTranscriptSelection {
            tsp.updateTranscriptSelectionDrag(with: event)
            return
        }
        super.mouseDragged(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        if let tsp = enclosingTspSurface, tsp.isDraggingTranscriptSelection {
            tsp.endTranscriptSelectionDrag(with: event)
            return
        }
        super.mouseUp(with: event)
    }

    /// Returns the link metadata at `point` (label coordinates), if any.
    func linkHit(at point: NSPoint) -> (link: Any, range: NSRange, charIndex: Int, toolTip: String?, text: String)? {
        guard let hit = characterHit(at: point) else { return nil }
        let full = NSRange(location: 0, length: hit.storage.length)
        var range = NSRange(location: NSNotFound, length: 0)
        guard let link = hit.storage.attribute(.link, at: hit.index, longestEffectiveRange: &range, in: full) else {
            return nil
        }
        let tip = hit.storage.attribute(.toolTip, at: hit.index, effectiveRange: nil) as? String
        let text = (hit.storage.string as NSString).substring(with: range)
        return (link, range, hit.index, tip, text)
    }

    /// Nearest UTF-16 character boundary (`0...length`) for `point` in label coordinates.
    func insertionIndex(at point: NSPoint) -> Int {
        let attr = attributedStringValue
        let length = attr.length
        guard length > 0, let cell else { return 0 }
        let rect = cell.titleRect(forBounds: bounds)
        guard rect.width > 0 else { return 0 }
        let local = NSPoint(x: point.x - rect.minX, y: isFlipped ? point.y - rect.minY : rect.maxY - point.y)
        if local.y < 0 { return 0 }
        let width = cell.wraps ? rect.width : CGFloat.greatestFiniteMagnitude
        let manager: NSLayoutManager
        let container: NSTextContainer
        if let labelCell = cell as? TspSelectableLabelCell,
           let cached = labelCell.cachedLayout(for: attr, width: width) {
            manager = cached.manager
            container = cached.container
        } else {
            let storage = Self.sharedHitTestStorage
            container = Self.sharedHitTestContainer
            manager = Self.sharedHitTestLayoutManager
            container.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
            container.maximumNumberOfLines = maximumNumberOfLines
            container.lineBreakMode = lineBreakMode
            storage.setAttributedString(attr)
        }
        manager.ensureLayout(for: container)
        let glyphCount = manager.numberOfGlyphs
        guard glyphCount > 0 else { return 0 }
        let used = manager.usedRect(for: container)
        if local.y > used.maxY { return length }
        var frac: CGFloat = 0
        let glyph = manager.glyphIndex(for: local, in: container, fractionOfDistanceThroughGlyph: &frac)
        if glyph >= glyphCount { return length }
        var charIdx = manager.characterIndexForGlyph(at: glyph)
        if frac >= 0.5, charIdx < length {
            charIdx = min(length, (attr.string as NSString).rangeOfComposedCharacterSequence(at: charIdx).upperBound)
        }
        return max(0, min(length, charIdx))
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        var cursor: NSView? = superview
        while let v = cursor {
            if let table = v as? TspTableContainerView {
                return table.makeCopyTableMenu()
            }
            cursor = v.superview
        }
        return super.menu(for: event)
    }
}

private nonisolated(unsafe) var tspDynamicToolTipKey: UInt8 = 0

extension NSView {
    /// Lightweight tooltip text served by `TspSurfaceView`'s single `NSViewToolTipOwner`
    /// rect instead of registering one WindowServer `NSTrackingArea` per conversation node.
    var tspDynamicToolTip: String? {
        get { objc_getAssociatedObject(self, &tspDynamicToolTipKey) as? String }
        set { objc_setAssociatedObject(self, &tspDynamicToolTipKey, newValue, .OBJC_ASSOCIATION_COPY_NONATOMIC) }
    }
}

/// Compact 5-bar live audio level meter for dictation recording (`omp.composer.dictation.wave`).
final class TspDictationWaveView: NSView {
    var level: CGFloat = 0 {
        didSet {
            let clamped = max(0, min(1, level))
            if abs(clamped - displayedLevel) > 0.01 {
                displayedLevel = clamped
                needsDisplay = true
            }
        }
    }
    var tintColor: NSColor = TspPalette.error {
        didSet { needsDisplay = true }
    }
    private var displayedLevel: CGFloat = 0
    private static let weights: [CGFloat] = [0.45, 0.85, 1.0, 0.78, 0.5]

    override var intrinsicContentSize: NSSize { NSSize(width: 22, height: 14) }

    override func draw(_ dirtyRect: NSRect) {
        let barCount = Self.weights.count
        let barW: CGFloat = 2.5
        let gap: CGFloat = 2.2
        let totalW = CGFloat(barCount) * barW + CGFloat(barCount - 1) * gap
        let startX = (bounds.width - totalW) * 0.5
        let maxH = max(4, bounds.height - 2)
        let minH: CGFloat = 3.0
        let active = max(0.15, displayedLevel)
        tintColor.setFill()
        for idx in 0..<barCount {
            let frac = min(1, active * Self.weights[idx])
            let h = minH + (maxH - minH) * frac
            let x = startX + CGFloat(idx) * (barW + gap)
            let y = (bounds.height - h) * 0.5
            let path = NSBezierPath(roundedRect: NSRect(x: x, y: y, width: barW, height: h), xRadius: barW * 0.5, yRadius: barW * 0.5)
            path.fill()
        }
    }
}

enum TspTerminalMenuAction {
    case clearTerminal
    case increaseFontSize
    case decreaseFontSize
}

/// Parsed `decor` range on a TSP `editor`/`input` node (UTF-16 offsets).
