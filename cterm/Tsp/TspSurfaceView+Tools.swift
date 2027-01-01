import AppKit

// MARK: - Disclosure (shared contract: tool/card/section folding and child previews)

/// Where a node sits relative to the nearest foldable ancestor (`tool`, `card` or `section` with
/// `collapsible: true`). Child `code`/`ansi` previews clamp only while that ancestor is folded,
/// give way while it is open, and clamp locally when there is no such ancestor.
enum TspDisclosure: Equatable {
    case standalone
    case open(ancestorId: String)
    case folded(ancestorId: String)
}

/// What a folded `tool` keeps showing under its head (`preview` prop).
enum TspToolPreview: Equatable {
    /// Body hidden.
    case none
    /// Body shown whole; its `code`/`ansi` children clamp themselves.
    case children
    /// First N lines under a bottom fade.
    case lines(Int)
    /// Last N lines under a top fade.
    case tail(Int)
}

/// Clips `content` to a fixed height (anchored at its top, or its bottom for a tail) and fades the
/// cut edge; with no clamp height it only fades.
final class TspPreviewClipView: NSView {
    private let fadeTop: Bool
    private var fadeHeight: CGFloat
    private let fadeMask = CAGradientLayer()
    private weak var content: NSView?
    private var heightConstraint: NSLayoutConstraint?
    /// Shown lines over the content's total: the clamp follows the content's real line height.
    private var proportion: (shown: Int, total: Int)?

    override var isFlipped: Bool { true }

    /// `proportion` sizes the clamp to `shown / total` of the content's laid-out height (mixed
    /// content whose line height is not known up front); `clampHeight` is the first guess.
    convenience init(content: NSView, clampLines shown: Int, of total: Int, estimatedLineHeight: CGFloat, fadeTop: Bool) {
        self.init(content: content, clampHeight: CGFloat(shown) * estimatedLineHeight, fadeTop: fadeTop, fadeHeight: 2.2 * estimatedLineHeight)
        proportion = (shown, max(1, total))
    }

    init(content: NSView, clampHeight: CGFloat?, fadeTop: Bool, fadeHeight: CGFloat) {
        self.fadeTop = fadeTop
        self.fadeHeight = fadeHeight
        self.content = content
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.masksToBounds = true
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        var constraints = [
            content.leadingAnchor.constraint(equalTo: leadingAnchor),
            content.trailingAnchor.constraint(equalTo: trailingAnchor),
        ]
        if let clampHeight {
            let height = heightAnchor.constraint(equalToConstant: clampHeight)
            heightConstraint = height
            constraints.append(height)
            constraints.append(fadeTop
                ? content.bottomAnchor.constraint(equalTo: bottomAnchor)
                : content.topAnchor.constraint(equalTo: topAnchor))
        } else {
            constraints.append(content.topAnchor.constraint(equalTo: topAnchor))
            constraints.append(content.bottomAnchor.constraint(equalTo: bottomAnchor))
        }
        NSLayoutConstraint.activate(constraints)
        layer?.mask = fadeMask
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layout() {
        super.layout()
        if let proportion, let content, let heightConstraint, content.frame.height > 0 {
            let lineHeight = content.frame.height / CGFloat(proportion.total)
            let target = (lineHeight * CGFloat(proportion.shown)).rounded()
            fadeHeight = 2.2 * lineHeight
            if abs(heightConstraint.constant - target) > 0.5 {
                heightConstraint.constant = target
                needsLayout = true
            }
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fadeMask.frame = bounds
        let f = bounds.height > 0 ? NSNumber(value: Double(min(1, fadeHeight / bounds.height))) : 0
        let opaque = NSColor.black.cgColor
        let clear = NSColor.clear.cgColor
        // Unit space follows the layer: y = 0 is the bottom edge unless the geometry is flipped.
        let flipped = layer?.contentsAreFlipped() ?? false
        let fadeAtLowY = fadeTop == flipped
        if fadeAtLowY {
            fadeMask.colors = [clear, opaque, opaque]
            fadeMask.locations = [0, f, 1]
        } else {
            fadeMask.colors = [opaque, opaque, clear]
            fadeMask.locations = [0, NSNumber(value: 1 - f.doubleValue), 1]
        }
        CATransaction.commit()
    }
}

extension TspSurfaceView {
    /// Whether foldable `node` is folded: never unless `collapsible`; otherwise the user's toggle,
    /// else the program's `collapsed`, else open.
    func isFoldCollapsed(_ node: TspNode) -> Bool {
        guard node.props["collapsible"]?.boolValue == true else { return false }
        return session.effectiveCollapsed(node: node, defaultValue: false)
    }

    func disclosureState(for node: TspNode, in doc: TspDocument) -> TspDisclosure {
        var cursor = node.parentId.flatMap { doc.node($0) }
        while let current = cursor {
            if ["tool", "card", "section"].contains(current.kind),
               current.props["collapsible"]?.boolValue == true {
                return isFoldCollapsed(current) ? .folded(ancestorId: current.id) : .open(ancestorId: current.id)
            }
            cursor = current.parentId.flatMap { doc.node($0) }
        }
        return .standalone
    }

    /// Opens or folds foldable node `id` as a click on its head would.
    func toggleDisclosure(_ id: String, in doc: TspDocument, surface: TspSurface) {
        guard let node = doc.node(id) else { return }
        session.toggleFold(surfaceId: surface.id, nodeId: node.id, key: node.siblingKey, currentlyCollapsed: isFoldCollapsed(node))
    }

    /// Whether `node` draws inside a tool body or an `omp.run` box, whose frame replaces its own
    /// (code drops its well, border and language head there).
    func isFlushInToolBody(_ node: TspNode, in doc: TspDocument) -> Bool {
        var cursor = node.parentId.flatMap { doc.node($0) }
        while let current = cursor {
            if current.kind == "tool" || current.role == "omp.run" { return true }
            cursor = current.parentId.flatMap { doc.node($0) }
        }
        return false
    }

    static func toolPreview(_ node: TspNode) -> TspToolPreview {
        guard let raw = node.props["preview"] else { return .none }
        if raw.stringValue == "children" { return .children }
        if let tail = raw["tail"]?.intValue, tail >= 1 { return .tail(tail) }
        if let lines = raw["lines"]?.intValue, lines >= 1 { return .lines(lines) }
        return .none
    }

    // MARK: - Role routing

    /// Routes `omp.run`, `omp.run.*` and `omp.tool.*` roles; nil for every other node.
    func buildToolsRole(
        _ node: TspNode,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double
    ) -> NSView? {
        guard let role = node.role, node.kind != "tool",
              role.hasPrefix("omp.run") || role.hasPrefix("omp.tool.") else { return nil }
        switch role {
        case "omp.run" where node.kind == "col":
            return buildRunBox(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
        case "omp.run.foot":
            return buildToolRow(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs, spacing: 8, minHeight: 24)
        case "omp.run.state" where node.kind == "text":
            return buildRunState(node, sans: sans)
        case "omp.run.caption" where node.kind == "text":
            return toolRoleLabel(node, sans: sans, size: 12, color: TspPalette.muted)
        case "omp.run.facts" where node.kind == "text":
            return toolRoleLabel(node, sans: sans, size: 12, color: TspPalette.dim, wraps: false)
        case "omp.tool.eval.status", "omp.tool.eval.status.phase":
            guard node.kind == "row" else {
                return node.kind == "text"
                    ? toolRoleLabel(node, sans: sans, size: 12, color: statusRowInk(node, doc: doc))
                    : nil
            }
            return buildToolRow(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs, spacing: 6, minHeight: 22)
        case "omp.tool.eval.status.verb" where node.kind == "text":
            let isPhase = node.parentId.flatMap { doc.node($0) }?.role == "omp.tool.eval.status.phase"
            return toolRoleLabel(
                node, sans: sans, size: 12,
                color: isPhase ? TspPalette.fg : statusRowInk(node, doc: doc),
                weight: isPhase ? .semibold : .medium, wraps: false
            )
        case "omp.tool.eval.status.target" where node.kind == "text":
            return toolRoleLabel(node, sans: sans, size: 12, color: TspPalette.muted, wraps: false)
        case "omp.tool.eval.status.facts" where node.kind == "text":
            return toolRoleLabel(node, sans: sans, size: 12, color: TspPalette.dim, wraps: false)
        case "omp.tool.eval.status.error" where node.kind == "text":
            return toolRoleLabel(node, sans: sans, size: 12, color: TspPalette.error, wraps: false)
        case "omp.tool.eval.status.items" where node.kind == "text":
            return askPadded(
                toolRoleLabel(node, sans: sans, size: 12, color: TspPalette.muted),
                NSEdgeInsets(top: 0, left: 19, bottom: 5, right: 0)
            )
        case "omp.tool.file" where node.kind == "row":
            return buildToolFileRow(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
        case "omp.tool.files":
            if node.kind == "col" {
                return buildToolColumn(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs, spacing: 6)
            }
            if node.kind == "row" {
                let gap = node.props["gap"]?.stringValue.map(gapPoints) ?? 12
                return buildToolFlow(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs, hSpacing: gap, vSpacing: 4)
            }
            return nil
        case "omp.tool.sources":
            guard node.kind == "col" else { return nil }
            return buildToolColumn(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs, spacing: 5)
        case "omp.tool.source" where node.kind == "row":
            return buildToolSource(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
        case "omp.tool.chip" where node.kind == "text":
            return buildToolChip(node, sans: sans)
        case "omp.tool.notice", "omp.tool.context", "omp.tool.elided":
            return node.kind == "text" ? toolRoleLabel(node, sans: sans, size: 12, color: TspPalette.muted) : nil
        case "omp.tool.stats":
            return node.kind == "text" ? toolRoleLabel(node, sans: sans, size: 12, color: TspPalette.dim) : nil
        case "omp.tool.error" where node.kind == "text":
            return toolRoleLabel(node, sans: sans, size: 11.5, color: TspPalette.error, mono: true)
        case "omp.tool.excerpt" where node.kind == "text":
            return toolRoleLabel(node, sans: sans, size: 12, color: TspPalette.muted, maxLines: node.props["lines"]?.intValue)
        case "omp.tool.diagnostics" where node.kind == "section":
            return buildToolDiagnostics(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
        case "omp.tool.diagnostic" where node.kind == "row":
            return buildToolRow(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs, spacing: 8, minHeight: 0, baseline: true)
        default:
            return nil
        }
    }

    // MARK: - Tool

    static var toolBodyLineHeight: CGFloat { NSLayoutManager().defaultLineHeight(for: TspPalette.monoFont(size: 11)) }

    static func toolIconName(_ name: String) -> String {
        switch name {
        case "bash", "shell": return "terminal"
        case "eval": return "code"
        case "python": return "python"
        case "edit": return "pen"
        case "write": return "file-plus"
        case "read": return "doc"
        case "grep", "glob", "search": return "search"
        case "find": return "sparkle"
        case "web_search", "fetch", "browser": return "globe"
        case "todo": return "list-checks"
        case "task": return "users"
        case "ask": return "message"
        case "lsp": return "braces"
        default: return "plug"
        }
    }

    /// Normalized `status`: `failed` reads as `error`; absent or unrecognized as `done`.
    static func toolStatus(_ node: TspNode) -> String {
        switch node.props["status"]?.stringValue {
        case "pending": return "pending"
        case "running": return "running"
        case "error", "failed": return "error"
        case "cancelled", "canceled": return "cancelled"
        case "ask": return "ask"
        default: return "done"
        }
    }

    func buildTool(
        _ node: TspNode,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double
    ) -> NSView {
        let status = Self.toolStatus(node)
        let folded = isFoldCollapsed(node)
        let preview = Self.toolPreview(node)
        let hasConfirm = node.props["confirm"] != nil
        let isInline = node.props["frame"]?.stringValue == "inline"
        let hPad: CGFloat = hasConfirm ? 8 : (isInsideAssistantTurn(node, in: doc) ? 0 : 8)
        let vPad: CGFloat = hasConfirm ? 4 : 1

        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 3
        stack.edgeInsets = NSEdgeInsets(top: vPad, left: hPad, bottom: vPad, right: hPad)

        let visibleChildren = node.children.compactMap { doc.node($0) }.filter { hasVisibleContent($0, in: doc) }
        let head = buildToolHead(
            node, doc: doc, surface: surface, sans: sans, nowMs: nowMs, status: status,
            folded: folded, footShowsStatus: preview == .children && !visibleChildren.isEmpty
        )
        stack.addArrangedSubview(head)
        head.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -(hPad * 2)).isActive = true

        if hasConfirm {
            let confirmRow = NSStackView()
            confirmRow.orientation = .horizontal
            confirmRow.spacing = 6
            for (label, act, tone) in [("Allow", "allow", "accent"), ("Always", "always", "info"), ("Deny", "deny", "error")] {
                let bNode = TspNode(id: node.id, kind: "button", props: [
                    "label": .string(label),
                    "act": .string(act),
                    "tone": .string(tone),
                ], parentId: nil, version: 0, nowMs: nowMs)
                confirmRow.addArrangedSubview(buildButton(bNode, doc: doc, surface: surface, sans: sans))
            }
            stack.addArrangedSubview(confirmRow)
        }

        let showBody = !visibleChildren.isEmpty && (!folded || preview != .none)
        if showBody {
            let body = NSStackView()
            body.translatesAutoresizingMaskIntoConstraints = false
            body.orientation = .vertical
            body.alignment = .leading
            body.spacing = 4
            body.setHuggingPriority(.required, for: .vertical)
            let dividers = !(folded && preview == .children)
            let kinds = visibleChildren.map(\.kind)
            // A `text` between two `code` blocks shares their well (no rule around it).
            func isGap(_ i: Int) -> Bool {
                i > 0 && i + 1 < kinds.count && kinds[i] == "text" && kinds[i - 1] == "code" && kinds[i + 1] == "code"
            }
            for (i, child) in visibleChildren.enumerated() {
                if child.role == "omp.tool.excerpt" && folded { continue }
                if dividers, i > 0, kinds[i - 1] != kinds[i], !isGap(i), !isGap(i - 1) {
                    let rule = toolHairline()
                    body.addArrangedSubview(rule)
                    rule.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true
                }
                let cv = buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs)
                body.addArrangedSubview(cv)
                pinVerticalChildWidth(cv, node: child, to: body)
            }

            var bodyView: NSView = body
            var moreButton: NSView?
            var isTail = false
            if folded {
                let clampLines: Int?
                switch preview {
                case let .lines(n): clampLines = n
                case let .tail(n): clampLines = n; isTail = true
                default: clampLines = nil
                }
                if let n = clampLines {
                    let total = visibleChildren.reduce(0) { $0 + estimatedPreviewLines($1, in: doc) }
                    if total > n {
                        let lh = Self.toolBodyLineHeight
                        bodyView = TspPreviewClipView(content: body, clampLines: n, of: total, estimatedLineHeight: lh, fadeTop: isTail)
                        moreButton = buildPreviewButton(
                            Self.previewMoreLabel(hidden: total - n, tail: isTail) + " · Show all",
                            chevronUp: isTail
                        ) { [weak self] in
                            self?.toggleDisclosure(node.id, in: surface.document, surface: surface)
                        }
                    }
                }
            }
            if isInline {
                bodyView = toolInlineIndent(bodyView)
            }
            if isTail, let moreButton {
                stack.addArrangedSubview(trailingAligned(moreButton))
                stack.arrangedSubviews.last?.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -(hPad * 2)).isActive = true
            }
            stack.addArrangedSubview(bodyView)
            bodyView.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -(hPad * 2)).isActive = true
            if !isTail, let moreButton {
                stack.addArrangedSubview(moreButton)
            }
        }

        let box = FlippedView()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.wantsLayer = true
        if hasConfirm {
            let isError = status == "error" || node.props["tone"]?.stringValue == "error"
            box.layer?.backgroundColor = (isError ? TspPalette.errorBg : TspPalette.cardBg).cgColor
            box.layer?.cornerRadius = 6
            box.layer?.borderWidth = 1
            box.layer?.borderColor = (isError ? TspPalette.error.withAlphaComponent(0.45) : TspPalette.borderMuted).cgColor
        }
        box.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            stack.topAnchor.constraint(equalTo: box.topAnchor),
            stack.bottomAnchor.constraint(equalTo: box.bottomAnchor),
        ])
        return box
    }

    /// Lines a node contributes to a tool's `preview.lines`/`tail` clamp.
    func estimatedPreviewLines(_ node: TspNode, in doc: TspDocument) -> Int {
        switch node.kind {
        case "code", "ansi", "diff":
            return max(1, Self.previewLineCount(node.props["text"]?.stringValue ?? node.props["patch"]?.stringValue ?? ""))
        case "shell":
            return max(1, Self.previewLineCount(Self.shellCommandText(node).text))
        case "col", "section", "card":
            let sum = node.children.compactMap { doc.node($0) }
                .filter { hasVisibleContent($0, in: doc) }
                .reduce(0) { $0 + estimatedPreviewLines($1, in: doc) }
            return max(1, sum)
        default:
            return 1
        }
    }

    private func buildToolHead(
        _ node: TspNode,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double,
        status: String,
        folded: Bool,
        footShowsStatus: Bool
    ) -> NSView {
        let props = node.props
        let isError = status == "error" || props["tone"]?.stringValue == "error"
        let isExpired = props["expired"]?.boolValue == true
        let collapsible = props["collapsible"]?.boolValue == true
        let isLive = status == "running" || status == "pending"

        let row = NSStackView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.setHuggingPriority(.init(740), for: .vertical)

        // Icon
        let name = props["name"]?.stringValue
            ?? node.role.flatMap { $0.hasPrefix("omp.tool.") ? String($0.dropFirst("omp.tool.".count)) : nil }
            ?? ""
        let iconName = Self.toolIconName(name)
        let iconTint: NSColor
        switch status {
        case "running", "pending": iconTint = TspPalette.accent
        case "error": iconTint = TspPalette.error
        case "ask": iconTint = TspPalette.warning
        default: iconTint = isError ? TspPalette.error : TspPalette.dim
        }
        if let image = Self.toolSymbolImage(iconName, pointSize: 11) {
            let iv = TspAlignedIconView(image: image)
            iv.translatesAutoresizingMaskIntoConstraints = false
            iv.contentTintColor = iconTint
            iv.strikethrough = isExpired
            iv.setContentCompressionResistancePriority(.required, for: .horizontal)
            iv.setContentHuggingPriority(.required, for: .horizontal)
            iv.widthAnchor.constraint(equalToConstant: 14).isActive = true
            row.addArrangedSubview(iv)
        }

        // Title + target in one truncating line.
        let line = NSMutableAttributedString()
        if let spans = props["title"]?.arrayValue, !spans.isEmpty {
            line.append(TspTextFormatter.attributedString(forSpans: spans, sans: sans, baseSize: 12.5, baseColor: TspPalette.fg))
        } else {
            let title = props["title"]?.textValue.map(strippedDecorativeSymbols) ?? (name.isEmpty ? "Tool" : name)
            line.append(NSAttributedString(string: title, attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 12.5, weight: .medium),
                .foregroundColor: TspPalette.fg,
            ]))
        }
        let targetKind = props["targetKind"]?.stringValue ?? "text"
        let targetAttr: NSAttributedString?
        if let spans = props["target"]?.arrayValue, !spans.isEmpty {
            targetAttr = TspTextFormatter.attributedString(forSpans: spans, sans: sans, baseSize: 12.5, baseColor: TspPalette.muted)
        } else if let target = props["target"]?.textValue.map(strippedDecorativeSymbols), !target.isEmpty {
            targetAttr = Self.toolTargetAttributed(target, kind: targetKind, sans: sans)
        } else {
            targetAttr = nil
        }
        let titleLabel = makeLabel(line, selectable: false, wraps: false)
        titleLabel.setContentCompressionResistancePriority(.init(260), for: .horizontal)
        titleLabel.setContentHuggingPriority(.required, for: .horizontal)
        row.addArrangedSubview(titleLabel)
        if let targetAttr {
            let targetLabel = makeLabel(targetAttr, selectable: false, wraps: false)
            targetLabel.setContentCompressionResistancePriority(.init(120), for: .horizontal)
            targetLabel.setContentHuggingPriority(.required, for: .horizontal)
            if targetKind == "path", let url = Self.toolOpenURL(node) {
                let tap = TspInteractiveBox()
                tap.translatesAutoresizingMaskIntoConstraints = false
                tap.onFocusTerminal = { [weak self] in self?.restoreAppropriateFirstResponder() }
                tap.onClick = { _ in NSWorkspace.shared.open(url) }
                tap.addSubview(targetLabel)
                NSLayoutConstraint.activate([
                    targetLabel.leadingAnchor.constraint(equalTo: tap.leadingAnchor),
                    targetLabel.trailingAnchor.constraint(equalTo: tap.trailingAnchor),
                    targetLabel.topAnchor.constraint(equalTo: tap.topAnchor),
                    targetLabel.bottomAnchor.constraint(equalTo: tap.bottomAnchor),
                ])
                tap.setContentCompressionResistancePriority(.init(120), for: .horizontal)
                row.addArrangedSubview(tap)
            } else {
                row.addArrangedSubview(targetLabel)
            }
        }

        // Badges
        for badge in props["badges"]?.arrayValue ?? [] {
            let text = badge.stringValue ?? badge["text"]?.stringValue ?? badge["label"]?.stringValue ?? ""
            guard !text.isEmpty else { continue }
            let pill = toolPill(text, color: badge["tone"]?.stringValue.map { TspPalette.color(forTone: $0) } ?? TspPalette.muted, sans: sans)
            if let tip = badge["title"]?.stringValue { pill.toolTip = tip }
            row.addArrangedSubview(pill)
        }

        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        row.addArrangedSubview(spacer)

        // Meta sits right-aligned beside the time (Reader).
        for meta in props["meta"]?.arrayValue ?? [] {
            let attr: NSAttributedString
            if let spans = meta.arrayValue {
                attr = TspTextFormatter.attributedString(forSpans: spans, sans: sans, baseSize: 11.5, baseColor: TspPalette.dim)
            } else if let text = meta.textValue, !text.isEmpty {
                attr = Self.toolMetaAttributed(text, sans: sans)
            } else { continue }
            let label = makeLabel(attr, selectable: false, wraps: false)
            label.setContentCompressionResistancePriority(.init(200), for: .horizontal)
            row.addArrangedSubview(label)
        }

        if !footShowsStatus {
            if let note = props["note"]?.textValue, !note.isEmpty {
                let label = makeLabel(NSAttributedString(string: note, attributes: [
                    .font: TspPalette.bodyFont(sans: sans, size: 12),
                    .foregroundColor: status == "error" ? TspPalette.error : TspPalette.muted,
                ]), selectable: false, wraps: false)
                label.setContentCompressionResistancePriority(.init(150), for: .horizontal)
                row.addArrangedSubview(label)
            }
            if let exit = props["exit"]?.intValue, exit != 0 {
                row.addArrangedSubview(toolPill("exit \(exit)", color: TspPalette.error, sans: sans))
            }
        }

        // Hover-only group: sub-second times, the chevron, copy / `tools` buttons.
        let hoverGroup = NSStackView()
        hoverGroup.translatesAutoresizingMaskIntoConstraints = false
        hoverGroup.orientation = .horizontal
        hoverGroup.alignment = .centerY
        hoverGroup.spacing = 4
        hoverGroup.setHuggingPriority(.required, for: .horizontal)

        let timeFont = TspPalette.digitFont(size: 11.5, weight: .regular)
        func timeText(_ now: Double) -> String? {
            if isLive {
                return node.displayedAgeMs(nowMs: now).map { TspTextFormatter.formatDuration($0) }
            }
            return (props["took"]?.numberValue ?? props["age"]?.numberValue).map { TspTextFormatter.formatDuration($0) }
        }
        var timeLabel: NSTextField?
        var glyphLabel: NSTextField?
        if !footShowsStatus {
            if let text = timeText(nowMs) {
                let label = makeLabel(NSAttributedString(string: text, attributes: [
                    .font: timeFont, .foregroundColor: TspPalette.dim,
                ]), selectable: false, wraps: false)
                label.setContentCompressionResistancePriority(.required, for: .horizontal)
                let frozen = props["took"]?.numberValue ?? props["age"]?.numberValue ?? 0
                if !isLive && frozen < 1000 {
                    hoverGroup.addArrangedSubview(label)
                } else {
                    row.addArrangedSubview(label)
                }
                timeLabel = label
            }
            let glyph: (String, NSColor)?
            switch status {
            case "running", "pending": glyph = (Self.spinnerFrames[clockPhase % Self.spinnerFrames.count], TspPalette.accent)
            case "error": glyph = ("✗", TspPalette.error)
            case "cancelled": glyph = ("⊘", TspPalette.dim)
            default: glyph = nil
            }
            if let glyph {
                let label = makeLabel(NSAttributedString(string: glyph.0, attributes: [
                    .font: TspPalette.bodyFont(size: 12), .foregroundColor: glyph.1,
                ]), selectable: false, wraps: false)
                label.setContentCompressionResistancePriority(.required, for: .horizontal)
                row.addArrangedSubview(label)
                glyphLabel = label
            }
        }
        if isLive, timeLabel != nil || glyphLabel != nil {
            appendToolClockUpdater { [weak timeLabel, weak glyphLabel] phase, tickNowMs in
                if let timeLabel, let text = timeText(tickNowMs), timeLabel.stringValue != text {
                    timeLabel.attributedStringValue = NSAttributedString(string: text, attributes: [
                        .font: timeFont, .foregroundColor: TspPalette.dim,
                    ])
                }
                if let glyphLabel {
                    glyphLabel.attributedStringValue = NSAttributedString(string: Self.spinnerFrames[phase % Self.spinnerFrames.count], attributes: [
                        .font: TspPalette.bodyFont(size: 12), .foregroundColor: TspPalette.accent,
                    ])
                }
            }
        }

        if collapsible, let chevron = Self.toolSymbolImage(folded ? "chevron-right" : "chevron-down", pointSize: 9) {
            let iv = TspAlignedIconView(image: chevron)
            iv.translatesAutoresizingMaskIntoConstraints = false
            iv.contentTintColor = TspPalette.dim
            hoverGroup.addArrangedSubview(iv)
        }
        let command = props["command"]?.stringValue
            ?? (targetKind == "command" ? props["target"]?.stringValue : nil)
        let tools = props["tools"]?.arrayValue ?? []
        if !tools.isEmpty {
            for tool in tools {
                guard let id = tool["id"]?.stringValue else { continue }
                let label = tool["label"]?.stringValue ?? id
                let keys = tool["keys"]?.arrayValue?.compactMap(\.stringValue) ?? tool["key"]?.stringValue.map { [$0] } ?? []
                let button = buildToolHoverButton(label: label, keys: keys, sans: sans) { [weak self] event, source in
                    self?.performToolAction(id, tool: node, command: command, surface: surface, event: event, sourceView: source)
                }
                button.identifier = NSUserInterfaceItemIdentifier("tsp-tool-action:\(id)")
                hoverGroup.addArrangedSubview(button)
            }
        } else if let command, !command.isEmpty {
            let button = buildToolHoverButton(label: nil, keys: [], sans: sans, icon: "copy") { [weak self] event, source in
                self?.performToolAction("copy", tool: node, command: command, surface: surface, event: event, sourceView: source)
            }
            button.identifier = NSUserInterfaceItemIdentifier("tsp-tool-action:copy")
            hoverGroup.addArrangedSubview(button)
        }

        let tap = TspInteractiveBox()
        tap.translatesAutoresizingMaskIntoConstraints = false
        tap.onFocusTerminal = { [weak self] in self?.restoreAppropriateFirstResponder() }
        let openURL = Self.toolOpenURL(node)
        if collapsible || openURL != nil {
            tap.onClick = { [weak self] event in
                if event.modifierFlags.contains(.command), let openURL {
                    NSWorkspace.shared.open(openURL)
                } else if collapsible, let self {
                    self.toggleDisclosure(node.id, in: surface.document, surface: surface)
                }
            }
        }
        if let intent = props["intent"]?.textValue, !intent.isEmpty {
            if isBuildingDock { tap.toolTip = intent } else { tap.tspDynamicToolTip = intent }
        }
        tap.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: tap.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: tap.trailingAnchor),
            row.centerYAnchor.constraint(equalTo: tap.centerYAnchor),
            row.topAnchor.constraint(greaterThanOrEqualTo: tap.topAnchor),
            row.bottomAnchor.constraint(lessThanOrEqualTo: tap.bottomAnchor),
            tap.heightAnchor.constraint(greaterThanOrEqualToConstant: 20),
        ])

        guard !hoverGroup.arrangedSubviews.isEmpty else { return tap }
        row.addArrangedSubview(hoverGroup)
        let container = TspHoverRevealContainer()
        container.translatesAutoresizingMaskIntoConstraints = false
        hoverGroup.alphaValue = 0
        container.revealedView = hoverGroup
        container.addSubview(tap)
        NSLayoutConstraint.activate([
            tap.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            tap.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            tap.topAnchor.constraint(equalTo: container.topAnchor),
            tap.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        return container
    }

    static let spinnerFrames = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]

    /// Runs a head `tools` button: built-in `copy` copies the command, `toggle` folds, `open` opens
    /// the tool's link; anything else goes to the program as an `action` on the tool.
    func performToolAction(
        _ id: String,
        tool: TspNode,
        command: String?,
        surface: TspSurface,
        event: NSEvent?,
        sourceView: NSView?
    ) {
        switch id {
        case "copy":
            let text = command ?? tool.props["target"]?.textValue ?? ""
            guard !text.isEmpty else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            markCopyIconChecked(nodeId: tool.id, inside: sourceView)
        case "toggle":
            toggleDisclosure(tool.id, in: surface.document, surface: surface)
        case "open":
            if let url = Self.toolOpenURL(tool) { NSWorkspace.shared.open(url) }
        default:
            let mods = event.map(Self.modifierNames) ?? []
            session.sendAction(surfaceId: surface.id, nodeId: tool.id, rawAction: id, mods: mods)
        }
    }

    static func toolOpenURL(_ node: TspNode) -> URL? {
        guard let href = node.props["href"]?.stringValue, !href.isEmpty else { return nil }
        return URL(string: href)
    }

    static func toolSymbolImage(_ icon: String, pointSize: CGFloat) -> NSImage? {
        let fallback: String
        switch icon {
        case "code", "python": fallback = "chevron.left.forwardslash.chevron.right"
        case "pen": fallback = "pencil"
        case "file-plus": fallback = "doc.badge.plus"
        case "doc": fallback = "doc.text"
        case "list-checks": fallback = "checklist"
        case "braces": fallback = "curlybraces"
        case "plug": fallback = "powerplug"
        default: fallback = "circle"
        }
        let symbol = TspPalette.symbolName(forIcon: icon) ?? fallback
        guard let image = NSImage(systemSymbolName: symbol, accessibilityDescription: icon) else { return nil }
        return image.withSymbolConfiguration(.init(pointSize: pointSize, weight: .regular)) ?? image
    }

    // MARK: Target & meta text

    /// The head's target, styled by `targetKind`: `command` tokens, `path` dim directory + bold name
    /// + dim `:line` suffix, `pattern` in curly quotes, `query`/`text` plain.
    static func toolTargetAttributed(_ target: String, kind: String, sans: Bool) -> NSAttributedString {
        let base = TspPalette.bodyFont(sans: sans, size: 12.5)
        switch kind {
        case "command":
            return shellCommandAttributed(target)
        case "path":
            let out = NSMutableAttributedString()
            var path = Substring(target)
            var suffix = ""
            if let colon = path.lastIndex(of: ":"),
               path[path.index(after: colon)...].allSatisfy({ $0.isNumber || $0 == "-" }),
               path.index(after: colon) < path.endIndex {
                suffix = String(path[colon...])
                path = path[..<colon]
            }
            let dir: Substring
            let file: Substring
            if let slash = path.lastIndex(of: "/") {
                dir = path[...slash]
                file = path[path.index(after: slash)...]
            } else {
                dir = ""
                file = path
            }
            if !dir.isEmpty {
                out.append(NSAttributedString(string: String(dir), attributes: [.font: base, .foregroundColor: TspPalette.dim]))
            }
            out.append(NSAttributedString(string: String(file), attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 12.5, weight: .medium), .foregroundColor: TspPalette.fg,
            ]))
            if !suffix.isEmpty {
                out.append(NSAttributedString(string: suffix, attributes: [.font: base, .foregroundColor: TspPalette.dim]))
            }
            return out
        case "pattern":
            let out = NSMutableAttributedString()
            let quote: [NSAttributedString.Key: Any] = [.font: base, .foregroundColor: TspPalette.dim]
            out.append(NSAttributedString(string: "\u{201C}", attributes: quote))
            out.append(NSAttributedString(string: target, attributes: [.font: base, .foregroundColor: TspPalette.fg]))
            out.append(NSAttributedString(string: "\u{201D}", attributes: quote))
            return out
        default:
            return NSAttributedString(string: target, attributes: [.font: base, .foregroundColor: TspPalette.muted])
        }
    }

    /// Shell command tokens: the command word bright, flags muted, strings/variables accented,
    /// operators dim.
    static func shellCommandAttributed(_ command: String, size: CGFloat = 11.5) -> NSAttributedString {
        let font = TspPalette.monoFont(size: size)
        let cmdFont = TspPalette.monoFont(size: size, weight: .medium)
        let out = NSMutableAttributedString()
        func add(_ s: String, _ color: NSColor, _ f: NSFont = font) {
            out.append(NSAttributedString(string: s, attributes: [.font: f, .foregroundColor: color]))
        }
        let chars = Array(command)
        var i = 0
        var expectCommand = true
        let ops: Set<Character> = ["|", "&", ";", ">", "<", "(", ")"]
        while i < chars.count {
            let c = chars[i]
            if c.isWhitespace {
                var j = i
                while j < chars.count, chars[j].isWhitespace { j += 1 }
                add(String(chars[i..<j]), TspPalette.muted)
                i = j
            } else if ops.contains(c) {
                var j = i
                while j < chars.count, ops.contains(chars[j]) || (chars[j].isNumber && j > i) { j += 1 }
                add(String(chars[i..<j]), TspPalette.dim)
                expectCommand = chars[i..<j].contains { $0 == "|" || $0 == "&" || $0 == ";" || $0 == "(" }
                i = j
            } else {
                // A word, with quoted runs kept whole.
                var j = i
                var quoted = false
                while j < chars.count, !chars[j].isWhitespace, !ops.contains(chars[j]) {
                    if chars[j] == "'" || chars[j] == "\"" {
                        quoted = true
                        let q = chars[j]
                        j += 1
                        while j < chars.count, chars[j] != q { j += 1 }
                        if j < chars.count { j += 1 }
                    } else {
                        j += 1
                    }
                }
                let word = String(chars[i..<j])
                if quoted {
                    add(word, TspPalette.accent)
                } else if word.hasPrefix("$") {
                    add(word, TspPalette.accent)
                } else if expectCommand && !word.contains("=") {
                    add(word, TspPalette.fg, cmdFont)
                    expectCommand = false
                } else {
                    add(word, TspPalette.muted)
                }
                i = j
            }
        }
        return out
    }

    /// A plain `meta` string: `+N` tokens in the success color, `-N`/`−N` in the error color.
    static func toolMetaAttributed(_ text: String, sans: Bool) -> NSAttributedString {
        let font = TspPalette.digitFont(size: 11.5, weight: .regular)
        let out = NSMutableAttributedString()
        let words = text.split(separator: " ", omittingEmptySubsequences: false)
        for (idx, word) in words.enumerated() {
            var color = TspPalette.dim
            if let first = word.first, word.count > 1, word.dropFirst().allSatisfy(\.isNumber) {
                if first == "+" { color = TspPalette.success }
                if first == "-" || first == "\u{2212}" { color = TspPalette.error }
            }
            out.append(NSAttributedString(string: String(word) + (idx < words.count - 1 ? " " : ""), attributes: [
                .font: font, .foregroundColor: color,
            ]))
        }
        return out
    }

    // MARK: - Elapsed

    func buildElapsed(_ node: TspNode, nowMs: Double) -> NSView {
        let clock = node.props["format"]?.stringValue == "clock"
        let stopped = node.props["stopped"]?.numberValue
        let isRunTime = node.role == "omp.run.time"
        let font = isRunTime ? TspPalette.digitFont(size: 12, weight: .regular) : TspPalette.monoFont(size: 11.5)
        let color = isRunTime ? TspPalette.dim : TspPalette.muted
        func text(_ now: Double) -> String {
            let ms = stopped ?? node.displayedAgeMs(nowMs: now) ?? max(0, node.props["age"]?.numberValue ?? 0)
            return TspTextFormatter.formatDuration(ms, clock: clock)
        }
        let label = makeLabel(NSAttributedString(string: text(nowMs), attributes: [
            .font: font, .foregroundColor: color,
        ]), selectable: false, wraps: false)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        guard stopped == nil else { return label }
        appendToolClockUpdater { [weak label, weak node] _, tickNowMs in
            guard let label, node != nil else { return }
            let next = text(tickNowMs)
            if label.stringValue != next {
                label.attributedStringValue = NSAttributedString(string: next, attributes: [
                    .font: font, .foregroundColor: color,
                ])
            }
        }
        return label
    }

    func appendToolClockUpdater(_ updater: @escaping (Int, Double) -> Void) {
        hasLiveClockNodes = true
        if isBuildingDock {
            dockLiveClockUpdaters.append(updater)
        } else if let rootId = currentMainRootChildId {
            mainLiveClockUpdaters[rootId, default: []].append(updater)
        }
    }

    // MARK: - ANSI & child previews

    func buildAnsi(_ node: TspNode, doc: TspDocument, surface: TspSurface) -> NSView {
        let text = node.props["text"]?.stringValue ?? ""
        let follow = node.props["follow"]?.boolValue == true
        let full = TspTextFormatter.attributedString(forAnsi: text)
        let total = Self.previewLineCount(full.string)
        guard let plan = previewPlan(node: node, totalLines: total, tail: follow, doc: doc, surface: surface) else {
            return makeLabel(full)
        }
        let shown: NSView
        if plan.clamped {
            let slice = Self.previewSlice(full, lines: plan.lines, fromEnd: follow)
            let lh = NSLayoutManager().defaultLineHeight(for: TspPalette.monoFont(size: 11))
            shown = TspPreviewClipView(content: makeLabel(slice), clampHeight: nil, fadeTop: follow, fadeHeight: 2.2 * lh)
        } else {
            shown = makeLabel(full)
        }
        return assemblePreview(shown, button: plan.button, buttonAbove: follow)
    }

    /// Clamps a child `code` (or other text block) per its `preview.lines` and the disclosure rules:
    /// standalone → local "N more lines" / "Show less"; ancestor folded → clamp, the button opens the
    /// ancestor; ancestor open → `content` unchanged. Returns `content` when nothing clamps.
    func buildPreviewClamp(
        _ content: NSView,
        node: TspNode,
        totalLines: Int,
        lineHeight: CGFloat,
        tail: Bool,
        doc: TspDocument,
        surface: TspSurface
    ) -> NSView {
        guard let plan = previewPlan(node: node, totalLines: totalLines, tail: tail, doc: doc, surface: surface) else {
            return content
        }
        let shown: NSView = plan.clamped
            ? TspPreviewClipView(content: content, clampHeight: CGFloat(plan.lines) * lineHeight, fadeTop: tail, fadeHeight: 2.2 * lineHeight)
            : content
        return assemblePreview(shown, button: plan.button, buttonAbove: tail)
    }

    /// nil when the preview shows everything with no control.
    private func previewPlan(
        node: TspNode,
        totalLines: Int,
        tail: Bool,
        doc: TspDocument,
        surface: TspSurface
    ) -> (lines: Int, clamped: Bool, button: NSView?)? {
        guard let n = node.props["preview"]?["lines"]?.intValue, n >= 1, totalLines > n else { return nil }
        let moreLabel = Self.previewMoreLabel(hidden: totalLines - n, tail: tail)
        switch disclosureState(for: node, in: doc) {
        case .open:
            return nil
        case let .folded(ancestorId):
            if previewButtonDeferredToOutput(node, in: doc) { return (n, true, nil) }
            let button = buildPreviewButton(moreLabel, chevronUp: tail) { [weak self] in
                self?.toggleDisclosure(ancestorId, in: surface.document, surface: surface)
            }
            return (n, true, button)
        case .standalone:
            let expanded = session.isPreviewExpanded(nodeId: node.id, lines: n)
            let button = buildPreviewButton(expanded ? "Show less" : moreLabel, chevronUp: expanded != tail) { [weak self] in
                self?.session.togglePreviewExpanded(nodeId: node.id, lines: n)
            }
            return (n, !expanded, button)
        }
    }

    /// In a folded run, a command whose following output already shows an "earlier lines" control
    /// drops its own: both open the same tool.
    private func previewButtonDeferredToOutput(_ node: TspNode, in doc: TspDocument) -> Bool {
        guard node.kind == "code" || node.kind == "shell",
              let parent = node.parentId.flatMap({ doc.node($0) }),
              let idx = parent.children.firstIndex(of: node.id) else { return false }
        guard let next = parent.children[(idx + 1)...].lazy.compactMap({ doc.node($0) })
            .first(where: { hasVisibleContent($0, in: doc) }),
              next.kind == "ansi",
              next.props["follow"]?.boolValue == true,
              let n = next.props["preview"]?["lines"]?.intValue, n >= 1 else { return false }
        return Self.previewLineCount(next.props["text"]?.stringValue ?? "") > n
    }

    private func assemblePreview(_ shown: NSView, button: NSView?, buttonAbove: Bool) -> NSView {
        guard let button else { return shown }
        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.setHuggingPriority(.required, for: .vertical)
        if buttonAbove { stack.addArrangedSubview(button) }
        stack.addArrangedSubview(shown)
        shown.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        if !buttonAbove { stack.addArrangedSubview(button) }
        return stack
    }

    static func previewMoreLabel(hidden: Int, tail: Bool) -> String {
        let noun = hidden == 1 ? "line" : "lines"
        return tail ? "\(hidden) earlier \(noun)" : "\(hidden) more \(noun)"
    }

    /// Drawn lines in `text`, not counting a trailing newline.
    static func previewLineCount(_ text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        var count = 1
        var last: UInt8 = 0
        for byte in text.utf8 {
            if byte == 10 { count += 1 }
            last = byte
        }
        return last == 10 ? count - 1 : count
    }

    /// The first (or last) `lines` lines of `text`.
    static func previewSlice(_ text: NSAttributedString, lines: Int, fromEnd: Bool) -> NSAttributedString {
        let str = text.string as NSString
        var length = str.length
        if length > 0, str.character(at: length - 1) == 10 { length -= 1 }
        var seen = 0
        if fromEnd {
            var i = length
            while i > 0 {
                i -= 1
                if str.character(at: i) == 10 {
                    seen += 1
                    if seen == lines {
                        return text.attributedSubstring(from: NSRange(location: i + 1, length: length - i - 1))
                    }
                }
            }
        } else {
            for i in 0..<length where str.character(at: i) == 10 {
                seen += 1
                if seen == lines {
                    return text.attributedSubstring(from: NSRange(location: 0, length: i))
                }
            }
        }
        return text.attributedSubstring(from: NSRange(location: 0, length: length))
    }

    /// The preview's "N more lines" / "Show less" control.
    func buildPreviewButton(_ title: String, chevronUp: Bool, action: @escaping () -> Void) -> NSView {
        let box = TspInteractiveBox()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.wantsLayer = true
        box.layer?.backgroundColor = TspAskStyle.fill.cgColor
        box.layer?.cornerRadius = 6
        box.layer?.borderWidth = 1
        box.layer?.borderColor = TspAskStyle.hairline.cgColor
        box.onFocusTerminal = { [weak self] in self?.restoreAppropriateFirstResponder() }
        box.onClick = { _ in action() }
        let row = NSStackView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 5
        let label = makeLabel(NSAttributedString(string: title, attributes: [
            .font: TspPalette.bodyFont(size: 12, weight: .medium),
            .foregroundColor: TspPalette.muted,
        ]), selectable: false, wraps: false)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        row.addArrangedSubview(label)
        if let chevron = Self.toolSymbolImage(chevronUp ? "chevron-up" : "chevron-down", pointSize: 9) {
            let iv = TspAlignedIconView(image: chevron)
            iv.translatesAutoresizingMaskIntoConstraints = false
            iv.contentTintColor = TspPalette.muted
            row.addArrangedSubview(iv)
        }
        box.addSubview(row)
        NSLayoutConstraint.activate([
            box.heightAnchor.constraint(equalToConstant: 22),
            row.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 8),
            row.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -8),
            row.centerYAnchor.constraint(equalTo: box.centerYAnchor),
        ])
        box.setContentHuggingPriority(.required, for: .horizontal)
        return box
    }

    // MARK: - omp.run

    func buildRunBox(_ node: TspNode, doc: TspDocument, surface: TspSurface, sans: Bool, nowMs: Double) -> NSView {
        let box = FlippedView()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.wantsLayer = true
        box.layer?.backgroundColor = TspPalette.codeBg.cgColor
        box.layer?.cornerRadius = 10
        box.layer?.masksToBounds = true
        box.layer?.borderWidth = 1
        let ring: NSColor
        switch node.props["tone"]?.stringValue {
        case "error": ring = TspPalette.error.withAlphaComponent(0.45)
        case "warning": ring = TspPalette.warning.withAlphaComponent(0.45)
        default: ring = TspPalette.border
        }
        box.layer?.borderColor = ring.cgColor

        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        var previousRole: String?
        var first = true
        for cid in node.children {
            guard let child = doc.node(cid), hasVisibleContent(child, in: doc) else { continue }
            let afterStep = previousRole == "omp.tool.bash.step"
            if !first && !afterStep {
                let rule = toolHairline()
                stack.addArrangedSubview(rule)
                rule.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            }
            let insets: NSEdgeInsets
            switch child.role {
            case "omp.run.foot": insets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 10)
            case "omp.run.caption": insets = NSEdgeInsets(top: 4, left: 10, bottom: 4, right: 10)
            case "omp.tool.bash.step": insets = NSEdgeInsets(top: 4, left: 10, bottom: 0, right: 10)
            default: insets = NSEdgeInsets(top: afterStep ? 3 : 5, left: 10, bottom: 5, right: 10)
            }
            let segment = askPadded(buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs), insets)
            stack.addArrangedSubview(segment)
            segment.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            previousRole = child.role
            first = false
        }
        box.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            stack.topAnchor.constraint(equalTo: box.topAnchor),
            stack.bottomAnchor.constraint(equalTo: box.bottomAnchor),
        ])
        return box
    }

    /// The run foot's state: a live dot, ✓ or ✕ by tone, then the state text.
    func buildRunState(_ node: TspNode, sans: Bool) -> NSView {
        let tone = node.props["tone"]?.stringValue
        let color: NSColor
        let prefix: String?
        switch tone {
        case "pending": color = TspPalette.pending; prefix = "●"
        case "success": color = TspPalette.success; prefix = "✓"
        case "error": color = TspPalette.error; prefix = "✕"
        case "warning": color = TspPalette.warning; prefix = "✕"
        default: color = TspPalette.muted; prefix = nil
        }
        let font = TspPalette.bodyFont(sans: sans, size: 12, weight: .medium)
        let out = NSMutableAttributedString()
        if let prefix {
            out.append(NSAttributedString(string: prefix + " ", attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: prefix == "●" ? 8 : 11, weight: .medium),
                .foregroundColor: color,
                .baselineOffset: prefix == "●" ? 1.5 : 0,
            ]))
        }
        let text = node.props["spans"]?.arrayValue?.compactMap { $0["t"]?.stringValue }.joined()
            ?? node.props["text"]?.stringValue ?? ""
        out.append(NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color]))
        let label = makeLabel(out, selectable: false, wraps: false)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        return label
    }

    // MARK: - Body roles

    /// Status row text turns the error color on an error row.
    private func statusRowInk(_ node: TspNode, doc: TspDocument) -> NSColor {
        let rowTone = node.props["tone"]?.stringValue ?? node.parentId.flatMap { doc.node($0) }?.props["tone"]?.stringValue
        return rowTone == "error" ? TspPalette.error : TspPalette.fg
    }

    /// A text role's spans (or `text`) at a fixed size and base color.
    func toolRoleLabel(
        _ node: TspNode,
        sans: Bool,
        size: CGFloat,
        color: NSColor,
        weight: NSFont.Weight = .regular,
        mono: Bool = false,
        wraps: Bool = true,
        maxLines: Int? = nil
    ) -> NSTextField {
        let attr: NSAttributedString
        if let spans = node.props["spans"]?.arrayValue, !spans.isEmpty {
            let m = NSMutableAttributedString(attributedString: TspTextFormatter.attributedString(
                forSpans: spans, sans: sans && !mono, baseSize: size, baseColor: color
            ))
            if weight != .regular || mono {
                let font = mono ? TspPalette.monoFont(size: size) : TspPalette.bodyFont(sans: sans, size: size, weight: weight)
                m.enumerateAttribute(.font, in: NSRange(location: 0, length: m.length)) { value, range, _ in
                    guard let current = value as? NSFont, !current.fontDescriptor.symbolicTraits.contains(.monoSpace) || mono else { return }
                    m.addAttribute(.font, value: font, range: range)
                }
            }
            attr = m
        } else {
            attr = NSAttributedString(string: node.props["text"]?.stringValue ?? "", attributes: [
                .font: mono ? TspPalette.monoFont(size: size) : TspPalette.bodyFont(sans: sans, size: size, weight: weight),
                .foregroundColor: color,
            ])
        }
        let label = makeLabel(attr, selectable: true, wraps: wraps)
        if let maxLines, maxLines > 0, wraps {
            label.maximumNumberOfLines = maxLines
            label.cell?.truncatesLastVisibleLine = true
        }
        return label
    }

    /// A horizontal role row; `facts`/`progress` children are pushed to the trailing edge.
    private func buildToolRow(
        _ node: TspNode,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double,
        spacing: CGFloat,
        minHeight: CGFloat,
        baseline: Bool = false
    ) -> NSView {
        let row = NSStackView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .horizontal
        row.alignment = baseline ? .top : .centerY
        row.distribution = .fill
        row.spacing = spacing
        var pushed = false
        for cid in node.children {
            guard let child = doc.node(cid), hasVisibleContent(child, in: doc) else { continue }
            if child.kind == "spacer" {
                pushed = true
            }
            let trailingRole = child.role == "omp.tool.eval.status.facts"
                || child.role == "omp.tool.eval.status.progress"
                || (node.role == "omp.run.foot" && (child.role == "omp.run.time" || child.role == "omp.run.facts"))
            if trailingRole && !pushed {
                let spacer = NSView()
                spacer.translatesAutoresizingMaskIntoConstraints = false
                spacer.setContentHuggingPriority(.init(1), for: .horizontal)
                spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
                row.addArrangedSubview(spacer)
                pushed = true
            }
            let cv = buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs)
            if child.role == "omp.tool.eval.status.progress" {
                cv.widthAnchor.constraint(equalToConstant: 64).isActive = true
            }
            if child.kind == "text", child.props["wrap"]?.stringValue == "word" {
                cv.setContentCompressionResistancePriority(.init(1), for: .horizontal)
                cv.setContentHuggingPriority(.init(1), for: .horizontal)
            }
            row.addArrangedSubview(cv)
        }
        if minHeight > 0 {
            row.heightAnchor.constraint(greaterThanOrEqualToConstant: minHeight).isActive = true
        }
        return row
    }

    private func buildToolColumn(
        _ node: TspNode,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double,
        spacing: CGFloat
    ) -> NSView {
        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = spacing
        for cid in node.children {
            guard let child = doc.node(cid), hasVisibleContent(child, in: doc) else { continue }
            let cv = buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs)
            stack.addArrangedSubview(cv)
            pinVerticalChildWidth(cv, node: child, to: stack)
        }
        return stack
    }

    private func buildToolFlow(
        _ node: TspNode,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double,
        hSpacing: CGFloat,
        vSpacing: CGFloat
    ) -> NSView {
        let flow = TspFlowView(hSpacing: hSpacing, vSpacing: vSpacing)
        for cid in node.children {
            guard let child = doc.node(cid), hasVisibleContent(child, in: doc) else { continue }
            flow.addItem(buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs))
        }
        return flow
    }

    /// A file row: its `path` span split into dim directory and bold name; clicking opens `href`.
    private func buildToolFileRow(_ node: TspNode, doc: TspDocument, surface: TspSurface, sans: Bool, nowMs: Double) -> NSView {
        let row = NSStackView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        for cid in node.children {
            guard let child = doc.node(cid), hasVisibleContent(child, in: doc) else { continue }
            if child.kind == "text", child.role == nil,
               let spans = child.props["spans"]?.arrayValue, spans.count == 1,
               spans[0]["s"]?.stringValue == "path", let path = spans[0]["t"]?.stringValue {
                let label = makeLabel(Self.toolTargetAttributed(path, kind: "path", sans: sans), selectable: false, wraps: false)
                label.setContentCompressionResistancePriority(.init(200), for: .horizontal)
                row.addArrangedSubview(label)
            } else {
                row.addArrangedSubview(buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs))
            }
        }
        row.heightAnchor.constraint(greaterThanOrEqualToConstant: 20).isActive = true
        guard node.props["actions"] == nil, let url = Self.toolOpenURL(node) else { return row }
        let tap = TspInteractiveBox()
        tap.translatesAutoresizingMaskIntoConstraints = false
        tap.onFocusTerminal = { [weak self] in self?.restoreAppropriateFirstResponder() }
        tap.onClick = { _ in NSWorkspace.shared.open(url) }
        tap.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: tap.leadingAnchor),
            row.trailingAnchor.constraint(lessThanOrEqualTo: tap.trailingAnchor),
            row.topAnchor.constraint(equalTo: tap.topAnchor),
            row.bottomAnchor.constraint(equalTo: tap.bottomAnchor),
        ])
        return tap
    }

    /// A web source: domain badge on the leading edge, linked title + host line + excerpt stacked beside it.
    private func buildToolSource(_ node: TspNode, doc: TspDocument, surface: TspSurface, sans: Bool, nowMs: Double) -> NSView {
        let folded: Bool
        if case .folded = disclosureState(for: node, in: doc) { folded = true } else { folded = false }
        let children = node.children.compactMap { doc.node($0) }.filter { hasVisibleContent($0, in: doc) }
        let leading = NSStackView()
        leading.translatesAutoresizingMaskIntoConstraints = false
        leading.orientation = .horizontal
        leading.alignment = .centerY
        leading.spacing = 6
        leading.setContentHuggingPriority(.required, for: .horizontal)
        leading.setContentCompressionResistancePriority(.required, for: .horizontal)

        let body = NSStackView()
        body.translatesAutoresizingMaskIntoConstraints = false
        body.orientation = .vertical
        body.alignment = .leading
        body.spacing = 2

        var titleView: NSView?
        var textIndex = 0
        for child in children {
            if child.role == "omp.tool.excerpt" && folded { continue }
            if child.kind == "text" {
                textIndex += 1
                if textIndex == 1 {
                    let title = toolRoleLabel(child, sans: sans, size: 12.5, color: TspPalette.fg, wraps: false)
                    title.setContentCompressionResistancePriority(.init(150), for: .horizontal)
                    body.addArrangedSubview(title)
                    title.widthAnchor.constraint(lessThanOrEqualTo: body.widthAnchor).isActive = true
                    titleView = title
                } else {
                    let cv = buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs)
                    body.addArrangedSubview(cv)
                    pinVerticalChildWidth(cv, node: child, to: body)
                }
            } else {
                leading.addArrangedSubview(buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs))
            }
        }

        let content: NSView
        if leading.arrangedSubviews.isEmpty {
            content = body
        } else {
            let box = FlippedView()
            box.translatesAutoresizingMaskIntoConstraints = false
            box.addSubview(leading)
            box.addSubview(body)
            var constraints: [NSLayoutConstraint] = [
                leading.leadingAnchor.constraint(equalTo: box.leadingAnchor),
                body.leadingAnchor.constraint(equalTo: leading.trailingAnchor, constant: 8),
                body.trailingAnchor.constraint(equalTo: box.trailingAnchor),
                body.topAnchor.constraint(equalTo: box.topAnchor),
                body.bottomAnchor.constraint(equalTo: box.bottomAnchor),
                leading.topAnchor.constraint(greaterThanOrEqualTo: box.topAnchor),
                leading.bottomAnchor.constraint(lessThanOrEqualTo: box.bottomAnchor),
            ]
            if let titleView {
                let align = leading.centerYAnchor.constraint(equalTo: titleView.centerYAnchor, constant: -0.5)
                align.priority = .init(900)
                constraints.append(align)
            } else {
                constraints.append(leading.topAnchor.constraint(equalTo: box.topAnchor))
            }
            NSLayoutConstraint.activate(constraints)
            content = box
        }

        guard node.props["actions"] == nil, let url = Self.toolOpenURL(node) else { return content }
        let tap = TspInteractiveBox()
        tap.translatesAutoresizingMaskIntoConstraints = false
        tap.onFocusTerminal = { [weak self] in self?.restoreAppropriateFirstResponder() }
        tap.onClick = { _ in NSWorkspace.shared.open(url) }
        tap.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: tap.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: tap.trailingAnchor),
            content.topAnchor.constraint(equalTo: tap.topAnchor),
            content.bottomAnchor.constraint(equalTo: tap.bottomAnchor),
        ])
        return tap
    }

    private func buildToolDiagnostics(_ node: TspNode, doc: TspDocument, surface: TspSurface, sans: Bool, nowMs: Double) -> NSView {
        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        if let head = node.props["head"]?.arrayValue, !head.isEmpty {
            stack.addArrangedSubview(makeLabel(TspTextFormatter.attributedString(
                forSpans: head, sans: sans, baseSize: 12, baseColor: TspPalette.muted
            ), selectable: false, wraps: false))
        } else if let head = node.props["head"]?.stringValue ?? node.props["title"]?.stringValue, !head.isEmpty {
            stack.addArrangedSubview(makeLabel(NSAttributedString(string: head, attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 12), .foregroundColor: TspPalette.muted,
            ]), selectable: false, wraps: false))
        }
        for cid in node.children {
            guard let child = doc.node(cid), hasVisibleContent(child, in: doc) else { continue }
            let cv = buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs)
            stack.addArrangedSubview(cv)
            pinVerticalChildWidth(cv, node: child, to: stack)
        }
        return stack
    }

    private func buildToolChip(_ node: TspNode, sans: Bool) -> NSView {
        let text = node.props["spans"]?.arrayValue?.compactMap { $0["t"]?.stringValue }.joined()
            ?? node.props["text"]?.stringValue ?? ""
        return toolPill(text, color: TspPalette.muted, sans: sans, height: 20)
    }

    // MARK: - Small pieces

    /// A compact pill (badges, chips, the exit chip).
    func toolPill(_ text: String, color: NSColor, sans: Bool, height: CGFloat = 18) -> NSView {
        let pill = FlippedView()
        pill.translatesAutoresizingMaskIntoConstraints = false
        pill.wantsLayer = true
        pill.layer?.backgroundColor = TspAskStyle.fill.cgColor
        pill.layer?.cornerRadius = 6
        pill.layer?.borderWidth = 1
        pill.layer?.borderColor = TspAskStyle.hairline.cgColor
        let label = makeLabel(NSAttributedString(string: text, attributes: [
            .font: TspPalette.bodyFont(sans: sans, size: 11, weight: .medium),
            .foregroundColor: color,
        ]), selectable: false, wraps: false)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        pill.addSubview(label)
        NSLayoutConstraint.activate([
            pill.heightAnchor.constraint(equalToConstant: height),
            label.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 6),
            label.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -6),
            label.centerYAnchor.constraint(equalTo: pill.centerYAnchor, constant: -1),
        ])
        pill.setContentHuggingPriority(.required, for: .horizontal)
        pill.setContentCompressionResistancePriority(.init(700), for: .horizontal)
        return pill
    }

    private func buildToolHoverButton(
        label: String?,
        keys: [String],
        sans: Bool,
        icon: String? = nil,
        action: @escaping (NSEvent, NSView) -> Void
    ) -> NSView {
        let box = TspInteractiveBox()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.wantsLayer = true
        box.layer?.backgroundColor = TspAskStyle.fill.cgColor
        box.layer?.cornerRadius = 6
        box.onFocusTerminal = { [weak self] in self?.restoreAppropriateFirstResponder() }
        box.onClick = { [weak box] event in
            guard let box else { return }
            action(event, box)
        }
        let row = NSStackView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 4
        if let icon, let image = Self.toolSymbolImage(icon, pointSize: 10) {
            let iv = TspAlignedIconView(image: image)
            iv.translatesAutoresizingMaskIntoConstraints = false
            iv.contentTintColor = TspPalette.muted
            row.addArrangedSubview(iv)
            box.toolTip = "Copy command"
        }
        if let label {
            let field = makeLabel(NSAttributedString(string: label, attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 11.5, weight: .medium),
                .foregroundColor: TspPalette.muted,
            ]), selectable: false, wraps: false)
            field.setContentCompressionResistancePriority(.required, for: .horizontal)
            row.addArrangedSubview(field)
        }
        for key in keys {
            row.addArrangedSubview(makeLabel(NSAttributedString(string: key, attributes: [
                .font: TspPalette.monoFont(size: 10),
                .foregroundColor: TspPalette.dim,
            ]), selectable: false, wraps: false))
        }
        box.addSubview(row)
        NSLayoutConstraint.activate([
            box.heightAnchor.constraint(equalToConstant: 20),
            row.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 6),
            row.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -6),
            row.centerYAnchor.constraint(equalTo: box.centerYAnchor),
        ])
        box.setContentHuggingPriority(.required, for: .horizontal)
        return box
    }

    func toolHairline() -> NSView {
        let line = NSView()
        line.translatesAutoresizingMaskIntoConstraints = false
        line.wantsLayer = true
        line.layer?.backgroundColor = TspAskStyle.hairline.cgColor
        line.heightAnchor.constraint(equalToConstant: 1).isActive = true
        return line
    }

    /// An inline tool's body: indented behind a hairline on its leading edge.
    private func toolInlineIndent(_ content: NSView) -> NSView {
        let box = FlippedView()
        box.translatesAutoresizingMaskIntoConstraints = false
        let rule = NSView()
        rule.translatesAutoresizingMaskIntoConstraints = false
        rule.wantsLayer = true
        rule.layer?.backgroundColor = TspAskStyle.hairline.cgColor
        content.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(rule)
        box.addSubview(content)
        NSLayoutConstraint.activate([
            rule.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 7),
            rule.widthAnchor.constraint(equalToConstant: 1),
            rule.topAnchor.constraint(equalTo: box.topAnchor),
            rule.bottomAnchor.constraint(equalTo: box.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: rule.trailingAnchor, constant: 14),
            content.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            content.topAnchor.constraint(equalTo: box.topAnchor),
            content.bottomAnchor.constraint(equalTo: box.bottomAnchor),
        ])
        return box
    }

    private func trailingAligned(_ content: NSView) -> NSView {
        let box = FlippedView()
        box.translatesAutoresizingMaskIntoConstraints = false
        content.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(content)
        NSLayoutConstraint.activate([
            content.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            content.leadingAnchor.constraint(greaterThanOrEqualTo: box.leadingAnchor),
            content.topAnchor.constraint(equalTo: box.topAnchor),
            content.bottomAnchor.constraint(equalTo: box.bottomAnchor),
        ])
        return box
    }
}
