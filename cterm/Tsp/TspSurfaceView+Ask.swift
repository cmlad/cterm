import AppKit

// MARK: - omp ask: docked ask, inline ask card, swipe deck, buttons

/// Neutral fills and lines for the ask surfaces (layer fills and a raised face on a dark canvas).
enum TspAskStyle {
    static let fill = NSColor(white: 1, alpha: 0.06)
    static let fillStrong = NSColor(white: 1, alpha: 0.11)
    static let hairline = NSColor(white: 1, alpha: 0.08)
    static let raised = NSColor(srgbRed: 0.10, green: 0.10, blue: 0.105, alpha: 1)
    static let secondaryText = NSColor(srgbRed: 0.76, green: 0.77, blue: 0.79, alpha: 1)
    static let ring = NSColor(white: 1, alpha: 0.30)
    static let chosenFill = TspPalette.fg
    static let chosenInk = NSColor.black
    static let primaryFill = NSColor(white: 0.92, alpha: 1)
    static let primaryInk = NSColor.black
}

/// The radio (or, for a multi-select question, a rounded check box) leading an ask option row:
/// a ring until chosen, then filled with a dot (radio) or a check.
final class TspAskMarkView: NSView {
    var isCheck = false { didSet { needsDisplay = true } }
    var isChosen = false { didSet { needsDisplay = true } }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: 16, height: 16) }

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: 0.75, dy: 0.75)
        let shape = isCheck
            ? NSBezierPath(roundedRect: rect, xRadius: 4.5, yRadius: 4.5)
            : NSBezierPath(ovalIn: rect)
        guard isChosen else {
            TspAskStyle.ring.setStroke()
            shape.lineWidth = 1.5
            shape.stroke()
            return
        }
        TspAskStyle.chosenFill.setFill()
        shape.fill()
        TspAskStyle.chosenInk.setFill()
        TspAskStyle.chosenInk.setStroke()
        if isCheck {
            let check = NSBezierPath()
            check.move(to: NSPoint(x: bounds.minX + 4.2, y: bounds.midY + 0.2))
            check.line(to: NSPoint(x: bounds.minX + 6.9, y: bounds.midY + 2.9))
            check.line(to: NSPoint(x: bounds.maxX - 3.8, y: bounds.minY + 5.0))
            check.lineWidth = 1.8
            check.lineCapStyle = .round
            check.lineJoinStyle = .round
            check.stroke()
        } else {
            let r: CGFloat = 2.75
            NSBezierPath(ovalIn: NSRect(x: bounds.midX - r, y: bounds.midY - r, width: r * 2, height: r * 2)).fill()
        }
    }
}

/// A countdown ring (`meter` with `style: "ring"`): the arc runs from twelve o'clock clockwise.
final class TspRingMeterView: NSView {
    var value: CGFloat = 0 { didSet { needsDisplay = true } }
    var diameter: CGFloat = 14 { didSet { invalidateIntrinsicContentSize() } }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: diameter, height: diameter) }

    override func draw(_ dirtyRect: NSRect) {
        let lineWidth: CGFloat = 2
        let rect = NSRect(x: (bounds.width - diameter) / 2, y: (bounds.height - diameter) / 2, width: diameter, height: diameter)
            .insetBy(dx: lineWidth / 2, dy: lineWidth / 2)
        let track = NSBezierPath(ovalIn: rect)
        track.lineWidth = lineWidth
        TspAskStyle.fillStrong.setStroke()
        track.stroke()
        let v = max(0, min(1, value))
        guard v > 0 else { return }
        let center = NSPoint(x: rect.midX, y: rect.midY)
        let arc = NSBezierPath()
        // Flipped view: -90° is twelve o'clock and increasing angles run clockwise.
        arc.appendArc(withCenter: center, radius: rect.width / 2, startAngle: -90, endAngle: -90 + 360 * v, clockwise: false)
        arc.lineWidth = lineWidth
        arc.lineCapStyle = .round
        (v < 0.2 ? TspPalette.warning : TspPalette.muted).setStroke()
        arc.stroke()
    }
}

extension TspSurfaceView {
    /// Routes omp's ask roles to their renderers; nil for every other node.
    func buildAskRole(
        _ node: TspNode,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double
    ) -> NSView? {
        guard let role = node.role else { return nil }
        switch role {
        case "omp.editor.ask":
            return buildAskShell(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
        case "omp.ask.options" where node.kind == "list":
            return buildAskOptions(node, doc: doc, surface: surface, sans: sans)
        case "omp.ask.option", "omp.ask.check", "omp.ask.other", "omp.ask.other.check":
            return node.kind == "item" ? buildAskOption(node, doc: doc, surface: surface, sans: sans) : nil
        case "omp.ask.question" where node.kind == "md":
            let text = (node.props["text"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let label = makeLabel(TspTextFormatter.inlineMarkdown(text, sans: sans, size: 15, weight: .semibold, color: TspPalette.fg))
            return askPadded(label, NSEdgeInsets(top: 2, left: 8, bottom: 2, right: 8))
        case "omp.ask.preview" where node.kind == "md":
            let box = askPadded(buildMarkdown(node, sans: sans), NSEdgeInsets(top: 7, left: 10, bottom: 7, right: 10))
            box.wantsLayer = true
            box.layer?.backgroundColor = TspAskStyle.fill.cgColor
            box.layer?.cornerRadius = 10
            return askPadded(box, NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 8))
        case "omp.ask.answers" where node.kind == "kv":
            return buildAskAnswers(node, sans: sans)
        case "omp.ask.form":
            // In the docked ask the form sits at the question's inset; the inline card pads it already.
            let inShell = node.parentId.flatMap { doc.node($0) }.flatMap { $0.parentId }.flatMap { doc.node($0) }?.role
                == "omp.editor.ask"
            let stack = askChildStack(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs, spacing: inShell ? 14 : 10)
            return inShell ? askPadded(stack, NSEdgeInsets(top: 4, left: 8, bottom: 2, right: 8)) : stack
        case "omp.tool.answer", "omp.tool.answer.off":
            return node.kind == "row" ? buildToolAnswerRow(node, doc: doc, sans: sans) : nil
        case "omp.ask.section" where node.kind == "section":
            return buildAskSection(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
        case "omp.ask.card":
            return buildAskCard(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
        case "omp.ask.open":
            let stack = askChildStack(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs, spacing: 8)
            let face = askPadded(stack, NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12))
            face.wantsLayer = true
            face.layer?.backgroundColor = TspAskStyle.raised.cgColor
            face.layer?.cornerRadius = 10
            face.layer?.borderWidth = 1
            face.layer?.borderColor = TspAskStyle.hairline.cgColor
            return face
        case "omp.ask.fold":
            return buildAskFold(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
        case "omp.ask.pills":
            return buildAskPills(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
        case "omp.ask.fold.well" where node.kind == "text":
            let label = askLabel(node, doc: doc, sans: sans, size: 13, weight: .regular, color: TspPalette.muted, wraps: false)
            let well = askPadded(label, NSEdgeInsets(top: 5, left: 10, bottom: 5, right: 10))
            well.wantsLayer = true
            well.layer?.backgroundColor = TspAskStyle.fill.cgColor
            well.layer?.cornerRadius = 8
            return well
        case "omp.ask.card.body":
            if askVisibleChildren(node, doc: doc).contains(where: { $0.role == "omp.swipe.deck" }) {
                return buildSwipeCardBody(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
            }
            return nil
        case "omp.swipe.deck":
            return buildSwipeDeck(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
        case "omp.swipe.done.keys":
            return askEmpty()
        case "omp.swipe.pips":
            return buildSwipePips(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
        case "omp.swipe.buttons":
            return buildSwipeChoices(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
        case "omp.swipe.stamp":
            return askEmpty()
        default:
            guard node.kind == "text", let style = askTextStyle(role) else { return nil }
            let label = askLabel(node, doc: doc, sans: sans, size: style.size, weight: style.weight, color: style.color, wraps: style.wraps)
            if role == "omp.ask.notice" {
                return askPadded(label, NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 8))
            }
            if role == "omp.ask.fold.mark" {
                label.alignment = .center
                label.widthAnchor.constraint(equalToConstant: 14).isActive = true
                label.setContentCompressionResistancePriority(.required, for: .horizontal)
            }
            return label
        }
    }

    private func askTextStyle(_ role: String) -> (size: CGFloat, weight: NSFont.Weight, color: NSColor, wraps: Bool)? {
        switch role {
        case "omp.ask.card.tag": return (11.5, .semibold, TspPalette.fg, false)
        case "omp.ask.card.progress": return (11.5, .regular, TspPalette.muted, false)
        case "omp.ask.legend": return (14, .semibold, TspPalette.fg, true)
        case "omp.ask.fold.question": return (13.5, .medium, TspAskStyle.secondaryText, true)
        case "omp.ask.fold.mark": return (12, .semibold, TspPalette.muted, false)
        case "omp.ask.fold.answer": return (13, .regular, TspPalette.fg, true)
        case "omp.ask.fold.note": return (12.5, .regular, TspPalette.muted, true)
        case "omp.ask.text": return (12.5, .regular, TspAskStyle.secondaryText, true)
        case "omp.ask.heading": return (13.5, .semibold, TspPalette.fg, true)
        case "omp.ask.label": return (13, .medium, TspPalette.fg, true)
        case "omp.ask.error": return (13, .regular, TspPalette.error, true)
        case "omp.ask.notice": return (12.5, .regular, TspPalette.muted, true)
        case "omp.ask.summary": return (12.5, .regular, TspPalette.fg, false)
        case "omp.ask.skip": return (12.5, .medium, TspPalette.fg, true)
        case "omp.swipe.title": return (13.5, .bold, TspPalette.fg, true)
        case "omp.swipe.done.title": return (13, .regular, TspPalette.fg, true)
        case "omp.swipe.done.tally": return (12.5, .medium, TspPalette.fg, true)
        default: return nil
        }
    }

    // MARK: Active ask & cancel

    /// Returns the active visible inline prompt container (`omp.editor.ask`, `omp.ask.card`, or
    /// `omp.overlay.*` mounted in `dock` / `main`), if any.
    func activeAskNode(in doc: TspDocument) -> TspNode? {
        guard !doc.askCardNodeIds.isEmpty else { return nil }
        func lastMatch(under root: TspNode, matching pred: (TspNode) -> Bool) -> TspNode? {
            var match: TspNode?
            var stack = [root]
            while let current = stack.popLast() {
                if current.isHidden { continue }
                if pred(current) {
                    match = current
                    continue
                }
                for cid in current.children {
                    if let child = doc.node(cid) {
                        stack.append(child)
                    }
                }
            }
            return match
        }
        if let dock = doc.dockNode,
           let found = lastMatch(under: dock, matching: { TspDocument.isInlinePromptRole($0.role) }) {
            return found
        }
        if let main = doc.mainNode,
           let found = lastMatch(under: main, matching: { TspDocument.isInlinePromptRole($0.role) }) {
            return found
        }
        return nil
    }

    /// True when `node` is an inline prompt container or sits inside one.
    func isInsideAsk(_ node: TspNode, in doc: TspDocument) -> Bool {
        var cursor: TspNode? = node
        while let current = cursor {
            if TspDocument.isInlinePromptRole(current.role) {
                return true
            }
            cursor = current.parentId.flatMap { doc.node($0) }
        }
        return false
    }

    /// True when `node` is the normal dock composer editor while an ask question is active.
    func isDockComposerDisabledForAsk(_ node: TspNode, in doc: TspDocument) -> Bool {
        activeAskNode(in: doc) != nil
            && doc.isDescendant(node.id, of: "dock")
            && !isInsideAsk(node, in: doc)
    }

    /// Cancels the active ask: invokes an explicit cancel button if present, else sends Escape to the PTY.
    func cancelActiveAsk(surface: TspSurface, doc: TspDocument) {
        if let askNode = activeAskNode(in: doc),
           let cancelButton = findDescendant(in: doc, root: askNode, matching: {
               !$0.isHidden && ($0.id.hasSuffix("/cancel") || $0.props["actions"]?["click"]?.stringValue == "cancel")
           }) {
            let rawAction = cancelButton.props["actions"]?["click"]?.stringValue ?? "cancel"
            session.sendAction(surfaceId: surface.id, nodeId: cancelButton.id, rawAction: rawAction)
            return
        }
        session.sendRawPty(Data([0x1B]))
    }

    /// Compact clickable `esc Cancel` hint for aborting an active ask.
    func makeAskEscCancelHint(surface: TspSurface, doc: TspDocument, sans: Bool) -> NSView {
        let box = TspInteractiveBox()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.identifier = NSUserInterfaceItemIdentifier("tsp:ask.esc.cancel")
        box.onFocusTerminal = { [weak self] in self?.onRequestTerminalFirstResponder?() }
        box.onClick = { [weak self] _ in
            guard let self else { return }
            self.cancelActiveAsk(surface: surface, doc: doc)
        }

        let row = NSStackView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 4
        row.setHuggingPriority(.required, for: .horizontal)

        let escField = makeLabel(NSAttributedString(string: "esc", attributes: [
            .font: TspPalette.monoFont(size: 10, weight: .medium),
            .foregroundColor: TspPalette.muted,
        ]), selectable: false, wraps: false)
        escField.setContentCompressionResistancePriority(.required, for: .horizontal)
        let escCap = askPadded(TspLabelAlignment.inkCenteredWrapper(for: escField), NSEdgeInsets(top: 1, left: 5, bottom: 1, right: 5))
        escCap.wantsLayer = true
        escCap.layer?.backgroundColor = TspAskStyle.fill.cgColor
        escCap.layer?.cornerRadius = 4
        escCap.setContentHuggingPriority(.required, for: .horizontal)
        escCap.setContentCompressionResistancePriority(.required, for: .horizontal)

        let cancelField = makeLabel(NSAttributedString(string: "Cancel", attributes: [
            .font: TspPalette.bodyFont(sans: sans, size: 11, weight: .regular),
            .foregroundColor: TspPalette.muted,
        ]), selectable: false, wraps: false)
        cancelField.setContentCompressionResistancePriority(.required, for: .horizontal)
        let cancelWrap = TspLabelAlignment.inkCenteredWrapper(for: cancelField)
        cancelWrap.setContentHuggingPriority(.required, for: .horizontal)
        cancelWrap.setContentCompressionResistancePriority(.required, for: .horizontal)

        row.addArrangedSubview(escCap)
        row.addArrangedSubview(cancelWrap)
        box.addSubview(row)
        box.setContentHuggingPriority(.required, for: .horizontal)
        box.setContentCompressionResistancePriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            row.topAnchor.constraint(equalTo: box.topAnchor),
            row.bottomAnchor.constraint(equalTo: box.bottomAnchor),
        ])
        return box
    }

    // MARK: Text

    /// A text node's spans at the ask's type: `size`/`weight` for plain runs (code and strong runs keep
    /// their faces). A list item under `omp.ask.bullets` hangs its wrapped lines under its text.
    func askLabel(
        _ node: TspNode,
        doc: TspDocument,
        sans: Bool,
        size: CGFloat,
        weight: NSFont.Weight,
        color: NSColor,
        wraps: Bool
    ) -> NSTextField {
        let spans = node.props["spans"]?.arrayValue
            ?? [.object(["t": .string(node.props["text"]?.stringValue ?? "")])]
        let base = TspTextFormatter.attributedString(forSpans: spans, sans: sans, baseSize: size, baseColor: color)
        let attr = askReweighted(base, sans: sans, size: size, weight: weight)
        let parentRole = node.parentId.flatMap { doc.node($0) }?.role
        if parentRole == "omp.ask.bullets",
           let marker = spans.first?["t"]?.stringValue, spans.count > 1,
           marker.trimmingCharacters(in: .whitespaces).count == 1 {
            let markerLen = (marker as NSString).length
            let indent = attr.attributedSubstring(from: NSRange(location: 0, length: min(markerLen, attr.length))).size().width
            let para = NSMutableParagraphStyle()
            para.headIndent = ceil(indent)
            para.lineSpacing = 2
            attr.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: attr.length))
        }
        return makeLabel(attr, selectable: wraps, wraps: wraps)
    }

    private func askReweighted(_ attr: NSAttributedString, sans: Bool, size: CGFloat, weight: NSFont.Weight) -> NSMutableAttributedString {
        let out = NSMutableAttributedString(attributedString: attr)
        out.enumerateAttribute(.font, in: NSRange(location: 0, length: out.length)) { value, range, _ in
            guard let font = value as? NSFont, !font.isFixedPitch else { return }
            let traits = font.fontDescriptor.object(forKey: .traits) as? [NSFontDescriptor.TraitKey: Any]
            let fontWeight = (traits?[.weight] as? CGFloat) ?? 0
            guard fontWeight < NSFont.Weight.semibold.rawValue - 0.01 else { return }
            var replacement = TspPalette.bodyFont(sans: sans, size: size, weight: weight)
            if NSFontManager.shared.traits(of: font).contains(.italicFontMask) {
                replacement = NSFontManager.shared.convert(replacement, toHaveTrait: .italicFontMask)
            }
            out.addAttribute(.font, value: replacement, range: range)
        }
        return out
    }

    // MARK: Layout helpers

    func askPadded(_ content: NSView, _ insets: NSEdgeInsets) -> NSView {
        let box = FlippedView()
        box.translatesAutoresizingMaskIntoConstraints = false
        content.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: insets.left),
            content.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -insets.right),
            content.topAnchor.constraint(equalTo: box.topAnchor, constant: insets.top),
            content.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -insets.bottom),
        ])
        return box
    }

    /// Holds `content` at its own width on the leading edge.
    private func askLeading(_ content: NSView) -> NSView {
        let box = FlippedView()
        box.translatesAutoresizingMaskIntoConstraints = false
        content.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            content.trailingAnchor.constraint(lessThanOrEqualTo: box.trailingAnchor),
            content.topAnchor.constraint(equalTo: box.topAnchor),
            content.bottomAnchor.constraint(equalTo: box.bottomAnchor),
        ])
        return box
    }

    private func askEmpty() -> NSView {
        let v = NSView()
        v.translatesAutoresizingMaskIntoConstraints = false
        v.heightAnchor.constraint(equalToConstant: 0).isActive = true
        return v
    }

    private func askHairline() -> NSView {
        let line = NSView()
        line.translatesAutoresizingMaskIntoConstraints = false
        line.wantsLayer = true
        line.layer?.backgroundColor = TspAskStyle.hairline.cgColor
        line.heightAnchor.constraint(equalToConstant: 1).isActive = true
        return line
    }

    private func askVerticalStack(spacing: CGFloat) -> NSStackView {
        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = spacing
        stack.setClippingResistancePriority(.init(1), for: .horizontal)
        stack.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        stack.setHuggingPriority(.required, for: .vertical)
        return stack
    }

    private func askAppend(_ view: NSView, node: TspNode, to stack: NSStackView) {
        stack.addArrangedSubview(view)
        pinVerticalChildWidth(view, node: node, to: stack)
    }

    private func askVisibleChildren(_ node: TspNode, doc: TspDocument) -> [TspNode] {
        node.children.compactMap { doc.node($0) }.filter { hasVisibleContent($0, in: doc) }
    }

    private func askChildStack(
        _ node: TspNode,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double,
        spacing: CGFloat,
        skip: Set<String> = []
    ) -> NSStackView {
        let stack = askVerticalStack(spacing: spacing)
        for child in askVisibleChildren(node, doc: doc) where !skip.contains(child.id) {
            askAppend(buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs), node: child, to: stack)
        }
        return stack
    }

    // MARK: Docked ask

    /// omp's questions in the composer's place: the question tabs on top, the question, preview,
    /// options and Review answers in a region that scrolls inside the dock's cap, and the actions
    /// as a footer under a hairline. The tabs and actions never leave the ask.
    func buildAskShell(
        _ node: TspNode,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double
    ) -> NSView {
        let children = askVisibleChildren(node, doc: doc)
        let head = children.first { $0.role == "omp.ask.head" }
        let footer = children.last.flatMap { $0.role == "omp.actions" ? $0 : nil }
        let middle = children.filter { $0.id != head?.id && $0.id != footer?.id }

        let shell = askVerticalStack(spacing: 7)
        shell.edgeInsets = NSEdgeInsets(top: 6, left: 0, bottom: 0, right: 0)
        if let head {
            askAppend(buildAskHead(head, doc: doc, surface: surface, sans: sans, nowMs: nowMs), node: head, to: shell)
        }
        if !middle.isEmpty {
            let content = askVerticalStack(spacing: 7)
            for child in middle {
                askAppend(buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs), node: child, to: content)
            }
            let scroll = askScrollRegion(content, nodeId: node.id)
            shell.addArrangedSubview(scroll)
            scroll.widthAnchor.constraint(equalTo: shell.widthAnchor).isActive = true
        }
        if let footer {
            let line = askHairline()
            shell.addArrangedSubview(line)
            line.widthAnchor.constraint(equalTo: shell.widthAnchor).isActive = true
            let bar = buildView(for: footer, in: doc, surface: surface, sans: sans, nowMs: nowMs)
            let padded = askPadded(bar, NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 4))
            shell.addArrangedSubview(padded)
            padded.widthAnchor.constraint(equalTo: shell.widthAnchor).isActive = true
            if let previous = shell.arrangedSubviews.dropLast(2).last {
                shell.setCustomSpacing(7, after: previous)
            }
            shell.setCustomSpacing(6, after: line)
        }
        return shell
    }

    /// The ask's head line: the question tabs in a strip that scrolls sideways when they outgrow the
    /// line (the active tab brought into view), anything else omp puts there at its own width.
    private func buildAskHead(_ head: TspNode, doc: TspDocument, surface: TspSurface, sans: Bool, nowMs: Double) -> NSView {
        let row = NSStackView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.setHuggingPriority(.required, for: .vertical)
        for child in askVisibleChildren(head, doc: doc) {
            if child.kind == "tabs" {
                let strip = askTabStrip(child, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
                row.addArrangedSubview(strip)
            } else {
                let view = buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs)
                view.setContentHuggingPriority(.defaultHigh, for: .horizontal)
                view.setContentCompressionResistancePriority(.required, for: .horizontal)
                row.addArrangedSubview(view)
            }
        }
        return row
    }

    private func askTabStrip(_ tabs: TspNode, doc: TspDocument, surface: TspSurface, sans: Bool, nowMs: Double) -> NSView {
        let tabsView = buildView(for: tabs, in: doc, surface: surface, sans: sans, nowMs: nowMs)
        tabsView.translatesAutoresizingMaskIntoConstraints = false
        let scroll = NSScrollView()
        scroll.identifier = NSUserInterfaceItemIdentifier(ViewLayoutAudit.horizontalScrollExemptIdentifier)
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasHorizontalScroller = false
        scroll.hasVerticalScroller = false
        scroll.verticalScrollElasticity = .none
        scroll.documentView = tabsView
        let clip = scroll.contentView
        let hug = scroll.widthAnchor.constraint(equalTo: tabsView.widthAnchor)
        hug.priority = .init(260)
        NSLayoutConstraint.activate([
            tabsView.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            tabsView.topAnchor.constraint(equalTo: clip.topAnchor),
            tabsView.heightAnchor.constraint(equalTo: clip.heightAnchor),
            scroll.heightAnchor.constraint(equalToConstant: 26),
            scroll.widthAnchor.constraint(lessThanOrEqualTo: tabsView.widthAnchor),
            hug,
        ])
        scroll.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        scroll.setContentHuggingPriority(.init(260), for: .horizontal)

        let items = tabs.props["items"]?.arrayValue ?? []
        let active = tabs.props["active"] ?? tabs.props["selected"]
        var activeIndex: Int?
        for (idx, item) in items.enumerated() where (item["id"] ?? item["value"] ?? .number(Double(idx))) == active {
            activeIndex = idx
            break
        }
        if let activeIndex, let stack = tabsView as? NSStackView ?? tabsView.subviews.first as? NSStackView {
            DispatchQueue.main.async { [weak stack] in
                guard let stack, stack.window != nil, stack.arrangedSubviews.indices.contains(activeIndex) else { return }
                stack.superview?.superview?.layoutSubtreeIfNeeded()
                let pill = stack.arrangedSubviews[activeIndex]
                pill.scrollToVisible(pill.bounds.insetBy(dx: -48, dy: 0))
            }
        }
        return scroll
    }

    /// A vertical scroller that is as tall as `content` until the dock's height cap squeezes it;
    /// it keeps its offset across dock rebuilds and brings the highlighted option into view when the
    /// highlight moves.
    private func askScrollRegion(_ content: NSView, nodeId: String) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        let documentView = FlippedView()
        documentView.translatesAutoresizingMaskIntoConstraints = false
        documentView.addSubview(content)
        scroll.documentView = documentView
        let clip = scroll.contentView
        // Below the dock's max-height (745) so the cap squeezes this region first, above the floor.
        let fitHeight = scroll.heightAnchor.constraint(equalTo: documentView.heightAnchor)
        fitHeight.priority = .init(740)
        let minVisible = scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 64)
        minVisible.priority = .init(745)
        NSLayoutConstraint.activate([
            documentView.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            documentView.topAnchor.constraint(equalTo: clip.topAnchor),
            documentView.widthAnchor.constraint(equalTo: clip.widthAnchor),
            content.leadingAnchor.constraint(equalTo: documentView.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: documentView.trailingAnchor),
            content.topAnchor.constraint(equalTo: documentView.topAnchor),
            content.bottomAnchor.constraint(equalTo: documentView.bottomAnchor),
            scroll.heightAnchor.constraint(lessThanOrEqualTo: documentView.heightAnchor),
            fitHeight,
            minVisible,
        ])

        let restoreY = askScrollNodeId == nodeId ? askScrollOffsetY : 0
        let highlightMoved = askHighlightId != askLastRevealedHighlightId
        askScrollView = scroll
        askScrollNodeId = nodeId
        DispatchQueue.main.async { [weak self, weak scroll] in
            guard let self, let scroll, scroll.window != nil else { return }
            scroll.layoutSubtreeIfNeeded()
            let clip = scroll.contentView
            let maxY = max(0, (scroll.documentView?.frame.height ?? 0) - clip.bounds.height)
            clip.scroll(to: NSPoint(x: 0, y: min(max(0, restoreY), maxY)))
            scroll.reflectScrolledClipView(clip)
            if highlightMoved, let highlighted = self.askHighlightView, highlighted.isDescendant(of: scroll) {
                highlighted.scrollToVisible(highlighted.bounds.insetBy(dx: 0, dy: -8))
            }
            self.askLastRevealedHighlightId = self.askHighlightId
        }
        return scroll
    }

    /// Called before the dock is torn down: the next ask shell resumes at this offset.
    func captureAskScrollOffset() {
        if let scroll = askScrollView {
            askScrollOffsetY = scroll.contentView.bounds.origin.y
        }
        askScrollView = nil
        askHighlightView = nil
        askHighlightId = nil
    }

    // MARK: Options

    func buildAskOptions(_ node: TspNode, doc: TspDocument, surface: TspSurface, sans: Bool) -> NSView {
        let stack = askVerticalStack(spacing: 2)
        for child in node.children.compactMap({ doc.node($0) }) where !child.isHidden {
            let view = buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: 0)
            stack.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        return stack
    }

    /// One answer: its radio or check (filled once chosen, `tone` accent/success), the label with an
    /// optional tag (`value`, e.g. "Recommended") and the detail under it. The highlight (the list's
    /// `selected`) is a neutral fill with an edge, never a choice. Clicks select, double clicks activate.
    func buildAskOption(_ node: TspNode, doc: TspDocument, surface: TspSurface, sans: Bool) -> NSView {
        let parent = node.parentId.flatMap { doc.node($0) }
        let role = node.role ?? ""
        let isCheck = role == "omp.ask.check" || role == "omp.ask.other.check"
        let isOther = role.hasPrefix("omp.ask.other")
        let tone = node.props["tone"]?.stringValue
        let isChosen = tone == "accent" || tone == "success"
        let isHighlighted = parent?.props["selected"] == .string(node.id) || node.props["selected"]?.boolValue == true
        let isDisabled = node.props["disabled"]?.boolValue == true

        let box = TspInteractiveBox()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.wantsLayer = true
        box.layer?.cornerRadius = 10
        box.layer?.backgroundColor = (isHighlighted ? TspAskStyle.fill : .clear).cgColor
        box.alphaValue = isDisabled ? 0.45 : 1
        box.onFocusTerminal = { [weak self] in self?.onRequestTerminalFirstResponder?() }
        let listId = parent?.kind == "list" ? parent!.id : node.id
        let item = TspValue.string(node.id)
        if !isDisabled && node.props["actions"]?["click"] == nil {
            box.onClick = { [weak self] _ in
                self?.session.sendSelect(surfaceId: surface.id, nodeId: listId, item: item)
            }
        }
        if !isDisabled && node.props["actions"]?["dblclick"] == nil {
            box.onDoubleClick = { [weak self] _ in
                self?.session.sendActivate(surfaceId: surface.id, nodeId: listId, item: item)
            }
        }
        if isHighlighted && isBuildingDock {
            askHighlightView = box
            askHighlightId = node.id
        }

        let mark = TspAskMarkView()
        mark.translatesAutoresizingMaskIntoConstraints = false
        mark.isCheck = isCheck
        mark.isChosen = isChosen
        box.addSubview(mark)

        let labelColor = isOther && !isChosen ? TspAskStyle.secondaryText : TspPalette.fg
        let labelSpans = node.props["label"]?.arrayValue
            ?? [.object(["t": .string(node.props["label"]?.stringValue ?? node.props["text"]?.stringValue ?? "")])]
        let labelAttr = askReweighted(
            TspTextFormatter.attributedString(forSpans: labelSpans, sans: sans, baseSize: 14, baseColor: labelColor),
            sans: sans, size: 14, weight: .medium
        )
        let label = makeLabel(labelAttr, selectable: false, wraps: true)
        box.addSubview(label)

        var tagView: NSView?
        if let tagSpans = node.props["value"]?.arrayValue, !tagSpans.isEmpty {
            let tagAttr = askReweighted(
                TspTextFormatter.attributedString(forSpans: tagSpans, sans: sans, baseSize: 12, baseColor: TspPalette.fg),
                sans: sans, size: 12, weight: .medium
            )
            let tagLabel = makeLabel(tagAttr, selectable: false, wraps: false)
            tagLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
            let tag = askPadded(tagLabel, NSEdgeInsets(top: 2, left: 8, bottom: 2, right: 8))
            tag.wantsLayer = true
            tag.layer?.backgroundColor = TspAskStyle.fillStrong.cgColor
            tag.layer?.cornerRadius = 9
            tag.setContentHuggingPriority(.required, for: .horizontal)
            tag.setContentCompressionResistancePriority(.required, for: .horizontal)
            box.addSubview(tag)
            tagView = tag
        }

        var detailLabel: NSTextField?
        let detailSpans = node.props["detail"]?.arrayValue
            ?? node.props["detail"]?.stringValue.map { [.object(["t": .string($0)])] }
        if let detailSpans, !detailSpans.isEmpty {
            let detailColor = isOther && isChosen ? TspPalette.fg : TspPalette.muted
            let attr = askReweighted(
                TspTextFormatter.attributedString(forSpans: detailSpans, sans: sans, baseSize: 13, baseColor: detailColor),
                sans: sans, size: 13, weight: .regular
            )
            let detail = makeLabel(attr, selectable: false, wraps: true)
            box.addSubview(detail)
            detailLabel = detail
        }

        var constraints: [NSLayoutConstraint] = [
            mark.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 10),
            mark.topAnchor.constraint(equalTo: box.topAnchor, constant: 8),
            mark.widthAnchor.constraint(equalToConstant: 16),
            mark.heightAnchor.constraint(equalToConstant: 16),
            label.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 32),
            label.topAnchor.constraint(equalTo: box.topAnchor, constant: 6),
            box.heightAnchor.constraint(greaterThanOrEqualToConstant: 32),
        ]
        if let tagView {
            constraints += [
                tagView.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -10),
                tagView.centerYAnchor.constraint(equalTo: mark.centerYAnchor),
                label.trailingAnchor.constraint(lessThanOrEqualTo: tagView.leadingAnchor, constant: -10),
            ]
        } else {
            constraints.append(label.trailingAnchor.constraint(lessThanOrEqualTo: box.trailingAnchor, constant: -10))
        }
        let visibleChildren = askVisibleChildren(node, doc: doc)
        let contentAboveChildren: NSView
        if let detailLabel {
            constraints += [
                detailLabel.leadingAnchor.constraint(equalTo: label.leadingAnchor),
                detailLabel.trailingAnchor.constraint(lessThanOrEqualTo: box.trailingAnchor, constant: -10),
                detailLabel.topAnchor.constraint(equalTo: label.bottomAnchor, constant: 1),
            ]
            contentAboveChildren = detailLabel
        } else {
            contentAboveChildren = label
        }
        if !visibleChildren.isEmpty {
            let childStack = askVerticalStack(spacing: 6)
            for child in visibleChildren {
                askAppend(buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: 0), node: child, to: childStack)
            }
            box.addSubview(childStack)
            constraints += [
                childStack.leadingAnchor.constraint(equalTo: label.leadingAnchor),
                childStack.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -10),
                childStack.topAnchor.constraint(equalTo: contentAboveChildren.bottomAnchor, constant: 6),
                childStack.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -8),
            ]
        } else {
            constraints.append(contentAboveChildren.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -6))
        }
        if isHighlighted {
            let edge = NSView()
            edge.translatesAutoresizingMaskIntoConstraints = false
            edge.wantsLayer = true
            edge.layer?.backgroundColor = TspPalette.fg.withAlphaComponent(0.85).cgColor
            edge.layer?.cornerRadius = 1
            box.addSubview(edge)
            constraints += [
                edge.leadingAnchor.constraint(equalTo: box.leadingAnchor),
                edge.widthAnchor.constraint(equalToConstant: 2),
                edge.topAnchor.constraint(equalTo: box.topAnchor, constant: 8),
                edge.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -8),
            ]
        }
        NSLayoutConstraint.activate(constraints)
        return box
    }

    /// An answered ask in the transcript: the chosen option checked in success, the others quiet.
    private func buildToolAnswerRow(_ node: TspNode, doc: TspDocument, sans: Bool) -> NSView {
        let chosen = node.role == "omp.tool.answer"
        let parts = node.children.compactMap { doc.node($0) }.filter { !$0.isHidden }
        let row = NSStackView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .horizontal
        row.alignment = .firstBaseline
        row.spacing = 6
        for (index, part) in parts.enumerated() {
            let isMark = index == 0 && parts.count > 1
            let color = isMark ? (chosen ? TspPalette.success : TspPalette.dim) : (chosen ? TspPalette.fg : TspPalette.dim)
            let label = askLabel(part, doc: doc, sans: sans, size: 13, weight: isMark ? .semibold : .regular, color: color, wraps: false)
            if isMark {
                label.alignment = .center
                label.widthAnchor.constraint(equalToConstant: 14).isActive = true
                label.setContentCompressionResistancePriority(.required, for: .horizontal)
            }
            row.addArrangedSubview(label)
        }
        return row
    }

    // MARK: Review answers, form sections

    /// Review: one hairline-ruled row per question, its answer under its name.
    func buildAskAnswers(_ node: TspNode, sans: Bool) -> NSView {
        let stack = askVerticalStack(spacing: 0)
        let entries = node.props["items"]?.arrayValue ?? node.props["entries"]?.arrayValue ?? []
        for (index, entry) in entries.enumerated() {
            func spans(_ keys: [String]) -> [TspValue] {
                for key in keys {
                    if let arr = entry[key]?.arrayValue { return arr }
                    if let s = entry[key]?.stringValue { return [.object(["t": .string(s)])] }
                }
                return []
            }
            let key = makeLabel(askReweighted(
                TspTextFormatter.attributedString(forSpans: spans(["k", "key"]), sans: sans, baseSize: 13, baseColor: TspPalette.muted),
                sans: sans, size: 13, weight: .regular
            ), selectable: true, wraps: true)
            let value = makeLabel(askReweighted(
                TspTextFormatter.attributedString(forSpans: spans(["v", "value"]), sans: sans, baseSize: 14, baseColor: TspPalette.fg),
                sans: sans, size: 14, weight: .medium
            ), selectable: true, wraps: true)
            let pair = askVerticalStack(spacing: 2)
            pair.addArrangedSubview(key)
            pair.addArrangedSubview(value)
            let row = askPadded(pair, NSEdgeInsets(top: 6, left: 10, bottom: 7, right: 10))
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            if index < entries.count - 1 {
                let line = askHairline()
                stack.addArrangedSubview(line)
                line.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -20).isActive = true
            }
        }
        return askPadded(stack, NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0))
    }

    /// A form fieldset: its legend as the title (the question's type), no disclosure, its fields under it.
    func buildAskSection(_ node: TspNode, doc: TspDocument, surface: TspSurface, sans: Bool, nowMs: Double) -> NSView {
        let headNode = sectionHeadNode(node, in: doc)
        let stack = askVerticalStack(spacing: 10)
        if let headSpans = node.props["head"]?.arrayValue {
            let attr = askReweighted(
                TspTextFormatter.attributedString(forSpans: headSpans, sans: sans, baseSize: 15, baseColor: TspPalette.fg),
                sans: sans, size: 15, weight: .semibold
            )
            stack.addArrangedSubview(makeLabel(attr))
        } else if let headNode, hasVisibleContent(headNode, in: doc) {
            askAppend(buildView(for: headNode, in: doc, surface: surface, sans: sans, nowMs: nowMs), node: headNode, to: stack)
        } else if let title = node.props["title"]?.stringValue ?? node.props["head"]?.stringValue, !title.isEmpty {
            stack.addArrangedSubview(makeLabel(NSAttributedString(string: title, attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 15, weight: .semibold),
                .foregroundColor: TspPalette.fg,
            ])))
        }
        for child in askVisibleChildren(node, doc: doc) where child.id != headNode?.id {
            askAppend(buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs), node: child, to: stack)
        }
        return stack
    }

    // MARK: Inline ask card

    private func hasAskShellAncestor(_ node: TspNode, in doc: TspDocument) -> Bool {
        var cursor = node.parentId.flatMap { doc.node($0) }
        while let current = cursor {
            if current.role == "omp.editor.ask" { return true }
            cursor = current.parentId.flatMap { doc.node($0) }
        }
        return false
    }

    /// omp's questions at the transcript's end: a washed card, `ask` and the progress heading it, the
    /// open question on a raised face, the others folded, Cancel/Submit under a full-bleed hairline.
    func buildAskCard(_ node: TspNode, doc: TspDocument, surface: TspSurface, sans: Bool, nowMs: Double) -> NSView {
        let children = askVisibleChildren(node, doc: doc)
        let footer = children.last.flatMap { $0.role == "omp.actions" ? $0 : nil }
        let scrollMiddleInDock = isBuildingDock && !hasAskShellAncestor(node, in: doc)
        let content = askVerticalStack(spacing: 7)
        let middleStack = scrollMiddleInDock ? askVerticalStack(spacing: 7) : nil
        for child in children where child.id != footer?.id {
            let built = buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs)
            if child.role == "omp.ask.card.head" {
                let headRow = NSStackView()
                headRow.translatesAutoresizingMaskIntoConstraints = false
                headRow.orientation = .horizontal
                headRow.alignment = .centerY
                headRow.spacing = 8
                headRow.setHuggingPriority(.required, for: .vertical)
                let spacer = NSView()
                spacer.translatesAutoresizingMaskIntoConstraints = false
                spacer.setContentHuggingPriority(.init(1), for: .horizontal)
                spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
                let escHint = makeAskEscCancelHint(surface: surface, doc: doc, sans: sans)
                headRow.addArrangedSubview(built)
                headRow.addArrangedSubview(spacer)
                headRow.addArrangedSubview(escHint)
                content.addArrangedSubview(headRow)
                headRow.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
            } else {
                askAppend(built, node: child, to: middleStack ?? content)
            }
        }
        if let middleStack, !middleStack.arrangedSubviews.isEmpty {
            let scroll = askScrollRegion(middleStack, nodeId: node.id)
            content.addArrangedSubview(scroll)
            scroll.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
        }
        let column = askVerticalStack(spacing: 0)
        let body = askPadded(content, NSEdgeInsets(top: 7, left: 10, bottom: footer == nil ? 8 : 7, right: 10))
        column.addArrangedSubview(body)
        body.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
        if let footer {
            let line = askHairline()
            column.addArrangedSubview(line)
            line.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
            let bar = askPadded(
                buildView(for: footer, in: doc, surface: surface, sans: sans, nowMs: nowMs),
                NSEdgeInsets(top: 6, left: 10, bottom: 7, right: 10)
            )
            column.addArrangedSubview(bar)
            bar.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
        }
        let card = askPadded(column, NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0))
        card.wantsLayer = true
        card.layer?.cornerRadius = 10
        card.layer?.backgroundColor = NSColor(white: 1, alpha: 0.03).cgColor
        card.layer?.borderWidth = 1
        card.layer?.borderColor = NSColor(white: 1, alpha: 0.12).cgColor
        return card
    }

    /// A folded question: its mark and question on one line, its answer or pills indented under the
    /// question; the whole row is the click target (`actions.click`, attached by `buildView`).
    func buildAskFold(_ node: TspNode, doc: TspDocument, surface: TspSurface, sans: Bool, nowMs: Double) -> NSView {
        let stack = askVerticalStack(spacing: 4)
        for child in askVisibleChildren(node, doc: doc) {
            let view = buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs)
            if child.role == "omp.ask.fold.head" {
                askAppend(view, node: child, to: stack)
            } else {
                let indented = askPadded(view, NSEdgeInsets(top: 0, left: 22, bottom: 0, right: 0))
                stack.addArrangedSubview(indented)
                indented.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            }
        }
        return askPadded(stack, NSEdgeInsets(top: 4, left: 0, bottom: 4, right: 0))
    }

    /// A folded question's answers as a joined track: words on one fill, the chosen one on a plate.
    func buildAskPills(_ node: TspNode, doc: TspDocument, surface: TspSurface, sans: Bool, nowMs: Double) -> NSView {
        let row = NSStackView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 0
        row.edgeInsets = NSEdgeInsets(top: 2, left: 2, bottom: 2, right: 2)
        row.setClippingResistancePriority(.init(1), for: .horizontal)
        for child in askVisibleChildren(node, doc: doc) {
            let view = buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs)
            view.setContentCompressionResistancePriority(.init(200), for: .horizontal)
            row.addArrangedSubview(view)
        }
        row.wantsLayer = true
        row.layer?.backgroundColor = TspAskStyle.fill.cgColor
        row.layer?.cornerRadius = 8
        return askLeading(row)
    }

    // MARK: Swipe deck

    enum SwipeActionKind {
        case yes, no, skip, note, undo

        init?(node: TspNode) {
            for (suffix, kind): (String, SwipeActionKind) in [
                ("yes", .yes), ("no", .no), ("skip", .skip), ("note", .note), ("undo", .undo),
            ] {
                if node.id.hasSuffix("/\(suffix)") || node.id.hasSuffix(".\(suffix)") {
                    self = kind
                    return
                }
            }
            return nil
        }

        var isPrimary: Bool { self == .yes || self == .no }
    }

    private func isSwipeNodeDisabled(_ node: TspNode) -> Bool {
        let disabled = node.props["disabled"]
        return disabled?.boolValue == true || disabled?.stringValue != nil
    }

    /// True when `node` is a progress-pip container (`omp.swipe.pips` directly, or omp's unroled
    /// `col { row { text(role: "omp.swipe.pips")... } }` wrapper).
    private func isSwipePipsContainer(_ node: TspNode, in doc: TspDocument) -> Bool {
        if node.role == "omp.swipe.pips" { return true }
        if node.kind == "row" {
            let kids = askVisibleChildren(node, doc: doc)
            return !kids.isEmpty && kids.allSatisfy { $0.role == "omp.swipe.pips" }
        }
        if node.kind == "col" {
            let kids = askVisibleChildren(node, doc: doc)
            return kids.count == 1 && isSwipePipsContainer(kids[0], in: doc)
        }
        return false
    }

    private func swipePipNodes(in node: TspNode, doc: TspDocument) -> [TspNode] {
        if node.kind == "text" && node.role == "omp.swipe.pips" { return [node] }
        if node.kind == "col" {
            let kids = askVisibleChildren(node, doc: doc)
            if kids.count == 1 { return swipePipNodes(in: kids[0], doc: doc) }
        }
        return askVisibleChildren(node, doc: doc)
    }

    /// The `<booldeck>` body: title (`omp.ask.intro`), then the current question right below it
    /// (or the plain done summary with a top margin), then the answer controls, then the progress
    /// dots grouped on the left after the answers.
    private func buildSwipeCardBody(_ node: TspNode, doc: TspDocument, surface: TspSurface, sans: Bool, nowMs: Double) -> NSView {
        let children = askVisibleChildren(node, doc: doc)
        let pipsNodes = children.filter { isSwipePipsContainer($0, in: doc) }
        let nonPips = children.filter { !isSwipePipsContainer($0, in: doc) }

        var ordered: [TspNode] = []
        var insertedPips = false
        for child in nonPips {
            ordered.append(child)
            if child.role == "omp.swipe.buttons" && !insertedPips {
                ordered.append(contentsOf: pipsNodes)
                insertedPips = true
            }
        }
        if !insertedPips {
            ordered.append(contentsOf: pipsNodes)
        }

        let isDone = nonPips.first(where: { $0.role == "omp.swipe.deck" })
            .map { deck in askVisibleChildren(deck, doc: doc).contains { $0.role == "omp.swipe.done" } } ?? false

        let stack = askVerticalStack(spacing: 8)
        for child in ordered {
            let view: NSView
            if isSwipePipsContainer(child, in: doc) {
                view = buildSwipePipsRow(child, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
            } else {
                view = buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs)
            }
            askAppend(view, node: child, to: stack)
            if child.role == "omp.ask.intro" {
                stack.setCustomSpacing(isDone ? 10 : 2, after: view)
            } else if child.role == "omp.swipe.buttons" {
                stack.setCustomSpacing(6, after: view)
            }
        }
        return stack
    }

    /// The `<booldeck>` stack: compact, left-aligned question or done summary with no extra bubble;
    /// the card under it, leaving cards and the stamps only matter mid-drag, which cterm leaves to the buttons and keys.
    func buildSwipeDeck(_ node: TspNode, doc: TspDocument, surface: TspSurface, sans: Bool, nowMs: Double) -> NSView {
        let shown = askVisibleChildren(node, doc: doc).filter {
            $0.role == "omp.swipe.card" || $0.role == "omp.swipe.done"
        }
        guard !shown.isEmpty else { return askEmpty() }
        let stack = askVerticalStack(spacing: 6)
        for card in shown {
            let face = card.role == "omp.swipe.card"
                ? buildSwipeCard(card, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
                : buildSwipeDone(card, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
            stack.addArrangedSubview(face)
            face.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        return stack
    }

    private func buildSwipeDone(_ node: TspNode, doc: TspDocument, surface: TspSurface, sans: Bool, nowMs: Double) -> NSView {
        askChildStack(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs, spacing: 4)
    }

    /// One progress pip (`text`) or a container of clickable pips, kept compact and left-aligned so
    /// Auto Layout never stretches the first dot across the row.
    private func buildSwipePips(_ node: TspNode, doc: TspDocument, surface: TspSurface, sans: Bool, nowMs: Double) -> NSView {
        if node.kind == "text" {
            let label = askLabel(node, doc: doc, sans: sans, size: 11, weight: .regular, color: TspPalette.dim, wraps: false)
            label.setContentHuggingPriority(.required, for: .horizontal)
            label.setContentCompressionResistancePriority(.required, for: .horizontal)
            return label
        }
        return buildSwipePipsRow(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
    }

    private func buildSwipePipsRow(_ node: TspNode, doc: TspDocument, surface: TspSurface, sans: Bool, nowMs: Double) -> NSView {
        let pipNodes = swipePipNodes(in: node, doc: doc)
        guard !pipNodes.isEmpty else { return askEmpty() }
        let row = NSStackView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.setHuggingPriority(.required, for: .horizontal)
        for child in pipNodes {
            let view = buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs)
            view.setContentHuggingPriority(.required, for: .horizontal)
            view.setContentCompressionResistancePriority(.required, for: .horizontal)
            row.addArrangedSubview(view)
        }
        return askLeading(row)
    }

    private func buildSwipeCard(_ node: TspNode, doc: TspDocument, surface: TspSurface, sans: Bool, nowMs: Double) -> NSView {
        let column = askVerticalStack(spacing: 6)
        for child in askVisibleChildren(node, doc: doc) where child.role != "omp.swipe.stamp" {
            let view: NSView
            if child.role == "omp.swipe.media" {
                let media = askPadded(
                    askChildStack(child, doc: doc, surface: surface, sans: sans, nowMs: nowMs, spacing: 6),
                    NSEdgeInsets(top: 6, left: 6, bottom: 6, right: 6)
                )
                media.wantsLayer = true
                media.layer?.masksToBounds = true
                media.layer?.cornerRadius = 8
                media.layer?.backgroundColor = NSColor(srgbRed: 0.086, green: 0.09, blue: 0.106, alpha: 1).cgColor
                view = media
            } else if child.role == "omp.swipe.copy" {
                view = askChildStack(child, doc: doc, surface: surface, sans: sans, nowMs: nowMs, spacing: 3)
            } else {
                view = buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs)
            }
            column.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
        }
        return column
    }

    /// The deck's controls: primary verdict options stacked vertically on separate lines (`yes →`
    /// then `no ←`, matching normal ask option lists) above a compact left-aligned strip of secondary
    /// controls (`Back ↓`, `Note ↑`, `Skip s`). On the done screen, only enabled secondary buttons show.
    private func buildSwipeChoices(_ node: TspNode, doc: TspDocument, surface: TspSurface, sans: Bool, nowMs: Double) -> NSView {
        let children = askVisibleChildren(node, doc: doc)
        let primaryOrder: [SwipeActionKind] = [.yes, .no]
        let secondaryOrder: [SwipeActionKind] = [.undo, .note, .skip]

        let primary = primaryOrder.compactMap { kind in
            children.first { SwipeActionKind(node: $0) == kind }
        }
        let knownIds = Set(primary.map(\.id))
        let secondary = secondaryOrder.compactMap { kind in
            children.first { SwipeActionKind(node: $0) == kind }
        } + children.filter { !knownIds.contains($0.id) && SwipeActionKind(node: $0) == nil }

        let allPrimaryDisabled = !primary.isEmpty && primary.allSatisfy(isSwipeNodeDisabled)
        let stack = askVerticalStack(spacing: 6)

        if !primary.isEmpty && !allPrimaryDisabled {
            let options = askVerticalStack(spacing: 4)
            for button in primary {
                let view = buildView(for: button, in: doc, surface: surface, sans: sans, nowMs: nowMs)
                options.addArrangedSubview(view)
                view.widthAnchor.constraint(equalTo: options.widthAnchor).isActive = true
            }
            stack.addArrangedSubview(options)
            options.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }

        let shownSecondary = allPrimaryDisabled
            ? secondary.filter { !isSwipeNodeDisabled($0) }
            : secondary
        if !shownSecondary.isEmpty {
            let row = NSStackView()
            row.translatesAutoresizingMaskIntoConstraints = false
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 6
            row.setHuggingPriority(.required, for: .horizontal)
            for button in shownSecondary {
                let view = buildView(for: button, in: doc, surface: surface, sans: sans, nowMs: nowMs)
                view.setContentHuggingPriority(.required, for: .horizontal)
                view.setContentCompressionResistancePriority(.required, for: .horizontal)
                row.addArrangedSubview(view)
            }
            let leading = askLeading(row)
            stack.addArrangedSubview(leading)
            leading.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }

        return stack
    }

    private func rawSwipeTitleParts(_ node: TspNode) -> (label: String, key: String?)? {
        guard let title = node.props["title"]?.stringValue else { return nil }
        let parts = title.components(separatedBy: "  ")
        let label = parts[0].trimmingCharacters(in: .whitespaces)
        guard !label.isEmpty else { return nil }
        let key = parts.dropFirst().joined(separator: "  ").trimmingCharacters(in: .whitespaces)
        return (label, key.isEmpty ? nil : key)
    }

    /// A deck button's words: omp titles each `<answer>  <key>` with the deck's own yes/no labels
    /// ("Remove  →"); nil off the deck. When `no` is relabeled "Skip", disambiguate the omit button
    /// to "Pass" so the two actions never share an identical label.
    func swipeChoice(_ node: TspNode, doc: TspDocument) -> (label: String, key: String?)? {
        guard let parent = node.parentId.flatMap({ doc.node($0) }),
              parent.role == "omp.swipe.buttons",
              let parsed = rawSwipeTitleParts(node) else { return nil }
        if SwipeActionKind(node: node) == .skip {
            let primaryLabels = parent.children
                .compactMap { doc.node($0) }
                .filter { SwipeActionKind(node: $0)?.isPrimary == true }
                .compactMap { rawSwipeTitleParts($0)?.label.lowercased() }
            if primaryLabels.contains(parsed.label.lowercased()) {
                return ("Pass", parsed.key)
            }
        }
        return parsed
    }

    /// Returns the enclosing `omp.ask.card` or `omp.editor.ask` root for `node`, if any.
    func enclosingAskRoot(for node: TspNode, in doc: TspDocument) -> TspNode? {
        var cursor: TspNode? = node
        while let current = cursor {
            if current.role == "omp.ask.card" || current.role == "omp.editor.ask" {
                return current
            }
            cursor = current.parentId.flatMap { doc.node($0) }
        }
        return nil
    }

    /// True when `node` is the footer Submit button of an ask (`omp.ask.card` or `omp.editor.ask`).
    func isAskSubmitButton(_ node: TspNode, in doc: TspDocument) -> Bool {
        guard node.parentId.flatMap({ doc.node($0) })?.role == "omp.actions",
              enclosingAskRoot(for: node, in: doc) != nil else { return false }
        let clickAction = node.props["actions"]?["click"]?.stringValue
        return node.id.hasSuffix("/submit") || clickAction == "submit"
    }

    enum AskNextTarget {
        case action(nodeId: String, rawAction: String)
        case select(nodeId: String, item: TspValue)
    }

    enum AskSubmitState {
        case submit
        case next(AskNextTarget)
        case disabled
    }

    private enum AskProgressState {
        case ready
        case swipeDeck(isDone: Bool)
        case multiQuestion(allKeys: [String], currentKey: String?, nextTargets: [String: AskNextTarget])
    }

    private static func foldClickTarget(for fold: TspNode, in doc: TspDocument) -> AskNextTarget? {
        if let click = fold.props["actions"]?["click"]?.stringValue, !click.isEmpty {
            return .action(nodeId: fold.id, rawAction: click)
        }
        for cid in fold.children {
            guard let child = doc.node(cid), !child.isHidden else { continue }
            if let click = child.props["actions"]?["click"]?.stringValue, !click.isEmpty {
                return .action(nodeId: child.id, rawAction: click)
            }
        }
        return nil
    }

    private static func askTabIdentifier(_ value: TspValue?) -> String? {
        if let s = value?.stringValue, !s.isEmpty { return s }
        if let n = value?.numberValue { return String(Int(n)) }
        return nil
    }

    private static func parseAskProgress(_ node: TspNode) -> (current: Int, total: Int)? {
        let raw: String
        if let spans = node.props["spans"]?.arrayValue {
            raw = spans.compactMap { $0["t"]?.stringValue }.joined()
        } else {
            raw = node.props["text"]?.stringValue ?? ""
        }
        let pattern = #"(\d+)\s*(?:of|/)\s*(\d+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)),
              let currentRange = Range(match.range(at: 1), in: raw),
              let totalRange = Range(match.range(at: 2), in: raw),
              let current = Int(raw[currentRange]),
              let total = Int(raw[totalRange]),
              total > 0 else {
            return nil
        }
        return (current, total)
    }

    private func askQuestionProgress(for askRoot: TspNode, in doc: TspDocument) -> AskProgressState {
        var hasSwipeDeck = false
        var hasSwipeDone = false
        var questionTabs: TspNode?
        var questionSlots: [TspNode] = []
        var progressNode: TspNode?

        func walk(_ node: TspNode, inSwipeDeck: Bool) {
            if node.isHidden { return }
            let role = node.role
            let nowInSwipeDeck = inSwipeDeck || role == "omp.swipe.deck"
            if role == "omp.swipe.deck" {
                hasSwipeDeck = true
            } else if nowInSwipeDeck && role == "omp.swipe.done" {
                hasSwipeDone = true
            } else if questionTabs == nil && node.kind == "tabs" && role == "omp.ask.questions" {
                questionTabs = node
            } else if role == "omp.ask.open" || role == "omp.ask.fold" {
                questionSlots.append(node)
            } else if progressNode == nil && role == "omp.ask.card.progress" {
                progressNode = node
            }
            for cid in node.children {
                if let child = doc.node(cid) {
                    walk(child, inSwipeDeck: nowInSwipeDeck)
                }
            }
        }
        walk(askRoot, inSwipeDeck: false)

        if hasSwipeDeck {
            return .swipeDeck(isDone: hasSwipeDone)
        }
        if let tabs = questionTabs {
            let items = tabs.props["items"]?.arrayValue ?? []
            var questionIds: [String] = []
            var nextTargets: [String: AskNextTarget] = [:]
            for (idx, item) in items.enumerated() {
                let rawValue = item["id"] ?? item["value"] ?? .number(Double(idx))
                let id = Self.askTabIdentifier(item["id"]) ?? Self.askTabIdentifier(item["value"]) ?? String(idx)
                guard id != "submit" else { continue }
                let key = "tab:\(id)"
                questionIds.append(id)
                nextTargets[key] = .select(nodeId: tabs.id, item: rawValue)
            }
            if questionIds.count > 1 {
                let activeId = Self.askTabIdentifier(tabs.props["active"] ?? tabs.props["selected"])
                let currentKey = activeId.flatMap { questionIds.contains($0) ? "tab:\($0)" : nil }
                return .multiQuestion(allKeys: questionIds.map { "tab:\($0)" }, currentKey: currentKey, nextTargets: nextTargets)
            }
            return .ready
        }
        if questionSlots.count > 1 {
            let allKeys = (0..<questionSlots.count).map { "slot:\($0)" }
            let openIdx = questionSlots.firstIndex { $0.role == "omp.ask.open" }
            var nextTargets: [String: AskNextTarget] = [:]
            for (idx, slot) in questionSlots.enumerated() where slot.role == "omp.ask.fold" {
                if let target = Self.foldClickTarget(for: slot, in: doc) {
                    nextTargets["slot:\(idx)"] = target
                }
            }
            return .multiQuestion(allKeys: allKeys, currentKey: openIdx.map { "slot:\($0)" }, nextTargets: nextTargets)
        }
        if let progressNode, let (current, total) = Self.parseAskProgress(progressNode), total > 1 {
            let allKeys = (1...total).map { "page:\($0)" }
            let currentKey = (1...total).contains(current) ? "page:\(current)" : nil
            return .multiQuestion(allKeys: allKeys, currentKey: currentKey, nextTargets: [:])
        }
        return .ready
    }

    /// Records the currently visible question for each active ask root and prunes finished asks.
    func updateAskVisitedQuestions(in doc: TspDocument) {
        if !askVisitedQuestions.isEmpty {
            let liveIds = doc.askCardNodeIds
            askVisitedQuestions = askVisitedQuestions.filter { id, _ in
                liveIds.contains(id) && doc.node(id).map { !$0.isHidden } == true
            }
        }
        for id in doc.askCardNodeIds {
            guard let askRoot = doc.node(id),
                  !askRoot.isHidden,
                  askRoot.role == "omp.ask.card" || askRoot.role == "omp.editor.ask" else { continue }
            if case let .multiQuestion(_, currentKey, _) = askQuestionProgress(for: askRoot, in: doc),
               let currentKey {
                askVisitedQuestions[askRoot.id, default: []].insert(currentKey)
            }
        }
    }

    /// Returns whether an ask Submit button should act as `Submit`, act as `Next` (advancing to
    /// the next unvisited question), or stay disabled until all questions are gone through.
    func askSubmitState(for node: TspNode, in doc: TspDocument) -> AskSubmitState {
        guard isAskSubmitButton(node, in: doc),
              let askRoot = enclosingAskRoot(for: node, in: doc) else { return .submit }
        switch askQuestionProgress(for: askRoot, in: doc) {
        case .ready:
            return .submit
        case let .swipeDeck(isDone):
            return isDone ? .submit : .disabled
        case let .multiQuestion(allKeys, currentKey, nextTargets):
            var visited = askVisitedQuestions[askRoot.id] ?? []
            if let currentKey {
                visited.insert(currentKey)
            }
            if allKeys.allSatisfy({ visited.contains($0) }) {
                return .submit
            }
            let startIdx = currentKey.flatMap { allKeys.firstIndex(of: $0) } ?? -1
            let orderedIndices = Array((startIdx + 1)..<allKeys.count) + Array(0..<max(0, startIdx))
            for idx in orderedIndices {
                let key = allKeys[idx]
                if !visited.contains(key), let target = nextTargets[key] {
                    return .next(target)
                }
            }
            return .disabled
        }
    }

    /// True when `node` is an ask Submit button that should stay disabled until all questions
    /// in its enclosing ask have been gone through.
    func isAskSubmitDisabled(_ node: TspNode, in doc: TspDocument) -> Bool {
        if case .disabled = askSubmitState(for: node, in: doc) { return true }
        return false
    }

    /// Leading shortcut glyph for ask footer actions (`Cancel` → `esc`, `Submit` → `↵`).
    func askActionShortcut(_ node: TspNode, doc: TspDocument) -> String? {
        guard node.parentId.flatMap({ doc.node($0) })?.role == "omp.actions",
              isInsideAsk(node, in: doc) else { return nil }
        let clickAction = node.props["actions"]?["click"]?.stringValue
        if node.id.hasSuffix("/cancel") || clickAction == "cancel" { return "esc" }
        if node.id.hasSuffix("/submit") || clickAction == "submit" { return "↵" }
        return nil
    }

    // MARK: Buttons

    /// Whether `node` sits in a sheet (overlay panel, the ask docked or inline) where a button says
    /// what it does and its key lives in its tooltip, not on it.
    func isInOmpSheet(_ node: TspNode, doc: TspDocument) -> Bool {
        var cursor = node.parentId.flatMap { doc.node($0) }
        while let current = cursor {
            if let role = current.role,
               role.hasPrefix("omp.overlay.") || role.hasPrefix("omp.editor.ask") || role == "omp.ask.card" {
                return true
            }
            cursor = current.parentId.flatMap { doc.node($0) }
        }
        return false
    }

    /// omp's button plate (`button` nodes and the `omp.btn` rows older omp builds send): a filled
    /// control, the primary (`tone: accent` / `variant: primary`) inverted, danger tinted, quiet bare,
    /// `on` lifted, `disabled` dimmed. Option pills sit on their track; the swipe deck's fill its list row.
    func buildOmpButtonPlate(
        label: NSAttributedString?,
        icon: String?,
        leadingKey: String? = nil,
        trailing: [NSView],
        node: TspNode,
        doc: TspDocument,
        sans: Bool
    ) -> NSView {
        let role = node.role ?? ""
        let parentRole = node.parentId.flatMap { doc.node($0) }?.role
        let tone = node.props["tone"]?.stringValue
        let variant = node.props["variant"]?.stringValue ?? node.props["trigger"]?.stringValue
        let isPill = role == "omp.ask.pill" || role == "omp.ask.pill.more"
        let isDeckChoice = parentRole == "omp.swipe.buttons"
        let deckKind = isDeckChoice ? SwipeActionKind(node: node) : nil
        let isDeckPrimary = deckKind?.isPrimary == true
        let isDeckSecondary = isDeckChoice && !isDeckPrimary
        let askSubmitGated = isAskSubmitDisabled(node, in: doc)
        let isPrimary = !isPill && !askSubmitGated && (variant == "primary" || (tone == "accent" && !isDeckChoice))
        let isDanger = variant == "danger" || (tone == "error" && !isDeckChoice)
        // The ask's Hide steps back from the answer actions.
        let isQuiet = variant == "quiet" || variant == "bare"
            || (node.id.hasSuffix("/hide") && isInOmpSheet(node, doc: doc))
        let isOn = node.props["on"]?.boolValue == true
        let isSmall = node.props["size"]?.stringValue == "sm" || isPill || isDeckSecondary

        let ink: NSColor
        var iconTint: NSColor?
        let fill: NSColor
        var borderColor: NSColor?
        if isPill {
            ink = isOn ? TspPalette.fg : (role == "omp.ask.pill.more" ? TspPalette.muted : TspAskStyle.secondaryText)
            fill = isOn ? TspAskStyle.fillStrong : .clear
        } else if deckKind == .yes {
            ink = TspPalette.fg
            iconTint = TspPalette.success
            fill = TspPalette.success.withAlphaComponent(0.14)
            borderColor = TspPalette.success.withAlphaComponent(0.32)
        } else if deckKind == .no {
            ink = TspPalette.fg
            iconTint = TspPalette.error
            fill = TspPalette.error.withAlphaComponent(0.12)
            borderColor = TspPalette.error.withAlphaComponent(0.28)
        } else if isDeckSecondary {
            ink = TspAskStyle.secondaryText
            iconTint = TspPalette.muted
            fill = TspAskStyle.fill
        } else if isPrimary {
            ink = TspAskStyle.primaryInk
            fill = TspAskStyle.primaryFill
        } else if isDanger {
            ink = TspPalette.error
            fill = TspPalette.error.withAlphaComponent(0.14)
        } else if isQuiet {
            ink = TspPalette.muted
            fill = .clear
        } else {
            ink = TspPalette.fg
            fill = isOn ? TspAskStyle.fillStrong : TspAskStyle.fill
        }

        let row = NSStackView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.setHuggingPriority(isDeckPrimary ? .defaultLow : .required, for: .horizontal)
        let fontSize: CGFloat = isDeckPrimary ? 12.5 : (isDeckSecondary ? 11.5 : (isSmall ? 12 : 13))
        if let leadingKey, !leadingKey.isEmpty {
            let keyColor = iconTint ?? (isPrimary ? TspAskStyle.primaryInk.withAlphaComponent(0.6) : TspPalette.muted)
            let keyField = makeLabel(
                NSAttributedString(string: leadingKey, attributes: [
                    .font: TspPalette.monoFont(size: fontSize - 0.5, weight: isDeckPrimary ? .semibold : .medium),
                    .foregroundColor: keyColor,
                ]),
                selectable: false,
                wraps: false
            )
            keyField.setContentHuggingPriority(.required, for: .horizontal)
            keyField.setContentCompressionResistancePriority(.required, for: .horizontal)
            let keyWrap = TspLabelAlignment.inkCenteredWrapper(for: keyField)
            keyWrap.setContentHuggingPriority(.required, for: .horizontal)
            keyWrap.setContentCompressionResistancePriority(.required, for: .horizontal)
            row.addArrangedSubview(keyWrap)
        } else {
            let resolvedSymbol: String? = !isPill && !isDeckChoice
                ? icon.flatMap { TspPalette.symbolName(forIcon: $0) }
                : nil
            if let symbol = resolvedSymbol,
               let image = NSImage(systemSymbolName: symbol, accessibilityDescription: icon ?? symbol) {
                let view = TspAlignedIconView(image: image.withSymbolConfiguration(.init(pointSize: fontSize - 1, weight: .medium)) ?? image)
                view.verticalNudge = 0
                view.translatesAutoresizingMaskIntoConstraints = false
                view.contentTintColor = iconTint ?? ink
                view.setContentHuggingPriority(.required, for: .horizontal)
                view.setContentCompressionResistancePriority(.required, for: .horizontal)
                row.addArrangedSubview(view)
            }
        }
        if let label, label.length > 0 {
            let restyled = askReweighted(label, sans: sans, size: fontSize, weight: .medium)
            restyled.addAttribute(.foregroundColor, value: ink, range: NSRange(location: 0, length: restyled.length))
            let field = makeLabel(restyled, selectable: false, wraps: false)
            field.setContentCompressionResistancePriority(isPill ? .init(200) : .required, for: .horizontal)
            // A primary deck answer reads on the left of its plate, its arrow key hint on the right.
            let labelView = TspLabelAlignment.inkCenteredWrapper(for: field)
            if isDeckPrimary {
                field.setContentHuggingPriority(.defaultLow, for: .horizontal)
                labelView.setContentHuggingPriority(.defaultLow, for: .horizontal)
            }
            row.addArrangedSubview(labelView)
        }
        for item in trailing {
            item.setContentHuggingPriority(.required, for: .horizontal)
            item.setContentCompressionResistancePriority(.required, for: .horizontal)
            row.addArrangedSubview(item)
        }

        let plate = FlippedView()
        plate.translatesAutoresizingMaskIntoConstraints = false
        plate.wantsLayer = true
        plate.layer?.backgroundColor = fill.cgColor
        if let borderColor {
            plate.layer?.borderWidth = 1
            plate.layer?.borderColor = borderColor.cgColor
        }
        plate.addSubview(row)
        // omp sends `disabled` as a reason string ("This is the first card") as well as a bool.
        let disabled = node.props["disabled"]
        let isDisabled = askSubmitGated || disabled?.boolValue == true || disabled?.stringValue != nil
        plate.alphaValue = isDisabled ? 0.4 : 1
        plate.setContentHuggingPriority(isDeckPrimary ? .defaultLow : .required, for: .horizontal)
        let height: CGFloat = isDeckPrimary ? 28 : (isDeckSecondary ? 24 : (isSmall ? 24 : 28))
        let hPad: CGFloat = isDeckPrimary ? 10 : (isDeckSecondary ? 8 : (isSmall ? 9 : 10))
        plate.layer?.cornerRadius = isPill ? 6 : (isDeckPrimary ? 8 : (isDeckSecondary ? 6 : 8))
        NSLayoutConstraint.activate([
            plate.heightAnchor.constraint(equalToConstant: height),
            row.leadingAnchor.constraint(equalTo: plate.leadingAnchor, constant: hPad),
            row.trailingAnchor.constraint(equalTo: plate.trailingAnchor, constant: -hPad),
            row.centerYAnchor.constraint(equalTo: plate.centerYAnchor),
        ])
        return plate
    }
}
