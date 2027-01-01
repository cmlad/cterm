import AppKit

extension TspSurfaceView {
    // MARK: - Kind Renderers

    func buildView(
        for node: TspNode,
        in doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double
    ) -> NSView {
        let content: NSView
        if node.role == "omp.welcome" {
            content = buildWelcome(node, doc: doc, sans: sans)
        } else if node.role?.hasPrefix("omp.notice.") == true {
            content = buildNotice(node, doc: doc, sans: sans)
        } else if node.role == "omp.recap" {
            content = buildRecap(node, doc: doc, sans: sans)
        } else if isCompactionNode(node, in: doc) {
            content = buildCompaction(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
        } else if node.role?.hasPrefix("omp.marker.") == true {
            content = buildRequestMarker(node, doc: doc, sans: sans)
        } else if node.role == "omp.hud.seg" {
            content = buildHudSeg(node, doc: doc, sans: sans)
        } else if node.role == "omp.composer.line" {
            content = buildComposerLine(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
        } else if node.role == "omp.composer.bar" {
            content = buildComposerBar(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
        } else if node.role == "omp.composer.chip" {
            content = buildComposerChip(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
        } else if node.role == "omp.composer.model" {
            let modelView = buildComposerModel(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
            if modelView.identifier == nil {
                modelView.identifier = NSUserInterfaceItemIdentifier("tsp:\(node.id)")
            }
            return modelView
        } else if node.role == "omp.composer.effort" {
            content = buildComposerEffort(node, doc: doc, sans: sans)
        } else if node.role == "omp.turn.usage" || node.role == "omp.user.tools" {
            content = buildTurnActionOverlay(
                node,
                copyOnly: node.role == "omp.turn.usage",
                doc: doc,
                surface: surface,
                sans: sans,
                nowMs: nowMs
            ) ?? NSView()
        } else if let toolsView = buildToolsRole(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs) {
            content = toolsView
        } else if let agentView = buildAgentRole(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs) {
            content = agentView
        } else if let askView = buildAskRole(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs) {
            content = askView
        } else if let usageView = buildUsageRole(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs) {
            content = usageView
        } else if node.kind == "row" && node.role == "omp.btn" {
            content = buildOmpButtonRow(node, doc: doc, sans: sans)
        } else {
            switch node.kind {
            case "col":
                content = buildStack(node, orientation: .vertical, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
            case "row":
                content = buildStack(node, orientation: .horizontal, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
            case "card", "overlay":
                content = buildCard(node, isOverlay: node.kind == "overlay", doc: doc, surface: surface, sans: sans, nowMs: nowMs)
            case "section":
            content = buildSection(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
        case "rule":
            content = buildRule()
        case "spacer":
            content = buildSpacer(node)
        case "scroll":
            content = buildScrollBox(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
        case "empty":
            content = buildEmpty(node, sans: sans)
        case "text":
            content = buildText(node, in: doc, sans: sans)
        case "md":
            content = buildMarkdown(node, sans: sans)
        case "doc":
            content = buildDoc(node, doc: doc, surface: surface, sans: sans)
        case "code":
            content = buildCode(node, doc: doc, surface: surface)
        case "shell":
            content = buildCode(Self.shellCodeNode(node), doc: doc, surface: surface)
        case "diff":
            content = buildDiff(node, doc: doc)
        case "ansi":
            content = buildAnsi(node, doc: doc, surface: surface)
        case "rows":
            content = buildRows(node)
        case "kv":
            content = buildKV(node, sans: sans)
        case "stats":
            content = buildStats(node, sans: sans)
        case "table":
            content = buildTable(node, sans: sans)
        case "tree":
            content = buildTree(node, surface: surface, sans: sans)
        case "chart":
            content = buildChart(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
        case "json":
            content = buildJson(node)
        case "badge":
            content = buildBadge(node, sans: sans)
        case "kbd":
            content = buildKbd(node)
        case "icon":
            content = buildIcon(node)
        case "image":
            content = buildImage(node)
        case "list":
            content = buildList(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
        case "picker":
            content = buildPicker(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
        case "item":
            content = buildItem(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
        case "tabs":
            content = buildTabs(node, surface: surface, sans: sans)
        case "spinner":
            content = buildSpinner(node)
        case "shimmer":
            content = buildShimmer(node, sans: sans)
        case "elapsed":
            content = buildElapsed(node, nowMs: nowMs)
        case "rate":
            content = buildRate(node)
        case "progress", "meter":

            content = buildMeter(node, sans: sans)
        case "effort":
            content = buildEffort(node, sans: sans)
        case "editor", "input":
            content = buildEditor(node, doc: doc, surface: surface, sans: sans)
        case "button":
            content = buildButton(node, doc: doc, surface: surface, sans: sans)
        case "menu":
            content = buildMenu(node, doc: doc, surface: surface, sans: sans)
        case "buttons":
            content = buildStack(node, orientation: .horizontal, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
        case "status":
            content = buildStack(node, orientation: .horizontal, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
        case "seg":
            content = buildSeg(node, sans: sans)
        case "toast":
            content = buildToast(node, sans: sans)
        case "tool":
            content = buildTool(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
        case "checklist":
            content = buildChecklist(node, doc: doc, surface: surface, sans: sans)
        case "agent":
            content = buildAgent(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
            default:
                content = buildUnknownKind(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
            }
        }
        // A tool's `title` is its head verb, not a tooltip.
        if node.kind != "tool", let tooltip = node.props["title"]?.stringValue, !tooltip.isEmpty {
            if isBuildingDock {
                content.toolTip = tooltip
            } else {
                content.tspDynamicToolTip = tooltip
            }
        }

        // A tab click selects its tab (the strip's `actions.click` names that event); a disabled
        // control takes no clicks. The git seg's own chip copies the branch; its counts stay inert.
        if node.role == "omp.composer.context" || node.kind == "tabs" || node.kind == "menu"
            || node.props["disabled"]?.boolValue == true
            || node.props["disabled"]?.stringValue != nil
            || (node.kind == "seg" && Self.isGitBranchSeg(node)) {
            if content.identifier == nil {
                content.identifier = NSUserInterfaceItemIdentifier("tsp:\(node.id)")
            }
            return content
        }
        let result = attachActionsIfNeeded(content, node: node, surface: surface)
        if result.identifier == nil {
            result.identifier = NSUserInterfaceItemIdentifier("tsp:\(node.id)")
        }
        return result
    }

    func gapPoints(_ raw: String?) -> CGFloat {
        switch raw {
        case "none": return 0
        case "xs": return 3
        case "sm": return 5
        case "md": return 8
        case "lg": return 12
        default: return 5
        }
    }

    func buildStack(
        _ node: TspNode,
        orientation: NSUserInterfaceLayoutOrientation,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double
    ) -> NSView {
        if node.role == "omp.secret-paste.value" {
            // head · censor · tail are one masked token split into mono runs: separate labels would
            // read as three words (row gap plus each field's padding), so draw them as one label.
            // The censor is random filler for the hidden middle; dim it and set each part off with a
            // dimmed `…` so the filler never reads as part of the secret.
            let attr = NSMutableAttributedString()
            let size: CGFloat = isBuildingDock ? 14 : 13
            for child in node.children.compactMap({ doc.node($0) }) {
                guard let spans = child.props["spans"]?.arrayValue else { continue }
                if attr.length > 0 {
                    attr.append(NSAttributedString(string: "…", attributes: [
                        .font: TspPalette.monoFont(size: size),
                        .foregroundColor: TspPalette.muted,
                    ]))
                }
                attr.append(TspTextFormatter.attributedString(
                    forSpans: spans,
                    sans: sans,
                    baseSize: size,
                    baseColor: child.role == "omp.secret-paste.censor" ? TspPalette.muted : TspPalette.color(forTone: nil)
                ))
            }
            return makeLabel(attr, selectable: true, wraps: false)
        }
        let isWorkingRow = (orientation == .horizontal && node.role == "omp.working")
        var visibleChildren = node.children.compactMap { doc.node($0) }.filter { child in
            if orientation == .vertical {
                if (node.role == "omp.welcome.block" || isBuildingDock) && child.kind == "spacer" {
                    return false
                }
                return hasVisibleContent(child, in: doc)
            }
            if (child.props["grow"]?.numberValue ?? 0) > 0 {
                return !child.isHidden
            }
            return hasVisibleContent(child, in: doc)
        }
        // Empty flex spacer containers (e.g. `row { grow: 1 }` in `omp.working`) or empty stacks
        // must never become vertically unconstrained NSStackViews that bloat dock or main height.
        if visibleChildren.isEmpty {
            let empty = NSView()
            empty.translatesAutoresizingMaskIntoConstraints = false
            let isFlex = (node.props["grow"]?.numberValue ?? 0) > 0
            empty.setContentHuggingPriority(isFlex ? .init(1) : .required, for: .horizontal)
            empty.setContentCompressionResistancePriority(.init(1), for: .horizontal)
            let zeroH = empty.heightAnchor.constraint(equalToConstant: 0)
            zeroH.priority = (orientation == .horizontal || isFlex) ? .defaultLow : .required
            zeroH.isActive = true
            if !isFlex {
                let zeroW = empty.widthAnchor.constraint(equalToConstant: 0)
                zeroW.priority = .defaultLow
                zeroW.isActive = true
            }
            return empty
        }
        if isWorkingRow {
            let hasWorkingLabel = visibleChildren.contains { child in
                child.role == "omp.working.label"
                    && !plainText(of: child).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            if !hasWorkingLabel {
                visibleChildren.removeAll { child in
                    child.role == "omp.working.sep" || child.role == "omp.working.label"
                }
            }
        }

        if orientation == .horizontal && node.props["wrap"]?.boolValue == true {
            let hGap = gapPoints(node.props["gap"]?.stringValue)
            let flow = TspFlowView(hSpacing: hGap, vSpacing: 4)
            for child in visibleChildren {
                let cv = buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs)
                // Text paste previews have no intrinsic width; give each half the row so `TspFlowView`
                // never freezes them at the narrow "+N lines" / "#1" width.
                let fraction: CGFloat? = isTextPasteChip(child, in: doc) ? 0.5 : nil
                flow.addItem(cv, widthFraction: fraction)
            }
            return flow
        }

        let isHudStatusRow = orientation == .horizontal
            && (isWorkingRow || node.role == "omp.hud.status" || node.role == "omp.working.stop")
        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = orientation
        stack.spacing = gapPoints(node.props["gap"]?.stringValue)
        // Working / HUD status rows truncate their long label (`…`) rather than overflowing past
        // their trailing edge onto the adjacent todo pill or outside the dock.
        stack.setClippingResistancePriority(isHudStatusRow ? .init(999) : .init(1), for: .horizontal)
        stack.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        // A row hugging its children at `.required` squeezes every child down to the shortest one
        // (e.g. 13.5pt labels clipped to an 11.5pt mono timer); stay below label compression (750).
        stack.setHuggingPriority(orientation == .horizontal ? .init(740) : .required, for: .vertical)
        if orientation == .horizontal {
            switch node.props["align"]?.stringValue {
            case "center": stack.alignment = .centerY
            case "end": stack.alignment = .bottom
            case "start": stack.alignment = .top
            default: stack.alignment = .centerY
            }
        } else {
            stack.alignment = .leading
        }
        let isAssistantTurn = (orientation == .vertical && node.role == "omp.assistant")
        let assistantHPad: CGFloat = isAssistantTurn ? 8 : 0
        if isAssistantTurn {
            stack.edgeInsets = NSEdgeInsets(top: 1, left: assistantHPad, bottom: 0, right: assistantHPad)
        } else if node.role == "omp.welcome.block" {
            stack.spacing = 8
        } else if isWorkingRow {
            stack.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
        }

        var assistantUsageNode: TspNode?
        for child in visibleChildren {
            if isAssistantTurn && child.role == "omp.turn.usage" {
                assistantUsageNode = child
                continue
            }
            let cv = buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs)
            var arranged = cv
            if (isWorkingRow || (orientation == .horizontal && node.role == "omp.working.stop")),
               let label = arranged as? NSTextField {
                // Mixed mono/sans/braille sizes: center each glyph band, not each line box.
                arranged = Self.inkCenteredWrapper(for: label, kind: child.kind)
            }
            stack.addArrangedSubview(arranged)
            if orientation == .vertical {
                pinVerticalChildWidth(arranged, node: child, to: stack, inset: assistantHPad * 2)
            } else {
                let isEditor = child.kind == "editor" || child.kind == "input"
                let grows = (child.props["grow"]?.numberValue ?? 0) > 0 || isEditor
                if isEditor && visibleChildren.count == 1 {
                    cv.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
                } else if grows {
                    cv.setContentHuggingPriority(.init(1), for: .horizontal)
                    cv.setContentCompressionResistancePriority(.init(1), for: .horizontal)
                } else if isHudStatusRow && (child.role == "omp.working.label" || child.kind == "shimmer") {
                    cv.setContentHuggingPriority(.defaultHigh, for: .horizontal)
                    cv.setContentCompressionResistancePriority(.init(50), for: .horizontal)
                    arranged.setContentCompressionResistancePriority(.init(50), for: .horizontal)
                } else if isHudStatusRow && (child.role == "omp.working.stop"
                    || child.kind == "spinner"
                    || child.kind == "elapsed"
                    || child.role == "omp.working.sep"
                    || node.role == "omp.working.stop") {
                    cv.setContentHuggingPriority(.required, for: .horizontal)
                    cv.setContentCompressionResistancePriority(.required, for: .horizontal)
                    arranged.setContentCompressionResistancePriority(.required, for: .horizontal)
                } else {
                    cv.setContentHuggingPriority(.defaultHigh, for: .horizontal)
                    let existingComp = cv.contentCompressionResistancePriority(for: .horizontal).rawValue
                    cv.setContentCompressionResistancePriority(.init(min(existingComp, 200)), for: .horizontal)
                }
                if isTextPasteChip(child, in: doc) {
                    // Text paste previews have no intrinsic width; without a floor they collapse to
                    // a few glyphs. Aim for half the row, yielding when several chips share it.
                    let half = cv.widthAnchor.constraint(equalTo: stack.widthAnchor, multiplier: 0.5)
                    half.priority = .init(700)
                    half.isActive = true
                }
            }
        }
        let isUserBadges = orientation == .horizontal && node.role == "omp.user.badges"
        if orientation == .horizontal && !isUserBadges && node.props["justify"]?.stringValue == "end" {
            // `justify: end` (e.g. the background agents/jobs HUD) right-aligns the row's content.
            let leadingSpacer = NSView()
            leadingSpacer.translatesAutoresizingMaskIntoConstraints = false
            leadingSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
            leadingSpacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
            let zeroH = leadingSpacer.heightAnchor.constraint(equalToConstant: 0)
            zeroH.priority = .defaultLow
            zeroH.isActive = true
            stack.insertArrangedSubview(leadingSpacer, at: 0)
        }
        if orientation == .horizontal && (node.role == "omp.composer.chips" || isUserBadges) {
            // Keep fixed-size attachment chips and user reaction/status badges left-aligned instead of stretching.
            let trailingSpacer = NSView()
            trailingSpacer.translatesAutoresizingMaskIntoConstraints = false
            trailingSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
            trailingSpacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
            let zeroH = trailingSpacer.heightAnchor.constraint(equalToConstant: 0)
            zeroH.priority = .defaultLow
            zeroH.isActive = true
            stack.addArrangedSubview(trailingSpacer)

        }
        if let assistantUsageNode,
           let pill = buildTurnActionOverlay(
               assistantUsageNode,
               copyOnly: true,
               doc: doc,
               surface: surface,
               sans: sans,
               nowMs: nowMs
           ) {
            let wrapper = TspHoverRevealContainer()
            wrapper.translatesAutoresizingMaskIntoConstraints = false
            wrapper.revealedView = pill
            wrapper.addSubview(stack)
            wrapper.addSubview(pill)
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor),
                stack.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor),
                stack.topAnchor.constraint(equalTo: wrapper.topAnchor),
                stack.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor),
                pill.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor, constant: -assistantHPad),
                pill.topAnchor.constraint(equalTo: stack.bottomAnchor, constant: -3),
            ])
            return wrapper
        }
        return stack
    }

    /// Whether `node` is a text-paste composer chip (an `omp.composer.chip` with no image child).
    private func isTextPasteChip(_ node: TspNode, in doc: TspDocument) -> Bool {
        node.role == "omp.composer.chip"
            && !node.children.contains(where: { doc.node($0)?.kind == "image" })
    }

    func plainText(of node: TspNode) -> String {
        if let spans = node.props["spans"]?.arrayValue, !spans.isEmpty {
            return spans.compactMap { $0["t"]?.stringValue }.joined()
        }
        return node.props["text"]?.stringValue ?? ""
    }

    func findDescendant(in doc: TspDocument, root: TspNode, matching: (TspNode) -> Bool) -> TspNode? {
        if matching(root) { return root }
        for cid in root.children {
            guard let child = doc.node(cid) else { continue }
            if let found = findDescendant(in: doc, root: child, matching: matching) {
                return found
            }
        }
        return nil
    }

    /// Flat, understated welcome block: `omp <version>` on line 1, tip text on line 2, no bold, no bubbles.
    func buildWelcome(_ node: TspNode, doc: TspDocument, sans: Bool) -> NSView {
        let wordmark = findDescendant(in: doc, root: node) { $0.role == "omp.welcome.wordmark" }.map(plainText) ?? "omp"
        let version = findDescendant(in: doc, root: node) { $0.role == "omp.welcome.version" }.map(plainText) ?? ""
        let tipNode = findDescendant(in: doc, root: node) { $0.role == "omp.welcome.tip-text" }
        let tip = tipNode.map(spacedPlainText) ?? ""

        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 3
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 8, bottom: 2, right: 8)

        let headerText = version.isEmpty ? wordmark : "\(wordmark) \(version)"
        stack.addArrangedSubview(makeLabel(NSAttributedString(string: headerText, attributes: [
            .font: TspPalette.bodyFont(sans: sans, size: 13, weight: .regular),
            .foregroundColor: TspPalette.muted,
        ])))

        if !tip.isEmpty {
            // Tips carry markdown-style `code` spans (e.g. "Type `/` to browse commands").
            let tipLabel = makeLabel(TspTextFormatter.inlineMarkdown(
                tip, sans: sans, size: 12.5, weight: .regular, color: TspPalette.dim
            ))
            stack.addArrangedSubview(tipLabel)
            tipLabel.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -16).isActive = true
        }
        return stack
    }

    /// Span text with `icon` spans separated from neighbouring words by single spaces.
    func spacedPlainText(of node: TspNode) -> String {
        guard let spans = node.props["spans"]?.arrayValue, !spans.isEmpty else { return plainText(of: node) }
        var out = ""
        var previousWasIcon = false
        for span in spans {
            guard let text = span["t"]?.stringValue, !text.isEmpty else { continue }
            let isIcon = (span["s"]?.stringValue ?? "").split(separator: " ").contains("icon")
            if (isIcon || previousWasIcon), let last = out.last, !last.isWhitespace, text.first?.isWhitespace == false {
                out += " "
            }
            out += text
            previousWasIcon = isIcon
        }
        return out
    }

    /// Understated notice block (e.g. `omp.notice.info` update banner): icon column, title on line 1,
    /// detail below it; every text line hangs at the title's leading edge.
    func buildNotice(_ node: TspNode, doc: TspDocument, sans: Bool) -> NSView {
        let iconNode = node.children.compactMap { doc.node($0) }.first { $0.kind == "icon" }
        let textNode = node.children.compactMap { doc.node($0) }.first { $0.kind == "text" || $0.kind == "md" }

        var titleStr = ""
        let bodyAttr = NSMutableAttributedString()

        if let spans = textNode?.props["spans"]?.arrayValue, !spans.isEmpty {
            let firstText = spans[0]["t"]?.stringValue ?? ""
            if spans.count > 1 {
                // `Title · detail` banners split onto two lines; `Read <path> · 43 lines` stays one line.
                let splitsTitle = spans[1]["t"]?.stringValue?.drop { $0 == " " }.hasPrefix("·") == true
                if splitsTitle {
                    titleStr = firstText
                } else {
                    bodyAttr.append(NSAttributedString(string: firstText, attributes: [
                        .font: TspPalette.bodyFont(sans: sans, size: 12, weight: .regular),
                        .foregroundColor: TspPalette.muted,
                    ]))
                }
                for spanVal in spans.dropFirst() {
                    guard var t = spanVal["t"]?.stringValue, !t.isEmpty else { continue }
                    if bodyAttr.length == 0 {
                        // The body starts its own line: drop the title separator (`·`) and spacing.
                        t = String(t.drop { $0 == " " || $0 == "·" })
                        guard !t.isEmpty else { continue }
                    }
                    let tokens = (spanVal["s"]?.stringValue ?? "").split(separator: " ").map(String.init)
                    let isCode = tokens.contains("code") || tokens.contains("mono")
                    let isPath = tokens.contains("path")
                    var attrs: [NSAttributedString.Key: Any] = [
                        .font: isCode || isPath ? TspPalette.monoFont(size: 11.5) : TspPalette.bodyFont(sans: sans, size: 12, weight: .regular),
                        .foregroundColor: isCode || isPath ? TspPalette.muted : TspPalette.dim,
                    ]
                    if isCode { attrs[.backgroundColor] = TspPalette.pillBg }
                    bodyAttr.append(NSAttributedString(string: t, attributes: attrs))
                }
            } else {
                let parts = firstText.components(separatedBy: " · ")
                if parts.count >= 2 {
                    titleStr = parts[0]
                    bodyAttr.append(NSAttributedString(string: parts.dropFirst().joined(separator: " · "), attributes: [
                        .font: TspPalette.bodyFont(sans: sans, size: 12, weight: .regular),
                        .foregroundColor: TspPalette.dim,
                    ]))
                } else {
                    titleStr = firstText
                }
            }
        } else if let raw = textNode?.props["text"]?.stringValue {
            titleStr = raw
        }

        let textStack = NSStackView()
        textStack.translatesAutoresizingMaskIntoConstraints = false
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2
        textStack.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        if !titleStr.isEmpty {
            let titleLabel = makeLabel(NSAttributedString(string: strippedDecorativeSymbols(titleStr), attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 12, weight: .regular),
                .foregroundColor: TspPalette.muted,
                .paragraphStyle: TspPalette.bodyParagraphStyle(lineSpacing: 3),
            ]))
            textStack.addArrangedSubview(titleLabel)
            titleLabel.widthAnchor.constraint(equalTo: textStack.widthAnchor).isActive = true
        }
        if bodyAttr.length > 0 {
            let bodyLabel = makeLabel(bodyAttr)
            textStack.addArrangedSubview(bodyLabel)
            bodyLabel.widthAnchor.constraint(equalTo: textStack.widthAnchor).isActive = true
        }

        let row = FlippedView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        row.addSubview(textStack)
        // Icon sits in its own column, top-aligned with the first text line (omp sends `align: start`).
        var textLeading: CGFloat = 8
        if let iconNode {
            let tone = iconNode.props["tone"]?.stringValue ?? node.props["tone"]?.stringValue
            let iconColor = (tone == "warning" || tone == "error") ? TspPalette.color(forTone: tone) : TspPalette.dim
            let icon = buildIcon(iconNode, overrideColor: iconColor, pointSize: 12)
            icon.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(icon)
            var iconConstraints = [
                icon.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 8),
                icon.topAnchor.constraint(equalTo: row.topAnchor, constant: 2),
            ]
            if icon is NSImageView {
                iconConstraints.append(icon.widthAnchor.constraint(equalToConstant: 14))
            }
            NSLayoutConstraint.activate(iconConstraints)
            textLeading += 19
        }
        NSLayoutConstraint.activate([
            textStack.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: textLeading),
            textStack.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -8),
            textStack.topAnchor.constraint(equalTo: row.topAnchor),
            textStack.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -2),
        ])
        return row
    }

    /// Understated recap line (`omp.recap`), prefixed with `Recap: ` at normal text width and muted gray.
    func buildRecap(_ node: TspNode, doc: TspDocument, sans: Bool) -> NSView {
        let children = node.children.compactMap { doc.node($0) }.filter { !$0.isHidden }
        let textNode = children.first { $0.kind == "text" || $0.kind == "md" }
        let recapText = (textNode.map(plainText) ?? node.props["text"]?.stringValue ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let insideAssistant = isInsideAssistantTurn(node, in: doc)
        let hPad: CGFloat = insideAssistant ? 0 : 8

        let displayText: String
        if recapText.isEmpty {
            displayText = ""
        } else if recapText.lowercased().hasPrefix("recap:") {
            displayText = recapText
        } else {
            displayText = "Recap: \(recapText)"
        }

        let attr = NSAttributedString(string: displayText, attributes: [
            .font: TspPalette.bodyFont(sans: sans, size: 12, weight: .regular),
            .foregroundColor: TspPalette.dim,
            .paragraphStyle: TspPalette.bodyParagraphStyle(lineSpacing: 3.5),
        ])

        let wrap = FlippedView()
        wrap.translatesAutoresizingMaskIntoConstraints = false
        let lbl = makeLabel(attr, selectable: true, wraps: true)
        wrap.addSubview(lbl)
        NSLayoutConstraint.activate([
            lbl.leadingAnchor.constraint(equalTo: wrap.leadingAnchor, constant: hPad),
            lbl.trailingAnchor.constraint(equalTo: wrap.trailingAnchor, constant: -hPad),
            lbl.topAnchor.constraint(equalTo: wrap.topAnchor, constant: 2),
            lbl.bottomAnchor.constraint(equalTo: wrap.bottomAnchor, constant: -2),
        ])
        return wrap
    }

    func strippedDecorativeSymbols(_ raw: String) -> String {
        let filteredScalars = raw.unicodeScalars.filter { scalar in
            let v = scalar.value
            // Strip Nerd Font BMP & Supplementary Plane 15/16 PUA glyphs, variation selectors,
            // and dingbat/snowflake/asterisk markers that wrap compaction labels.
            if v >= 0xE000 && v <= 0xF8FF { return false }
            if v >= 0xF0000 && v <= 0xFFFFD { return false }
            if v >= 0x100000 && v <= 0x10FFFD { return false }
            if v == 0xFE0E || v == 0xFE0F { return false }
            if v >= 0x2720 && v <= 0x274F { return false }
            if v == 0x2299 || v == 0x25C6 || v == 0x25C7 || v == 0x273B || v == 0x273D { return false }
            return true
        }
        var str = String(String.UnicodeScalarView(filteredScalars))
        // Glyphs often separate words without whitespace (`Shaken<glyph>· 298K`); keep a gap before `·`.
        str = str.replacingOccurrences(of: "·", with: " · ")
        return str.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    func isCompactionNode(_ node: TspNode, in doc: TspDocument) -> Bool {
        if let role = node.role {
            if role == "omp.compaction"
                || role.hasPrefix("omp.compaction.")
                || role.contains("snapcompact")
                || role == "omp.handoff"
                || role == "omp.branch"
                || role == "omp.task.context" {
                return true
            }
            if role == "omp.user"
                || role == "omp.assistant"
                || role == "omp.recap"
                || role == "omp.welcome"
                || role == "omp.welcome.block"
                || role == "omp.working"
                || role.hasPrefix("omp.composer.")
                || role.hasPrefix("omp.overlay.")
                || role == "omp.autocomplete" {
                return false
            }
        }
        // `toast` covers omp's transient `showStatus("Snapcompacted")` bubble, which duplicates the
        // compaction line; classifying it here drops it next to that line (or draws it without a bubble).
        guard node.kind == "card" || node.kind == "section" || node.kind == "row" || node.kind == "toast" else {
            return false
        }
        // Only infer compaction style on compact stub cards/sections/rows without rich body content.
        let headId = sectionHeadNode(node, in: doc)?.id ?? node.props["head"]?.stringValue
        let nonHeadChildren = node.children.filter { $0 != headId }.compactMap { doc.node($0) }.filter { !$0.isHidden }
        let isStubShape = nonHeadChildren.isEmpty
            || nonHeadChildren.allSatisfy { $0.kind == "text" || $0.kind == "icon" || ($0.kind == "row" && $0.children.count <= 3) }
        guard isStubShape else { return false }

        let clean = compactionCleanLabel(for: node, in: doc).lowercased()
        let prefixes = ["snapcompacted", "auto-compacted", "context compacted", "compacted", "shaken"]
        return prefixes.contains { prefix in
            guard clean.hasPrefix(prefix) else { return false }
            if clean.count == prefix.count { return true }
            let next = clean[clean.index(clean.startIndex, offsetBy: prefix.count)]
            return next == " " || next == "·" || next == ":" || next == "-" || next == "("
        }
    }

    func isInsideAssistantTurn(_ node: TspNode, in doc: TspDocument) -> Bool {
        var cur = node.parentId.flatMap { doc.node($0) }
        while let p = cur {
            if p.role == "omp.assistant" { return true }
            cur = p.parentId.flatMap { doc.node($0) }
        }
        return false
    }

    func compactionCleanLabel(for node: TspNode, in doc: TspDocument) -> String {
        let headNodeId = node.props["head"]?.stringValue
        let rawLabel: String = {
            if let headSpans = node.props["head"]?.arrayValue, !headSpans.isEmpty {
                return headSpans.compactMap { $0["t"]?.stringValue }.joined()
            }
            if let headNodeId, let headNode = doc.node(headNodeId) {
                return collectTextFragments(of: headNode, in: doc).joined(separator: " ")
            }
            if let title = node.props["title"]?.stringValue, !title.isEmpty {
                return title
            }
            if let headNodeId, !headNodeId.isEmpty {
                return headNodeId
            }
            return collectTextFragments(of: node, in: doc).joined(separator: " ")
        }()
        return strippedDecorativeSymbols(rawLabel)
    }

    func collectTextFragments(of node: TspNode, in doc: TspDocument) -> [String] {
        var out: [String] = []
        if let label = node.props["label"]?.stringValue, !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            out.append(label.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let own = plainText(of: node).trimmingCharacters(in: .whitespacesAndNewlines)
        if !own.isEmpty && !out.contains(own) {
            out.append(own)
        }
        if out.isEmpty {
            for cid in node.children {
                guard let child = doc.node(cid), !child.isHidden else { continue }
                out.append(contentsOf: collectTextFragments(of: child, in: doc))
            }
        }
        return out
    }

    /// Understated compaction/shake line (`omp.compaction`), styled identically to `omp.recap`
    /// without a bordered card box or stray decorative glyphs.
    func buildCompaction(
        _ node: TspNode,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double
    ) -> NSView {
        let headNodeId = sectionHeadNode(node, in: doc)?.id ?? node.props["head"]?.stringValue
        let cleanLabel = compactionCleanLabel(for: node, in: doc)
        let bodyChildren = node.children.filter { $0 != headNodeId }
            .compactMap { doc.node($0) }
            .filter { child in
                guard hasVisibleContent(child, in: doc) else { return false }
                // Exclude inline label-only children that were already lifted into `cleanLabel`.
                if headNodeId == nil && node.props["head"] == nil && node.props["title"] == nil {
                    let childClean = strippedDecorativeSymbols(collectTextFragments(of: child, in: doc).joined(separator: " "))
                    if !childClean.isEmpty && childClean == cleanLabel {
                        return false
                    }
                }
                return true
            }

        let insideAssistant = isInsideAssistantTurn(node, in: doc)
        let hPad: CGFloat = insideAssistant ? 0 : 8
        let attr = NSAttributedString(string: cleanLabel, attributes: [
            .font: TspPalette.bodyFont(sans: sans, size: 12, weight: .regular),
            .foregroundColor: TspPalette.dim,
            .paragraphStyle: TspPalette.bodyParagraphStyle(lineSpacing: 3.5),
        ])

        guard !bodyChildren.isEmpty else {
            let wrap = FlippedView()
            wrap.translatesAutoresizingMaskIntoConstraints = false
            let lbl = makeLabel(attr, selectable: true, wraps: true)
            wrap.addSubview(lbl)
            NSLayoutConstraint.activate([
                lbl.leadingAnchor.constraint(equalTo: wrap.leadingAnchor, constant: hPad),
                lbl.trailingAnchor.constraint(equalTo: wrap.trailingAnchor, constant: -hPad),
                lbl.topAnchor.constraint(equalTo: wrap.topAnchor, constant: 2),
                lbl.bottomAnchor.constraint(equalTo: wrap.bottomAnchor, constant: -2),
            ])
            return wrap
        }

        let collapsed = session.effectiveCollapsed(node: node, defaultValue: node.props["collapsed"]?.boolValue ?? true)
        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 3
        stack.edgeInsets = NSEdgeInsets(top: 2, left: hPad, bottom: 2, right: hPad)
        stack.setHuggingPriority(.required, for: .vertical)

        let headerTap = TspInteractiveBox()
        headerTap.translatesAutoresizingMaskIntoConstraints = false
        headerTap.onFocusTerminal = { [weak self] in self?.restoreAppropriateFirstResponder() }
        headerTap.onClick = { [weak self] _ in
            self?.session.toggleFold(
                surfaceId: surface.id,
                nodeId: node.id,
                key: node.siblingKey,
                currentlyCollapsed: collapsed
            )
        }
        let toggleAttr = NSMutableAttributedString(string: collapsed ? "▸ " : "▾ ", attributes: [
            .font: TspPalette.monoFont(size: 10),
            .foregroundColor: TspPalette.dim,
        ])
        toggleAttr.append(attr)
        let lbl = makeLabel(toggleAttr, selectable: false, wraps: true)
        headerTap.addSubview(lbl)
        NSLayoutConstraint.activate([
            lbl.leadingAnchor.constraint(equalTo: headerTap.leadingAnchor),
            lbl.trailingAnchor.constraint(equalTo: headerTap.trailingAnchor),
            lbl.topAnchor.constraint(equalTo: headerTap.topAnchor),
            lbl.bottomAnchor.constraint(equalTo: headerTap.bottomAnchor),
        ])
        stack.addArrangedSubview(headerTap)
        headerTap.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -(hPad * 2)).isActive = true

        if !collapsed {
            for child in bodyChildren {
                let cv = buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs)
                stack.addArrangedSubview(cv)
                pinVerticalChildWidth(cv, node: child, to: stack, inset: hPad * 2)
            }
        }
        return stack
    }

    /// Left-aligned request diagnostic marker (`omp.marker.request`, e.g. `! stream silent 1m1s`).
    func buildRequestMarker(_ node: TspNode, doc: TspDocument, sans: Bool) -> NSView {
        let raw = collectTextFragments(of: node, in: doc).joined(separator: " · ")
        var clean = strippedDecorativeSymbols(raw)
        if clean.hasPrefix("! ") {
            clean = String(clean.dropFirst(2))
        } else if clean.hasPrefix("!") {
            clean = String(clean.dropFirst()).trimmingCharacters(in: .whitespaces)
        }

        let insideAssistant = isInsideAssistantTurn(node, in: doc)
        let hPad: CGFloat = insideAssistant ? 0 : 8
        let showBang = node.role == "omp.marker.request" || node.role == "omp.marker.served-model"
        let attr = NSMutableAttributedString()
        if showBang {
            attr.append(NSAttributedString(string: "! ", attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 12, weight: .medium),
                .foregroundColor: TspPalette.warning,
                .paragraphStyle: TspPalette.bodyParagraphStyle(lineSpacing: 3.5),
            ]))
        }
        attr.append(NSAttributedString(string: clean, attributes: [
            .font: TspPalette.bodyFont(sans: sans, size: 12, weight: .regular),
            .foregroundColor: TspPalette.dim,
            .paragraphStyle: TspPalette.bodyParagraphStyle(lineSpacing: 3.5),
        ]))

        let wrap = FlippedView()
        wrap.translatesAutoresizingMaskIntoConstraints = false
        let lbl = makeLabel(attr, selectable: true, wraps: true)
        wrap.addSubview(lbl)
        NSLayoutConstraint.activate([
            lbl.leadingAnchor.constraint(equalTo: wrap.leadingAnchor, constant: hPad),
            lbl.trailingAnchor.constraint(equalTo: wrap.trailingAnchor, constant: -hPad),
            lbl.topAnchor.constraint(equalTo: wrap.topAnchor, constant: 2),
            lbl.bottomAnchor.constraint(equalTo: wrap.bottomAnchor, constant: -2),
        ])
        return wrap
    }

    /// Background jobs / subagents HUD pill (`omp.hud.seg`), showing icon + readable label (e.g. `1 job running`)
    /// instead of a bare unlabelled count number above the working timer.
    /// Omits `omp.hud.glance` children: their metric name lives only in the `title` tooltip, so rendering
    /// them inline appends a stray unlabelled number beside the running count (e.g. `2 jobs running 248`).
    func buildHudSeg(
        _ node: TspNode,
        doc: TspDocument,
        sans: Bool
    ) -> NSView {
        let children = node.children.compactMap { doc.node($0) }.filter { !$0.isHidden }
        let iconChild = children.first { $0.kind == "icon" }
        let countChild = children.first { $0.kind == "text" && $0.role != "omp.hud.glance" }

        let aria = (node.props["aria"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let labelText: String
        if !aria.isEmpty {
            labelText = aria
        } else if let countChild {
            let raw = plainText(of: countChild).trimmingCharacters(in: .whitespacesAndNewlines)
            if let iconName = iconChild?.props["name"]?.stringValue {
                switch TspPalette.iconKey(iconName) {
                case "job":
                    labelText = raw == "1" ? "1 job running" : "\(raw) jobs running"
                case "agent", "agents", "user", "users":
                    labelText = raw == "1" ? "1 agent running" : "\(raw) agents running"
                default:
                    labelText = raw
                }
            } else {
                labelText = raw
            }
        } else {
            labelText = ""
        }

        let pill = FlippedView()
        pill.translatesAutoresizingMaskIntoConstraints = false
        pill.wantsLayer = true
        pill.layer?.backgroundColor = TspPalette.pillBg.cgColor
        pill.layer?.cornerRadius = 5
        pill.layer?.borderWidth = 1
        pill.layer?.borderColor = TspPalette.borderMuted.cgColor

        let row = NSStackView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 5
        row.setHuggingPriority(.init(740), for: .vertical)
        // Pills size to their content; the HUD row's `justify` decides where they sit.
        pill.setContentHuggingPriority(.required, for: .horizontal)
        row.setHuggingPriority(.required, for: .horizontal)

        if let iconChild {
            let iconView = buildIcon(iconChild, pointSize: 11)
            (iconView as? TspAlignedIconView)?.verticalNudge = 0
            row.addArrangedSubview(iconView)
        }
        if !labelText.isEmpty {
            let label = makeLabel(NSAttributedString(string: labelText, attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 12),
                .foregroundColor: TspPalette.muted,
            ]), selectable: false, wraps: false)
            label.setContentHuggingPriority(.required, for: .horizontal)
            row.addArrangedSubview(TspLabelAlignment.inkCenteredWrapper(for: label))
        }
        pill.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 7),
            row.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -7),
            row.topAnchor.constraint(equalTo: pill.topAnchor, constant: 2),
            row.bottomAnchor.constraint(equalTo: pill.bottomAnchor, constant: -2),
        ])
        return pill
    }

    /// Composer input row (`omp.composer.line`): puts the session name above the box (left-aligned),
    /// hoists any mode/compaction badge (e.g. `Shake <64k`) to the far right on that same top line,
    /// and gives the text box 100% full width underneath.
    func buildComposerLine(
        _ node: TspNode,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double
    ) -> NSView {
        let visible = node.children.compactMap { doc.node($0) }.filter { !$0.isHidden }
        let modeNodes = visible.filter {
            let r = $0.role ?? ""
            return r == "omp.composer.mode" || r.hasPrefix("omp.composer.mode-")
        }
        let inputNodes = visible.filter {
            let r = $0.role ?? ""
            return !(r == "omp.composer.mode" || r.hasPrefix("omp.composer.mode-") || r == "omp.composer.dictation")
        }

        let parsedTitle = resolvedSessionAndPr(surface: surface)
        let sessionName = parsedTitle.sessionName

        let outer = NSStackView()
        outer.translatesAutoresizingMaskIntoConstraints = false
        outer.orientation = .vertical
        outer.alignment = .leading
        outer.spacing = 3
        outer.setHuggingPriority(.required, for: .vertical)
        outer.setClippingResistancePriority(.init(1), for: .horizontal)
        outer.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        if !sessionName.isEmpty || !modeNodes.isEmpty {
            let topRow = NSStackView()
            topRow.translatesAutoresizingMaskIntoConstraints = false
            topRow.orientation = .horizontal
            topRow.alignment = .centerY
            topRow.spacing = 10
            topRow.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
            topRow.setHuggingPriority(.init(740), for: .vertical)
            topRow.setClippingResistancePriority(.init(240), for: .horizontal)
            topRow.setContentCompressionResistancePriority(.init(1), for: .horizontal)

            if !sessionName.isEmpty {
                let titleLbl = makeLabel(NSAttributedString(string: sessionName, attributes: [
                    .font: TspPalette.bodyFont(sans: sans, size: 13),
                    .foregroundColor: TspPalette.footerFg,
                ]), selectable: true, wraps: false)
                titleLbl.toolTip = sessionName
                titleLbl.setContentHuggingPriority(.defaultHigh, for: .horizontal)
                titleLbl.setContentCompressionResistancePriority(.init(100), for: .horizontal)
                topRow.addArrangedSubview(titleLbl)
            }

            let flexSpacer = NSView()
            flexSpacer.translatesAutoresizingMaskIntoConstraints = false
            flexSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
            flexSpacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
            flexSpacer.heightAnchor.constraint(equalToConstant: 0).isActive = true
            topRow.addArrangedSubview(flexSpacer)

            for modeNode in modeNodes {
                let mv = buildView(for: modeNode, in: doc, surface: surface, sans: sans, nowMs: nowMs)
                mv.setContentHuggingPriority(.defaultHigh, for: .horizontal)
                mv.setContentCompressionResistancePriority(.init(230), for: .horizontal)
                topRow.addArrangedSubview(mv)
            }

            outer.addArrangedSubview(topRow)
            topRow.widthAnchor.constraint(equalTo: outer.widthAnchor).isActive = true
        }

        let nativeEditor = eligibleNativeDictationEditor(in: doc, surface: surface)
        let dictationNode = (nativeEditor == nil) ? composerDictationNode(in: doc) : nil
        if !inputNodes.isEmpty, (nativeEditor != nil || dictationNode != nil) {
            let inputRow = NSStackView()
            inputRow.translatesAutoresizingMaskIntoConstraints = false
            inputRow.orientation = .horizontal
            inputRow.alignment = .bottom
            inputRow.spacing = 5
            inputRow.setHuggingPriority(.required, for: .vertical)
            inputRow.setClippingResistancePriority(.init(1), for: .horizontal)
            inputRow.setContentCompressionResistancePriority(.init(1), for: .horizontal)

            let inputCol = NSStackView()
            inputCol.translatesAutoresizingMaskIntoConstraints = false
            inputCol.orientation = .vertical
            inputCol.alignment = .leading
            inputCol.spacing = 4
            inputCol.setHuggingPriority(.required, for: .vertical)
            inputCol.setContentHuggingPriority(.init(1), for: .horizontal)
            inputCol.setContentCompressionResistancePriority(.init(1), for: .horizontal)
            for child in inputNodes {
                let v = buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs)
                inputCol.addArrangedSubview(v)
                v.widthAnchor.constraint(equalTo: inputCol.widthAnchor).isActive = true
            }
            inputRow.addArrangedSubview(inputCol)

            let micBtn: NSView
            if let nativeEditor {
                micBtn = buildNativeComposerMicButton(surface: surface, editorNodeId: nativeEditor.id)
            } else {
                micBtn = buildComposerMicButton(dictationNode!, doc: doc, surface: surface)
            }
            let actionCol = buildComposerActionColumn(micButton: micBtn)
            inputRow.addArrangedSubview(actionCol)

            outer.addArrangedSubview(inputRow)
            inputRow.widthAnchor.constraint(equalTo: outer.widthAnchor).isActive = true
        } else {
            for child in inputNodes {
                let v = buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs)
                outer.addArrangedSubview(v)
                v.widthAnchor.constraint(equalTo: outer.widthAnchor).isActive = true
            }
        }
        return outer
    }

    private enum ComposerDictationState {
        case idle
        case starting
        case recording
        case transcribing
    }

    private func composerDictationNode(in doc: TspDocument) -> TspNode? {
        guard let dock = doc.dockNode else { return nil }
        return findDescendant(in: doc, root: dock) { $0.role == "omp.composer.dictation" && !$0.isHidden }
    }

    private func composerDictationState(of node: TspNode, in doc: TspDocument) -> ComposerDictationState {
        let tone = node.props["tone"]?.stringValue
        let children = node.children.compactMap { doc.node($0) }.filter { !$0.isHidden }
        if tone == "error"
            || children.contains(where: { $0.role == "omp.composer.dictation.wave" })
            || children.contains(where: { $0.kind == "icon" && $0.props["name"]?.stringValue == "stop" }) {
            return .recording
        }
        if let spinner = children.first(where: { $0.kind == "spinner" }) {
            let label = spinner.props["label"]?.textValue?.lowercased() ?? ""
            return label.contains("start") ? .starting : .transcribing
        }
        if tone == "pending" {
            let title = node.props["title"]?.stringValue?.lowercased() ?? ""
            return title.contains("cancel") || title.contains("start") ? .starting : .transcribing
        }
        return .idle
    }

    /// Full-size microphone button placed immediately to the right of the composer editor box.
    private func buildComposerMicButton(_ node: TspNode, doc: TspDocument, surface: TspSurface) -> NSView {
        let state = composerDictationState(of: node, in: doc)
        let box = TspInteractiveBox()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.wantsLayer = true
        box.layer?.cornerRadius = 8
        box.setContentHuggingPriority(.required, for: .horizontal)
        box.setContentCompressionResistancePriority(.required, for: .horizontal)

        let symbolName = (state == .recording) ? "mic.fill" : "mic"
        let iconView = NSImageView()
        iconView.translatesAutoresizingMaskIntoConstraints = false
        if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: "Speech to text") {
            let cfg = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
            iconView.image = img.withSymbolConfiguration(cfg) ?? img
        }
        let restBg: NSColor
        let restTint: NSColor
        let borderColor: NSColor
        switch state {
        case .recording:
            restBg = TspPalette.error.withAlphaComponent(0.14)
            restTint = TspPalette.error
            borderColor = TspPalette.error.withAlphaComponent(0.40)
        case .starting, .transcribing:
            restBg = TspPalette.editorBg
            restTint = TspPalette.dim
            borderColor = .clear
        case .idle:
            restBg = TspPalette.editorBg
            restTint = TspPalette.footerFg
            borderColor = .clear
        }
        iconView.contentTintColor = restTint
        box.layer?.backgroundColor = restBg.cgColor
        box.layer?.borderWidth = borderColor == .clear ? 0 : 1
        box.layer?.borderColor = borderColor.cgColor

        box.addSubview(iconView)
        NSLayoutConstraint.activate([
            box.widthAnchor.constraint(equalToConstant: 36),
            box.heightAnchor.constraint(equalToConstant: nativeEditorActionButtonHeight),
            iconView.centerXAnchor.constraint(equalTo: box.centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: box.centerYAnchor),
        ])

        if let tip = node.props["title"]?.stringValue, !tip.isEmpty {
            box.toolTip = tip
        }
        let clickAction = node.props["actions"]?["click"]?.stringValue
        box.onFocusTerminal = { [weak self] in self?.restoreAppropriateFirstResponder() }
        if let clickAction, !clickAction.isEmpty {
            let sf = surface.id
            let nid = node.id
            box.onClick = { [weak self] event in
                self?.session.sendAction(
                    surfaceId: sf,
                    nodeId: nid,
                    rawAction: clickAction,
                    mods: Self.modifierNames(event)
                )
            }
        }
        box.identifier = NSUserInterfaceItemIdentifier(state == .idle ? "tsp:\(node.id)" : "tsp:\(node.id):mic")
        return box
    }

    /// Recording / starting / transcribing pill pinned to the far right of the composer footer.
    private func buildComposerDictationFooterBlock(
        _ node: TspNode,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double
    ) -> NSView {
        let state = composerDictationState(of: node, in: doc)
        let children = node.children.compactMap { doc.node($0) }.filter { !$0.isHidden }

        let pill = TspInteractiveBox()
        pill.translatesAutoresizingMaskIntoConstraints = false
        pill.wantsLayer = true
        pill.layer?.cornerRadius = 6
        pill.setContentHuggingPriority(.required, for: .horizontal)
        pill.setContentCompressionResistancePriority(.required, for: .horizontal)

        let row = NSStackView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.setHuggingPriority(.required, for: .horizontal)

        let restBg: NSColor
        let borderColor: NSColor

        switch state {
        case .recording:
            restBg = TspPalette.error.withAlphaComponent(0.14)
            borderColor = TspPalette.error.withAlphaComponent(0.38)

            if let waveNode = children.first(where: { $0.role == "omp.composer.dictation.wave" || ($0.kind == "meter" && $0.props["style"]?.stringValue == "wave") }) {
                let wave = TspDictationWaveView()
                wave.translatesAutoresizingMaskIntoConstraints = false
                wave.tintColor = TspPalette.error
                wave.level = CGFloat(waveNode.props["value"]?.numberValue ?? 0)
                wave.setContentHuggingPriority(.required, for: .horizontal)
                wave.setContentCompressionResistancePriority(.required, for: .horizontal)
                if isBuildingDock && !waveNode.id.isEmpty {
                    dockTextUpdaters[waveNode.id] = { [weak wave] updatedNode in
                        guard let wave else { return }
                        wave.level = CGFloat(updatedNode.props["value"]?.numberValue ?? 0)
                    }
                }
                row.addArrangedSubview(wave)
            }

            if let elapsedNode = children.first(where: { $0.kind == "elapsed" }) {
                let clock = elapsedNode.props["format"]?.stringValue == "clock"
                let stopped = elapsedNode.props["stopped"]?.numberValue
                let timeAttrs: [NSAttributedString.Key: Any] = [
                    .font: TspPalette.bodyFont(sans: sans, size: Self.composerFooterFontSize),
                    .foregroundColor: TspPalette.error,
                ]
                func timeText(_ now: Double) -> String {
                    let ms = stopped ?? elapsedNode.displayedAgeMs(nowMs: now) ?? max(0, elapsedNode.props["age"]?.numberValue ?? 0)
                    return TspTextFormatter.formatDuration(ms, clock: clock)
                }
                let timeLbl = makeLabel(NSAttributedString(string: timeText(nowMs), attributes: timeAttrs), selectable: false, wraps: false)
                timeLbl.setContentCompressionResistancePriority(.required, for: .horizontal)
                timeLbl.setContentHuggingPriority(.required, for: .horizontal)
                if stopped == nil {
                    appendToolClockUpdater { [weak timeLbl, weak elapsedNode] _, tickNowMs in
                        guard let timeLbl, elapsedNode != nil else { return }
                        let next = timeText(tickNowMs)
                        if timeLbl.stringValue != next {
                            timeLbl.attributedStringValue = NSAttributedString(string: next, attributes: timeAttrs)
                        }
                    }
                }
                row.addArrangedSubview(timeLbl)
            }

            let stopIcon = NSImageView()
            stopIcon.translatesAutoresizingMaskIntoConstraints = false
            if let img = NSImage(systemSymbolName: "stop.fill", accessibilityDescription: "Stop") {
                let cfg = NSImage.SymbolConfiguration(pointSize: 9.5, weight: .semibold)
                stopIcon.image = img.withSymbolConfiguration(cfg) ?? img
            }
            stopIcon.contentTintColor = TspPalette.error
            stopIcon.setContentHuggingPriority(.required, for: .horizontal)
            stopIcon.setContentCompressionResistancePriority(.required, for: .horizontal)
            row.addArrangedSubview(stopIcon)

            let fallbackText = children.first(where: { $0.kind == "text" }).map { plainText(of: $0) }
            let stopText = (fallbackText?.isEmpty == false) ? fallbackText! : "Stop"
            let stopLbl = makeLabel(NSAttributedString(string: stopText, attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: Self.composerFooterFontSize),
                .foregroundColor: TspPalette.error,
            ]), selectable: false, wraps: false)
            stopLbl.setContentCompressionResistancePriority(.required, for: .horizontal)
            stopLbl.setContentHuggingPriority(.required, for: .horizontal)
            row.addArrangedSubview(stopLbl)

        case .starting, .transcribing, .idle:
            restBg = TspPalette.fg.withAlphaComponent(0.06)
            borderColor = TspPalette.borderMuted.withAlphaComponent(0.6)
            if let spinnerNode = children.first(where: { $0.kind == "spinner" }) {
                let sv = buildSpinner(spinnerNode)
                sv.setContentCompressionResistancePriority(.required, for: .horizontal)
                row.addArrangedSubview(sv)
            } else {
                let lbl = makeLabel(NSAttributedString(string: state == .starting ? "Starting…" : "Transcribing…", attributes: [
                    .font: TspPalette.bodyFont(sans: sans, size: Self.composerFooterFontSize),
                    .foregroundColor: TspPalette.muted,
                ]), selectable: false, wraps: false)
                lbl.setContentCompressionResistancePriority(.required, for: .horizontal)
                row.addArrangedSubview(lbl)
            }
        }

        pill.layer?.backgroundColor = restBg.cgColor
        pill.layer?.borderWidth = 1
        pill.layer?.borderColor = borderColor.cgColor
        pill.addSubview(row)
        NSLayoutConstraint.activate([
            pill.heightAnchor.constraint(equalToConstant: 22),
            row.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 8),
            row.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -8),
            row.centerYAnchor.constraint(equalTo: pill.centerYAnchor),
        ])

        if let tip = node.props["title"]?.stringValue, !tip.isEmpty {
            pill.toolTip = tip
        }
        let clickAction = node.props["actions"]?["click"]?.stringValue
        pill.onFocusTerminal = { [weak self] in self?.restoreAppropriateFirstResponder() }
        if let clickAction, !clickAction.isEmpty {
            let sf = surface.id
            let nid = node.id
            pill.onClick = { [weak self] event in
                self?.session.sendAction(
                    surfaceId: sf,
                    nodeId: nid,
                    rawAction: clickAction,
                    mods: Self.modifierNames(event)
                )
            }
        }
        pill.identifier = NSUserInterfaceItemIdentifier("tsp:\(node.id)")
        return pill
    }

    /// Stacks the microphone button (top) and submit button (bottom) to match the 3-line composer height.
    private func buildComposerActionColumn(micButton: NSView) -> NSView {
        let col = NSStackView()
        col.translatesAutoresizingMaskIntoConstraints = false
        col.orientation = .vertical
        col.alignment = .centerX
        col.spacing = 4
        col.setHuggingPriority(.required, for: .vertical)
        col.setHuggingPriority(.required, for: .horizontal)
        col.setContentCompressionResistancePriority(.required, for: .horizontal)
        col.addArrangedSubview(micButton)

        let submitBox = TspInteractiveBox()
        submitBox.translatesAutoresizingMaskIntoConstraints = false
        submitBox.wantsLayer = true
        submitBox.layer?.cornerRadius = 8
        submitBox.layer?.backgroundColor = TspPalette.editorBg.cgColor
        submitBox.toolTip = "Send (Return)"
        submitBox.identifier = NSUserInterfaceItemIdentifier("tsp:cterm.composer.submit")
        submitBox.setContentHuggingPriority(.required, for: .horizontal)
        submitBox.setContentCompressionResistancePriority(.required, for: .horizontal)

        let sendIcon = NSImageView()
        sendIcon.translatesAutoresizingMaskIntoConstraints = false
        if let img = NSImage(systemSymbolName: "arrow.up", accessibilityDescription: "Send") {
            let cfg = NSImage.SymbolConfiguration(pointSize: 13.5, weight: .semibold)
            sendIcon.image = img.withSymbolConfiguration(cfg) ?? img
        }
        sendIcon.contentTintColor = TspPalette.footerFg
        submitBox.addSubview(sendIcon)
        NSLayoutConstraint.activate([
            submitBox.widthAnchor.constraint(equalToConstant: 36),
            submitBox.heightAnchor.constraint(equalToConstant: nativeEditorActionButtonHeight),
            sendIcon.centerXAnchor.constraint(equalTo: submitBox.centerXAnchor),
            sendIcon.centerYAnchor.constraint(equalTo: submitBox.centerYAnchor),
        ])
        submitBox.onFocusTerminal = { [weak self] in self?.restoreAppropriateFirstResponder() }
        submitBox.onClick = { [weak self] _ in
            self?.nativeEditorView.submitFromButton()
        }
        col.addArrangedSubview(submitBox)
        return col
    }

    /// Native cTerm microphone button (top half of the composer action column).
    func buildNativeComposerMicButton(surface: TspSurface, editorNodeId: String) -> NSView {
        let box = TspInteractiveBox()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.wantsLayer = true
        box.layer?.cornerRadius = 8
        box.setContentHuggingPriority(.required, for: .horizontal)
        box.setContentCompressionResistancePriority(.required, for: .horizontal)

        let iconView = NSImageView()
        iconView.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(iconView)
        NSLayoutConstraint.activate([
            box.widthAnchor.constraint(equalToConstant: 36),
            box.heightAnchor.constraint(equalToConstant: nativeEditorActionButtonHeight),
            iconView.centerXAnchor.constraint(equalTo: box.centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: box.centerYAnchor),
        ])

        let sf = surface.id
        let inc = surface.incarnation
        box.onFocusTerminal = { [weak self] in self?.restoreAppropriateFirstResponder() }
        box.onClick = { [weak self] _ in
            self?.onToggleNativeDictation?(sf, inc, editorNodeId)
        }
        box.identifier = NSUserInterfaceItemIdentifier("tsp:cterm.dictation.mic")
        nativeDictationMicBox = box
        nativeDictationMicIcon = iconView
        syncNativeDictationMicButton(nativeDictationState)
        return box
    }

    /// Stable far-right footer slot for native dictation state; updated in place without dock rebuilds.
    func buildNativeComposerDictationFooterSlot(sans: Bool) -> NSView {
        let slot = FlippedView()
        slot.translatesAutoresizingMaskIntoConstraints = false
        slot.setContentHuggingPriority(.required, for: .horizontal)
        slot.setContentCompressionResistancePriority(.required, for: .horizontal)
        slot.identifier = NSUserInterfaceItemIdentifier("tsp:cterm.dictation.footer")
        nativeDictationFooterSlot = slot
        nativeDictationSans = sans
        syncNativeDictationFooterSlot(nativeDictationState)
        return slot
    }

    func buildNativeComposerDictationPill(for state: TspDictationUiState, sans: Bool) -> NSView {
        let pill = NSView()
        pill.translatesAutoresizingMaskIntoConstraints = false
        pill.wantsLayer = true
        pill.layer?.cornerRadius = 6
        pill.setContentHuggingPriority(.required, for: .horizontal)
        pill.setContentCompressionResistancePriority(.required, for: .horizontal)

        let row = NSStackView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.setHuggingPriority(.required, for: .horizontal)

        let restBg: NSColor
        let borderColor: NSColor
        var borderless = false

        switch state {
        case .recording(let level, let startedAt, _):
            restBg = .clear
            borderColor = .clear
            borderless = true
            pill.identifier = NSUserInterfaceItemIdentifier("tsp:cterm.dictation.recording")

            let wave = TspDictationWaveView()
            wave.translatesAutoresizingMaskIntoConstraints = false
            wave.tintColor = TspPalette.error
            wave.level = level
            wave.setContentHuggingPriority(.required, for: .horizontal)
            wave.setContentCompressionResistancePriority(.required, for: .horizontal)
            nativeDictationWaveView = wave
            row.addArrangedSubview(wave)

            let clockLbl = makeLabel(NSAttributedString(string: "0:00", attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: Self.composerFooterFontSize),
                .foregroundColor: TspPalette.error,
            ]), selectable: false, wraps: false)
            clockLbl.setContentHuggingPriority(.required, for: .horizontal)
            clockLbl.setContentCompressionResistancePriority(.required, for: .horizontal)
            updateNativeDictationClockLabel(clockLbl, startedAtUptime: startedAt)
            nativeDictationClockLabel = clockLbl
            row.addArrangedSubview(clockLbl)

        case .downloading(let progress):
            restBg = TspPalette.fg.withAlphaComponent(0.06)
            borderColor = TspPalette.borderMuted.withAlphaComponent(0.6)
            let pct = Int((max(0, min(1, progress)) * 100).rounded())
            let lbl = makeLabel(NSAttributedString(string: "Downloading \(pct)%", attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 12),
                .foregroundColor: TspPalette.muted,
            ]), selectable: false, wraps: false)
            lbl.setContentCompressionResistancePriority(.required, for: .horizontal)
            row.addArrangedSubview(lbl)

            let cancelBtn = TspInteractiveBox()
            cancelBtn.translatesAutoresizingMaskIntoConstraints = false
            cancelBtn.toolTip = "Cancel download"
            let cancelLbl = makeLabel(NSAttributedString(string: "Cancel", attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 11.5, weight: .medium),
                .foregroundColor: TspPalette.muted,
            ]), selectable: false, wraps: false)
            cancelBtn.addSubview(cancelLbl)
            NSLayoutConstraint.activate([
                cancelLbl.leadingAnchor.constraint(equalTo: cancelBtn.leadingAnchor),
                cancelLbl.trailingAnchor.constraint(equalTo: cancelBtn.trailingAnchor),
                cancelLbl.topAnchor.constraint(equalTo: cancelBtn.topAnchor),
                cancelLbl.bottomAnchor.constraint(equalTo: cancelBtn.bottomAnchor),
            ])
            cancelBtn.onFocusTerminal = { [weak self] in self?.restoreAppropriateFirstResponder() }
            cancelBtn.onClick = { [weak self] _ in self?.onCancelNativeDictation?() }
            row.addArrangedSubview(cancelBtn)

        case .starting, .finalizing, .idle:
            restBg = TspPalette.fg.withAlphaComponent(0.06)
            borderColor = TspPalette.borderMuted.withAlphaComponent(0.6)
            let title = (state == .starting) ? "Starting…" : "Finalizing…"
            let lbl = makeLabel(NSAttributedString(string: title, attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 12),
                .foregroundColor: TspPalette.muted,
            ]), selectable: false, wraps: false)
            lbl.setContentCompressionResistancePriority(.required, for: .horizontal)
            row.addArrangedSubview(lbl)

        case .error(let msg):
            restBg = TspPalette.error.withAlphaComponent(0.14)
            borderColor = TspPalette.error.withAlphaComponent(0.38)
            let lbl = makeLabel(NSAttributedString(string: msg, attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 11.5, weight: .medium),
                .foregroundColor: TspPalette.error,
            ]), selectable: false, wraps: false)
            lbl.lineBreakMode = .byTruncatingTail
            lbl.setContentCompressionResistancePriority(.init(250), for: .horizontal)
            row.addArrangedSubview(lbl)
        }

        pill.layer?.backgroundColor = restBg.cgColor
        pill.layer?.borderWidth = borderless ? 0 : 1
        pill.layer?.borderColor = borderColor.cgColor
        let hPad: CGFloat = borderless ? 0 : 8
        pill.addSubview(row)
        NSLayoutConstraint.activate([
            pill.heightAnchor.constraint(equalToConstant: 22),
            row.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: hPad),
            row.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -hPad),
            row.centerYAnchor.constraint(equalTo: pill.centerYAnchor),
        ])
        return pill
    }

    /// Single consistent font size for every item in the composer footer bar (`omp.composer.bar`)
    /// so model, effort, rate, cwd, git branch/status, PR link, context, and cost share one baseline.
    static let composerFooterFontSize: CGFloat = 13

    /// Composer metadata bar: model name, effort, cwd before git branch, session name, context % / total, usage.
    /// Suppresses the Enter icon and deduplicates Stop when `omp.working.stop` is shown above the box.
    func buildComposerBar(
        _ node: TspNode,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double
    ) -> NSView {
        let hasWorkingStopAbove: Bool = {
            guard let dock = doc.dockNode else { return false }
            return findDescendant(in: doc, root: dock) { $0.role == "omp.working.stop" && !$0.isHidden } != nil
        }()

        let visible = node.children.compactMap { doc.node($0) }.filter { child in
            guard !child.isHidden else { return false }
            if child.role == "omp.composer.send" { return false }
            if child.role == "omp.composer.stop" && hasWorkingStopAbove { return false }
            return true
        }

        let modelNode = visible.first { $0.role == "omp.composer.model" }
        let effortNode = visible.first { $0.role == "omp.composer.effort" }
        let extrasNode = visible.first { $0.role == "omp.composer.extras" }
        let usageNode = visible.first { $0.role == "omp.composer.usage" }
        let rateNode = visible.first { $0.role == "omp.composer.rate" }
        let dictationNode = visible.first { $0.role == "omp.composer.dictation" }
        let otherNodes = visible.filter {
            $0.role != "omp.composer.model"
                && $0.role != "omp.composer.effort"
                && $0.role != "omp.composer.rate"
                && $0.role != "omp.composer.extras"
                && $0.role != "omp.composer.usage"
                && $0.role != "omp.composer.context"
                && $0.role != "omp.composer.dictation"
        }

        let contextNode: TspNode? = visible.first { $0.role == "omp.composer.context" } ?? {
            guard let parentId = node.parentId, let parent = doc.node(parentId) else { return nil }
            return parent.children.compactMap { doc.node($0) }.first { $0.role == "omp.composer.context" && !$0.isHidden }
        }()

        let cwdText = workingDirectoryProvider?() ?? ""
        let narrow = isComposerNarrow
        lastComposerNarrow = narrow

        let row = TspComposerBarRow()
        row.translatesAutoresizingMaskIntoConstraints = false
        nativeDictationBarRow = row
        nativeDictationSans = sans
        row.orientation = .horizontal
        row.alignment = .centerY
        row.normalSpacing = 5
        row.tightSpacing = 4
        row.spacing = 5
        // Keep vertical edgeInsets symmetric on a `.centerY`-aligned NSStackView so AppKit's
        // equal-priority Min.Top / Min.Bottom constraints never become ambiguous (±6pt jitter);
        // top spacing is applied via the outer wrapper below. Reserve the 22pt height of the
        // dictation pill so toggling dictation never shifts the composer box vertically.
        row.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
        row.heightAnchor.constraint(greaterThanOrEqualToConstant: 22).isActive = true
        row.setClippingResistancePriority(.init(240), for: .horizontal)
        row.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        func addFixed(_ v: NSView, compression: Float = 230) {
            v.setContentHuggingPriority(.defaultHigh, for: .horizontal)
            v.setContentCompressionResistancePriority(.init(compression), for: .horizontal)
            row.addArrangedSubview(v)
        }

        func addDotSeparator() {
            let dot = makeLabel(NSAttributedString(string: "·", attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: Self.composerFooterFontSize),
                .foregroundColor: TspPalette.dim,
            ]), selectable: false, wraps: false)
            dot.setContentHuggingPriority(.required, for: .horizontal)
            dot.setContentCompressionResistancePriority(.required, for: .horizontal)
            row.separatorViews.insert(ObjectIdentifier(dot))
            row.addArrangedSubview(dot)
        }

        var hasItemOnSide = false
        func addField(_ v: NSView, compression: Float = 230, separated: Bool = true) {
            if separated && hasItemOnSide {
                addDotSeparator()
            }
            addFixed(v, compression: compression)
            hasItemOnSide = true
        }

        // 1. Model (+ inline effort if nested inside `omp.composer.model`)
        var modelView: NSView?
        if let modelNode {
            let mv = buildView(for: modelNode, in: doc, surface: surface, sans: sans, nowMs: nowMs)
            addField(mv, separated: false)
            modelView = mv
            row.modelView = mv
        }
        // 2. Effort (when sibling node — sits right after model name without a dot)
        if let effortNode, !resolvedComposerEffortLabel(effortNode, in: doc).isEmpty {
            let ev = buildView(for: effortNode, in: doc, surface: surface, sans: sans, nowMs: nowMs)
            addField(ev, separated: false)
            row.effortView = ev
            if let modelView {
                row.setCustomSpacing(row.modelEffortSpacing, after: modelView)
            }
        }
        // 3. Working directory (click to copy; ellipsizes with full path in tooltip)
        var cwdChipView: NSView?
        if !cwdText.isEmpty {
            let cwdChip = buildCopyableFooterChip(
                display: NSAttributedString(string: cwdText, attributes: [
                    .font: TspPalette.bodyFont(sans: sans, size: Self.composerFooterFontSize),
                    .foregroundColor: TspPalette.footerFg,
                ]),
                copyText: cwdText,
                toolTip: "\(cwdText) (click to copy)",
                lineBreakMode: .byTruncatingMiddle,
                compressionPriority: 130
            )
            addField(cwdChip, compression: 130)
            cwdChipView = cwdChip
        }
        // 4. Git branch / extras (flattened directly into row so branch ellipsizes cleanly with full name in tooltip)
        var hasPrExtra = false
        var branchChipView: NSView?
        if let extrasNode, hasVisibleContent(extrasNode, in: doc) {
            let extraChildren = extrasNode.children
                .compactMap { doc.node($0) }
                .filter { !$0.isHidden }
            if !extraChildren.isEmpty {
                for extra in extraChildren {
                    let isPrExtra = extra.id.hasSuffix("/pr")
                        || extra.props["icon"]?.stringValue == "pr"
                        || (extra.props["spans"]?.arrayValue?.contains(where: { $0["href"]?.stringValue != nil }) == true)
                    let isBranchExtra = Self.isGitBranchSeg(extra)
                    if isPrExtra { hasPrExtra = true }
                    let ev = buildView(for: extra, in: doc, surface: surface, sans: sans, nowMs: nowMs)
                    // Branch chip + git counts: only the chip shrinks; the counts keep their width and stay paired without a dot.
                    if isBranchExtra, let pair = ev as? NSStackView, pair.arrangedSubviews.count == 2,
                       let chip = pair.arrangedSubviews[0] as? TspInteractiveBox {
                        let status = pair.arrangedSubviews[1]
                        pair.arrangedSubviews.forEach { $0.removeFromSuperview() }
                        addField(chip, compression: 130)
                        addField(status, compression: 230, separated: false)
                        row.branchChipView = chip
                        row.branchStatusView = status
                        row.setCustomSpacing(row.branchStatusSpacing, after: chip)
                        if branchChipView == nil { branchChipView = chip }
                        continue
                    }
                    addField(ev, compression: isPrExtra ? 220 : 130)
                    if isBranchExtra && branchChipView == nil {
                        branchChipView = ev
                    } else if !isPrExtra {
                        row.shrinkableViews.append(ev)
                    }
                }
            } else {
                let extrasView = buildView(for: extrasNode, in: doc, surface: surface, sans: sans, nowMs: nowMs)
                addField(extrasView, compression: 130)
            }
        }
        // Shrink directory and git branch together instead of crushing directory to 0 before branch trims.
        if let cwdChipView { row.shrinkableViews.append(cwdChipView) }
        if let branchChipView { row.shrinkableViews.append(branchChipView) }
        if let cwdChipView, let branchChipView {
            let equalWidth = cwdChipView.widthAnchor.constraint(equalTo: branchChipView.widthAnchor)
            equalWidth.priority = .init(125)
            equalWidth.isActive = true
        }
        // 4b. Clickable PR link (`PR #1245`) parsed from omp's OSC 0 title (`<session> · #1245`) when not already in extras.
        if !hasPrExtra, let prNumber = resolvedSessionAndPr(surface: surface).prNumber {
            let prURL = resolvePullRequestURL(prNumber: prNumber)
            let prChip = buildLinkFooterChip(
                text: "PR #\(prNumber)",
                url: prURL,
                sans: sans,
                compressionPriority: 220
            )
            addField(prChip, compression: 220)
        }
        // Any other status controls (e.g. rate / stop / inline context row)
        for other in otherNodes {
            let ov = buildView(for: other, in: doc, surface: surface, sans: sans, nowMs: nowMs)
            addField(ov, compression: 220)
            if other.role == "omp.composer.context" && row.contextView == nil {
                row.contextView = ov
            }
        }

        // Flexible spacer pushing rate, context & cost cleanly to the right (collapses to 0 first when space is tight).
        let flexSpacer = NSView()
        flexSpacer.translatesAutoresizingMaskIntoConstraints = false
        flexSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        flexSpacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        flexSpacer.heightAnchor.constraint(equalToConstant: 0).isActive = true
        row.addArrangedSubview(flexSpacer)
        row.flexSpacer = flexSpacer
        hasItemOnSide = false

        // 5a. Generation rate (`composer.tokenRate`): right side, immediately left of context; updated in place
        // while streaming so each new reading does not rebuild the dock.
        if let rateNode {
            let rateAttrs: [NSAttributedString.Key: Any] = [
                .font: TspPalette.bodyFont(sans: sans, size: Self.composerFooterFontSize),
                .foregroundColor: TspPalette.footerFg,
            ]
            let rateLbl = makeLabel(
                NSAttributedString(string: Self.formattedRate(rateNode), attributes: rateAttrs),
                selectable: false,
                wraps: false
            )
            rateLbl.toolTip = rateNode.props["title"]?.stringValue
            if isBuildingDock && !rateNode.id.isEmpty {
                dockTextUpdaters[rateNode.id] = { [weak self, weak rateLbl] updatedNode in
                    guard let rateLbl else { return }
                    let next = Self.formattedRate(updatedNode)
                    if rateLbl.stringValue != next {
                        rateLbl.attributedStringValue = NSAttributedString(string: next, attributes: rateAttrs)
                        self?.nativeDictationBarRow?.invalidateNaturalWidth(of: rateLbl)
                    }
                }
            }
            addField(rateLbl, compression: 220)
        }

        // 5. Context (% / total) — display-only (non-clickable), hidden completely when horizontal space is tight
        if let ctx = contextNode, let ctxView = buildContextSummary(ctx, in: doc, sans: sans) {
            addField(ctxView)
            row.contextView = ctxView
        }
        // 6. Cost / usage
        if let usageNode {
            let rawUsage = plainText(of: usageNode)
            if !rawUsage.isEmpty {
                let usageAttrs: [NSAttributedString.Key: Any] = [
                    .font: TspPalette.bodyFont(sans: sans, size: Self.composerFooterFontSize),
                    .foregroundColor: TspPalette.footerFg,
                ]
                let usageAttr = TspTextFormatter.costUsageAttributedString(rawUsage, attributes: usageAttrs)
                let usageLbl = makeLabel(usageAttr, selectable: false, wraps: false)
                if let tooltip = usageNode.props["title"]?.stringValue, !tooltip.isEmpty {
                    usageLbl.toolTip = tooltip
                }
                let usageView = attachActionsIfNeeded(usageLbl, node: usageNode, surface: surface)
                if isBuildingDock && !usageNode.id.isEmpty {
                    dockTextUpdaters[usageNode.id] = { [weak self, weak usageLbl, weak usageView] updatedNode in
                        guard let self, let usageLbl else { return }
                        let nextAttr = TspTextFormatter.costUsageAttributedString(self.plainText(of: updatedNode), attributes: usageAttrs)
                        if !usageLbl.attributedStringValue.isEqual(to: nextAttr) {
                            usageLbl.attributedStringValue = nextAttr
                            if let usageView {
                                self.nativeDictationBarRow?.invalidateNaturalWidth(of: usageView)
                            }
                        }
                        if let tip = updatedNode.props["title"]?.stringValue, !tip.isEmpty {
                            usageLbl.toolTip = tip
                        }
                    }
                }
                addField(usageView, compression: 250)
            }
        }
        // 7. Active dictation block (recording waveform + clock + Stop, or downloading/starting/finalizing) pinned far right.
        if eligibleNativeDictationEditor(in: doc, surface: surface) != nil {
            let slot = buildNativeComposerDictationFooterSlot(sans: sans)
            addField(slot, compression: 1000)
        } else if let dictationNode, composerDictationState(of: dictationNode, in: doc) != .idle {
            let pill = buildComposerDictationFooterBlock(dictationNode, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
            addField(pill, compression: 1000)
        }

        row.syncSeparatorVisibility()

        let wrapper = FlippedView()
        wrapper.translatesAutoresizingMaskIntoConstraints = false
        wrapper.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor),
            row.topAnchor.constraint(equalTo: wrapper.topAnchor, constant: 1),
            row.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor),
        ])
        return wrapper
    }

    func buildCopyableFooterChip(
        display: NSAttributedString,
        copyText: String,
        toolTip: String,
        lineBreakMode: NSLineBreakMode = .byTruncatingTail,
        compressionPriority: Float = 140
    ) -> NSView {
        let box = TspInteractiveBox()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.toolTip = toolTip
        box.setContentCompressionResistancePriority(.init(compressionPriority), for: .horizontal)
        let label = TspSelectableLabel(labelWithString: display.string)
        label.translatesAutoresizingMaskIntoConstraints = false
        label.isSelectable = false
        label.drawsBackground = false
        label.isBordered = false
        label.lineBreakMode = lineBreakMode
        label.maximumNumberOfLines = 1
        label.toolTip = toolTip
        label.setContentCompressionResistancePriority(.init(compressionPriority), for: .horizontal)
        label.setContentHuggingPriority(.required, for: .vertical)
        if display.length > 0 {
            label.font = display.attribute(.font, at: 0, effectiveRange: nil) as? NSFont ?? TspPalette.bodyFont(size: Self.composerFooterFontSize)
            label.textColor = display.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor ?? TspPalette.footerFg
        }
        box.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            label.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            label.topAnchor.constraint(equalTo: box.topAnchor),
            label.bottomAnchor.constraint(equalTo: box.bottomAnchor),
        ])
        box.onFocusTerminal = { [weak self] in self?.restoreAppropriateFirstResponder() }
        box.onClick = { [weak label] _ in
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(copyText, forType: .string)
            guard let label else { return }
            let prevColor = label.textColor
            label.textColor = TspPalette.success
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak label] in
                label?.textColor = prevColor
            }
        }
        return box
    }

    func resolvedSessionAndPr(surface: TspSurface) -> (sessionName: String, prNumber: Int?) {
        let fromTerm = sessionNameProvider?() ?? ""
        if !fromTerm.isEmpty {
            return TspGitPrHelper.parseSessionAndPr(from: fromTerm)
        }
        let fromSurface = (surface.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if fromSurface.isEmpty || fromSurface == "omp" {
            return ("", nil)
        }
        return TspGitPrHelper.parseSessionAndPr(from: fromSurface)
    }

    /// Editor placeholder text (string or span array). omp uses the session title as the composer
    /// placeholder; cterm already shows that title above the box, so the duplicate is dropped.
    func composerPlaceholder(for editorNode: TspNode, surface: TspSurface) -> String {
        let placeholder = strippedDecorativeSymbols(editorNode.props["placeholder"]?.textValue ?? "")
        let title = strippedDecorativeSymbols(resolvedSessionAndPr(surface: surface).sessionName)
        return !title.isEmpty && placeholder == title ? "" : placeholder
    }

    func resolvePullRequestURL(prNumber: Int) -> URL? {
        if let reported = gitRemoteURLProvider?() {
            return TspGitPrHelper.pullRequestURL(prNumber: prNumber, remoteURL: reported)
        }
        let rawCwd = rawWorkingDirectoryProvider?() ?? ""
        guard !rawCwd.isEmpty else { return nil }
        let remote: String?
        if let cached = cachedGitRemoteByCwd[rawCwd] {
            remote = cached.isEmpty ? nil : cached
        } else {
            let resolved = TspGitPrHelper.gitRemoteURL(for: rawCwd)
            cachedGitRemoteByCwd[rawCwd] = resolved ?? ""
            remote = resolved
        }
        guard let remote else { return nil }
        return TspGitPrHelper.pullRequestURL(prNumber: prNumber, remoteURL: remote)
    }

    func buildLinkFooterChip(
        text: String,
        url: URL?,
        sans: Bool,
        compressionPriority: Float = 220
    ) -> NSView {
        let box = TspInteractiveBox()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.toolTip = url?.absoluteString ?? text
        box.setContentCompressionResistancePriority(.init(compressionPriority), for: .horizontal)

        let label = TspSelectableLabel(labelWithString: text)
        label.translatesAutoresizingMaskIntoConstraints = false
        label.isSelectable = false
        label.drawsBackground = false
        label.isBordered = false
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        label.font = TspPalette.bodyFont(sans: sans, size: Self.composerFooterFontSize)
        label.textColor = url != nil ? TspPalette.accent : TspPalette.footerFg
        label.toolTip = url?.absoluteString ?? text
        label.setContentCompressionResistancePriority(.init(compressionPriority), for: .horizontal)
        label.setContentHuggingPriority(.required, for: .vertical)
        box.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            label.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            label.topAnchor.constraint(equalTo: box.topAnchor),
            label.bottomAnchor.constraint(equalTo: box.bottomAnchor),
        ])
        box.onFocusTerminal = { [weak self] in self?.restoreAppropriateFirstResponder() }
        if let url {
            box.onClick = { [weak self] _ in
                if let hook = self?.onOpenURL {
                    hook(url)
                } else {
                    NSWorkspace.shared.open(url)
                }
            }
        }
        return box
    }

    func buildContextSummary(_ node: TspNode, in doc: TspDocument? = nil, sans: Bool) -> NSView? {
        var label = node.props["label"]?.textValue ?? ""
        if label.isEmpty {
            let own = plainText(of: node).trimmingCharacters(in: .whitespacesAndNewlines)
            if !own.isEmpty {
                label = own
            } else if let doc {
                label = node.children
                    .compactMap { doc.node($0) }
                    .filter { !$0.isHidden }
                    .map { plainText(of: $0).trimmingCharacters(in: .whitespacesAndNewlines) }
                    .first { !$0.isEmpty } ?? ""
            }
        }
        let total = node.props["total"]?.textValue
        guard !label.isEmpty else { return nil }
        let text = total.map { "\(label) / \($0)" } ?? label
        let value = node.props["value"]?.numberValue ?? 0
        let color: NSColor = value > 0.85 ? TspPalette.error : (value > 0.65 ? TspPalette.warning : TspPalette.footerFg)
        let lbl = makeLabel(NSAttributedString(string: text, attributes: [
            .font: TspPalette.bodyFont(sans: sans, size: Self.composerFooterFontSize),
            .foregroundColor: color,
        ]), selectable: false, wraps: false)
        if let tooltip = node.props["title"]?.stringValue, !tooltip.isEmpty {
            lbl.toolTip = tooltip
        }
        return lbl
    }

    /// Model selector chip: model name first, inline effort after (no stray chevron). The whole chip,
    /// gap included, opens omp's model picker; the inline effort chip keeps its own click (dropdown).
    func buildComposerModel(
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
        row.spacing = 6
        row.setHuggingPriority(.init(740), for: .vertical)

        let children = node.children.compactMap { doc.node($0) }.filter { !$0.isHidden }
        let textNodes = children.filter { $0.kind == "text" }
        let effortNodes = children.filter { $0.kind == "effort" }

        for textNode in textNodes {
            let name = plainText(of: textNode)
            guard !name.isEmpty else { continue }
            let lbl = makeLabel(NSAttributedString(string: name, attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: Self.composerFooterFontSize),
                .foregroundColor: TspPalette.fg,
            ]), selectable: false, wraps: false)
            row.addArrangedSubview(lbl)
        }
        for effortNode in effortNodes {
            let v = buildEffort(effortNode, sans: sans)
            let chip = attachActionsIfNeeded(v, node: effortNode, surface: surface)
            chip.identifier = NSUserInterfaceItemIdentifier("tsp:\(effortNode.id)")
            if let tooltip = effortNode.props["title"]?.stringValue, !tooltip.isEmpty {
                chip.toolTip = tooltip
            }
            row.addArrangedSubview(chip)
        }
        let chip = attachActionsIfNeeded(row, node: node, surface: surface)
        if let tooltip = node.props["title"]?.stringValue, !tooltip.isEmpty {
            chip.toolTip = tooltip
        }
        return chip
    }

    func resolvedComposerEffortLabel(_ node: TspNode, in doc: TspDocument) -> String {
        let children = node.children.compactMap { doc.node($0) }.filter { !$0.isHidden }
        // `persistent` arrives as the glyph alone (omp sends no level text beside it).
        return children.first(where: { $0.kind == "text" }).map(plainText)
            ?? children.first(where: { $0.kind == "effort" })?.props["level"]?.stringValue.map(Self.effortGlyphText)
            ?? ""
    }

    /// Effort chip in composer bar: understated non-bold level text (no loud colored dot).
    func buildComposerEffort(_ node: TspNode, doc: TspDocument, sans: Bool) -> NSView {
        let textLabel = resolvedComposerEffortLabel(node, in: doc)
        return makeLabel(NSAttributedString(string: textLabel, attributes: [
            .font: TspPalette.bodyFont(sans: sans, size: Self.composerFooterFontSize),
            .foregroundColor: TspPalette.accent,
        ]), selectable: false, wraps: false)
    }

    /// Hover-revealed action bar placed right-aligned just below user prompts (`omp.user.tools`: copy + edit)
    /// and assistant responses (`omp.turn.usage`: copy only) inside the existing inter-turn margin without
    /// adding vertical layout height.
    func buildTurnActionOverlay(
        _ node: TspNode,
        backgroundColor: NSColor = .clear,
        topInset: CGFloat = 0,
        copyOnly: Bool,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double
    ) -> NSView? {
        let row = NSStackView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 4
        row.setHuggingPriority(.required, for: .horizontal)
        row.setHuggingPriority(.required, for: .vertical)
        let iconColor = TspPalette.muted

        for cid in node.children {
            guard let child = doc.node(cid), !child.isHidden else { continue }
            guard child.kind == "icon" || child.kind == "button" else { continue }
            let isCopy = child.props["name"]?.stringValue == "copy"
                || child.props["icon"]?.stringValue == "copy"
                || child.role == "omp.turn.copy"
                || (child.props["actions"]?["click"]?.stringValue?.contains("copy") == true)
            if copyOnly {
                guard isCopy else { continue }
            }
            let itemView: NSView
            let iconName = child.props["name"]?.stringValue ?? child.props["icon"]?.stringValue
            let buttonText = child.props["label"]?.stringValue ?? child.props["text"]?.stringValue
            if child.kind == "icon" || (child.kind == "button" && iconName != nil && (buttonText?.isEmpty ?? true)) {
                let iconView = buildIcon(child, overrideColor: iconColor, pointSize: 11)
                (iconView as? TspAlignedIconView)?.verticalNudge = 0
                let pad = FlippedView()
                pad.translatesAutoresizingMaskIntoConstraints = false
                pad.addSubview(iconView)
                let idealW = pad.widthAnchor.constraint(equalToConstant: 18)
                idealW.priority = .defaultHigh
                let idealH = pad.heightAnchor.constraint(equalToConstant: 13)
                idealH.priority = .defaultHigh
                NSLayoutConstraint.activate([
                    pad.widthAnchor.constraint(greaterThanOrEqualToConstant: 18),
                    pad.heightAnchor.constraint(greaterThanOrEqualToConstant: 13),
                    idealW,
                    idealH,
                    iconView.centerXAnchor.constraint(equalTo: pad.centerXAnchor),
                    iconView.leadingAnchor.constraint(greaterThanOrEqualTo: pad.leadingAnchor),
                    iconView.trailingAnchor.constraint(lessThanOrEqualTo: pad.trailingAnchor),
                    iconView.centerYAnchor.constraint(equalTo: pad.centerYAnchor),
                    iconView.topAnchor.constraint(greaterThanOrEqualTo: pad.topAnchor),
                    iconView.bottomAnchor.constraint(lessThanOrEqualTo: pad.bottomAnchor),
                ])
                let attached = attachActionsIfNeeded(pad, node: child, surface: surface)
                if attached === pad, isCopy || child.kind == "button" {
                    let fallbackAct = isCopy
                        ? (copyOnly ? "copy-answer" : "copy-message")
                        : (child.props["act"]?.stringValue ?? child.props["action"]?.stringValue ?? "click")
                    let box = TspInteractiveBox()
                    box.translatesAutoresizingMaskIntoConstraints = false
                    box.onFocusTerminal = { [weak self] in self?.restoreAppropriateFirstResponder() }
                    box.onClick = { [weak self, weak box] event in
                        self?.performAction(fallbackAct, node: child, surface: surface, event: event, sourceView: box)
                    }
                    box.addSubview(pad)
                    NSLayoutConstraint.activate([
                        pad.leadingAnchor.constraint(equalTo: box.leadingAnchor),
                        pad.trailingAnchor.constraint(equalTo: box.trailingAnchor),
                        pad.topAnchor.constraint(equalTo: box.topAnchor),
                        pad.bottomAnchor.constraint(equalTo: box.bottomAnchor),
                    ])
                    itemView = box
                } else {
                    itemView = attached
                }
            } else {
                itemView = buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs)
            }
            if itemView.identifier == nil {
                itemView.identifier = NSUserInterfaceItemIdentifier("tsp:\(child.id)")
            }
            row.addArrangedSubview(itemView)
        }

        guard !row.arrangedSubviews.isEmpty else { return nil }

        let pill = TspHoverOverlayPill()
        pill.translatesAutoresizingMaskIntoConstraints = false
        pill.wantsLayer = true
        pill.layer?.backgroundColor = backgroundColor.cgColor
        pill.layer?.cornerRadius = 5
        pill.alphaValue = 0
        pill.identifier = NSUserInterfaceItemIdentifier("tsp:\(node.id)")
        pill.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 2),
            row.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -2),
            row.topAnchor.constraint(equalTo: pill.topAnchor, constant: topInset),
            row.bottomAnchor.constraint(equalTo: pill.bottomAnchor),
        ])
        return pill
    }

    func buildCard(
        _ node: TspNode,
        isOverlay: Bool,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double
    ) -> NSView {
        let container = FlippedView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.wantsLayer = true
        let tone = node.props["tone"]?.stringValue
        let isUserPrompt = !isOverlay && (node.role == "omp.user" || tone == "user")

        container.layer?.backgroundColor = (isOverlay ? TspPalette.overlayBg : TspPalette.cardBackground(forTone: tone)).cgColor
        if isUserPrompt {
            // Borderless rounded background matching the composer text box (10pt radius).
            container.layer?.cornerRadius = 10
            container.layer?.borderWidth = 0
        } else {
            container.layer?.cornerRadius = isOverlay ? 10 : 8
            container.layer?.borderWidth = 1
            container.layer?.borderColor = (isOverlay ? TspPalette.borderAccent : TspPalette.cardBorder(forTone: tone)).cgColor
        }

        let visibleChildren = node.children.compactMap { doc.node($0) }.filter { !$0.isHidden }
        let bodyChildren = (isUserPrompt ? visibleChildren.filter { $0.role != "omp.user.tools" } : visibleChildren)
            .filter { hasVisibleContent($0, in: doc) }
        let toolsChild = isUserPrompt ? visibleChildren.first(where: { $0.role == "omp.user.tools" }) : nil

        let isAutocompleteOverlay = isOverlay && (node.role == "omp.autocomplete" || node.props["anchor"]?["caret"] != nil)
        if isAutocompleteOverlay {
            TspOptionMenuStyle.applyContainerChrome(to: container)
            container.layer?.masksToBounds = true
        }
        let hPad: CGFloat = isAutocompleteOverlay ? TspOptionMenuStyle.containerPad : (isUserPrompt ? 8 : 9)
        let topPad: CGFloat = isAutocompleteOverlay ? TspOptionMenuStyle.containerPad : 6
        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4

        if let headSpans = node.props["head"]?.arrayValue, !headSpans.isEmpty {
            let headLabel = makeLabel(TspTextFormatter.attributedString(forSpans: headSpans, sans: sans, baseSize: isOverlay ? 13 : 12))
            stack.addArrangedSubview(headLabel)
            headLabel.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -(hPad * 2)).isActive = true
        } else if let title = node.props["title"]?.stringValue, isOverlay, !title.isEmpty {
            let headLabel = makeLabel(NSAttributedString(string: title, attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 13.5, weight: .semibold),
                .foregroundColor: TspPalette.fg,
            ]))
            stack.addArrangedSubview(headLabel)
        }

        for child in bodyChildren {
            let cv = buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs)
            stack.addArrangedSubview(cv)
            pinVerticalChildWidth(cv, node: child, to: stack, inset: hPad * 2)
        }

        // Multiline `TspSelectableLabel` carries a 4pt bottom measurement buffer (plus descender space);
        // trim `bottomPad` on user prompt boxes ending in one so top and bottom ink margins match optically.
        // Non-text tails (code blocks, images, chips) keep the full 6pt.
        var trailingView: NSView? = stack.arrangedSubviews.last
        while let nested = trailingView as? NSStackView, nested.orientation == .vertical {
            trailingView = nested.arrangedSubviews.last
        }
        let endsWithMultilineLabel = (trailingView as? TspSelectableLabel)?.maximumNumberOfLines == 0
        let bottomPad: CGFloat = isAutocompleteOverlay
            ? TspOptionMenuStyle.containerPad
            : (isUserPrompt && endsWithMultilineLabel ? 2 : 6)
        stack.edgeInsets = NSEdgeInsets(top: topPad, left: hPad, bottom: bottomPad, right: hPad)

        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])

        if let toolsChild,
           let pill = buildTurnActionOverlay(
               toolsChild,
               topInset: 3,
               copyOnly: false,
               doc: doc,
               surface: surface,
               sans: sans,
               nowMs: nowMs
           ) {
            let wrapper = TspHoverRevealContainer()
            wrapper.translatesAutoresizingMaskIntoConstraints = false
            wrapper.revealedView = pill
            wrapper.addSubview(container)
            wrapper.addSubview(pill)
            NSLayoutConstraint.activate([
                container.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor),
                container.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor),
                container.topAnchor.constraint(equalTo: wrapper.topAnchor),
                container.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor),
                pill.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),
                pill.topAnchor.constraint(equalTo: container.bottomAnchor, constant: 0),
            ])
            return wrapper
        }
        return container
    }

    func buildSectionHeaderItem(
        _ item: TspNode,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double,
        canToggle: Bool
    ) -> NSView {
        if item.kind == "text" {
            let toneColor = TspPalette.color(forTone: item.props["tone"]?.stringValue ?? "muted")
            let attr: NSAttributedString
            if let spans = item.props["spans"]?.arrayValue, !spans.isEmpty {
                attr = TspTextFormatter.attributedString(
                    forSpans: spans,
                    sans: sans,
                    baseSize: 12,
                    baseColor: toneColor
                )
            } else {
                attr = NSAttributedString(string: item.props["text"]?.stringValue ?? "", attributes: [
                    .font: TspPalette.bodyFont(sans: sans, size: 12),
                    .foregroundColor: toneColor,
                ])
            }
            let lbl = makeLabel(attr, selectable: !canToggle, wraps: false)
            lbl.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
            return lbl
        }
        let v = buildView(for: item, in: doc, surface: surface, sans: sans, nowMs: nowMs)
        v.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        return v
    }

    func buildSection(
        _ node: TspNode,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double
    ) -> NSView {
        let headNode = sectionHeadNode(node, in: doc)
        let headNodeId = headNode?.id ?? node.props["head"]?.stringValue
        let headSpans = node.props["head"]?.arrayValue
        let bodyChildren = node.children.filter { $0 != headNodeId }
            .compactMap { doc.node($0) }
            .filter { hasVisibleContent($0, in: doc) }
        let hasHeader = sectionHasVisibleHeader(node, in: doc)
        let isLazyCollapsible = (node.props["collapsible"]?.boolValue == true)
            && (node.props["collapsed"]?.boolValue == true)
        let canToggle = hasHeader && (((node.props["collapsible"]?.boolValue ?? true) && !bodyChildren.isEmpty) || isLazyCollapsible)
        let collapsed = canToggle
            ? session.effectiveCollapsed(node: node, defaultValue: node.props["collapsed"]?.boolValue ?? false)
            : false

        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 3
        stack.setHuggingPriority(.required, for: .vertical)

        if hasHeader {
            let headerBox = TspInteractiveBox()
            headerBox.translatesAutoresizingMaskIntoConstraints = false
            headerBox.onFocusTerminal = { [weak self] in self?.restoreAppropriateFirstResponder() }
            if canToggle {
                headerBox.onClick = { [weak self] _ in
                    self?.session.toggleFold(
                        surfaceId: surface.id,
                        nodeId: node.id,
                        key: node.siblingKey,
                        currentlyCollapsed: collapsed
                    )
                }
            }

            let headerRow = NSStackView()
            headerRow.translatesAutoresizingMaskIntoConstraints = false
            headerRow.orientation = .horizontal
            headerRow.alignment = .centerY
            headerRow.spacing = 6
            headerRow.setClippingResistancePriority(.required, for: .horizontal)
            headerRow.setHuggingPriority(.required, for: .vertical)

            if canToggle {
                let chevron = makeLabel(NSAttributedString(string: collapsed ? "▸" : "▾", attributes: [
                    .font: TspPalette.monoFont(size: 10),
                    .foregroundColor: TspPalette.dim,
                ]), selectable: false, wraps: false)
                chevron.setContentCompressionResistancePriority(.required, for: .horizontal)
                headerRow.addArrangedSubview(chevron)
            }

            if let headSpans, !headSpans.isEmpty {
                let attr = TspTextFormatter.attributedString(forSpans: headSpans, sans: sans, baseSize: 12, baseColor: TspPalette.muted)
                let lbl = makeLabel(attr, selectable: !canToggle, wraps: false)
                lbl.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
                headerRow.addArrangedSubview(lbl)
            } else if let headNode {
                // Flatten row headers directly into `headerRow` so nested `NSStackView` clipping
                // never drops "Thinking…", elapsed timers, or rate labels after the spinner.
                if headNode.kind == "row" {
                    for cid in headNode.children {
                        guard let item = doc.node(cid), hasVisibleContent(item, in: doc) else { continue }
                        headerRow.addArrangedSubview(buildSectionHeaderItem(
                            item, doc: doc, surface: surface, sans: sans, nowMs: nowMs, canToggle: canToggle
                        ))
                    }
                } else {
                    headerRow.addArrangedSubview(buildSectionHeaderItem(
                        headNode, doc: doc, surface: surface, sans: sans, nowMs: nowMs, canToggle: canToggle
                    ))
                }
                if let tip = headNode.props["title"]?.stringValue, !tip.isEmpty {
                    if isBuildingDock {
                        headerBox.toolTip = tip
                    } else {
                        headerBox.tspDynamicToolTip = tip
                    }
                }
            } else if let title = node.props["title"]?.stringValue ?? headNodeId, !title.isEmpty {
                let lbl = makeLabel(NSAttributedString(string: title, attributes: [
                    .font: TspPalette.bodyFont(sans: sans, size: 12, weight: .regular),
                    .foregroundColor: TspPalette.muted,
                ]), selectable: !canToggle, wraps: false)
                lbl.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
                headerRow.addArrangedSubview(lbl)
            }

            headerBox.addSubview(headerRow)
            NSLayoutConstraint.activate([
                headerRow.leadingAnchor.constraint(equalTo: headerBox.leadingAnchor),
                headerRow.trailingAnchor.constraint(lessThanOrEqualTo: headerBox.trailingAnchor),
                headerRow.topAnchor.constraint(equalTo: headerBox.topAnchor, constant: 1),
                headerRow.bottomAnchor.constraint(equalTo: headerBox.bottomAnchor, constant: -1),
            ])
            stack.addArrangedSubview(headerBox)
            headerBox.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }


        if !collapsed && !bodyChildren.isEmpty {
            let leftIndent: CGFloat = hasHeader ? 12 : 0
            let bodyStack = NSStackView()
            bodyStack.translatesAutoresizingMaskIntoConstraints = false
            bodyStack.orientation = .vertical
            bodyStack.alignment = .leading
            bodyStack.spacing = 3
            bodyStack.edgeInsets = NSEdgeInsets(top: hasHeader ? 1 : 0, left: leftIndent, bottom: 1, right: 0)
            bodyStack.setHuggingPriority(.required, for: .vertical)
            for child in bodyChildren {
                let cv = buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs)
                bodyStack.addArrangedSubview(cv)
                pinVerticalChildWidth(cv, node: child, to: bodyStack, inset: leftIndent)
            }
            stack.addArrangedSubview(bodyStack)
            bodyStack.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        return stack
    }

    func buildRule() -> NSView {
        let wrap = FlippedView()
        wrap.translatesAutoresizingMaskIntoConstraints = false
        let line = NSView()
        line.translatesAutoresizingMaskIntoConstraints = false
        line.wantsLayer = true
        line.layer?.backgroundColor = TspPalette.borderMuted.cgColor
        wrap.addSubview(line)
        NSLayoutConstraint.activate([
            line.leadingAnchor.constraint(equalTo: wrap.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: wrap.trailingAnchor),
            line.topAnchor.constraint(equalTo: wrap.topAnchor, constant: 3),
            line.bottomAnchor.constraint(equalTo: wrap.bottomAnchor, constant: -3),
            line.heightAnchor.constraint(equalToConstant: 1),
        ])
        return wrap
    }

    func buildSpacer(_ node: TspNode) -> NSView {
        let v = NSView()
        v.translatesAutoresizingMaskIntoConstraints = false
        let h: CGFloat
        switch node.props["size"]?.stringValue {
        case "xs": h = 4
        case "sm": h = 8
        case "md": h = 14
        case "lg": h = 20
        default: h = 8
        }
        v.heightAnchor.constraint(equalToConstant: h).isActive = true
        return v
    }

    func buildScrollBox(
        _ node: TspNode,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double
    ) -> NSView {
        let inner = buildStack(node, orientation: .vertical, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.borderType = .noBorder
        scroll.documentView = inner
        scroll.heightAnchor.constraint(lessThanOrEqualToConstant: 260).isActive = true
        return scroll
    }

    /// Stands in for a kind cterm cannot draw yet, naming it so a new omp block gets noticed while
    /// still rendering its children or fallback text underneath.
    func buildUnknownKind(
        _ node: TspNode,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double
    ) -> NSView {
        let header = makeLabel(NSAttributedString(string: "⚠︎ unsupported block: \(node.kind)", attributes: [
            .font: TspPalette.monoFont(size: 11),
            .foregroundColor: TspPalette.warning,
        ]), selectable: true, wraps: false)
        let stack = NSStackView(views: [header])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        if !node.children.isEmpty {
            stack.addArrangedSubview(buildStack(node, orientation: .vertical, doc: doc, surface: surface, sans: sans, nowMs: nowMs))
        } else if let text = [
            plainText(of: node),
            node.props["label"]?.stringValue,
            node.props["title"]?.stringValue,
            node.props["alt"]?.stringValue,
        ].compactMap({ $0 }).first(where: { !$0.isEmpty }) {
            stack.addArrangedSubview(makeLabel(NSAttributedString(string: text, attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 12),
                .foregroundColor: TspPalette.dim,
            ])))
        }
        let box = askPadded(stack, NSEdgeInsets(top: 4, left: 8, bottom: 4, right: 8))
        box.wantsLayer = true
        box.layer?.backgroundColor = TspPalette.warning.withAlphaComponent(0.08).cgColor
        box.layer?.borderColor = TspPalette.warning.withAlphaComponent(0.45).cgColor
        box.layer?.borderWidth = 1
        box.layer?.cornerRadius = 6
        box.setContentHuggingPriority(.required, for: .horizontal)
        return box
    }

    func buildEmpty(_ node: TspNode, sans: Bool) -> NSView {
        let text = node.props["text"]?.stringValue ?? node.props["title"]?.stringValue ?? ""
        return makeLabel(NSAttributedString(string: text, attributes: [
            .font: TspPalette.bodyFont(sans: sans, size: 11.5),
            .foregroundColor: TspPalette.dim,
        ]))
    }

    func buildText(_ node: TspNode, in doc: TspDocument, sans: Bool) -> NSView {
        let toneColor = TspPalette.color(forTone: node.props["tone"]?.stringValue)
        let parent = node.parentId.flatMap { doc.node($0) }
        let parentRole = parent?.role
        let inComposerBar = parentRole == "omp.composer.bar" || node.role == "omp.composer.context"
        let attr: NSAttributedString
        if let spans = node.props["spans"]?.arrayValue, !spans.isEmpty {
            attr = TspTextFormatter.attributedString(
                forSpans: spans,
                sans: sans,
                baseSize: inComposerBar ? Self.composerFooterFontSize : (isBuildingDock ? 14 : 13),
                baseColor: toneColor
            )
        } else {
            let text = node.props["text"]?.stringValue ?? ""
            let plain = NSMutableAttributedString(string: text, attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: inComposerBar ? Self.composerFooterFontSize : (isBuildingDock ? 13 : 12)),
                .foregroundColor: toneColor,
            ])
            TspTextFormatter.applyDetectedURLs(to: plain, color: TspPalette.hyperlink)
            attr = plain
        }
        let isSingleLineRole = node.role == "omp.working.sep"
            || node.role == "omp.working.label"
            || parentRole == "omp.working.stop"
        // Inside a row, text only wraps when omp asks for it (`wrap: "word"`): a wrapping label has no
        // intrinsic width, so the row would squeeze it to a few points and stack it one glyph per line.
        let isInRow = ["row", "status", "buttons"].contains(parent?.kind ?? "")
        let wrap = node.props["wrap"]?.stringValue
        let truncate = node.props["truncate"]?.stringValue
        let wrapNone = wrap == "none" || isSingleLineRole || (isInRow && wrap == nil) || (truncate != nil && wrap != "word")
        if wrapNone, !isSingleLineRole, let lines = node.props["lines"]?.intValue, lines > 1,
           let clipped = Self.truncatedLines(attr, max: lines) {
            // `wrap: "none"` with `lines: N` (a paste preview): up to N unwrapped lines, each ending in `…`.
            // A single-line field would draw only the first line.
            let label = makeLabel(clipped, selectable: true, wraps: true)
            label.attributedStringValue = clipped // the cell's line break mode restyles every run
            return label
        }
        let label = makeLabel(attr, selectable: !isSingleLineRole, wraps: !wrapNone)
        if wrapNone, let truncate {
            switch truncate {
            case "start": label.lineBreakMode = .byTruncatingHead
            case "middle": label.lineBreakMode = .byTruncatingMiddle
            default: label.lineBreakMode = .byTruncatingTail
            }
        }
        return label
    }

    /// The first `max` lines of `attr`, each truncated at its tail instead of wrapping; nil when it is one line.
    static func truncatedLines(_ attr: NSAttributedString, max: Int) -> NSAttributedString? {
        let out = NSMutableAttributedString(attributedString: attr)
        let s = out.mutableString
        // Pasted text may carry `\r\n` / `\r`; each `\r` would draw as an extra paragraph.
        s.replaceOccurrences(of: "\r\n", with: "\n", options: [], range: NSRange(location: 0, length: s.length))
        s.replaceOccurrences(of: "\r", with: "\n", options: [], range: NSRange(location: 0, length: s.length))
        var searchFrom = 0
        for _ in 0..<max {
            let r = s.range(of: "\n", options: [], range: NSRange(location: searchFrom, length: s.length - searchFrom))
            guard r.location != NSNotFound else { searchFrom = s.length; break }
            searchFrom = r.location + 1
        }
        if searchFrom < s.length { out.deleteCharacters(in: NSRange(location: searchFrom, length: s.length - searchFrom)) }
        while s.hasSuffix("\n") { out.deleteCharacters(in: NSRange(location: s.length - 1, length: 1)) }
        guard s.contains("\n") else { return nil }
        let full = NSRange(location: 0, length: out.length)
        var styles: [(NSRange, NSParagraphStyle?)] = []
        out.enumerateAttribute(.paragraphStyle, in: full) { value, range, _ in styles.append((range, value as? NSParagraphStyle)) }
        for (range, style) in styles {
            let p = (style?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
            p.lineBreakMode = .byTruncatingTail
            out.addAttribute(.paragraphStyle, value: p, range: range)
        }
        return out
    }

    /// Footnote definitions as a compact muted list under a short hairline.
    func buildFootnoteList(_ items: [(label: String, text: String)], sans: Bool) -> NSView {
        let container = FlippedView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        container.setContentHuggingPriority(.required, for: .vertical)
        let rule = NSView()
        rule.translatesAutoresizingMaskIntoConstraints = false
        rule.wantsLayer = true
        rule.layer?.backgroundColor = TspPalette.borderMuted.cgColor

        let size: CGFloat = 12
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 3
        style.paragraphSpacing = 3
        let text = NSMutableAttributedString()
        for (index, item) in items.enumerated() {
            text.append(TspTextFormatter.footnotePill(item.label, size: size))
            text.append(NSAttributedString(string: " ", attributes: [.font: TspPalette.bodyFont(sans: sans, size: size)]))
            text.append(TspTextFormatter.inlineMarkdown(
                item.text, sans: sans, size: size, weight: .regular, color: TspPalette.muted
            ))
            if index < items.count - 1 {
                text.append(NSAttributedString(string: "\n"))
            }
        }
        text.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: text.length))
        let label = makeLabel(text)
        container.addSubview(rule)
        container.addSubview(label)
        NSLayoutConstraint.activate([
            rule.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            rule.topAnchor.constraint(equalTo: container.topAnchor),
            rule.widthAnchor.constraint(equalToConstant: 48),
            rule.heightAnchor.constraint(equalToConstant: 1),
            label.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            label.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            label.topAnchor.constraint(equalTo: rule.bottomAnchor, constant: 8),
            label.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        return container
    }

    func buildBlockquote(_ text: String, sans: Bool) -> NSView {
        let container = FlippedView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.wantsLayer = true
        container.layer?.backgroundColor = TspPalette.quoteBg.cgColor
        container.layer?.cornerRadius = 6
        container.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        container.setContentHuggingPriority(.required, for: .vertical)

        let rail = NSView()
        rail.translatesAutoresizingMaskIntoConstraints = false
        rail.wantsLayer = true
        rail.layer?.backgroundColor = TspPalette.quoteBar.cgColor
        rail.layer?.cornerRadius = 1.5

        // A quote holding a directive or callout lays out its blocks; plain quotes stay one label.
        let holdsBlocks = TspTextFormatter.parseMarkdownBlocks(text).contains {
            switch $0 {
            case .directive, .callout: return true
            default: return false
            }
        }
        let label: NSView = holdsBlocks ? buildMarkdownContent(text, sans: sans) : makeLabel(TspTextFormatter.attributedString(
            forMarkdown: text,
            sans: sans,
            baseSize: 13,
            baseColor: TspPalette.footerFg
        ))

        container.addSubview(rail)
        container.addSubview(label)
        NSLayoutConstraint.activate([
            rail.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 0),
            rail.topAnchor.constraint(equalTo: container.topAnchor, constant: 4),
            rail.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -4),
            rail.widthAnchor.constraint(equalToConstant: 3),
            label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
            label.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -10),
            label.topAnchor.constraint(equalTo: container.topAnchor, constant: 6),
            label.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -6),
        ])
        return container
    }

    static func formatMarkdownTable(
        headers: [String],
        alignments: [NSTextAlignment],
        rows: [[String]]
    ) -> String {
        let colCount = max(headers.count, rows.map(\.count).max() ?? 0)
        guard colCount > 0 else { return "" }
        func escapeCell(_ s: String) -> String {
            s.replacingOccurrences(of: "|", with: "\\|")
                .replacingOccurrences(of: "\n", with: " ")
        }
        var lines: [String] = []
        let headerRow = (0..<colCount).map { c in escapeCell(c < headers.count ? headers[c] : "") }
        lines.append("| " + headerRow.joined(separator: " | ") + " |")
        let sepRow = (0..<colCount).map { c -> String in
            let align = c < alignments.count ? alignments[c] : .left
            switch align {
            case .center: return ":---:"
            case .right: return "---:"
            default: return "---"
            }
        }
        lines.append("| " + sepRow.joined(separator: " | ") + " |")
        for row in rows {
            let cells = (0..<colCount).map { c in escapeCell(c < row.count ? row[c] : "") }
            lines.append("| " + cells.joined(separator: " | ") + " |")
        }
        return lines.joined(separator: "\n")
    }

    /// GFM table: flat hairline grid whose widest prose columns wrap first; once columns reach their
    /// floor (`min(14em, 45%)`) the table scrolls horizontally instead of crushing them.
    func buildNativeTableView(
        headers: [String],
        alignments: [NSTextAlignment],
        rows: [[String]],
        sans: Bool
    ) -> NSView {
        let colCount = max(headers.count, rows.map(\.count).max() ?? 0)
        let totalRows = (headers.isEmpty ? 0 : 1) + rows.count
        let markdown = Self.formatMarkdownTable(headers: headers, alignments: alignments, rows: rows)
        let container = TspTableContainerView(tableMarkdown: markdown, rowCount: totalRows, columnCount: colCount)
        container.translatesAutoresizingMaskIntoConstraints = false
        container.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        guard colCount > 0 else { return container }

        let size: CGFloat = 12.5
        var columns: [TspGridTableView.Column] = []
        columns.reserveCapacity(colCount)
        for c in 0..<colCount {
            let header = c < headers.count ? headers[c] : ""
            columns.append(TspGridTableView.Column(
                header: headers.isEmpty ? nil : TspTextFormatter.inlineMarkdown(
                    header, sans: sans, size: size, weight: .semibold, color: TspPalette.fg
                ),
                alignment: c < alignments.count ? alignments[c] : .left
            ))
        }
        let cells: [[NSAttributedString]] = rows.map { row in
            (0..<colCount).map { c in
                TspTextFormatter.attributedString(forMarkdown: c < row.count ? row[c] : "", sans: sans, baseSize: size)
            }
        }
        let grid = TspGridTableView(mode: .prose, columns: columns, rows: cells, floorEm: 14 * size)
        container.addSubview(grid)
        NSLayoutConstraint.activate([
            grid.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            grid.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            grid.topAnchor.constraint(equalTo: container.topAnchor),
            grid.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        return container
    }

    func buildRows(_ node: TspNode) -> NSView {
        let lines = node.props["lines"]?.arrayValue?.compactMap(\.stringValue)
            ?? node.props["rows"]?.arrayValue?.compactMap(\.stringValue)
            ?? []
        return makeLabel(TspTextFormatter.attributedString(forAnsi: lines.joined(separator: "\n")))
    }

    func buildKV(_ node: TspNode, sans: Bool) -> NSView {
        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        let pairs = node.props["items"]?.arrayValue ?? node.props["entries"]?.arrayValue ?? []
        for entry in pairs {
            let row = NSMutableAttributedString()
            if let kSpans = entry["k"]?.arrayValue ?? entry["key"]?.arrayValue {
                row.append(TspTextFormatter.attributedString(forSpans: kSpans, sans: sans, baseSize: 11.5, baseColor: TspPalette.muted))
            } else {
                let k = entry["k"]?.stringValue ?? entry["key"]?.stringValue ?? ""
                row.append(NSAttributedString(string: k, attributes: [
                    .font: TspPalette.bodyFont(sans: sans, size: 11.5),
                    .foregroundColor: TspPalette.muted,
                ]))
            }
            row.append(NSAttributedString(string: ": ", attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 11.5),
                .foregroundColor: TspPalette.dim,
            ]))
            if let vSpans = entry["v"]?.arrayValue ?? entry["value"]?.arrayValue {
                row.append(TspTextFormatter.attributedString(forSpans: vSpans, sans: sans, baseSize: 11.5, baseColor: TspPalette.fg))
            } else {
                let v = entry["v"]?.stringValue ?? entry["value"]?.stringValue ?? ""
                row.append(NSAttributedString(string: v, attributes: [
                    .font: TspPalette.bodyFont(sans: sans, size: 11.5),
                    .foregroundColor: TspPalette.fg,
                ]))
            }
            stack.addArrangedSubview(makeLabel(row))
        }
        return stack
    }

    func buildStats(_ node: TspNode, sans: Bool) -> NSView {
        let row = NSStackView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .horizontal
        row.spacing = 12
        for item in node.props["items"]?.arrayValue ?? [] {
            let label = item["label"]?.stringValue ?? ""
            let value = item["value"]?.stringValue ?? ""
            let s = NSMutableAttributedString(string: "\(value) ", attributes: [
                .font: TspPalette.monoFont(size: 12, weight: .semibold),
                .foregroundColor: TspPalette.fg,
            ])
            s.append(NSAttributedString(string: label, attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 11.5),
                .foregroundColor: TspPalette.muted,
            ]))
            row.addArrangedSubview(makeLabel(s, wraps: false))
        }
        return row
    }

    func buildTable(_ node: TspNode, sans: Bool) -> NSView {
        if let cols = node.props["cols"]?.arrayValue {
            return buildDataTable(node, cols: cols, sans: sans)
        }
        let headers = (node.props["headers"]?.arrayValue ?? node.props["columns"]?.arrayValue ?? [])
            .compactMap { $0.stringValue ?? $0["label"]?.stringValue }
        let rows: [[String]] = (node.props["rows"]?.arrayValue ?? []).map { rowVal in
            let cells = rowVal.arrayValue ?? rowVal["cells"]?.arrayValue ?? []
            return cells.map { $0.stringValue ?? "" }
        }
        let alignments = Array(repeating: NSTextAlignment.left, count: max(headers.count, rows.map(\.count).max() ?? 0))
        return buildNativeTableView(headers: headers, alignments: alignments, rows: rows, sans: sans)
    }

    /// omp `table`: `cols [{id, head, align, truncate, priority, grow, mono}]` and keyed
    /// `rows [{id, cells: {colId: Cell}}]`. Single-line cells; lowest-priority columns hide first
    /// when the pane is too narrow.
    func buildDataTable(_ node: TspNode, cols: [TspValue], sans: Bool) -> NSView {
        let isHotkeys = node.role == "omp.hotkeys.table"
        var columns: [TspGridTableView.Column] = []
        var ids: [String] = []
        var monos: [Bool] = []
        for col in cols {
            guard let id = col["id"]?.stringValue else { continue }
            ids.append(id)
            monos.append(col["mono"]?.boolValue == true)
            var header: NSAttributedString?
            let headAttrs: [NSAttributedString.Key: Any] = [
                .font: TspPalette.bodyFont(sans: sans, size: 12, weight: .medium),
                .foregroundColor: TspPalette.muted,
            ]
            if let text = col["head"]?.stringValue, !text.isEmpty {
                header = NSAttributedString(string: text, attributes: headAttrs)
            } else if let spans = col["head"]?.arrayValue, !spans.isEmpty {
                header = TspTextFormatter.attributedString(forSpans: spans, sans: sans, baseSize: 12, baseColor: TspPalette.muted)
            }
            let alignment: NSTextAlignment
            switch col["align"]?.stringValue {
            case "end": alignment = .right
            case "center": alignment = .center
            default: alignment = .left
            }
            let lineBreak: NSLineBreakMode
            switch col["truncate"]?.stringValue {
            case "start": lineBreak = .byTruncatingHead
            case "middle": lineBreak = .byTruncatingMiddle
            default: lineBreak = .byTruncatingTail
            }
            columns.append(TspGridTableView.Column(
                header: header,
                alignment: alignment,
                lineBreak: lineBreak,
                priority: col["priority"]?.numberValue ?? 0,
                grow: col["grow"]?.numberValue ?? 0
            ))
        }
        var plainRows: [[String]] = []
        let cells: [[NSAttributedString]] = (node.props["rows"]?.arrayValue ?? []).map { row in
            let dict = row["cells"]?.objectValue ?? [:]
            let disabled = row["disabled"]?.boolValue == true || row["disabled"]?.stringValue != nil
            let rendered: [NSAttributedString] = ids.enumerated().map { index, id in
                let size: CGFloat = isHotkeys && index > 0 ? 13 : 12.5
                let cell = dict[id].map {
                    Self.tableCellString($0, sans: sans, size: size, mono: monos[index])
                } ?? NSAttributedString()
                guard disabled else { return cell }
                let dimmed = NSMutableAttributedString(attributedString: cell)
                dimmed.addAttribute(.foregroundColor, value: TspPalette.dim, range: NSRange(location: 0, length: dimmed.length))
                return dimmed
            }
            plainRows.append(rendered.map(\.string))
            return rendered
        }
        let headers = columns.map { $0.header?.string ?? "" }
        let markdown = Self.formatMarkdownTable(
            headers: headers,
            alignments: columns.map(\.alignment),
            rows: plainRows
        )
        let container = TspTableContainerView(
            tableMarkdown: markdown,
            rowCount: cells.count + (columns.contains { $0.header != nil } ? 1 : 0),
            columnCount: columns.count
        )
        container.translatesAutoresizingMaskIntoConstraints = false
        container.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        guard !columns.isEmpty else { return container }
        let grid = TspGridTableView(mode: .data, columns: columns, rows: cells, floorEm: 0)
        // Content-sized overlays (`/hotkeys`) widen to show every column; pane widths still win.
        grid.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        container.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        container.addSubview(grid)
        NSLayoutConstraint.activate([
            grid.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            grid.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            grid.topAnchor.constraint(equalTo: container.topAnchor),
            grid.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        return container
    }

    /// One `table` cell: a string, a span list (`key` spans as flat keycaps), a number/bool, or a
    /// `{text, tone, dot, icon}` / `{badge}` / `{button}` object.
    static func tableCellString(_ value: TspValue, sans: Bool, size: CGFloat, mono: Bool) -> NSAttributedString {
        let font = mono ? TspPalette.monoFont(size: size - 0.5) : TspPalette.bodyFont(sans: sans, size: size)
        func plain(_ text: String, color: NSColor = TspPalette.fg) -> NSAttributedString {
            let out = NSMutableAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
            TspTextFormatter.applyDetectedURLs(to: out, color: TspPalette.hyperlink)
            return out
        }
        func spans(_ list: [TspValue], color: NSColor = TspPalette.fg) -> NSAttributedString {
            let out = NSMutableAttributedString()
            var previousWasKey = false
            for span in list {
                let isKey = (span["s"]?.stringValue ?? "").split(separator: " ").contains("key")
                if isKey, previousWasKey {
                    out.append(NSAttributedString(string: " ", attributes: [.font: font]))
                }
                let piece = NSMutableAttributedString(attributedString: TspTextFormatter.attributedString(
                    forSpans: [span], sans: sans, baseSize: size, baseColor: color
                ))
                if isKey {
                    piece.insert(NSAttributedString(string: "\u{2009}", attributes: [.font: font]), at: 0)
                    piece.append(NSAttributedString(string: "\u{2009}", attributes: [.font: font]))
                    piece.addAttribute(
                        .backgroundColor,
                        value: NSColor(white: 1, alpha: 0.09),
                        range: NSRange(location: 0, length: piece.length)
                    )
                }
                out.append(piece)
                previousWasKey = isKey
            }
            if mono {
                out.enumerateAttribute(.font, in: NSRange(location: 0, length: out.length)) { value, range, _ in
                    guard let f = value as? NSFont, !f.isFixedPitch else { return }
                    out.addAttribute(.font, value: TspPalette.monoFont(size: size - 0.5), range: range)
                }
            }
            return out
        }
        func text(_ value: TspValue?, color: NSColor) -> NSAttributedString {
            if let s = value?.stringValue { return plain(s, color: color) }
            if let list = value?.arrayValue { return spans(list, color: color) }
            return NSAttributedString()
        }
        if let s = value.stringValue { return plain(s) }
        if let list = value.arrayValue { return spans(list) }
        if let n = value.numberValue {
            return plain(n.rounded() == n && abs(n) < 1e15 ? String(Int64(n)) : String(n))
        }
        if let b = value.boolValue { return plain(b ? "true" : "false") }
        guard value.objectValue != nil else { return NSAttributedString() }
        if let badge = value["badge"] {
            let tone = TspPalette.color(forTone: badge["tone"]?.stringValue ?? "muted")
            return text(badge["text"], color: tone)
        }
        if let button = value["button"] {
            return text(button["text"], color: TspPalette.accent)
        }
        let tone = value["tone"]?.stringValue
        let color = tone.map { TspPalette.color(forTone: $0) } ?? TspPalette.fg
        let out = NSMutableAttributedString()
        if let dot = value["dot"]?.stringValue {
            out.append(plain("● ", color: TspPalette.color(forTone: dot)))
        } else if let icon = value["icon"]?.stringValue,
                  let symbol = TspPalette.symbolName(forIcon: icon),
                  let image = NSImage(systemSymbolName: symbol, accessibilityDescription: icon) {
            let tint = tone.map { TspPalette.color(forTone: $0) } ?? TspPalette.dim
            let cfg = NSImage.SymbolConfiguration(pointSize: size - 1, weight: .regular)
                .applying(.init(paletteColors: [tint]))
            let attachment = NSTextAttachment()
            attachment.image = image.withSymbolConfiguration(cfg) ?? image
            let h = size
            let imgSize = attachment.image?.size ?? NSSize(width: h, height: h)
            let w = imgSize.height > 0 ? imgSize.width / imgSize.height * h : h
            attachment.bounds = NSRect(x: 0, y: TspPalette.centeredAttachmentY(height: h, font: font), width: w, height: h)
            out.append(NSAttributedString(attachment: attachment))
            out.append(plain(" "))
        }
        out.append(text(value["text"], color: color))
        return out
    }

    func buildBadge(_ node: TspNode, sans: Bool) -> NSView {
        let tone = node.props["tone"]?.stringValue
        let text = node.props["text"]?.stringValue ?? node.props["label"]?.stringValue ?? ""
        let accentColor = TspPalette.color(forTone: tone)
        let label = makeLabel(NSAttributedString(string: text, attributes: [
            .font: TspPalette.bodyFont(sans: sans, size: 11, weight: .medium),
            .foregroundColor: accentColor,
        ]), selectable: false, wraps: false)
        label.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        label.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        return TspLabelAlignment.makePill(
            label: label,
            background: accentColor.withAlphaComponent(0.16),
            cornerRadius: 4,
            horizontalPadding: 5,
            verticalPadding: 1.5,
            minSquare: true,
            compression: NSLayoutConstraint.Priority.required.rawValue
        )
    }

    func buildKbd(_ node: TspNode) -> NSView {
        buildKbd(keys: node.props["keys"]?.arrayValue?.compactMap(\.stringValue)
            ?? (node.props["text"]?.stringValue.map { [$0] } ?? []))
    }

    func buildKbd(keys: [String]) -> NSView {
        let labelText = keys.map { key -> String in
            switch key.lowercased() {
            case "enter", "return": return "⏎"
            case "escape", "esc": return "esc"
            case "tab": return "⇥"
            case "shift": return "⇧"
            case "cmd", "meta": return "⌘"
            case "ctrl": return "⌃"
            case "alt", "opt": return "⌥"
            default: return key
            }
        }.joined(separator: " ")

        let font = TspPalette.monoFont(size: 11, weight: .medium)
        let attributed = NSAttributedString(string: labelText, attributes: [
            .font: font,
            .foregroundColor: TspPalette.muted,
        ])
        let label = makeLabel(attributed, selectable: false, wraps: false)
        return TspLabelAlignment.makePill(
            label: label,
            background: TspPalette.pillBg,
            border: TspPalette.border,
            cornerRadius: 4,
            horizontalPadding: 6,
            verticalPadding: 2,
            compression: NSLayoutConstraint.Priority.required.rawValue
        )
    }

    func buildIcon(
        _ node: TspNode,
        overrideColor: NSColor? = nil,
        pointSize: CGFloat = 11
    ) -> NSView {
        let isFlashedCopy = copiedIconNodeIds.contains(node.id)
        let name = node.props["name"]?.stringValue ?? node.props["icon"]?.stringValue ?? ""
        let color = isFlashedCopy
            ? TspPalette.success
            : (overrideColor ?? TspPalette.iconTint(forIcon: name, tone: node.props["tone"]?.stringValue))
        let symbolName = isFlashedCopy ? "checkmark" : TspPalette.symbolName(forIcon: name)
        if let symbolName, let baseImg = NSImage(systemSymbolName: symbolName, accessibilityDescription: name) {
            let cfg = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .regular)
            let img = baseImg.withSymbolConfiguration(cfg) ?? baseImg
            let iv = TspAlignedIconView(image: img)
            iv.translatesAutoresizingMaskIntoConstraints = false
            iv.contentTintColor = color
            iv.symbolConfiguration = cfg
            iv.imageScaling = .scaleProportionallyDown
            iv.imageAlignment = .alignCenter
            iv.setContentHuggingPriority(.required, for: .horizontal)
            iv.setContentHuggingPriority(.required, for: .vertical)
            iv.setContentCompressionResistancePriority(.required, for: .horizontal)
            iv.setContentCompressionResistancePriority(.required, for: .vertical)
            let box = ceil(pointSize + 2)
            NSLayoutConstraint.activate([
                iv.widthAnchor.constraint(equalToConstant: box),
                iv.heightAnchor.constraint(equalToConstant: box),
            ])
            return iv
        }
        // Never print raw internal icon identifier names as visible text.
        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.widthAnchor.constraint(equalToConstant: 0).isActive = true
        spacer.heightAnchor.constraint(equalToConstant: 0).isActive = true
        return spacer
    }

    func resolvedImage(for node: TspNode) -> NSImage? {
        if let blobId = node.props["blob"]?.stringValue, !blobId.isEmpty {
            let key = blobId.lowercased()
            if let cached = blobImageCache[key] {
                return cached
            }
            if let data = session.blobData(for: key),
               let image = NSImage(data: data),
               image.isValid {
                blobImageCache[key] = image
                return image
            }
        }
        if let rawPath = node.props["href"]?.stringValue ?? node.props["path"]?.stringValue,
           !rawPath.isEmpty {
            let filePath: String?
            if rawPath.hasPrefix("/") {
                filePath = rawPath
            } else if rawPath.hasPrefix("file://"), let url = URL(string: rawPath), url.isFileURL {
                filePath = url.path
            } else {
                filePath = nil
            }
            if let filePath,
               let image = NSImage(contentsOfFile: filePath),
               image.isValid {
                return image
            }
        }
        return nil
    }

    /// Compact horizontal attachment chip (`60x60` rounded thumbnail left, `#1` + dims right).
    func buildComposerChip(
        _ node: TspNode,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double
    ) -> NSView {
        let visibleChildren = node.children.compactMap { doc.node($0) }.filter { !$0.isHidden }
        if node.props["kind"]?.stringValue == "paste" || node.props["expansion"]?.stringValue != nil {
            return buildComposerPasteChip(node, visibleChildren: visibleChildren, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
        }
        guard let imageNode = visibleChildren.first(where: { $0.kind == "image" }) else {
            return buildCard(node, isOverlay: false, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
        }
        let textChildren = visibleChildren.filter { $0.kind != "image" }

        let chip = FlippedView()
        chip.translatesAutoresizingMaskIntoConstraints = false
        chip.wantsLayer = true
        chip.layer?.backgroundColor = TspPalette.cardBg.cgColor
        chip.layer?.cornerRadius = 8
        chip.layer?.borderWidth = 1
        chip.layer?.borderColor = TspPalette.border.cgColor

        let thumb = TspInteractiveBox()
        thumb.translatesAutoresizingMaskIntoConstraints = false
        thumb.wantsLayer = true
        thumb.layer?.cornerRadius = 6
        thumb.layer?.masksToBounds = true
        thumb.layer?.backgroundColor = TspPalette.pillBg.cgColor
        if let img = resolvedImage(for: imageNode) {
            makeEnlargeable(thumb, image: img)
            let iv = NSImageView(image: img)
            iv.translatesAutoresizingMaskIntoConstraints = false
            iv.imageScaling = .scaleProportionallyUpOrDown
            iv.wantsLayer = true
            iv.layer?.contentsGravity = .resizeAspectFill
            thumb.addSubview(iv)
            NSLayoutConstraint.activate([
                iv.leadingAnchor.constraint(equalTo: thumb.leadingAnchor),
                iv.trailingAnchor.constraint(equalTo: thumb.trailingAnchor),
                iv.topAnchor.constraint(equalTo: thumb.topAnchor),
                iv.bottomAnchor.constraint(equalTo: thumb.bottomAnchor),
            ])
        } else if let sym = NSImage(systemSymbolName: "photo", accessibilityDescription: nil) {
            let cfg = NSImage.SymbolConfiguration(pointSize: 16, weight: .regular)
            let iv = NSImageView(image: sym.withSymbolConfiguration(cfg) ?? sym)
            iv.translatesAutoresizingMaskIntoConstraints = false
            iv.contentTintColor = TspPalette.dim
            thumb.addSubview(iv)
            NSLayoutConstraint.activate([
                iv.centerXAnchor.constraint(equalTo: thumb.centerXAnchor),
                iv.centerYAnchor.constraint(equalTo: thumb.centerYAnchor),
            ])
        }

        let metaBox = FlippedView()
        metaBox.translatesAutoresizingMaskIntoConstraints = false
        metaBox.setContentHuggingPriority(.required, for: .vertical)
        metaBox.setContentCompressionResistancePriority(.required, for: .vertical)
        var metaLabels: [NSTextField] = []
        if let headSpans = node.props["head"]?.arrayValue, !headSpans.isEmpty {
            let headAttr = NSMutableAttributedString(attributedString: TspTextFormatter.attributedString(
                forSpans: headSpans,
                sans: sans,
                baseSize: 13,
                baseColor: TspPalette.accent
            ))
            let full = NSRange(location: 0, length: headAttr.length)
            headAttr.removeAttribute(.underlineStyle, range: full)
            headAttr.removeAttribute(.link, range: full)
            headAttr.removeAttribute(.paragraphStyle, range: full)
            let headLbl = makeLabel(headAttr, selectable: false, wraps: false)
            headLbl.lineBreakMode = .byTruncatingTail
            headLbl.setContentCompressionResistancePriority(.required, for: .vertical)
            metaLabels.append(headLbl)
        }
        for tc in textChildren {
            let dims = plainText(of: tc)
            guard !dims.isEmpty else { continue }
            let dimLbl = makeLabel(NSAttributedString(string: dims, attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 12),
                .foregroundColor: TspPalette.muted,
            ]), selectable: false, wraps: false)
            dimLbl.lineBreakMode = .byTruncatingTail
            dimLbl.setContentCompressionResistancePriority(.required, for: .vertical)
            metaLabels.append(dimLbl)
        }
        var prevMeta: NSTextField?
        for lbl in metaLabels {
            metaBox.addSubview(lbl)
            NSLayoutConstraint.activate([
                lbl.leadingAnchor.constraint(equalTo: metaBox.leadingAnchor),
                lbl.trailingAnchor.constraint(lessThanOrEqualTo: metaBox.trailingAnchor),
            ])
            if let prev = prevMeta {
                lbl.topAnchor.constraint(equalTo: prev.bottomAnchor, constant: 1).isActive = true
            } else {
                lbl.topAnchor.constraint(equalTo: metaBox.topAnchor).isActive = true
            }
            prevMeta = lbl
        }
        if let last = prevMeta {
            last.bottomAnchor.constraint(equalTo: metaBox.bottomAnchor).isActive = true
        }

        chip.addSubview(thumb)
        chip.addSubview(metaBox)
        chip.setContentHuggingPriority(.required, for: .horizontal)
        chip.setContentCompressionResistancePriority(.init(240), for: .horizontal)

        NSLayoutConstraint.activate([
            chip.widthAnchor.constraint(equalToConstant: 176),
            chip.heightAnchor.constraint(equalToConstant: 72),
            thumb.leadingAnchor.constraint(equalTo: chip.leadingAnchor, constant: 6),
            thumb.centerYAnchor.constraint(equalTo: chip.centerYAnchor),
            thumb.widthAnchor.constraint(equalToConstant: 60),
            thumb.heightAnchor.constraint(equalToConstant: 60),
            metaBox.leadingAnchor.constraint(equalTo: thumb.trailingAnchor, constant: 10),
            metaBox.trailingAnchor.constraint(equalTo: chip.trailingAnchor, constant: -10),
            metaBox.centerYAnchor.constraint(equalTo: chip.centerYAnchor),
        ])
        return chip
    }

    /// Compact clickable pasted-text composer chip (`omp.composer.chip` with `kind:"paste"` / `expansion`).
    /// Clicking opens an editable popover whose Save sends `ev:"change"` with the new text.
    private func buildComposerPasteChip(
        _ node: TspNode,
        visibleChildren: [TspNode],
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double
    ) -> NSView {
        let chip = TspInteractiveBox()
        chip.translatesAutoresizingMaskIntoConstraints = false
        chip.wantsLayer = true
        let tone = node.props["tone"]?.stringValue
        chip.layer?.backgroundColor = TspPalette.cardBackground(forTone: tone).cgColor
        chip.layer?.cornerRadius = 8
        chip.layer?.borderWidth = 1
        chip.layer?.borderColor = TspPalette.cardBorder(forTone: tone).cgColor

        let hPad: CGFloat = 9
        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.edgeInsets = NSEdgeInsets(top: 6, left: hPad, bottom: 6, right: hPad)

        let headText: NSAttributedString
        if let headSpans = node.props["head"]?.arrayValue, !headSpans.isEmpty {
            let attr = NSMutableAttributedString(attributedString: TspTextFormatter.attributedString(
                forSpans: headSpans, sans: sans, baseSize: 12, baseColor: TspPalette.fg
            ))
            let full = NSRange(location: 0, length: attr.length)
            attr.removeAttribute(.underlineStyle, range: full)
            attr.removeAttribute(.link, range: full)
            headText = attr
        } else {
            let headStr = node.props["head"]?.stringValue ?? "Paste"
            headText = NSAttributedString(string: headStr.isEmpty ? "Paste" : headStr, attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 12, weight: .semibold),
                .foregroundColor: TspPalette.fg,
            ])
        }
        let headLbl = makeLabel(headText, selectable: false, wraps: false)
        headLbl.lineBreakMode = .byTruncatingTail
        stack.addArrangedSubview(headLbl)
        headLbl.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor, constant: -(hPad * 2)).isActive = true

        let bodyChildren = visibleChildren.filter { hasVisibleContent($0, in: doc) }
        for child in bodyChildren {
            let cv = buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs)
            stack.addArrangedSubview(cv)
            pinVerticalChildWidth(cv, node: child, to: stack, inset: hPad * 2)
        }
        if bodyChildren.isEmpty, let metaText = node.props["meta"]?.textValue, !metaText.isEmpty {
            let metaLbl = makeLabel(NSAttributedString(string: metaText, attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 11),
                .foregroundColor: TspPalette.muted,
            ]), selectable: false, wraps: false)
            metaLbl.lineBreakMode = .byTruncatingTail
            stack.addArrangedSubview(metaLbl)
            metaLbl.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor, constant: -(hPad * 2)).isActive = true
        }

        chip.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: chip.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: chip.trailingAnchor),
            stack.topAnchor.constraint(equalTo: chip.topAnchor),
            stack.bottomAnchor.constraint(equalTo: chip.bottomAnchor),
        ])

        if let expansion = node.props["expansion"]?.stringValue {
            chip.toolTip = "Click to preview or edit pasted text"
            let surfaceId = surface.id
            let nodeId = node.id
            chip.onClick = { [weak self, weak chip] _ in
                guard let self, let anchor = chip else { return }
                self.showComposerPasteEditor(
                    text: expansion,
                    title: headText.string,
                    from: anchor,
                    surfaceId: surfaceId,
                    nodeId: nodeId
                )
            }
        } else if let clickAction = node.props["actions"]?["click"]?.stringValue, !clickAction.isEmpty {
            let surfaceId = surface.id
            let nodeId = node.id
            chip.onClick = { [weak self] _ in
                self?.session.sendAction(surfaceId: surfaceId, nodeId: nodeId, rawAction: clickAction)
            }
        }
        return chip
    }

    /// Opens an editable popover for a pasted-text composer chip (`omp.composer.chip` `kind:"paste"`).
    /// Saving a changed buffer emits `ev:"change"` with the edited string.
    func showComposerPasteEditor(
        text: String,
        title: String,
        from anchor: NSView,
        surfaceId: String,
        nodeId: String
    ) {
        markdownWidgetState.expansionPopover?.close()
        let width: CGFloat = 560
        let height: CGFloat = 340

        let root = FlippedView(frame: NSRect(x: 0, y: 0, width: width, height: height))

        let header = FlippedView()
        header.translatesAutoresizingMaskIntoConstraints = false
        let titleLbl = NSTextField(labelWithString: title.isEmpty ? "Pasted Text" : title)
        titleLbl.translatesAutoresizingMaskIntoConstraints = false
        titleLbl.font = TspPalette.bodyFont(sans: true, size: 12.5, weight: .medium)
        titleLbl.textColor = TspPalette.fg
        let lineCount = text.isEmpty ? 0 : text.split(separator: "\n", omittingEmptySubsequences: false).count
        let countLbl = NSTextField(labelWithString: "\(lineCount) \(lineCount == 1 ? "line" : "lines") · \(text.count) chars")
        countLbl.translatesAutoresizingMaskIntoConstraints = false
        countLbl.font = TspPalette.monoFont(size: 11)
        countLbl.textColor = TspPalette.muted
        header.addSubview(titleLbl)
        header.addSubview(countLbl)

        let topRule = NSView()
        topRule.translatesAutoresizingMaskIntoConstraints = false
        topRule.wantsLayer = true
        topRule.layer?.backgroundColor = TspPalette.borderMuted.cgColor

        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder

        let editor = TspPastePopoverTextView(frame: NSRect(x: 0, y: 0, width: width, height: height - 76))
        editor.isEditable = true
        editor.isSelectable = true
        editor.isRichText = false
        editor.allowsUndo = true
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.drawsBackground = false
        editor.font = TspPalette.monoFont(size: 12)
        editor.textColor = TspPalette.fg
        editor.insertionPointColor = TspPalette.accent
        editor.textContainerInset = NSSize(width: 10, height: 10)
        editor.isVerticallyResizable = true
        editor.isHorizontallyResizable = false
        editor.autoresizingMask = [.width]
        editor.textContainer?.widthTracksTextView = true
        editor.string = text
        scroll.documentView = editor

        let bottomRule = NSView()
        bottomRule.translatesAutoresizingMaskIntoConstraints = false
        bottomRule.wantsLayer = true
        bottomRule.layer?.backgroundColor = TspPalette.borderMuted.cgColor

        let footer = FlippedView()
        footer.translatesAutoresizingMaskIntoConstraints = false
        let cancelBtn = TspInteractiveBox()
        cancelBtn.translatesAutoresizingMaskIntoConstraints = false
        cancelBtn.wantsLayer = true
        cancelBtn.layer?.cornerRadius = 5
        cancelBtn.layer?.backgroundColor = TspPalette.pillBg.cgColor
        cancelBtn.layer?.borderWidth = 1
        cancelBtn.layer?.borderColor = TspPalette.borderMuted.cgColor
        let cancelLbl = NSTextField(labelWithString: "Cancel")
        cancelLbl.translatesAutoresizingMaskIntoConstraints = false
        cancelLbl.font = TspPalette.bodyFont(sans: true, size: 12)
        cancelLbl.textColor = TspPalette.muted
        cancelBtn.addSubview(cancelLbl)

        let saveBtn = TspInteractiveBox()
        saveBtn.translatesAutoresizingMaskIntoConstraints = false
        saveBtn.wantsLayer = true
        saveBtn.layer?.cornerRadius = 5
        saveBtn.layer?.backgroundColor = TspPalette.accent.withAlphaComponent(0.22).cgColor
        saveBtn.layer?.borderWidth = 1
        saveBtn.layer?.borderColor = TspPalette.borderAccent.cgColor
        let saveLbl = NSTextField(labelWithString: "Save  ⌘↵")
        saveLbl.translatesAutoresizingMaskIntoConstraints = false
        saveLbl.font = TspPalette.bodyFont(sans: true, size: 12, weight: .medium)
        saveLbl.textColor = TspPalette.fg
        saveBtn.addSubview(saveLbl)

        footer.addSubview(cancelBtn)
        footer.addSubview(saveBtn)

        root.addSubview(header)
        root.addSubview(topRule)
        root.addSubview(scroll)
        root.addSubview(bottomRule)
        root.addSubview(footer)

        NSLayoutConstraint.activate([
            header.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            header.topAnchor.constraint(equalTo: root.topAnchor),
            header.heightAnchor.constraint(equalToConstant: 34),
            titleLbl.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 12),
            titleLbl.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            countLbl.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -12),
            countLbl.centerYAnchor.constraint(equalTo: header.centerYAnchor),

            topRule.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            topRule.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            topRule.topAnchor.constraint(equalTo: header.bottomAnchor),
            topRule.heightAnchor.constraint(equalToConstant: 1),

            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: topRule.bottomAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomRule.topAnchor),

            bottomRule.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            bottomRule.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            bottomRule.bottomAnchor.constraint(equalTo: footer.topAnchor),
            bottomRule.heightAnchor.constraint(equalToConstant: 1),

            footer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            footer.heightAnchor.constraint(equalToConstant: 40),

            saveBtn.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -12),
            saveBtn.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            saveLbl.leadingAnchor.constraint(equalTo: saveBtn.leadingAnchor, constant: 10),
            saveLbl.trailingAnchor.constraint(equalTo: saveBtn.trailingAnchor, constant: -10),
            saveLbl.topAnchor.constraint(equalTo: saveBtn.topAnchor, constant: 4),
            saveLbl.bottomAnchor.constraint(equalTo: saveBtn.bottomAnchor, constant: -4),

            cancelBtn.trailingAnchor.constraint(equalTo: saveBtn.leadingAnchor, constant: -8),
            cancelBtn.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            cancelLbl.leadingAnchor.constraint(equalTo: cancelBtn.leadingAnchor, constant: 10),
            cancelLbl.trailingAnchor.constraint(equalTo: cancelBtn.trailingAnchor, constant: -10),
            cancelLbl.topAnchor.constraint(equalTo: cancelBtn.topAnchor, constant: 4),
            cancelLbl.bottomAnchor.constraint(equalTo: cancelBtn.bottomAnchor, constant: -4),
        ])

        let controller = NSViewController()
        controller.view = root
        let popover = NSPopover()
        popover.behavior = .transient
        popover.appearance = NSAppearance(named: .darkAqua)
        popover.contentViewController = controller
        popover.contentSize = NSSize(width: width, height: height)

        let closePopover: () -> Void = { [weak self, weak popover] in
            popover?.close()
            self?.restoreAppropriateFirstResponder()
        }
        let commitEdit: () -> Void = { [weak self, weak editor] in
            guard let self, let editor else { return }
            let updated = editor.string
            if updated != text {
                self.session.sendChange(surfaceId: surfaceId, nodeId: nodeId, value: .string(updated))
            }
            closePopover()
        }
        cancelBtn.onClick = { _ in closePopover() }
        saveBtn.onClick = { _ in commitEdit() }
        editor.onCommit = commitEdit
        editor.onCancel = closePopover

        markdownWidgetState.expansionPopover = popover
        guard anchor.window != nil else { return }
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: anchor.isFlipped ? .minY : .maxY)
        anchor.window?.makeFirstResponder(editor)
    }

    /// Clicking `box` (an image or its thumbnail) opens `image` in the surface's lightbox.
    func makeEnlargeable(_ box: TspInteractiveBox, image: NSImage) {
        box.toolTip = "Click to enlarge"
        box.onClick = { [weak self] _ in self?.showImageViewer(image) }
    }

    /// Opens the click-to-enlarge lightbox over the whole surface; a click or Escape closes it.
    func showImageViewer(_ image: NSImage) {
        dismissImageViewer()
        let viewer = TspImageViewerView(image: image)
        viewer.translatesAutoresizingMaskIntoConstraints = false
        viewer.onDismiss = { [weak self] in
            self?.dismissImageViewer()
            self?.restoreAppropriateFirstResponder()
        }
        addSubview(viewer)
        NSLayoutConstraint.activate([
            viewer.leadingAnchor.constraint(equalTo: leadingAnchor),
            viewer.trailingAnchor.constraint(equalTo: trailingAnchor),
            viewer.topAnchor.constraint(equalTo: topAnchor),
            viewer.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        imageViewer = viewer
        imageViewerKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak viewer] event in
            guard let self, let viewer, self.imageViewer === viewer,
                  event.window === self.window, event.keyCode == 0x35 else { return event }
            viewer.onDismiss?()
            return nil
        }
    }

    func dismissImageViewer() {
        if let monitor = imageViewerKeyMonitor {
            NSEvent.removeMonitor(monitor)
            imageViewerKeyMonitor = nil
        }
        imageViewer?.removeFromSuperview()
        imageViewer = nil
    }

    func buildImage(_ node: TspNode) -> NSView {
        if node.props["builtin"]?.stringValue == "omp" {
            let badge = FlippedView()
            badge.translatesAutoresizingMaskIntoConstraints = false
            badge.wantsLayer = true
            badge.layer?.backgroundColor = TspPalette.accent.withAlphaComponent(0.14).cgColor
            badge.layer?.cornerRadius = 10
            badge.layer?.borderWidth = 1
            badge.layer?.borderColor = TspPalette.borderAccent.cgColor
            let lbl = makeLabel(NSAttributedString(string: "omp", attributes: [
                .font: TspPalette.monoFont(size: 16, weight: .bold),
                .foregroundColor: TspPalette.accent,
            ]), selectable: false, wraps: false)
            badge.addSubview(lbl)
            NSLayoutConstraint.activate([
                badge.widthAnchor.constraint(equalToConstant: 56),
                badge.heightAnchor.constraint(equalToConstant: 36),
                lbl.centerXAnchor.constraint(equalTo: badge.centerXAnchor),
                lbl.centerYAnchor.constraint(equalTo: badge.centerYAnchor),
            ])
            return badge
        }
        if let img = resolvedImage(for: node) {
            let rawW = CGFloat(node.props["w"]?.numberValue ?? Double(img.size.width))
            let rawH = CGFloat(node.props["h"]?.numberValue ?? Double(img.size.height))
            let safeW = rawW > 0 ? rawW : 200
            let safeH = rawH > 0 ? rawH : 150
            let maxW: CGFloat = 240
            let maxH: CGFloat = 220
            let scale = min(1.0, min(maxW / safeW, maxH / safeH))
            let displayW = max(32, round(safeW * scale))
            let displayH = max(32, round(safeH * scale))

            let frame = TspInteractiveBox()
            makeEnlargeable(frame, image: img)
            frame.translatesAutoresizingMaskIntoConstraints = false
            frame.wantsLayer = true
            frame.layer?.cornerRadius = 8
            frame.layer?.masksToBounds = true
            frame.layer?.borderWidth = 1
            frame.layer?.borderColor = TspPalette.borderMuted.cgColor
            frame.layer?.backgroundColor = TspPalette.codeBg.cgColor

            let iv = NSImageView(image: img)
            iv.translatesAutoresizingMaskIntoConstraints = false
            iv.imageScaling = .scaleProportionallyUpOrDown
            iv.setContentCompressionResistancePriority(.init(1), for: .horizontal)
            iv.setContentCompressionResistancePriority(.init(1), for: .vertical)
            iv.setContentHuggingPriority(.init(1), for: .horizontal)
            iv.setContentHuggingPriority(.init(1), for: .vertical)
            frame.addSubview(iv)
            let maxFrameW = frame.widthAnchor.constraint(lessThanOrEqualToConstant: displayW)
            let prefW = frame.widthAnchor.constraint(equalToConstant: displayW)
            prefW.priority = .defaultHigh
            let prefH = frame.heightAnchor.constraint(equalToConstant: displayH)
            prefH.priority = .defaultHigh
            let aspect = frame.heightAnchor.constraint(equalTo: frame.widthAnchor, multiplier: displayH / displayW)
            aspect.priority = .defaultHigh
            NSLayoutConstraint.activate([
                maxFrameW,
                prefW,
                prefH,
                aspect,
                iv.leadingAnchor.constraint(equalTo: frame.leadingAnchor),
                iv.trailingAnchor.constraint(equalTo: frame.trailingAnchor),
                iv.topAnchor.constraint(equalTo: frame.topAnchor),
                iv.bottomAnchor.constraint(equalTo: frame.bottomAnchor),
            ])
            return frame
        }
        let alt = node.props["alt"]?.stringValue ?? "[image]"
        let attr = TspTextFormatter.attributedStringReplacingAttachmentGlyphs(
            alt,
            attributes: [
                .font: TspPalette.bodyFont(size: 12),
                .foregroundColor: TspPalette.dim,
            ],
            font: TspPalette.bodyFont(size: 12)
        )
        return makeLabel(attr, selectable: false, wraps: false)
    }

    func buildList(
        _ node: TspNode,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double
    ) -> NSView {
        let isInCaretOverlay: Bool = {
            var cur = node.parentId.flatMap { doc.node($0) }
            while let p = cur {
                if p.role == "omp.autocomplete" || p.props["anchor"]?["caret"] != nil { return true }
                cur = p.parentId.flatMap { doc.node($0) }
            }
            return false
        }()
        let allChildrenAreItems = node.children.allSatisfy { doc.node($0)?.kind == "item" }
        let useVirtualizedList = isInCaretOverlay
            || node.props["max"]?["lines"]?.intValue != nil
            || (allChildrenAreItems && (node.children.count > 8 || (node.props["items"]?.arrayValue?.count ?? 0) > 8))

        if useVirtualizedList && (allChildrenAreItems || node.children.isEmpty) {
            let listView: TspListView
            if let cached = listViewCache[node.id] {
                listView = cached
            } else {
                listView = TspListView()
                listViewCache[node.id] = listView
            }
            listView.onFocusAfterClick = { [weak self] in
                if isInCaretOverlay {
                    self?.restoreAppropriateFirstResponder()
                } else {
                    self?.onRequestTerminalFirstResponder?()
                }
            }
            listView.onSelect = { [weak self] itemVal in
                self?.session.sendSelect(surfaceId: surface.id, nodeId: node.id, item: itemVal)
            }
            listView.onActivate = { [weak self] itemVal in
                self?.session.sendActivate(surfaceId: surface.id, nodeId: node.id, item: itemVal)
            }
            listView.update(node: node, doc: doc, sans: sans)
            return listView
        }

        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 2

        if let title = node.props["title"]?.stringValue, !title.isEmpty {
            stack.addArrangedSubview(makeLabel(NSAttributedString(string: title, attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 12, weight: .semibold),
                .foregroundColor: TspPalette.muted,
            ]), selectable: false))
        }

        if !node.children.isEmpty {
            for cid in node.children {
                guard let child = doc.node(cid), !child.isHidden else { continue }
                let v = buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs)
                stack.addArrangedSubview(v)
                pinVerticalChildWidth(v, node: child, to: stack)
            }
        } else if let items = node.props["items"]?.arrayValue, !items.isEmpty {
            let selectedVal = node.props["selected"]
            for (idx, item) in items.enumerated() {
                let itemId = item["id"] ?? item["value"] ?? .number(Double(idx))
                let isSelected = (selectedVal == itemId) || (item["selected"]?.boolValue == true)
                let box = TspInteractiveBox()
                box.translatesAutoresizingMaskIntoConstraints = false
                box.wantsLayer = true
                box.layer?.cornerRadius = 5
                box.layer?.backgroundColor = (isSelected ? TspPalette.selectedBg : .clear).cgColor
                box.onFocusTerminal = { [weak self] in self?.onRequestTerminalFirstResponder?() }
                box.onClick = { [weak self] _ in
                    self?.session.sendSelect(surfaceId: surface.id, nodeId: node.id, item: itemId)
                }
                box.onDoubleClick = { [weak self] _ in
                    self?.session.sendActivate(surfaceId: surface.id, nodeId: node.id, item: itemId)
                }

                let textAttr: NSAttributedString
                if let spans = item["label"]?.arrayValue {
                    textAttr = TspTextFormatter.attributedString(forSpans: spans, sans: sans, baseSize: 12.5)
                } else {
                    let label = item["label"]?.stringValue ?? item.stringValue ?? ""
                    let detail = item["detail"]?.stringValue ?? item["desc"]?.stringValue
                    let s = NSMutableAttributedString(string: label, attributes: [
                        .font: TspPalette.bodyFont(sans: sans, size: 12.5, weight: isSelected ? .semibold : .regular),
                        .foregroundColor: TspPalette.fg,
                    ])
                    if let detail, !detail.isEmpty {
                        s.append(NSAttributedString(string: "  \(detail)", attributes: [
                            .font: TspPalette.bodyFont(sans: sans, size: 11.5),
                            .foregroundColor: TspPalette.muted,
                        ]))
                    }
                    textAttr = s
                }

                let lbl = makeLabel(textAttr, selectable: false)
                box.addSubview(lbl)
                NSLayoutConstraint.activate([
                    lbl.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 8),
                    lbl.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -8),
                    lbl.topAnchor.constraint(equalTo: box.topAnchor, constant: 4),
                    lbl.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -4),
                ])
                stack.addArrangedSubview(box)
                box.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            }
        } else if let empty = node.props["empty"]?.stringValue, !empty.isEmpty {
            stack.addArrangedSubview(makeLabel(NSAttributedString(string: empty, attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 12.5),
                .foregroundColor: TspPalette.dim,
            ]), selectable: false))
        }
        return stack
    }

    static func inkCenteredWrapper(for label: NSTextField, kind: String) -> NSView {
        TspLabelAlignment.inkCenteredWrapper(for: label, kind: kind)
    }

    static func escapeAction(for node: TspNode) -> String? {
        for act in node.props["actions"]?.arrayValue ?? [] {
            let keys = act["keys"]?.arrayValue?.compactMap(\.stringValue) ?? []
            if keys.contains(where: { $0.lowercased() == "esc" || $0.lowercased() == "escape" }),
               let id = act["id"]?.stringValue, !id.isEmpty {
                return id
            }
        }
        return nil
    }

    static func pickerCloseAction(for node: TspNode) -> String {
        escapeAction(for: node) ?? "close"
    }

    func buildPicker(
        _ node: TspNode,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double
    ) -> NSView {
        let pickerView: TspPickerView
        if let cached = pickerViewCache[node.id] {
            pickerView = cached
        } else {
            pickerView = TspPickerView()
            pickerViewCache[node.id] = pickerView
        }
        let isCaretAnchored = node.props["anchor"]?["caret"] != nil
        pickerView.onFocusTerminal = { [weak self] in
            if isCaretAnchored {
                self?.restoreAppropriateFirstResponder()
            } else {
                self?.onRequestTerminalFirstResponder?()
            }
        }
        pickerView.onAction = { [weak self] rawAction in
            self?.session.sendAction(surfaceId: surface.id, nodeId: node.id, rawAction: rawAction)
        }
        pickerView.onSelect = { [weak self] itemId in
            self?.session.sendSelect(surfaceId: surface.id, nodeId: node.id, item: itemId)
        }
        pickerView.onActivate = { [weak self] itemId in
            self?.session.sendActivate(surfaceId: surface.id, nodeId: node.id, item: itemId)
        }
        pickerView.onRange = { [weak self] from, to in
            self?.session.sendRange(surfaceId: surface.id, nodeId: node.id, from: from, to: to)
        }
        pickerView.update(
            node: node,
            doc: doc,
            surface: surface,
            sans: sans,
            closeAction: Self.pickerCloseAction(for: node),
            buildPreviewChild: { [weak self] child in
                self?.buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs) ?? NSView()
            }
        )
        return pickerView
    }

    func buildItem(
        _ node: TspNode,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double
    ) -> NSView {
        let parentNode = node.parentId.flatMap { doc.node($0) }
        let parentSelected = parentNode?.props["selected"]
        // Item events name the item node; `value` is display (a tag like "Recommended").
        let itemVal = TspValue.string(node.id)
        let selected = node.props["selected"]?.boolValue == true
            || node.props["active"]?.boolValue == true
            || parentSelected == itemVal
            || (node.props["value"].map { $0.stringValue != nil && parentSelected == $0 } ?? false)
        let box = TspInteractiveBox()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.wantsLayer = true
        box.layer?.cornerRadius = 5
        box.layer?.backgroundColor = (selected ? TspPalette.selectedBg : .clear).cgColor
        box.onFocusTerminal = { [weak self] in self?.onRequestTerminalFirstResponder?() }

        // The secret-paste prompt's "Not a secret" option reads as a button with its key, not a
        // passive row under the name field: clicking it (or Esc) pastes the value as plain text.
        let isPasteAsTextButton = parentNode?.role == "omp.hook-select.options"
            && parentNode?.parentId.flatMap { doc.node($0) }.map { Self.isSecretPastePrompt($0, in: doc) } == true
        if isPasteAsTextButton {
            box.layer?.cornerRadius = 7
            box.layer?.borderWidth = 1
            box.layer?.borderColor = (selected ? TspPalette.accent : TspPalette.borderAccent).cgColor
            box.layer?.backgroundColor = (selected ? TspPalette.selectedBg : TspPalette.pillBg).cgColor
        }

        let parentId = parentNode?.kind == "list" ? parentNode!.id : node.id
        let isDisabled = node.props["disabled"]?.boolValue == true
        if !isDisabled && node.props["actions"]?["click"] == nil {
            box.onClick = { [weak self] _ in
                self?.session.sendSelect(surfaceId: surface.id, nodeId: parentId, item: itemVal)
            }
        }
        if !isDisabled && node.props["actions"]?["dblclick"] == nil {
            box.onDoubleClick = { [weak self] _ in
                self?.session.sendActivate(surfaceId: surface.id, nodeId: parentId, item: itemVal)
            }
        }

        let content: NSView
        if !node.children.isEmpty {
            content = buildStack(node, orientation: .horizontal, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
        } else {
            let row = NSStackView()
            row.translatesAutoresizingMaskIntoConstraints = false
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 8

            if let iconName = node.props["icon"]?.stringValue,
               let sym = TspPalette.symbolName(forIcon: iconName),
               let baseImg = NSImage(systemSymbolName: sym, accessibilityDescription: iconName) {
                let cfg = NSImage.SymbolConfiguration(pointSize: 12.5, weight: .regular)
                let iv = NSImageView(image: baseImg.withSymbolConfiguration(cfg) ?? baseImg)
                iv.translatesAutoresizingMaskIntoConstraints = false
                iv.contentTintColor = TspPalette.iconTint(forIcon: iconName, tone: node.props["tone"]?.stringValue, isSelected: selected)
                iv.setContentHuggingPriority(.required, for: .horizontal)
                NSLayoutConstraint.activate([
                    iv.widthAnchor.constraint(equalToConstant: 15),
                    iv.heightAnchor.constraint(equalToConstant: 15),
                ])
                row.addArrangedSubview(iv)
            }

            let labelAttr: NSAttributedString
            if let spans = node.props["label"]?.arrayValue {
                labelAttr = TspTextFormatter.attributedString(forSpans: spans, sans: sans, baseSize: 13)
            } else {
                let label = node.props["label"]?.stringValue ?? node.props["text"]?.stringValue ?? ""
                labelAttr = NSAttributedString(string: label, attributes: [
                    .font: TspPalette.bodyFont(sans: sans, size: 13, weight: selected ? .medium : .regular),
                    .foregroundColor: TspPalette.fg,
                ])
            }
            let lbl = makeLabel(labelAttr, selectable: false, wraps: false)
            lbl.setContentHuggingPriority(.defaultHigh, for: .horizontal)
            row.addArrangedSubview(lbl)

            if let detailSpans = node.props["detail"]?.arrayValue, !detailSpans.isEmpty {
                let detailLbl = makeLabel(TspTextFormatter.attributedString(forSpans: detailSpans, sans: sans, baseSize: 12, baseColor: TspPalette.muted), selectable: false, wraps: false)
                detailLbl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                row.addArrangedSubview(detailLbl)
            } else if let detailStr = node.props["detail"]?.stringValue, !detailStr.isEmpty {
                let detailLbl = makeLabel(NSAttributedString(string: detailStr, attributes: [
                    .font: TspPalette.bodyFont(sans: sans, size: 12),
                    .foregroundColor: TspPalette.muted,
                ]), selectable: false, wraps: false)
                detailLbl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                row.addArrangedSubview(detailLbl)
            }
            if isPasteAsTextButton {
                let spacer = NSView()
                spacer.translatesAutoresizingMaskIntoConstraints = false
                spacer.setContentHuggingPriority(.init(1), for: .horizontal)
                row.addArrangedSubview(spacer)
                // omp's default `tui.select.cancel` key; its footer names the bound key too.
                let kbd = buildKbd(keys: ["esc"])
                kbd.setContentCompressionResistancePriority(.required, for: .horizontal)
                row.addArrangedSubview(kbd)
            }

            content = row
        }
        box.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 8),
            content.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -8),
            content.topAnchor.constraint(equalTo: box.topAnchor, constant: 4),
            content.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -4),
        ])
        return box
    }

    /// omp's secret-paste prompt: a hook-select overlay whose head carries the masked value line.
    static func isSecretPastePrompt(_ overlay: TspNode, in doc: TspDocument) -> Bool {
        overlay.children.contains { headId in
            doc.node(headId)?.children.contains { doc.node($0)?.role == "omp.secret-paste.line" } == true
        }
    }

    /// A tab strip. Labels may be spans (the ask's answered tabs lead with a success `✓`). The ask's
    /// question tabs (`omp.ask.questions`) are a joined track: quiet words, the active one on a plate.
    func buildTabs(_ node: TspNode, surface: TspSurface, sans: Bool) -> NSView {
        let isAskTrack = node.role == "omp.ask.questions"
        let row = NSStackView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = isAskTrack ? 0 : 6
        row.setClippingResistancePriority(.init(1), for: .horizontal)
        let active = node.props["active"] ?? node.props["selected"]
        let fontSize: CGFloat = isAskTrack ? 13 : 12
        for (idx, item) in (node.props["items"]?.arrayValue ?? []).enumerated() {
            let id = item["id"] ?? item["value"] ?? .number(Double(idx))
            let isSelected = id == active
            let color = isSelected ? TspPalette.fg : TspPalette.muted
            let weight: NSFont.Weight = isAskTrack ? .medium : (isSelected ? .semibold : .regular)
            let labelAttr: NSAttributedString
            if let spans = item["label"]?.arrayValue {
                let attr = NSMutableAttributedString(attributedString: TspTextFormatter.attributedString(
                    forSpans: spans, sans: sans, baseSize: fontSize, baseColor: color
                ))
                attr.enumerateAttribute(.font, in: NSRange(location: 0, length: attr.length)) { value, range, _ in
                    if let font = value as? NSFont, !font.isFixedPitch {
                        attr.addAttribute(.font, value: TspPalette.bodyFont(sans: sans, size: fontSize, weight: weight), range: range)
                    }
                }
                labelAttr = attr
            } else {
                labelAttr = NSAttributedString(string: item["label"]?.stringValue ?? item.stringValue ?? "", attributes: [
                    .font: TspPalette.bodyFont(sans: sans, size: fontSize, weight: weight),
                    .foregroundColor: color,
                ])
            }
            let pill = TspInteractiveBox()
            pill.translatesAutoresizingMaskIntoConstraints = false
            pill.wantsLayer = true
            pill.layer?.cornerRadius = isAskTrack ? 6 : 5
            let idleFill: NSColor = isAskTrack ? .clear : TspPalette.pillBg
            pill.layer?.backgroundColor = (isSelected ? (isAskTrack ? TspAskStyle.fillStrong : TspPalette.selectedBg) : idleFill).cgColor
            pill.onFocusTerminal = { [weak self] in self?.onRequestTerminalFirstResponder?() }
            pill.onClick = { [weak self] _ in
                self?.session.sendSelect(surfaceId: surface.id, nodeId: node.id, item: id)
            }
            let lbl = makeLabel(labelAttr, selectable: false, wraps: false)
            pill.addSubview(lbl)
            let hPad: CGFloat = isAskTrack ? 10 : 8
            NSLayoutConstraint.activate([
                lbl.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: hPad),
                lbl.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -hPad),
                lbl.centerYAnchor.constraint(equalTo: pill.centerYAnchor),
                pill.heightAnchor.constraint(equalToConstant: isAskTrack ? 26 : 22),
            ])
            if isSelected {
                lbl.setContentCompressionResistancePriority(.init(300), for: .horizontal)
            }
            row.addArrangedSubview(pill)
        }
        return row
    }

    func buildSpinner(_ node: TspNode) -> NSView {
        hasLiveClockNodes = true
        let frames = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]
        let color = TspPalette.color(forTone: node.props["tone"]?.stringValue ?? "accent")
        let font = TspPalette.monoFont(size: 13)
        let glyph = frames[clockPhase % frames.count]
        let label = makeLabel(NSAttributedString(string: glyph, attributes: [
            .font: font,
            .foregroundColor: color,
        ]), selectable: false, wraps: false)
        let updater: (Int, Double) -> Void = { [weak label] phase, _ in
            guard let label else { return }
            let nextGlyph = frames[phase % frames.count]
            label.attributedStringValue = NSAttributedString(string: nextGlyph, attributes: [
                .font: font,
                .foregroundColor: color,
            ])
        }
        if isBuildingDock {
            dockLiveClockUpdaters.append(updater)
        } else if let rootId = currentMainRootChildId {
            mainLiveClockUpdaters[rootId, default: []].append(updater)
        }
        return label
    }

    func buildShimmer(_ node: TspNode, sans: Bool) -> NSView {
        let text = plainText(of: node)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: TspPalette.bodyFont(sans: sans, size: 13.5),
            .foregroundColor: TspPalette.accent.withAlphaComponent(0.92),
        ]
        let label = makeLabel(NSAttributedString(string: text, attributes: attrs), selectable: false, wraps: false)
        label.setContentCompressionResistancePriority(.init(120), for: .horizontal)
        if isBuildingDock && !node.id.isEmpty {
            dockTextUpdaters[node.id] = { [weak self, weak label] updatedNode in
                guard let self, let label else { return }
                let next = self.plainText(of: updatedNode)
                if label.stringValue != next {
                    label.attributedStringValue = NSAttributedString(string: next, attributes: attrs)
                }
            }
        }
        return label
    }

    static func formattedRate(_ node: TspNode) -> String {
        let value = node.props["value"]?.numberValue ?? 0
        let unit = node.props["unit"]?.stringValue ?? "tok/s"
        return value >= 100
            ? String(format: "%.0f %@", value, unit)
            : String(format: "%.1f %@", value, unit)
    }

    func buildRate(_ node: TspNode) -> NSView {
        return makeLabel(NSAttributedString(string: Self.formattedRate(node), attributes: [
            .font: TspPalette.monoFont(size: 11.5),
            .foregroundColor: TspPalette.dim,
        ]), selectable: false, wraps: false)
    }

    func buildMeter(_ node: TspNode, sans: Bool) -> NSView {

        let value = max(0, min(1, node.props["value"]?.numberValue ?? 0))
        let label = node.props["label"]?.textValue
        let total = node.props["total"]?.textValue

        if node.props["style"]?.stringValue == "wave" {
            let wave = TspDictationWaveView()
            wave.translatesAutoresizingMaskIntoConstraints = false
            wave.level = CGFloat(value)
            if node.props["tone"]?.stringValue == "error" {
                wave.tintColor = TspPalette.error
            } else {
                wave.tintColor = TspPalette.accent
            }
            wave.setContentHuggingPriority(.required, for: .horizontal)
            wave.setContentCompressionResistancePriority(.required, for: .horizontal)
            return wave
        }

        if node.props["style"]?.stringValue == "ring" {
            // The ask's countdown: a small ring and the seconds left beside it.
            let ringRow = NSStackView()
            ringRow.translatesAutoresizingMaskIntoConstraints = false
            ringRow.orientation = .horizontal
            ringRow.alignment = .centerY
            ringRow.spacing = 6
            let ring = TspRingMeterView()
            ring.translatesAutoresizingMaskIntoConstraints = false
            ring.diameter = node.props["size"]?.stringValue == "sm" ? 14 : 18
            ring.value = CGFloat(value)
            ring.setContentHuggingPriority(.required, for: .horizontal)
            ringRow.addArrangedSubview(ring)
            if let label, !label.isEmpty {
                let text = makeLabel(NSAttributedString(string: label, attributes: [
                    .font: TspPalette.monoFont(size: 11.5),
                    .foregroundColor: value < 0.2 ? TspPalette.warning : TspPalette.muted,
                ]), selectable: false, wraps: false)
                text.setContentCompressionResistancePriority(.required, for: .horizontal)
                ringRow.addArrangedSubview(text)
            }
            ringRow.setHuggingPriority(.required, for: .horizontal)
            return ringRow
        }

        let row = NSStackView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8

        let track = NSView()
        track.translatesAutoresizingMaskIntoConstraints = false
        track.wantsLayer = true
        track.layer?.backgroundColor = TspPalette.borderMuted.cgColor
        track.layer?.cornerRadius = 2

        let fill = NSView()
        fill.translatesAutoresizingMaskIntoConstraints = false
        fill.wantsLayer = true
        let tone = node.props["tone"]?.stringValue
        let barColor: NSColor = tone.map { TspPalette.color(forTone: $0) }
            ?? (value > 0.85 ? TspPalette.error : (value > 0.65 ? TspPalette.warning : TspPalette.muted))
        fill.layer?.backgroundColor = barColor.cgColor
        fill.layer?.cornerRadius = 2
        fill.isHidden = value <= 0.001
        track.addSubview(fill)

        NSLayoutConstraint.activate([
            track.heightAnchor.constraint(equalToConstant: 4),
            track.widthAnchor.constraint(greaterThanOrEqualToConstant: 48),
            fill.leadingAnchor.constraint(equalTo: track.leadingAnchor),
            fill.topAnchor.constraint(equalTo: track.topAnchor),
            fill.bottomAnchor.constraint(equalTo: track.bottomAnchor),
            fill.widthAnchor.constraint(equalTo: track.widthAnchor, multiplier: max(0.01, CGFloat(value))),
        ])
        track.setContentHuggingPriority(.defaultLow, for: .horizontal)
        row.addArrangedSubview(track)

        if let label, !label.isEmpty {
            let text = total.map { "\(label) / \($0)" } ?? label
            row.addArrangedSubview(makeLabel(NSAttributedString(string: text, attributes: [
                .font: TspPalette.monoFont(size: 10.5),
                .foregroundColor: TspPalette.dim,
            ]), selectable: false, wraps: false))
        }
        return row
    }

    /// Hard-coded effort menu when the `effort` node carries no `levels`.
    static let defaultEffortLevels = ["off", "minimal", "low", "medium", "high", "xhigh", "max"]

    /// What an `effort` level reads as: `persistent` has no depth and draws an infinity loop.
    static func effortGlyphText(_ level: String) -> String {
        level == "persistent" ? "∞" : level
    }

    /// The effort menu's label for a level: the infinity glyph keeps its name beside it.
    static func effortMenuLabel(_ level: String) -> String {
        level == "persistent" ? "∞ persistent" : level
    }

    /// The current level and selectable `levels` of an effort chip: on the node itself (the
    /// model chip's own `effort`) or on its `effort` glyph child (the `omp.composer.effort` row).
    func effortState(of node: TspNode, in doc: TspDocument) -> (level: String, levels: [String]?) {
        func levels(_ n: TspNode) -> [String]? {
            n.props["levels"]?.arrayValue.map { $0.compactMap(\.stringValue) }
        }
        if let direct = node.props["level"]?.stringValue { return (direct, levels(node)) }
        var levelText: String?
        for cid in node.children {
            guard let child = doc.node(cid) else { continue }
            if let lvl = child.props["level"]?.stringValue { return (lvl, levels(child)) }
            if levelText == nil, child.kind == "text" {
                let t = plainText(of: child)
                if !t.isEmpty { levelText = t }
            }
        }
        return (levelText ?? "", levels(node))
    }

    func buildEffort(_ node: TspNode, sans: Bool = false) -> NSView {
        let level = Self.effortGlyphText(node.props["level"]?.stringValue ?? "")
        return makeLabel(NSAttributedString(string: level, attributes: [
            .font: TspPalette.bodyFont(sans: sans, size: Self.composerFooterFontSize),
            .foregroundColor: TspPalette.accent,
        ]), selectable: false, wraps: false)
    }

    func buildEditor(
        _ node: TspNode,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool
    ) -> NSView {
        let typingEditorId = keyboardEditorId(forFocus: doc.focusedId, in: doc)
        let isFocused = typingEditorId == node.id
        let text = node.props["text"]?.stringValue ?? ""
        let placeholder = composerPlaceholder(for: node, surface: surface)
        let cursorUtf16 = max(0, min(text.utf16.count, node.props["cursor"]?.intValue ?? text.utf16.count))
        let isReadonly = node.props["readonly"]?.boolValue == true
        let hasVimMode = node.props["mode"]?.stringValue != nil
        let decor = TspEditorDecor.parse(node.props["decor"])
        let ghost = node.props["ghost"]?.textValue ?? ""
        let holdKeys = node.props["hold"]?.arrayValue?.compactMap(\.stringValue) ?? []

        if isDockComposerDisabledForAsk(node, in: doc) {
            let box = TspInteractiveBox()
            box.translatesAutoresizingMaskIntoConstraints = false
            box.wantsLayer = true
            box.layer?.backgroundColor = TspPalette.editorBg.withAlphaComponent(0.55).cgColor
            box.layer?.cornerRadius = 10
            box.layer?.borderWidth = 0
            box.isTextEntry = false
            box.onFocusTerminal = { [weak self] in self?.onRequestTerminalFirstResponder?() }

            let font = TspPalette.bodyFont(sans: sans, size: 13)
            let displayText = text.isEmpty ? "Answer the question above" : text
            let label = makeLabel(NSAttributedString(string: displayText, attributes: [
                .font: font,
                .foregroundColor: TspPalette.dim,
            ]), selectable: false, wraps: false)
            label.lineBreakMode = .byTruncatingTail
            label.setContentCompressionResistancePriority(.init(1), for: .horizontal)
            label.setContentHuggingPriority(.init(1), for: .horizontal)

            let escHint = makeAskEscCancelHint(surface: surface, doc: doc, sans: sans)

            let row = NSStackView()
            row.translatesAutoresizingMaskIntoConstraints = false
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 8
            row.addArrangedSubview(TspLabelAlignment.inkCenteredWrapper(for: label))
            row.addArrangedSubview(escHint)
            box.addSubview(row)
            NSLayoutConstraint.activate([
                box.heightAnchor.constraint(equalToConstant: nativeEditorMinHeight),
                row.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 10),
                row.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -10),
                row.centerYAnchor.constraint(equalTo: box.centerYAnchor),
            ])
            return box
        }

        let isDockComposer = doc.isDescendant(node.id, of: "dock") && !isInsideAsk(node, in: doc)
        let modalOverlayActive = session.hasModalLayerOverlay
        let keepNativeWhileModal = modalOverlayActive && nativeEditorView.activeNodeId == node.id
        // One native editor exists: a focused editor elsewhere (an ask's text field) owns it, and the
        // dock composer shows its static face meanwhile.
        let otherEditorFocused: Bool = {
            guard let fid = typingEditorId, fid != node.id, let focused = doc.node(fid) else { return false }
            return focused.props["readonly"]?.boolValue != true && focused.props["mode"]?.stringValue == nil
        }()
        let dockComposerOwnsNative = isDockComposer && !otherEditorFocused
        if (isFocused || dockComposerOwnsNative || keepNativeWhileModal) && !isReadonly && !hasVimMode && session.supportsNativeEdit {
            let otherNonMainFocused: Bool = {
                guard let fid = doc.focusedId, fid != node.id else { return false }
                guard doc.node(fid) != nil else { return false }
                return !doc.isDescendant(fid, of: "main")
            }()
            let effectiveNativeFocus = isFocused
                || (isDockComposer && surface.drawsInline && !modalOverlayActive && !otherNonMainFocused)
            isUsingNativeEditor = effectiveNativeFocus
            if doc.isDescendant(node.id, of: "dock") {
                lastMountedDockEditorId = node.id
            }
            nativeEditorBox.removeFromSuperview()
            nativeEditorPlaceholder.stringValue = placeholder
            let ownsNativeDictation = (eligibleNativeDictationEditor(in: doc, surface: surface)?.id == node.id)
            nativeEditorView.canNativeUndo = session.supportsNativeUndo
            nativeEditorView.allowBareExitCommand = isDockComposer && (surface.role == "omp.session")
            nativeEditorView.nativeSpaceHoldEnabled = ownsNativeDictation
            nativeEditorView.syncFromProgram(
                surfaceId: surface.id,
                nodeId: node.id,
                text: text,
                cursorUtf16: cursorUtf16,
                decor: decor,
                ghost: ghost,
                holdKeys: Self.filteredHoldKeys(holdKeys, strippingSpace: ownsNativeDictation),
                isDockComposer: isDockComposer
            )
            updateNativeEditorHeightAndPlaceholder()
            if effectiveNativeFocus {
                focusedEditorView = nativeEditorBox
            }
            return nativeEditorBox
        }

        if isFocused {
            isUsingNativeEditor = false
        }
        let box = TspInteractiveBox()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.wantsLayer = true
        box.layer?.backgroundColor = TspPalette.editorBg.cgColor
        box.layer?.cornerRadius = 10
        box.layer?.borderWidth = 0
        box.isTextEntry = true
        box.onFocusTerminal = { [weak self] in self?.onRequestTerminalFirstResponder?() }
        box.onClick = { [weak self] _ in
            guard let self else { return }
            if !isFocused {
                self.session.sendFocus(surfaceId: surface.id, nodeId: node.id)
            }
        }

        let font = TspPalette.bodyFont(sans: sans, size: 14)
        let currentPreedit = preeditText
        let isEmpty = text.isEmpty && currentPreedit.isEmpty

        func makeNonEmptyEditorAttr(showCaret: Bool) -> NSAttributedString {
            let para = TspPalette.bodyParagraphStyle(lineSpacing: 3)
            let baseAttrs: [NSAttributedString.Key: Any] = [
                .font: font, .foregroundColor: TspPalette.fg, .paragraphStyle: para,
            ]
            let full = NSMutableAttributedString(string: text, attributes: baseAttrs)
            for d in decor {
                let s = max(0, min(full.length, d.from))
                let e = max(s, min(full.length, d.to))
                guard e > s else { continue }
                var dAttrs: [NSAttributedString.Key: Any] = [:]
                if let fg = d.resolvedForegroundColor { dAttrs[.foregroundColor] = fg }
                if d.isStrong { dAttrs[.font] = TspPalette.bodyFont(sans: sans, size: 14, weight: .semibold) }
                if d.isTypo {
                    dAttrs[.underlineStyle] = TspPalette.typoUnderlineStyle
                    dAttrs[.underlineColor] = TspPalette.typoUnderline
                }
                if !dAttrs.isEmpty { full.addAttributes(dAttrs, range: NSRange(location: s, length: e - s)) }

            }
            let splitLoc = max(0, min(full.length, cursorUtf16))
            let attr = NSMutableAttributedString()
            if splitLoc > 0 {
                attr.append(full.attributedSubstring(from: NSRange(location: 0, length: splitLoc)))
            }
            if isFocused && !currentPreedit.isEmpty {
                attr.append(NSAttributedString(string: currentPreedit, attributes: [
                    .font: font,
                    .foregroundColor: TspPalette.fg,
                    .underlineStyle: NSUnderlineStyle.single.rawValue,
                    .backgroundColor: TspPalette.selectedBg,
                    .paragraphStyle: para,
                ]))
            }
            if isFocused {
                attr.append(NSAttributedString(string: "▎", attributes: [
                    .font: font,
                    .foregroundColor: showCaret ? TspPalette.fg : NSColor.clear,
                    .paragraphStyle: para,
                ]))
            }
            if !ghost.isEmpty && splitLoc >= full.length {
                attr.append(NSAttributedString(string: ghost, attributes: [
                    .font: font, .foregroundColor: TspPalette.dim, .paragraphStyle: para,
                ]))
            }
            if splitLoc < full.length {
                attr.append(full.attributedSubstring(from: NSRange(location: splitLoc, length: full.length - splitLoc)))
            }
            return attr
        }

        if isEmpty {
            let caretBar = NSView()
            caretBar.translatesAutoresizingMaskIntoConstraints = false
            caretBar.wantsLayer = true
            caretBar.layer?.backgroundColor = TspPalette.fg.cgColor
            caretBar.isHidden = !(isFocused && caretVisible)
            box.addSubview(caretBar)

            let hintText = ghost.isEmpty ? placeholder : ghost
            let placeholderAttr = NSAttributedString(string: hintText, attributes: [
                .font: font,
                .foregroundColor: TspPalette.dim,
            ])
            let label = makeLabel(placeholderAttr, selectable: false)
            box.addSubview(label)
            NSLayoutConstraint.activate([
                caretBar.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 8),
                caretBar.topAnchor.constraint(equalTo: box.topAnchor, constant: 7),
                caretBar.widthAnchor.constraint(equalToConstant: 1.5),
                caretBar.heightAnchor.constraint(equalToConstant: 16),
                label.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 8),
                label.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -8),
                label.topAnchor.constraint(equalTo: box.topAnchor, constant: 7),
                label.bottomAnchor.constraint(lessThanOrEqualTo: box.bottomAnchor, constant: -7),
                box.heightAnchor.constraint(equalToConstant: nativeEditorMinHeight),
            ])
            if isFocused {
                focusedEditorView = box
                focusedCaretUpdater = { [weak caretBar] visible in
                    caretBar?.isHidden = !visible
                }
            }
        } else {
            let label = makeLabel(makeNonEmptyEditorAttr(showCaret: caretVisible), selectable: false)
            box.addSubview(label)
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 8),
                label.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -8),
                label.topAnchor.constraint(equalTo: box.topAnchor, constant: 7),
                label.bottomAnchor.constraint(lessThanOrEqualTo: box.bottomAnchor, constant: -7),
                box.heightAnchor.constraint(equalToConstant: nativeEditorMinHeight),
            ])
            if isFocused {
                focusedEditorView = box
                focusedCaretUpdater = { [weak label] visible in
                    label?.attributedStringValue = makeNonEmptyEditorAttr(showCaret: visible)
                }
            }
        }
        return box
    }

    func buildButton(_ node: TspNode, doc: TspDocument, surface: TspSurface, sans: Bool) -> NSView {
        // A card deck's button shows only its leading shortcut key and worded answer; ask footer
        // Cancel/Submit also show their leading shortcut key (`esc` / `↵`).
        let choice = swipeChoice(node, doc: doc)
        let leadingKey = choice?.key ?? askActionShortcut(node, doc: doc)
        let text = choice?.label ?? node.props["label"]?.stringValue ?? node.props["text"]?.stringValue
        let icon = (choice == nil && leadingKey == nil) ? node.props["icon"]?.stringValue : nil
        let label = (text?.isEmpty == false || icon == nil) ? (text ?? "Action") : nil
        let plate = buildOmpButtonPlate(
            label: label.map { NSAttributedString(string: $0, attributes: [.font: TspPalette.bodyFont(sans: sans, size: 13)]) },
            icon: icon,
            leadingKey: leadingKey,
            trailing: [],
            node: node,
            doc: doc,
            sans: sans
        )
        guard node.props["actions"] == nil,
              node.props["disabled"]?.boolValue != true,
              node.props["disabled"]?.stringValue == nil else { return plate }
        let box = TspInteractiveBox()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.onFocusTerminal = { [weak self] in self?.restoreAppropriateFirstResponder() }
        let act = node.props["act"]?.stringValue ?? node.props["action"]?.stringValue ?? "click"
        box.onClick = { [weak self, weak box] event in
            self?.performAction(act, node: node, surface: surface, event: event, sourceView: box)
        }
        box.addSubview(plate)
        NSLayoutConstraint.activate([
            plate.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            plate.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            plate.topAnchor.constraint(equalTo: box.topAnchor),
            plate.bottomAnchor.constraint(equalTo: box.bottomAnchor),
        ])
        return box
    }

    // MARK: - Menu (`menu`), Document (`doc`), and Tree (`tree`)

    private struct TspParsedMenuItem {
        let option: TspOptionMenuPopover.Option
        let checkedOnSelect: Bool?
        let isActive: Bool
    }

    private func parseMenuItems(from node: TspNode) -> [TspParsedMenuItem] {
        let rawItems = node.props["items"]?.arrayValue ?? []
        let activeId = node.props["active"]?.stringValue
        var out: [TspParsedMenuItem] = []
        out.reserveCapacity(rawItems.count)
        for (idx, item) in rawItems.enumerated() {
            if let str = item.stringValue {
                if str == "-" {
                    out.append(TspParsedMenuItem(
                        option: TspOptionMenuPopover.Option(id: "__div_\(idx)", label: "", isDivider: true),
                        checkedOnSelect: nil,
                        isActive: false
                    ))
                } else {
                    out.append(TspParsedMenuItem(
                        option: TspOptionMenuPopover.Option(id: "__hdr_\(idx)", label: str, isHeader: true),
                        checkedOnSelect: nil,
                        isActive: false
                    ))
                }
                continue
            }
            guard let obj = item.objectValue else { continue }
            if let header = obj["header"]?.stringValue {
                out.append(TspParsedMenuItem(
                    option: TspOptionMenuPopover.Option(id: "__hdr_\(idx)", label: header, isHeader: true),
                    checkedOnSelect: nil,
                    isActive: false
                ))
                continue
            }
            guard let id = obj["id"]?.stringValue, !id.isEmpty else { continue }
            let hasSubmenu = obj["items"]?.arrayValue != nil
            let rawLabel = obj["label"]?.textValue ?? obj["label"]?.stringValue ?? id
            let label = hasSubmenu ? "\(rawLabel) ▸" : rawLabel
            let detail = obj["detail"]?.textValue ?? obj["detail"]?.stringValue
            let disabled = hasSubmenu
                || obj["disabled"]?.boolValue == true
                || (obj["disabled"]?.stringValue?.isEmpty == false)
            let danger = obj["danger"]?.boolValue == true
            let hasRadio = (obj["radio"]?.stringValue?.isEmpty == false) || (obj["radio"]?.boolValue == true)
            let checkedProp = obj["checked"]?.boolValue
            let isCurrent = checkedProp == true
            let isActive = activeId != nil && activeId == id
            let checkedOnSelect: Bool?
            if hasRadio {
                checkedOnSelect = true
            } else if let checkedProp {
                checkedOnSelect = !checkedProp
            } else {
                checkedOnSelect = nil
            }
            out.append(TspParsedMenuItem(
                option: TspOptionMenuPopover.Option(
                    id: id,
                    label: label,
                    detail: detail,
                    isCurrent: isCurrent,
                    isDisabled: disabled,
                    isDanger: danger
                ),
                checkedOnSelect: checkedOnSelect,
                isActive: isActive
            ))
        }
        return out
    }

    func buildMenu(_ node: TspNode, doc: TspDocument, surface: TspSurface, sans: Bool) -> NSView {
        let text = node.props["text"]?.textValue ?? node.props["label"]?.textValue
        let icon = node.props["icon"]?.stringValue
        let showCaret = node.props["caret"]?.boolValue == true
        let disabled = node.props["disabled"]?.boolValue == true
            || (node.props["disabled"]?.stringValue?.isEmpty == false)
        let labelText = (text?.isEmpty == false || icon == nil) ? (text ?? "⋯") : nil

        var trailing: [NSView] = []
        if showCaret,
           let chev = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil) {
            let isPrimary = node.props["trigger"]?.stringValue == "primary" || node.props["variant"]?.stringValue == "primary"
            let iv = TspAlignedIconView(image: chev.withSymbolConfiguration(.init(pointSize: 10, weight: .semibold)) ?? chev)
            iv.verticalNudge = 0
            iv.translatesAutoresizingMaskIntoConstraints = false
            iv.contentTintColor = isPrimary ? TspAskStyle.primaryInk : TspPalette.muted
            iv.setContentHuggingPriority(.required, for: .horizontal)
            iv.setContentCompressionResistancePriority(.required, for: .horizontal)
            trailing.append(iv)
        }

        let plate = buildOmpButtonPlate(
            label: labelText.map { NSAttributedString(string: $0, attributes: [.font: TspPalette.bodyFont(sans: sans, size: 13)]) },
            icon: icon,
            trailing: trailing,
            node: node,
            doc: doc,
            sans: sans
        )
        if disabled {
            plate.alphaValue = 0.5
            return plate
        }

        let parsedItems = parseMenuItems(from: node)
        let box = TspInteractiveBox()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.onFocusTerminal = { [weak self] in self?.restoreAppropriateFirstResponder() }
        box.onClick = { [weak self, weak box] _ in
            guard let self, let box else { return }
            self.presentTspMenuPopover(for: node, items: parsedItems, surface: surface, anchor: box, sans: sans)
        }
        box.addSubview(plate)
        NSLayoutConstraint.activate([
            plate.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            plate.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            plate.topAnchor.constraint(equalTo: box.topAnchor),
            plate.bottomAnchor.constraint(equalTo: box.bottomAnchor),
        ])
        return box
    }

    private func presentTspMenuPopover(
        for node: TspNode,
        items: [TspParsedMenuItem],
        surface: TspSurface,
        anchor: NSView,
        sans: Bool
    ) {
        if activeOptionMenu != nil {
            dismissActiveOptionMenu()
            return
        }
        let options = items.map(\.option)
        guard options.contains(where: \.isInteractive) else { return }
        let initialHighlight = items.firstIndex(where: { $0.isActive && $0.option.isInteractive })

        let popover = TspOptionMenuPopover(options: options, sans: sans, initialHighlightIndex: initialHighlight)
        popover.onSelectIndex = { [weak self] row in
            guard let self, items.indices.contains(row) else { return }
            let picked = items[row]
            self.dismissActiveOptionMenu()
            self.session.sendAction(
                surfaceId: surface.id,
                nodeId: node.id,
                rawAction: picked.option.id,
                checked: picked.checkedOnSelect,
                splitRawAction: false
            )
            self.restoreAppropriateFirstResponder()
        }

        let backdrop = TspInteractiveBox()
        backdrop.translatesAutoresizingMaskIntoConstraints = false
        backdrop.onClick = { [weak self] _ in
            self?.dismissActiveOptionMenu()
            self?.restoreAppropriateFirstResponder()
        }
        addSubview(backdrop)
        addSubview(popover)

        let anchorRect = convert(anchor.bounds, from: anchor)
        let rawMenuW = TspOptionMenuPopover.preferredWidth(for: options, sans: sans)
        let menuW = min(rawMenuW, max(1, bounds.width - 16))
        let menuH = popover.intrinsicContentSize.height
        let alignEnd = node.props["align"]?.stringValue == "end"
        let rawX = alignEnd ? (anchorRect.maxX - menuW) : anchorRect.minX
        let clampedX = max(8, min(rawX, max(8, bounds.width - menuW - 8)))

        let spaceBelow: CGFloat
        let spaceAbove: CGFloat
        if isFlipped {
            spaceBelow = bounds.height - anchorRect.maxY - 8
            spaceAbove = anchorRect.minY - 8
        } else {
            spaceBelow = anchorRect.minY - 8
            spaceAbove = bounds.height - anchorRect.maxY - 8
        }
        let openBelow = spaceBelow >= menuH || spaceBelow >= spaceAbove
        let availableH = max(44, (openBelow ? spaceBelow : spaceAbove) - 4)

        var constraints: [NSLayoutConstraint] = [
            backdrop.leadingAnchor.constraint(equalTo: leadingAnchor),
            backdrop.trailingAnchor.constraint(equalTo: trailingAnchor),
            backdrop.topAnchor.constraint(equalTo: topAnchor),
            backdrop.bottomAnchor.constraint(equalTo: bottomAnchor),
            popover.leadingAnchor.constraint(equalTo: leadingAnchor, constant: clampedX),
            popover.widthAnchor.constraint(equalToConstant: menuW),
            popover.heightAnchor.constraint(lessThanOrEqualToConstant: availableH),
        ]
        if openBelow {
            let topOffset = isFlipped ? (anchorRect.maxY + 4) : (bounds.height - anchorRect.minY + 4)
            constraints.append(popover.topAnchor.constraint(equalTo: topAnchor, constant: max(8, topOffset)))
        } else {
            let bottomOffset = isFlipped ? (bounds.height - anchorRect.minY + 4) : (anchorRect.maxY + 4)
            constraints.append(popover.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -max(8, bottomOffset)))
        }
        NSLayoutConstraint.activate(constraints)

        optionMenuBackdrop = backdrop
        activeOptionMenu = popover
        activeOptionMenuDismissCallback = { [weak self] in
            self?.session.sendToggleOpen(surfaceId: surface.id, nodeId: node.id, open: false)
        }
        session.sendToggleOpen(surfaceId: surface.id, nodeId: node.id, open: true)
        optionMenuKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak popover] event in
            guard let self, let popover, self.activeOptionMenu === popover else { return event }
            guard event.window === self.window, self.isActivePaneProvider?() != false else { return event }
            switch event.keyCode {
            case 0x35: // Esc
                self.dismissActiveOptionMenu()
                self.restoreAppropriateFirstResponder()
                return nil
            case 0x7E: // Up
                popover.moveSelection(delta: -1)
                return nil
            case 0x7D: // Down
                popover.moveSelection(delta: 1)
                return nil
            case 0x24, 0x4C: // Return / Enter
                popover.confirmSelection()
                return nil
            default:
                // Any other key (typing, Alt+P opening the model picker) closes the menu first.
                self.dismissActiveOptionMenu()
                return event
            }
        }
    }

    private func docMaxHeightPoints(for node: TspNode) -> CGFloat? {
        guard let maxProp = node.props["max"] else { return nil }
        if let lines = maxProp["lines"]?.intValue, lines > 0 {
            return CGFloat(lines) * 19
        }
        if let hStr = maxProp["h"]?.stringValue {
            if hStr.hasSuffix("lines"), let n = Double(hStr.dropLast(5)), n > 0 {
                return CGFloat(n) * 19
            }
            if hStr.hasSuffix("px"), let n = Double(hStr.dropLast(2)), n > 0 {
                return CGFloat(n)
            }
        }
        if let hNum = maxProp["h"]?.numberValue, hNum > 0 {
            if hNum <= 1.0 {
                let refH = bounds.height > 80 ? bounds.height : 520
                return max(120, floor(refH * CGFloat(hNum)))
            }
            return CGFloat(hNum)
        }
        return nil
    }

    func buildDoc(_ node: TspNode, doc: TspDocument, surface: TspSurface, sans: Bool) -> NSView {
        let rawText = (node.props["text"]?.stringValue ?? "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let canEdit = node.props["edit"]?.boolValue == true
        let canComment = node.props["comment"]?.boolValue == true
        let comments = node.props["comments"]?.arrayValue ?? []
        let isEditing = canEdit && docEditingNodeIds.contains(node.id)
        let activeCommentDraft = canComment ? docCommentingByNodeId[node.id] : nil

        let root = NSStackView()
        root.translatesAutoresizingMaskIntoConstraints = false
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 10
        root.setClippingResistancePriority(.init(1), for: .horizontal)
        root.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        if canEdit || canComment {
            let toolbar = NSStackView()
            toolbar.translatesAutoresizingMaskIntoConstraints = false
            toolbar.orientation = .horizontal
            toolbar.alignment = .centerY
            toolbar.spacing = 8

            let spacer = NSView()
            spacer.translatesAutoresizingMaskIntoConstraints = false
            spacer.setContentHuggingPriority(.init(1), for: .horizontal)
            toolbar.addArrangedSubview(spacer)

            if canComment && !isEditing && activeCommentDraft == nil {
                let addBtn = makeDocToolbarPill(title: "Add note", symbol: "text.bubble", accent: false, sans: sans) { [weak self] in
                    guard let self else { return }
                    let firstLine = rawText.split(separator: "\n", omittingEmptySubsequences: true).first.map(String.init) ?? ""
                    let quote = String(firstLine.prefix(80))
                    let atOffset = Self.utf16Offset(of: quote, in: rawText)
                    self.docEditingNodeIds.remove(node.id)
                    self.docDraftTextByNodeId.removeValue(forKey: node.id)
                    self.docCommentingByNodeId[node.id] = TspDocCommentDraft(commentId: nil, quote: quote, at: atOffset, note: "")
                    self.session.sendEditing(surfaceId: surface.id, nodeId: node.id, on: true)
                    self.invalidateLocalTspUiState()
                }
                toolbar.addArrangedSubview(addBtn)
            }

            if canEdit && !isEditing && activeCommentDraft == nil {
                let editBtn = makeDocToolbarPill(title: "Edit", symbol: "pencil", accent: false, sans: sans) { [weak self] in
                    guard let self else { return }
                    self.docCommentingByNodeId.removeValue(forKey: node.id)
                    self.docEditingNodeIds.insert(node.id)
                    self.docDraftTextByNodeId[node.id] = rawText
                    self.session.sendEditing(surfaceId: surface.id, nodeId: node.id, on: true)
                    self.invalidateLocalTspUiState()
                }
                toolbar.addArrangedSubview(editBtn)
            }

            if toolbar.arrangedSubviews.count > 1 {
                root.addArrangedSubview(toolbar)
                toolbar.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
            }
        }

        if isEditing {
            let draft = docDraftTextByNodeId[node.id] ?? rawText
            let editorScroll = NSScrollView()
            editorScroll.translatesAutoresizingMaskIntoConstraints = false
            editorScroll.hasVerticalScroller = true
            editorScroll.autohidesScrollers = true
            editorScroll.borderType = .noBorder
            editorScroll.drawsBackground = true
            editorScroll.backgroundColor = TspPalette.editorBg
            editorScroll.wantsLayer = true
            editorScroll.layer?.cornerRadius = 8
            editorScroll.layer?.borderWidth = 1
            editorScroll.layer?.borderColor = TspPalette.accent.withAlphaComponent(0.55).cgColor

            let tv = NSTextView()
            tv.isEditable = true
            tv.isSelectable = true
            tv.isRichText = false
            tv.allowsUndo = true
            tv.isAutomaticQuoteSubstitutionEnabled = false
            tv.isAutomaticDashSubstitutionEnabled = false
            tv.isAutomaticTextReplacementEnabled = false
            tv.drawsBackground = false
            tv.textColor = TspPalette.fg
            tv.insertionPointColor = TspPalette.accent
            tv.font = TspPalette.monoFont(size: 12.5)
            tv.textContainerInset = NSSize(width: 10, height: 10)
            tv.isVerticallyResizable = true
            tv.isHorizontallyResizable = false
            tv.autoresizingMask = [.width]
            tv.textContainer?.widthTracksTextView = true
            tv.string = draft
            editorScroll.documentView = tv

            docLiveDraftSyncByNodeId[node.id] = { [weak self, weak tv] in
                guard let self, let tv, self.docEditingNodeIds.contains(node.id) else { return }
                self.docDraftTextByNodeId[node.id] = tv.string
            }

            let lineCount = max(6, min(18, draft.split(separator: "\n", omittingEmptySubsequences: false).count + 1))
            editorScroll.heightAnchor.constraint(equalToConstant: CGFloat(lineCount) * 18 + 20).isActive = true
            root.addArrangedSubview(editorScroll)
            editorScroll.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true

            let actions = NSStackView()
            actions.translatesAutoresizingMaskIntoConstraints = false
            actions.orientation = .horizontal
            actions.alignment = .centerY
            actions.spacing = 8

            let saveBtn = makeDocToolbarPill(title: "Save", symbol: "checkmark", accent: true, sans: sans) { [weak self, weak tv] in
                guard let self else { return }
                let updated = tv?.string ?? self.docDraftTextByNodeId[node.id] ?? rawText
                self.docEditingNodeIds.remove(node.id)
                self.docDraftTextByNodeId.removeValue(forKey: node.id)
                self.docLiveDraftSyncByNodeId.removeValue(forKey: node.id)
                self.session.sendDocChange(surfaceId: surface.id, nodeId: node.id, text: updated)
                self.session.sendEditing(surfaceId: surface.id, nodeId: node.id, on: false)
                self.invalidateLocalTspUiState()
                self.restoreAppropriateFirstResponder()
            }
            let cancelBtn = makeDocToolbarPill(title: "Cancel", symbol: "xmark", accent: false, sans: sans) { [weak self] in
                guard let self else { return }
                self.docEditingNodeIds.remove(node.id)
                self.docDraftTextByNodeId.removeValue(forKey: node.id)
                self.docLiveDraftSyncByNodeId.removeValue(forKey: node.id)
                self.session.sendEditing(surfaceId: surface.id, nodeId: node.id, on: false)
                self.invalidateLocalTspUiState()
                self.restoreAppropriateFirstResponder()
            }
            actions.addArrangedSubview(saveBtn)
            actions.addArrangedSubview(cancelBtn)
            root.addArrangedSubview(actions)

            DispatchQueue.main.async { [weak tv] in
                guard let tv, let win = tv.window else { return }
                win.makeFirstResponder(tv)
            }
        } else {
            let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            var headingViews: [NSView] = []
            let marks = node.props["marks"]?.arrayValue ?? []
            let bodyView: NSView = TspTextFormatter.withMarkdownContext(markdownContext(for: node, marks: marks)) {
                if trimmed.isEmpty {
                    return makeLabel(NSAttributedString(string: " ", attributes: [
                        .font: TspPalette.bodyFont(sans: sans, size: 13),
                        .foregroundColor: TspPalette.muted,
                    ]))
                }
                let blocks = TspTextFormatter.parseMarkdownBlocks(trimmed)
                let mdStack = makeMarkdownStack()
                var previous: MarkdownBlockItem?
                for block in blocks {
                    let item = buildMarkdownBlock(block, sans: sans)
                    if item.headingLevel != nil {
                        headingViews.append(item.view)
                    }
                    appendMarkdownBlock(item, to: mdStack, after: previous)
                    previous = item
                }
                return mdStack
            }
            root.addArrangedSubview(bodyView)
            bodyView.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true

            if let jump = node.props["jump"]?.objectValue,
               let headingIdx = jump["heading"]?.intValue,
               let jumpN = jump["n"]?.intValue,
               docLastJumpNByNodeId[node.id] != jumpN {
                docLastJumpNByNodeId[node.id] = jumpN
                if headingViews.indices.contains(headingIdx) {
                    let targetHeading = headingViews[headingIdx]
                    DispatchQueue.main.async { [weak targetHeading] in
                        guard let targetHeading, let scroll = targetHeading.enclosingScrollView,
                              let docView = scroll.documentView else { return }
                        let rect = docView.convert(targetHeading.bounds, from: targetHeading)
                        docView.scroll(NSPoint(x: 0, y: max(0, rect.minY - 8)))
                    }
                }
            }
        }

        if let draft = activeCommentDraft {
            let form = buildDocCommentEditor(draft: draft, rawText: rawText, node: node, surface: surface, sans: sans)
            root.addArrangedSubview(form)
            form.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
        }

        if !comments.isEmpty {
            let commentStack = NSStackView()
            commentStack.translatesAutoresizingMaskIntoConstraints = false
            commentStack.orientation = .vertical
            commentStack.alignment = .leading
            commentStack.spacing = 6
            for (idx, item) in comments.enumerated() {
                guard let obj = item.objectValue else { continue }
                let commentId = obj["id"]?.stringValue ?? "c\(idx)"
                let quote = (obj["quote"]?.stringValue ?? "")
                    .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let note = obj["note"]?.stringValue ?? ""
                let at = obj["at"]?.intValue ?? 0
                let card = buildDocCommentCard(
                    commentId: commentId,
                    quote: quote,
                    at: at,
                    note: note,
                    editable: canComment,
                    node: node,
                    surface: surface,
                    sans: sans
                )
                commentStack.addArrangedSubview(card)
                card.widthAnchor.constraint(equalTo: commentStack.widthAnchor).isActive = true
            }
            if !commentStack.arrangedSubviews.isEmpty {
                root.addArrangedSubview(commentStack)
                commentStack.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
            }
        }

        if let maxH = docMaxHeightPoints(for: node) {
            let scroll = NSScrollView()
            scroll.translatesAutoresizingMaskIntoConstraints = false
            scroll.hasVerticalScroller = true
            scroll.hasHorizontalScroller = false
            scroll.autohidesScrollers = true
            scroll.drawsBackground = false
            scroll.borderType = .noBorder
            let clipDoc = FlippedView()
            clipDoc.translatesAutoresizingMaskIntoConstraints = false
            clipDoc.addSubview(root)
            scroll.documentView = clipDoc
            NSLayoutConstraint.activate([
                root.leadingAnchor.constraint(equalTo: clipDoc.leadingAnchor),
                root.trailingAnchor.constraint(equalTo: clipDoc.trailingAnchor),
                root.topAnchor.constraint(equalTo: clipDoc.topAnchor),
                root.bottomAnchor.constraint(equalTo: clipDoc.bottomAnchor),
                clipDoc.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
                clipDoc.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
                clipDoc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
                scroll.heightAnchor.constraint(lessThanOrEqualToConstant: maxH),
            ])
            let prefH = scroll.heightAnchor.constraint(equalTo: clipDoc.heightAnchor)
            prefH.priority = .init(500)
            prefH.isActive = true
            return scroll
        }
        return root
    }

    private func makeDocToolbarPill(
        title: String,
        symbol: String,
        accent: Bool,
        sans: Bool,
        action: @escaping () -> Void
    ) -> NSView {
        let box = TspInteractiveBox()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.wantsLayer = true
        box.layer?.cornerRadius = 6
        box.layer?.backgroundColor = (accent ? TspAskStyle.primaryFill : TspAskStyle.fill).cgColor
        box.onClick = { _ in action() }

        let ink = accent ? TspAskStyle.primaryInk : TspPalette.muted
        let row = NSStackView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 4
        row.edgeInsets = NSEdgeInsets(top: 4, left: 8, bottom: 4, right: 8)
        if let img = NSImage(systemSymbolName: symbol, accessibilityDescription: title) {
            let iv = TspAlignedIconView(image: img.withSymbolConfiguration(.init(pointSize: 11, weight: .medium)) ?? img)
            iv.verticalNudge = 0
            iv.translatesAutoresizingMaskIntoConstraints = false
            iv.contentTintColor = ink
            row.addArrangedSubview(iv)
        }
        let lbl = makeLabel(NSAttributedString(string: title, attributes: [
            .font: TspPalette.bodyFont(sans: sans, size: 11.5, weight: accent ? .semibold : .medium),
            .foregroundColor: ink,
        ]), selectable: false, wraps: false)
        row.addArrangedSubview(lbl)
        box.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            row.topAnchor.constraint(equalTo: box.topAnchor),
            row.bottomAnchor.constraint(equalTo: box.bottomAnchor),
        ])
        return box
    }

    private func buildDocCommentCard(
        commentId: String,
        quote: String,
        at: Int,
        note: String,
        editable: Bool,
        node: TspNode,
        surface: TspSurface,
        sans: Bool
    ) -> NSView {
        let card = NSView()
        card.translatesAutoresizingMaskIntoConstraints = false
        card.wantsLayer = true
        card.layer?.cornerRadius = 7
        card.layer?.backgroundColor = TspPalette.cardBg.cgColor
        card.layer?.borderWidth = 1
        card.layer?.borderColor = TspPalette.border.cgColor

        let accentBar = NSView()
        accentBar.translatesAutoresizingMaskIntoConstraints = false
        accentBar.wantsLayer = true
        accentBar.layer?.backgroundColor = TspPalette.accent.withAlphaComponent(0.7).cgColor
        accentBar.layer?.cornerRadius = 1

        let col = NSStackView()
        col.translatesAutoresizingMaskIntoConstraints = false
        col.orientation = .vertical
        col.alignment = .leading
        col.spacing = 4

        if !quote.isEmpty {
            let quoteLbl = makeLabel(NSAttributedString(string: quote, attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 11.5),
                .foregroundColor: TspPalette.muted,
            ]))
            col.addArrangedSubview(quoteLbl)
            quoteLbl.widthAnchor.constraint(equalTo: col.widthAnchor).isActive = true
        }

        let noteRow = NSStackView()
        noteRow.translatesAutoresizingMaskIntoConstraints = false
        noteRow.orientation = .horizontal
        noteRow.alignment = .centerY
        noteRow.spacing = 6

        if let img = NSImage(systemSymbolName: "pencil", accessibilityDescription: "Note") {
            let iv = TspAlignedIconView(image: img.withSymbolConfiguration(.init(pointSize: 11, weight: .medium)) ?? img)
            iv.verticalNudge = 0
            iv.translatesAutoresizingMaskIntoConstraints = false
            iv.contentTintColor = TspPalette.accent
            noteRow.addArrangedSubview(iv)
        }
        let noteLbl = makeLabel(NSAttributedString(string: note.isEmpty ? " " : note, attributes: [
            .font: TspPalette.bodyFont(sans: sans, size: 12.5),
            .foregroundColor: TspPalette.fg,
        ]))
        noteLbl.setContentHuggingPriority(.init(1), for: .horizontal)
        noteRow.addArrangedSubview(noteLbl)

        if editable {
            let editBtn = makeDocToolbarPill(title: "Edit", symbol: "pencil", accent: false, sans: sans) { [weak self] in
                guard let self else { return }
                self.docEditingNodeIds.remove(node.id)
                self.docDraftTextByNodeId.removeValue(forKey: node.id)
                self.docCommentingByNodeId[node.id] = TspDocCommentDraft(
                    commentId: commentId,
                    quote: quote,
                    at: at,
                    note: note
                )
                self.session.sendEditing(surfaceId: surface.id, nodeId: node.id, on: true)
                self.invalidateLocalTspUiState()
            }
            let delBtn = makeDocToolbarPill(title: "Delete", symbol: "trash", accent: false, sans: sans) { [weak self] in
                self?.session.sendUncomment(surfaceId: surface.id, nodeId: node.id, commentId: commentId)
            }
            noteRow.addArrangedSubview(editBtn)
            noteRow.addArrangedSubview(delBtn)
        }

        col.addArrangedSubview(noteRow)
        noteRow.widthAnchor.constraint(equalTo: col.widthAnchor).isActive = true

        card.addSubview(accentBar)
        card.addSubview(col)
        NSLayoutConstraint.activate([
            accentBar.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 8),
            accentBar.topAnchor.constraint(equalTo: card.topAnchor, constant: 8),
            accentBar.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -8),
            accentBar.widthAnchor.constraint(equalToConstant: 2),
            col.leadingAnchor.constraint(equalTo: accentBar.trailingAnchor, constant: 8),
            col.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -10),
            col.topAnchor.constraint(equalTo: card.topAnchor, constant: 7),
            col.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -7),
        ])
        return card
    }

    private static func utf16Offset(of quote: String, in source: String) -> Int {
        guard !quote.isEmpty, let range = source.range(of: quote) else { return 0 }
        return source.utf16.distance(from: source.utf16.startIndex, to: range.lowerBound)
    }

    private func buildDocCommentEditor(
        draft: TspDocCommentDraft,
        rawText: String,
        node: TspNode,
        surface: TspSurface,
        sans: Bool
    ) -> NSView {
        let card = NSView()
        card.translatesAutoresizingMaskIntoConstraints = false
        card.wantsLayer = true
        card.layer?.cornerRadius = 8
        card.layer?.backgroundColor = TspPalette.cardBg.cgColor
        card.layer?.borderWidth = 1
        card.layer?.borderColor = TspPalette.accent.withAlphaComponent(0.5).cgColor

        let col = NSStackView()
        col.translatesAutoresizingMaskIntoConstraints = false
        col.orientation = .vertical
        col.alignment = .leading
        col.spacing = 6

        let quoteField = NSTextField(string: draft.quote)
        quoteField.translatesAutoresizingMaskIntoConstraints = false
        quoteField.placeholderString = "Quoted excerpt"
        quoteField.font = TspPalette.bodyFont(sans: sans, size: 12)
        quoteField.textColor = TspPalette.muted
        quoteField.backgroundColor = TspPalette.editorBg
        quoteField.isBezeled = true
        quoteField.bezelStyle = .roundedBezel
        quoteField.isEditable = draft.commentId == nil

        let noteField = NSTextField(string: draft.note)
        noteField.translatesAutoresizingMaskIntoConstraints = false
        noteField.placeholderString = "Write a note…"
        noteField.font = TspPalette.bodyFont(sans: sans, size: 12.5)
        noteField.textColor = TspPalette.fg
        noteField.backgroundColor = TspPalette.editorBg
        noteField.isBezeled = true
        noteField.bezelStyle = .roundedBezel

        let actions = NSStackView()
        actions.translatesAutoresizingMaskIntoConstraints = false
        actions.orientation = .horizontal
        actions.alignment = .centerY
        actions.spacing = 8

        docLiveDraftSyncByNodeId["comment:\(node.id)"] = { [weak self, weak quoteField, weak noteField] in
            guard let self, let current = self.docCommentingByNodeId[node.id] else { return }
            let q = quoteField?.stringValue ?? current.quote
            let n = noteField?.stringValue ?? current.note
            self.docCommentingByNodeId[node.id] = TspDocCommentDraft(
                commentId: current.commentId,
                quote: q,
                at: Self.utf16Offset(of: q, in: rawText),
                note: n
            )
        }

        let saveBtn = makeDocToolbarPill(title: "Save note", symbol: "checkmark", accent: true, sans: sans) { [weak self, weak quoteField, weak noteField] in
            guard let self else { return }
            let noteText = (noteField?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let quoteText = (quoteField?.stringValue ?? draft.quote).trimmingCharacters(in: .whitespacesAndNewlines)
            self.docCommentingByNodeId.removeValue(forKey: node.id)
            self.docLiveDraftSyncByNodeId.removeValue(forKey: "comment:\(node.id)")
            if let existingId = draft.commentId {
                if noteText.isEmpty {
                    self.session.sendUncomment(surfaceId: surface.id, nodeId: node.id, commentId: existingId)
                } else {
                    self.session.sendCommentNote(surfaceId: surface.id, nodeId: node.id, commentId: existingId, note: noteText)
                }
            } else if !noteText.isEmpty {
                let atOffset = Self.utf16Offset(of: quoteText, in: rawText)
                self.session.sendComment(surfaceId: surface.id, nodeId: node.id, quote: quoteText, at: atOffset, note: noteText)
            }
            self.session.sendEditing(surfaceId: surface.id, nodeId: node.id, on: false)
            self.invalidateLocalTspUiState()
            self.restoreAppropriateFirstResponder()
        }
        let cancelBtn = makeDocToolbarPill(title: "Cancel", symbol: "xmark", accent: false, sans: sans) { [weak self] in
            guard let self else { return }
            self.docCommentingByNodeId.removeValue(forKey: node.id)
            self.docLiveDraftSyncByNodeId.removeValue(forKey: "comment:\(node.id)")
            self.session.sendEditing(surfaceId: surface.id, nodeId: node.id, on: false)
            self.invalidateLocalTspUiState()
            self.restoreAppropriateFirstResponder()
        }
        actions.addArrangedSubview(saveBtn)
        actions.addArrangedSubview(cancelBtn)

        col.addArrangedSubview(quoteField)
        col.addArrangedSubview(noteField)
        col.addArrangedSubview(actions)
        quoteField.widthAnchor.constraint(equalTo: col.widthAnchor).isActive = true
        noteField.widthAnchor.constraint(equalTo: col.widthAnchor).isActive = true

        card.addSubview(col)
        NSLayoutConstraint.activate([
            col.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 10),
            col.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -10),
            col.topAnchor.constraint(equalTo: card.topAnchor, constant: 8),
            col.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -8),
        ])
        DispatchQueue.main.async { [weak noteField] in
            guard let noteField, let win = noteField.window else { return }
            win.makeFirstResponder(noteField)
        }
        return card
    }

    func buildTree(_ node: TspNode, surface: TspSurface, sans: Bool) -> NSView {
        let items = node.props["nodes"]?.arrayValue ?? []
        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 3
        stack.setClippingResistancePriority(.init(1), for: .horizontal)
        stack.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        func appendTreeItems(_ list: [TspValue], depth: Int) {
            for (idx, raw) in list.enumerated() {
                guard let obj = raw.objectValue else { continue }
                let itemId = obj["id"]?.stringValue ?? "\(depth):\(idx)"
                let children = obj["children"]?.arrayValue ?? []
                let hasChildren = !children.isEmpty
                let overrideKey = "\(node.id)#\(itemId)"
                let propOpen = obj["open"]?.boolValue ?? false
                if let seen = treeLastPropOpen[overrideKey], seen != propOpen {
                    treeOpenOverrides.removeValue(forKey: overrideKey)
                }
                treeLastPropOpen[overrideKey] = propOpen
                let isOpen = treeOpenOverrides[overrideKey] ?? propOpen

                let row = NSStackView()
                row.translatesAutoresizingMaskIntoConstraints = false
                row.orientation = .horizontal
                row.alignment = .centerY
                row.spacing = 5
                row.edgeInsets = NSEdgeInsets(top: 1, left: CGFloat(depth) * 16, bottom: 1, right: 0)

                let glyphSymbol = hasChildren
                    ? (isOpen ? "chevron.down" : "chevron.right")
                    : "circle.fill"
                let glyphSize: CGFloat = hasChildren ? 9 : 4
                if let img = NSImage(systemSymbolName: glyphSymbol, accessibilityDescription: nil) {
                    let iv = TspAlignedIconView(image: img.withSymbolConfiguration(.init(pointSize: glyphSize, weight: .semibold)) ?? img)
                    iv.verticalNudge = 0
                    iv.translatesAutoresizingMaskIntoConstraints = false
                    iv.contentTintColor = hasChildren ? TspPalette.muted : TspPalette.dim
                    iv.setContentHuggingPriority(.required, for: .horizontal)
                    iv.setContentCompressionResistancePriority(.required, for: .horizontal)
                    row.addArrangedSubview(iv)
                }

                if let iconName = obj["icon"]?.stringValue,
                   let sym = TspPalette.symbolName(forIcon: iconName),
                   let img = NSImage(systemSymbolName: sym, accessibilityDescription: iconName) {
                    let iv = TspAlignedIconView(image: img.withSymbolConfiguration(.init(pointSize: 12, weight: .medium)) ?? img)
                    iv.verticalNudge = 0
                    iv.translatesAutoresizingMaskIntoConstraints = false
                    iv.contentTintColor = TspPalette.muted
                    iv.setContentHuggingPriority(.required, for: .horizontal)
                    iv.setContentCompressionResistancePriority(.required, for: .horizontal)
                    row.addArrangedSubview(iv)
                }

                let labelAttr: NSAttributedString
                if let spans = obj["label"]?.arrayValue {
                    labelAttr = TspTextFormatter.attributedString(forSpans: spans, sans: sans, baseSize: 12.5)
                } else {
                    let text = obj["label"]?.stringValue ?? itemId
                    labelAttr = NSAttributedString(string: text, attributes: [
                        .font: TspPalette.bodyFont(sans: sans, size: 12.5),
                        .foregroundColor: TspPalette.fg,
                    ])
                }
                let lbl = makeLabel(labelAttr)
                row.addArrangedSubview(lbl)

                let rowView: NSView
                if hasChildren {
                    let box = TspInteractiveBox()
                    box.translatesAutoresizingMaskIntoConstraints = false
                    box.onClick = { [weak self] _ in
                        guard let self else { return }
                        let nextOpen = !isOpen
                        self.treeOpenOverrides[overrideKey] = nextOpen
                        self.session.sendToggleOpen(surfaceId: surface.id, nodeId: node.id, open: nextOpen, item: itemId)
                        self.invalidateLocalTspUiState()
                    }
                    box.addSubview(row)
                    NSLayoutConstraint.activate([
                        row.leadingAnchor.constraint(equalTo: box.leadingAnchor),
                        row.trailingAnchor.constraint(equalTo: box.trailingAnchor),
                        row.topAnchor.constraint(equalTo: box.topAnchor),
                        row.bottomAnchor.constraint(equalTo: box.bottomAnchor),
                    ])
                    rowView = box
                } else {
                    rowView = row
                }
                stack.addArrangedSubview(rowView)
                rowView.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

                if hasChildren && isOpen {
                    appendTreeItems(children, depth: depth + 1)
                }
            }
        }

        appendTreeItems(items, depth: 0)
        return stack
    }

    /// An `omp.btn` row (older omp builds): its text children as the label, its keys after it except
    /// in sheets, where the key stays in the tooltip. A bare keycap button keeps its key.
    func buildOmpButtonRow(_ node: TspNode, doc: TspDocument, sans: Bool) -> NSView {
        let children = node.children.compactMap { doc.node($0) }.filter { !$0.isHidden }
        let label = NSMutableAttributedString()
        for child in children where child.kind == "text" {
            if let spans = child.props["spans"]?.arrayValue {
                label.append(TspTextFormatter.attributedString(forSpans: spans, sans: sans, baseSize: 13))
            } else if let text = child.props["text"]?.stringValue {
                label.append(NSAttributedString(string: text, attributes: [.font: TspPalette.bodyFont(sans: sans, size: 13)]))
            }
        }
        let hideKeys = label.length > 0 && isInOmpSheet(node, doc: doc)
        let keys = hideKeys ? [] : children.filter { $0.kind == "kbd" }.map { buildKbd($0) }
        let icon = children.first { $0.kind == "icon" }?.props["name"]?.stringValue
        return buildOmpButtonPlate(label: label, icon: icon, trailing: keys, node: node, doc: doc, sans: sans)
    }

    func buildSeg(_ node: TspNode, sans: Bool) -> NSView {
        let isFooterFact = node.role == "omp.composer.fact"
        let fontSize: CGFloat = (isFooterFact || isBuildingDock) ? Self.composerFooterFontSize : 12
        let spans = node.props["spans"]?.arrayValue ?? []
        let isGitBranch = Self.isGitBranchSeg(node)

        let displayAttr: NSAttributedString
        if !spans.isEmpty {
            displayAttr = TspTextFormatter.attributedString(forSpans: spans, sans: sans, baseSize: fontSize)
        } else {
            let text = node.props["text"]?.stringValue ?? ""
            displayAttr = NSAttributedString(string: text, attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: fontSize),
                .foregroundColor: TspPalette.muted,
            ])
        }

        if isGitBranch {
            let branchName: String
            if let first = spans.first?["t"]?.stringValue {
                branchName = first.trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                branchName = (node.props["text"]?.stringValue ?? "")
                    .split(whereSeparator: \.isWhitespace)
                    .first
                    .map(String.init) ?? ""
            }
            if !branchName.isEmpty {
                let chip = buildCopyableFooterChip(
                    display: NSAttributedString(string: branchName, attributes: [
                        .font: TspPalette.bodyFont(sans: sans, size: Self.composerFooterFontSize),
                        .foregroundColor: TspPalette.footerFg,
                    ]),
                    copyText: branchName,
                    toolTip: "\(branchName) (click to copy)",
                    lineBreakMode: .byTruncatingTail,
                    compressionPriority: 130
                )
                // Working-tree counts (`*13 +2 ?19`) sit beside the chip as icons: visible, not part of the copy target.
                let status = spans.dropFirst().compactMap { $0["t"]?.stringValue }.joined()
                guard let statusView = buildGitStatus(status, sans: sans) else { return chip }
                let row = NSStackView(views: [chip, statusView])
                row.translatesAutoresizingMaskIntoConstraints = false
                row.orientation = .horizontal
                row.alignment = .centerY
                row.spacing = 8
                row.setClippingResistancePriority(.init(240), for: .horizontal)
                return row
            }
        }
        if let hrefStr = spans.compactMap({ $0["href"]?.stringValue }).first(where: { !$0.isEmpty })
            ?? node.props["href"]?.stringValue,
           !hrefStr.isEmpty,
           let url = URL(string: hrefStr) {
            let linkText = displayAttr.string.trimmingCharacters(in: .whitespacesAndNewlines)
            if !linkText.isEmpty {
                return buildLinkFooterChip(
                    text: linkText,
                    url: url,
                    sans: sans,
                    compressionPriority: 220
                )
            }
        }

        let row = NSStackView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 4
        if isBuildingDock {
            row.setClippingResistancePriority(.init(999), for: .horizontal)
            row.setContentCompressionResistancePriority(.init(130), for: .horizontal)
        }
        if let iconName = node.props["icon"]?.stringValue, !iconName.isEmpty {
            let iconNode = TspNode(id: "", kind: "icon", props: ["name": .string(iconName)], parentId: nil, version: 0, nowMs: 0)
            row.addArrangedSubview(buildIcon(iconNode))
        }
        if displayAttr.length > 0 {
            let lbl = makeLabel(displayAttr, selectable: false, wraps: false)
            if isBuildingDock {
                lbl.setContentCompressionResistancePriority(.init(100), for: .horizontal)
            }
            row.addArrangedSubview(lbl)
        }
        return row
    }

    // MARK: - Actions & Labels

    static func isGitBranchSeg(_ node: TspNode) -> Bool {
        node.id.hasSuffix("/git")
            || node.props["icon"]?.stringValue == "branch"
            || (node.props["spans"]?.arrayValue?.contains(where: { ($0["s"]?.stringValue ?? "").contains("Git") }) == true)
    }

    /// omp's git counts (`*N` unstaged, `+N` staged, `?N` untracked) in the footer's standard foreground color;
    /// tooltip spells them out. Unrecognized text stays plain. Not clickable: clicks fall through to the footer.
    func buildGitStatus(_ text: String, sans: Bool) -> NSView? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let font = TspPalette.bodyFont(sans: sans, size: Self.composerFooterFontSize)
        let row = NSStackView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        var descriptions: [String] = []
        var unknown: [Substring] = []
        for token in trimmed.split(whereSeparator: \.isWhitespace) {
            let label: String
            switch token.first {
            case "*": label = "modified"
            case "+": label = "staged"
            case "?": label = "untracked"
            default: unknown.append(token); continue
            }
            let count = token.dropFirst()
            guard !count.isEmpty, count.allSatisfy(\.isNumber) else {
                unknown.append(token)
                continue
            }
            let tokenLabel = makeLabel(
                NSAttributedString(string: String(token), attributes: [.font: font, .foregroundColor: TspPalette.footerFg]),
                selectable: false,
                wraps: false
            )
            tokenLabel.setContentCompressionResistancePriority(.init(230), for: .horizontal)
            row.addArrangedSubview(tokenLabel)
            descriptions.append("\(count) \(label)")
        }
        if !unknown.isEmpty {
            let label = makeLabel(
                NSAttributedString(string: unknown.joined(separator: " "), attributes: [
                    .font: TspPalette.bodyFont(sans: sans, size: Self.composerFooterFontSize),
                    .foregroundColor: TspPalette.footerFg,
                ]),
                selectable: false,
                wraps: false
            )
            label.setContentCompressionResistancePriority(.init(230), for: .horizontal)
            row.addArrangedSubview(label)
        }
        row.toolTip = descriptions.isEmpty ? nil : descriptions.joined(separator: ", ")
        return row
    }

    func attachActionsIfNeeded(_ view: NSView, node: TspNode, surface: TspSurface) -> NSView {
        guard let actions = node.props["actions"]?.objectValue, !actions.isEmpty else {
            return view
        }
        let rawClickAct = actions["click"]?.stringValue
        let clickAct = (rawClickAct == "status.context") ? nil : rawClickAct
        let dblClickAct = actions["dblclick"]?.stringValue
        let menuRaw = actions["menu"]?.arrayValue ?? actions["hold"]?.arrayValue ?? []

        guard clickAct != nil || dblClickAct != nil || !menuRaw.isEmpty else {
            return view
        }

        let wrapper = TspInteractiveBox()
        wrapper.translatesAutoresizingMaskIntoConstraints = false
        wrapper.onFocusTerminal = { [weak self] in self?.restoreAppropriateFirstResponder() }

        if let clickAct {
            wrapper.onClick = { [weak self, weak wrapper] event in
                self?.performAction(clickAct, node: node, surface: surface, event: event, sourceView: wrapper)
            }
        }
        if let dblClickAct {
            wrapper.onDoubleClick = { [weak self, weak wrapper] event in
                self?.performAction(dblClickAct, node: node, surface: surface, event: event, sourceView: wrapper)
            }
        }
        if !menuRaw.isEmpty {
            wrapper.contextMenuItems = menuRaw.compactMap { entry in
                if let s = entry.stringValue {
                    if s == "-" { return ("", "", true, false) }
                    return (s, s, false, false)
                }
                if let obj = entry.objectValue,
                   let id = obj["id"]?.stringValue,
                   let label = obj["label"]?.stringValue {
                    return (id, label, false, obj["danger"]?.boolValue == true)
                }
                return nil
            }
            wrapper.onMenuAction = { [weak self] actId in
                self?.performAction(actId, node: node, surface: surface, event: nil)
            }
        }

        view.translatesAutoresizingMaskIntoConstraints = false
        wrapper.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor),
            view.topAnchor.constraint(equalTo: wrapper.topAnchor),
            view.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor),
        ])
        return wrapper
    }

    func dismissActiveOptionMenu() {
        if let monitor = optionMenuKeyMonitor {
            NSEvent.removeMonitor(monitor)
            optionMenuKeyMonitor = nil
        }
        activeOptionMenu?.removeFromSuperview()
        activeOptionMenu = nil
        activeOptionMenuAnchorNodeId = nil
        optionMenuBackdrop?.removeFromSuperview()
        optionMenuBackdrop = nil
        let cb = activeOptionMenuDismissCallback
        activeOptionMenuDismissCallback = nil
        cb?()
    }

    func showEffortDropdown(for node: TspNode, surface: TspSurface, anchor: NSView) {
        if activeOptionMenu != nil {
            dismissActiveOptionMenu()
            return
        }
        let state = effortState(of: node, in: surface.document)
        let levels = state.levels.flatMap { $0.isEmpty ? nil : $0 } ?? Self.defaultEffortLevels
        let items = levels.map { level in
            TspOptionMenuPopover.Option(
                id: level,
                label: Self.effortMenuLabel(level),
                detail: nil,
                isCurrent: level == state.level
            )
        }
        let sans = surface.font != "mono"
        let popover = TspOptionMenuPopover(options: items, sans: sans)
        popover.onSelect = { [weak self] chosen in
            self?.dismissActiveOptionMenu()
            self?.session.sendAction(surfaceId: surface.id, nodeId: node.id, rawAction: "thinking.set=\(chosen)")
            self?.restoreAppropriateFirstResponder()
        }

        let backdrop = TspInteractiveBox()
        backdrop.translatesAutoresizingMaskIntoConstraints = false
        backdrop.onClick = { [weak self] _ in
            self?.dismissActiveOptionMenu()
            self?.restoreAppropriateFirstResponder()
        }
        addSubview(backdrop)
        addSubview(popover)

        let anchorRect = convert(anchor.bounds, from: anchor)
        let labelFont = TspPalette.unscaledBodyFont(size: 13, weight: .medium)
        let widestLabel = items.reduce(CGFloat(0)) { acc, opt in
            max(acc, (opt.label as NSString).size(withAttributes: [.font: labelFont]).width)
        }
        let chromeW = TspOptionMenuStyle.containerPad * 2
            + TspOptionMenuStyle.contentLeftPadding
            + TspOptionMenuStyle.contentRightPadding
            + TspOptionMenuStyle.iconSlotWidth
        let maxAllowedW = max(136, min(280, bounds.width - 16))
        let menuW = min(maxAllowedW, max(136, ceil(widestLabel + chromeW)))
        let clampedX = max(8, min(anchorRect.minX, max(8, bounds.width - menuW - 8)))
        // The menu opens upward from the chip: its bottom sits 6pt above the chip's visual top.
        let anchorTopFromBottom = isFlipped ? bounds.height - anchorRect.minY : anchorRect.maxY
        let bottomOffset = max(8, anchorTopFromBottom + 6)
        let topLimit = popover.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 8)
        topLimit.priority = .init(999)

        NSLayoutConstraint.activate([
            backdrop.leadingAnchor.constraint(equalTo: leadingAnchor),
            backdrop.trailingAnchor.constraint(equalTo: trailingAnchor),
            backdrop.topAnchor.constraint(equalTo: topAnchor),
            backdrop.bottomAnchor.constraint(equalTo: bottomAnchor),
            popover.leadingAnchor.constraint(equalTo: leadingAnchor, constant: clampedX),
            popover.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -bottomOffset),
            topLimit,
            popover.widthAnchor.constraint(equalToConstant: menuW),
        ])

        optionMenuBackdrop = backdrop
        activeOptionMenu = popover
        activeOptionMenuAnchorNodeId = node.id
        optionMenuKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak popover] event in
            guard let self, let popover, self.activeOptionMenu === popover else { return event }
            guard event.window === self.window else { return event }
            switch event.keyCode {
            case 0x35: // Esc
                self.dismissActiveOptionMenu()
                self.restoreAppropriateFirstResponder()
                return nil
            case 0x7E: // Up
                popover.moveSelection(delta: -1)
                return nil
            case 0x7D: // Down
                popover.moveSelection(delta: 1)
                return nil
            case 0x24, 0x4C: // Return / Enter
                popover.confirmSelection()
                return nil
            default:
                // Any other key (typing, Alt+P opening the model picker) closes the menu first.
                self.dismissActiveOptionMenu()
                return event
            }
        }
    }

    func markCopyIconChecked(nodeId: String, inside sourceView: NSView?) {
        copiedIconNodeIds.insert(nodeId)
        func findImageView(_ root: NSView?) -> NSImageView? {
            guard let root else { return nil }
            if let iv = root as? NSImageView { return iv }
            for sub in root.subviews {
                if let found = findImageView(sub) { return found }
            }
            return nil
        }
        let imageView = findImageView(sourceView)
        if let imageView {
            let origTint = imageView.contentTintColor
            let origImage = imageView.image
            if let check = NSImage(systemSymbolName: "checkmark", accessibilityDescription: "Copied") {
                imageView.image = imageView.symbolConfiguration.flatMap { check.withSymbolConfiguration($0) } ?? check
            }
            imageView.contentTintColor = TspPalette.success
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self, weak imageView] in
                self?.copiedIconNodeIds.remove(nodeId)
                imageView?.image = origImage
                imageView?.contentTintColor = origTint
            }
        } else {
            // Icon-less copy targets (e.g. omp's MCP auth `Copy URL:` rows) flash their text green,
            // like an auto-copied selection, so the click reads as a copy rather than a failed open.
            flashCopiedText(inside: sourceView)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
                self?.copiedIconNodeIds.remove(nodeId)
            }
        }
    }

    /// Tints every label under `root` with the selection-copy green for a moment, then restores it.
    func flashCopiedText(inside root: NSView?) {
        func labels(_ view: NSView) -> [NSTextField] {
            if let field = view as? NSTextField { return [field] }
            return view.subviews.flatMap(labels)
        }
        guard let root else { return }
        for label in labels(root) {
            // Drop a baked hover underline first so the restored text never keeps it.
            (label as? TspSelectableLabel)?.clearLinkHover()
            let original = label.attributedStringValue
            guard original.length > 0 else { continue }
            let flashed = NSMutableAttributedString(attributedString: original)
            let full = NSRange(location: 0, length: flashed.length)
            flashed.addAttributes([
                .foregroundColor: TspPalette.success,
                .backgroundColor: TspPalette.success.withAlphaComponent(0.28),
            ], range: full)
            label.attributedStringValue = flashed
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak label] in
                // Hover may have re-underlined the flashed text meanwhile; only skip text replaced since.
                guard let label, label.stringValue == original.string else { return }
                (label as? TspSelectableLabel)?.clearLinkHover()
                label.attributedStringValue = original
            }
        }
    }

    func performAction(
        _ actionName: String,
        node: TspNode,
        surface: TspSurface,
        event: NSEvent?,
        sourceView: NSView? = nil
    ) {
        switch actionName {
        case "thinking.cycle":
            if let sourceView {
                showEffortDropdown(for: node, surface: surface, anchor: sourceView)
            } else {
                session.sendAction(surfaceId: surface.id, nodeId: node.id, rawAction: actionName)
            }
        case "toggle":
            let cur = session.effectiveCollapsed(node: node, defaultValue: false)
            session.toggleFold(surfaceId: surface.id, nodeId: node.id, key: node.siblingKey, currentlyCollapsed: cur)
        case "copy":
            let directText = node.props["text"]?.stringValue ?? node.props["href"]?.stringValue ?? ""
            let copyText = !directText.isEmpty
                ? directText
                : (localCopyText(for: actionName, node: node, in: surface.document) ?? "")
            if !copyText.isEmpty {
                copyTextToPasteboard(copyText)
                markCopyIconChecked(nodeId: node.id, inside: sourceView)
            }
            if node.role == "omp.turn.copy" || node.role == "omp.user.tool" {
                let mods = event.map(Self.modifierNames) ?? []
                session.sendAction(surfaceId: surface.id, nodeId: node.id, rawAction: actionName, mods: mods)
            }
        case "copy-message", "copy-answer", "btw-copy":
            if let fallback = localCopyText(for: actionName, node: node, in: surface.document), !fallback.isEmpty {
                copyTextToPasteboard(fallback)
            }
            markCopyIconChecked(nodeId: node.id, inside: sourceView)
            let mods = event.map(Self.modifierNames) ?? []
            session.sendAction(surfaceId: surface.id, nodeId: node.id, rawAction: actionName, mods: mods)
        case "open":
            if let href = node.props["href"]?.stringValue, let url = URL(string: href) {
                NSWorkspace.shared.open(url)
            } else if let path = node.props["path"]?.stringValue {
                NSWorkspace.shared.open(URL(fileURLWithPath: path))
            }
        case "select":
            session.sendSelect(surfaceId: surface.id, nodeId: node.id, item: node.props["value"] ?? .string(node.id))
        case "activate":
            session.sendActivate(surfaceId: surface.id, nodeId: node.id, item: node.props["value"] ?? .string(node.id))
        default:
            let isCopyNode = node.role == "omp.turn.copy"
                || node.props["icon"]?.stringValue == "copy"
                || node.props["name"]?.stringValue == "copy"
                || actionName.contains("copy")
            if isCopyNode,
               let fallback = localCopyText(for: actionName, node: node, in: surface.document),
               !fallback.isEmpty {
                copyTextToPasteboard(fallback)
                markCopyIconChecked(nodeId: node.id, inside: sourceView)
            }
            let mods = event.map(Self.modifierNames) ?? []
            session.sendAction(surfaceId: surface.id, nodeId: node.id, rawAction: actionName, mods: mods)
        }
    }
    /// Extracts the full markdown text for `copy-answer`, `copy-message`, `btw-copy`, or `copy`
    /// directly from the TSP document so the clipboard is populated synchronously on click.
    func localCopyText(for actionName: String, node: TspNode, in doc: TspDocument) -> String? {
        TspTextFormatter.copyMarkdown(forAction: actionName, node: node, in: doc)
    }

    static func modifierNames(_ event: NSEvent) -> [String] {
        var mods: [String] = []
        let flags = event.modifierFlags
        if flags.contains(.shift) { mods.append("shift") }
        if flags.contains(.control) { mods.append("ctrl") }
        if flags.contains(.option) { mods.append("alt") }
        if flags.contains(.command) { mods.append("meta") }
        return mods
    }

    func makeLabel(
        _ attributed: NSAttributedString,
        selectable: Bool = true,
        wraps: Bool = true
    ) -> NSTextField {
        let field = TspSelectableLabel(labelWithAttributedString: attributed)
        field.translatesAutoresizingMaskIntoConstraints = false
        // The cell positions single-line text by its own font (system 13pt by default), so a
        // smaller mono run would draw below its box's center; match the text's leading font.
        if attributed.length > 0, let font = attributed.attribute(.font, at: 0, effectiveRange: nil) as? NSFont {
            field.font = font
            field.attributedStringValue = attributed // the font setter restyles every run
        }
        field.isSelectable = selectable
        field.allowsEditingTextAttributes = true
        field.drawsBackground = false
        field.isBordered = false
        field.lineBreakMode = wraps ? .byWordWrapping : .byTruncatingTail
        field.maximumNumberOfLines = wraps ? 0 : 1
        if !wraps {
            // Labels default to wrapping cells: a squeezed single-line label would break at a word and
            // clip the rest instead of ending in `…`. Also stamp `.byTruncatingTail` onto the
            // attributed string's paragraph style so AppKit never falls back to mid-glyph clipping.
            if attributed.length > 0 {
                let styled = NSMutableAttributedString(attributedString: attributed)
                let full = NSRange(location: 0, length: styled.length)
                let existing = (styled.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
                let para = (existing?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
                if para.lineBreakMode != .byTruncatingHead && para.lineBreakMode != .byTruncatingMiddle {
                    para.lineBreakMode = .byTruncatingTail
                }
                styled.addAttribute(.paragraphStyle, value: para, range: full)
                field.attributedStringValue = styled
            }
            field.usesSingleLineMode = true
            field.cell?.isScrollable = false
            field.cell?.wraps = false
            field.cell?.truncatesLastVisibleLine = true
            field.lineBreakMode = .byTruncatingTail // `wraps = false` resets it to clipping
        }
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.setContentHuggingPriority(.required, for: .vertical)
        return field
    }
}

// MARK: - Streaming Markdown (`md` with `stream: true`, `pace` feature)

private nonisolated(unsafe) var tspMarkdownStreamStateKey: UInt8 = 0

/// Per-surface-view streaming bookkeeping: live streaming views by node id (weak, so a view goes
/// away with its tree) and the document version of the first markdown pass on the current surface.
final class TspMarkdownStreamState {
    let views = NSMapTable<NSString, TspStreamingMarkdownView>.strongToWeakObjects()
    private var firstPassKey: String?
    private var firstPassVersion: UInt64 = 0

    /// Records the first pass over `surfaceKey`, so streams arriving in later passes are paced
    /// while those present on first mount show whole.
    func noteMarkdownPass(surfaceKey: String?, version: UInt64) {
        guard let surfaceKey, surfaceKey != firstPassKey else { return }
        firstPassKey = surfaceKey
        firstPassVersion = version
    }

    /// Whether this pass (at document `version`) comes after the surface's first rendered pass.
    func isLaterPass(surfaceKey: String?, version: UInt64) -> Bool {
        surfaceKey != nil && surfaceKey == firstPassKey && version != firstPassVersion
    }
}

extension TspSurfaceView {
    var markdownStreamState: TspMarkdownStreamState {
        if let state = objc_getAssociatedObject(self, &tspMarkdownStreamStateKey) as? TspMarkdownStreamState {
            return state
        }
        let state = TspMarkdownStreamState()
        objc_setAssociatedObject(self, &tspMarkdownStreamStateKey, state, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return state
    }

    var activeSurfaceStreamKey: String? {
        session.activeSurface.map { "\($0.id)#\($0.incarnation)" }
    }

    var activeDocumentVersion: UInt64 {
        session.activeSurface?.document.versionClock ?? 0
    }

    /// The streaming view for `node`, kept across transcript rebuilds so its reveal continues
    /// instead of restarting; it re-renders only its trailing block per reveal step.
    func streamingMarkdownView(for node: TspNode, source: String, sans: Bool, thinking: Bool = false) -> NSView {
        let state = markdownStreamState
        let key = node.id as NSString
        if let existing = state.views.object(forKey: key) {
            existing.update(source: source, sans: sans, thinking: thinking)
            return existing
        }
        let revealAll = !state.isLaterPass(surfaceKey: activeSurfaceStreamKey, version: activeDocumentVersion)
            || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let view = TspStreamingMarkdownView(owner: self, source: source, sans: sans, thinking: thinking, revealAll: revealAll)
        state.views.setObject(view, forKey: key)
        return view
    }

    /// Applies a reveal step, keeping an inline transcript pinned to its bottom if it was there.
    func applyStreamingReveal(_ change: () -> Void) {
        let follow = session.activeSurface?.drawsInline == true && mainFollowsBottom
        change()
        guard follow else { return }
        layoutSubtreeIfNeeded()
        scrollMainToBottom()
    }
}

/// Typing cadence: 30 Hz steps of `max(3, 1/8 of the backlog)` graphemes, with link
/// destinations and GFM table rows revealed atomically so raw syntax never flashes.
struct TspMarkdownTyping {
    static let stepMs = 1000.0 / 30.0
    static let minStep = 3.0
    static let catchUp = 1.0 / 8.0

    /// UTF-8 length of the revealed prefix.
    private(set) var shown: Int
    private var carry = 0.0
    private var lastAt: Double?

    init(shown: Int) {
        self.shown = shown
    }

    func isCaughtUp(_ source: String) -> Bool {
        shown >= source.utf8.count
    }

    func revealed(_ source: String) -> Substring {
        let utf8 = source.utf8
        return source[..<utf8.index(utf8.startIndex, offsetBy: min(shown, utf8.count))]
    }

    mutating func revealAll(_ source: String) {
        shown = source.utf8.count
        carry = 0
        lastAt = nil
    }

    /// Keeps the revealed prefix across an append; a rewrite clamps it to the common prefix.
    mutating func sourceChanged(from old: String, to new: String) {
        let oldBytes = old.utf8.prefix(shown)
        if new.utf8.starts(with: oldBytes) { return }
        var common = 0
        for (a, b) in zip(oldBytes, new.utf8) {
            guard a == b else { break }
            common += 1
        }
        // Back off to a scalar boundary.
        let bytes = Array(new.utf8.prefix(common + 1))
        while common > 0, common < bytes.count, bytes[common] & 0xC0 == 0x80 { common -= 1 }
        shown = common
    }

    /// Advances the reveal for time `nowMs`; returns whether more text became visible.
    mutating func step(_ source: String, nowMs: Double) -> Bool {
        let utf8 = source.utf8
        guard shown < utf8.count else {
            lastAt = nil
            carry = 0
            return false
        }
        let start = utf8.index(utf8.startIndex, offsetBy: shown)
        let backlog = source[start...].count
        if lastAt == nil {
            // After a lull the first step renders immediately.
            lastAt = nowMs - Self.stepMs
            carry = 0
        }
        let elapsed = nowMs - (lastAt ?? nowMs)
        guard elapsed + 1 >= Self.stepMs else { return false }
        let steps = elapsed / Self.stepMs
        let caught = Double(backlog) * (1 - pow(1 - Self.catchUp, steps))
        let owed = max(Self.minStep * steps, caught) + carry
        let n = min(Int(floor(owed + 1e-9)), backlog)
        carry = n == backlog ? 0 : owed - Double(n)
        lastAt = nowMs
        guard n > 0 else { return false }
        let cut = Self.settle(source, source.index(start, offsetBy: n))
        shown = utf8.distance(from: utf8.startIndex, to: cut)
        return true
    }

    /// Moves `cut` past a link destination or table row it lands in, once that has fully arrived.
    static func settle(_ source: String, _ cut: String.Index) -> String.Index {
        var cut = cut
        for _ in 0..<8 {
            let next = settleOnce(source, cut)
            if next == cut { break }
            cut = next
        }
        return cut
    }

    private static func isDelimiterRow(_ line: Substring) -> Bool {
        line.contains("|") && line.contains("-") && line.allSatisfy { "|:- \t".contains($0) }
    }

    private static func settleOnce(_ s: String, _ cut: String.Index) -> String.Index {
        guard cut < s.endIndex else { return cut }
        let lineStart = s[..<cut].lastIndex(of: "\n").map { s.index(after: $0) } ?? s.startIndex
        let lineEnd = s[cut...].firstIndex(of: "\n")
        let line = s[lineStart..<(lineEnd ?? s.endIndex)]
        // GFM table row: whole rows only (a header jumps with its delimiter row).
        if line.drop(while: { $0 == " " }).hasPrefix("|"), let lineEnd {
            let nextStart = s.index(after: lineEnd)
            if !isDelimiterRow(line), let nextEnd = s[nextStart...].firstIndex(of: "\n"),
               isDelimiterRow(s[nextStart..<nextEnd]) {
                return s.index(after: nextEnd)
            }
            return nextStart
        }
        let rest = s[cut..<(lineEnd ?? s.endIndex)]
        // Link / image destination: `[label](dest)` with the closing `)` already arrived.
        if let open = s[lineStart..<cut].range(of: "](", options: .backwards) {
            let dest = s[open.upperBound..<cut]
            if !dest.contains(")"), !dest.contains(where: \.isWhitespace),
               let close = rest.firstIndex(of: ")"), !rest[..<close].contains(where: \.isWhitespace) {
                return s.index(after: close)
            }
        }
        if s[cut] == "(", cut > lineStart, s[s.index(before: cut)] == "]",
           let close = rest.firstIndex(of: ")"), !rest[..<close].contains(where: \.isWhitespace) {
            return s.index(after: close)
        }
        return cut
    }
}

/// Live `md` reply: reveals appended text at a steady cadence, re-rendering only blocks whose source
/// changed (normally just the trailing paragraph), dims the provisional tail and shows a pulsing
/// caret after the last glyph.
final class TspStreamingMarkdownView: NSView {
    override var isFlipped: Bool { true }

    private weak var owner: TspSurfaceView?
    private(set) var source: String
    private var sans: Bool
    private var thinking: Bool
    private(set) var typing: TspMarkdownTyping
    private let stack: NSStackView
    private var blocks: [(key: String, item: TspSurfaceView.MarkdownBlockItem)] = []
    private let emptyCaret = TspStreamCaret()
    private var timer: Timer?
    private(set) var displayedText = ""
    private var hasRendered = false
    /// The `md` node's marks, folder and ids, captured from the pass that made or updated it
    /// (reveal ticks render outside it).
    private var markdownContext = TspTextFormatter.markdownContext

    init(owner: TspSurfaceView, source: String, sans: Bool, thinking: Bool = false, revealAll: Bool) {
        self.owner = owner
        self.source = source
        self.sans = sans
        self.thinking = thinking
        typing = TspMarkdownTyping(shown: revealAll ? source.utf8.count : 0)
        stack = owner.makeMarkdownStack()
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setContentCompressionResistancePriority(.init(1), for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)
        addSubview(stack)
        addSubview(emptyCaret)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            heightAnchor.constraint(greaterThanOrEqualToConstant: 18),
        ])
        renderRevealed()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func update(source newSource: String, sans newSans: Bool, thinking newThinking: Bool = false) {
        markdownContext = TspTextFormatter.markdownContext
        if newSans != sans || newThinking != thinking {
            sans = newSans
            thinking = newThinking
            hasRendered = false
        }
        if newSource != source {
            typing.sourceChanged(from: source, to: newSource)
            source = newSource
        }
        renderRevealed()
        scheduleIfNeeded()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            stopTimer()
        } else {
            scheduleIfNeeded()
        }
    }

    override func layout() {
        super.layout()
        emptyCaret.frame = NSRect(x: 2, y: 2, width: 2, height: 15)
    }

    private func scheduleIfNeeded() {
        guard timer == nil, window != nil, !typing.isCaughtUp(source) else { return }
        let timer = Timer(timeInterval: TspMarkdownTyping.stepMs / 1000, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func tick() {
        guard let owner else {
            stopTimer()
            return
        }
        if owner.isViewOccluded || owner.isHiddenOrHasHiddenAncestor
            || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            typing.revealAll(source)
        } else {
            _ = typing.step(source, nowMs: ProcessInfo.processInfo.systemUptime * 1000)
        }
        let revealed = typing.revealed(source).trimmingCharacters(in: .whitespacesAndNewlines)
        if revealed != displayedText {
            owner.applyStreamingReveal { renderRevealed() }
        }
        if typing.isCaughtUp(source) { stopTimer() }
    }

    private static func key(_ block: TspTextFormatter.MarkdownBlock) -> String {
        switch block {
        case let .prose(text, _): return "p\u{1}" + text
        case let .blockquote(text, indent): return "q\(indent)\u{1}" + text
        case let .code(lang, text, indent): return "c\(lang ?? "")\u{2}\(indent)\u{1}" + text
        case let .table(headers, _, rows, indent):
            return "t\(indent)\u{1}" + headers.joined(separator: "\u{2}") + "\u{1}"
                + rows.map { $0.joined(separator: "\u{2}") }.joined(separator: "\u{3}")
        case .rule: return "r"
        case let .callout(kind, title, body, indent): return "a\(kind)\(indent)\u{2}\(title)\u{1}" + body
        case let .directive(directive, indent): return "d\(indent)\u{1}" + String(describing: directive)
        case let .footnotes(items, indent):
            return "f\(indent)\u{1}" + items.map { $0.label + "\u{2}" + $0.text }.joined(separator: "\u{3}")
        }
    }

    /// Renders the revealed prefix, rebuilding only from the first block whose source changed.
    private func renderRevealed() {
        guard let owner else { return }
        let text = typing.revealed(source).trimmingCharacters(in: .whitespacesAndNewlines)
        guard text != displayedText || !hasRendered else { return }
        displayedText = text
        var parsed = TspTextFormatter.splitStreamingProse(TspTextFormatter.parseMarkdownBlocks(text))
        // An unclosed diagram fence stays plain code until it closes (no half-drawn diagrams).
        if case let .code(lang, codeText, indent)? = parsed.last,
           text.split(separator: "\n", omittingEmptySubsequences: false)
               .filter({ $0.trimmingCharacters(in: .whitespaces).hasPrefix("```") }).count % 2 == 1,
           TspMermaidRenderer.isMermaid(lang: lang, text: codeText) || TspSvgRenderer.isSvg(lang: lang, text: codeText) {
            parsed[parsed.count - 1] = .code(lang: "text", text: codeText, indent: indent)
        }
        let keys = parsed.map(Self.key)
        var keep = hasRendered ? 0 : -1
        if hasRendered {
            while keep < min(keys.count, blocks.count), blocks[keep].key == keys[keep] { keep += 1 }
        }
        keep = max(0, keep)
        for stale in blocks[keep...] {
            stack.removeArrangedSubview(stale.item.view)
            stale.item.view.removeFromSuperview()
        }
        blocks.removeSubrange(keep...)
        for index in keep..<parsed.count {
            var item = TspTextFormatter.withMarkdownContext(markdownContext) {
                owner.buildMarkdownBlock(parsed[index], sans: sans)
            }
            if thinking {
                owner.restyleThinking(item.view)
            }
            if item.isProse, let label = item.view as? NSTextField {
                item = TspSurfaceView.MarkdownBlockItem(
                    view: TspCaretHostView(label: label),
                    headingLevel: item.headingLevel,
                    isBoxed: item.isBoxed,
                    endsWithHeadingLevel: item.endsWithHeadingLevel,
                    isProse: true
                )
            }
            owner.appendMarkdownBlock(item, to: stack, after: blocks.last?.item)
            blocks.append((keys[index], item))
        }
        hasRendered = true
        for (index, block) in blocks.enumerated() {
            let isLast = index == blocks.count - 1
            block.item.view.alphaValue = isLast ? 0.86 : 1
            (block.item.view as? TspCaretHostView)?.showsCaret = isLast
        }
        emptyCaret.isHidden = !blocks.isEmpty
    }
}

/// The 2pt pulsing streaming caret (`sf-pulse`: opacity 1 → 0.45 over 1.2 s).
final class TspStreamCaret: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = TspPalette.accent.cgColor
        layer?.cornerRadius = 1
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, layer?.animation(forKey: "pulse") == nil else { return }
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 1
        pulse.toValue = 0.45
        pulse.duration = 0.6
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer?.add(pulse, forKey: "pulse")
    }
}

/// Hosts a streamed prose label and places the caret after its last glyph once laid out.
final class TspCaretHostView: NSView {
    override var isFlipped: Bool { true }
    let label: NSTextField
    let caret = TspStreamCaret()
    var showsCaret = false {
        didSet {
            caret.isHidden = !showsCaret
            if showsCaret { needsLayout = true }
        }
    }

    private static let storage = NSTextStorage()
    private static let container: NSTextContainer = {
        let tc = NSTextContainer(containerSize: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        tc.lineFragmentPadding = 2
        return tc
    }()
    private static let layoutManager: NSLayoutManager = {
        let lm = NSLayoutManager()
        lm.addTextContainer(container)
        storage.addLayoutManager(lm)
        return lm
    }()

    init(label: NSTextField) {
        self.label = label
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setContentCompressionResistancePriority(.init(1), for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)
        addSubview(label)
        caret.isHidden = true
        addSubview(caret)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor),
            label.trailingAnchor.constraint(equalTo: trailingAnchor),
            label.topAnchor.constraint(equalTo: topAnchor),
            label.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func layout() {
        super.layout()
        guard showsCaret else { return }
        label.layoutSubtreeIfNeeded()
        let attr = label.attributedStringValue
        let width = label.bounds.width
        guard attr.length > 0, width > 0 else {
            caret.frame = NSRect(x: 2, y: 2, width: 2, height: 15)
            return
        }
        let lm = Self.layoutManager
        Self.container.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        Self.storage.setAttributedString(attr)
        let glyphs = lm.numberOfGlyphs
        guard glyphs > 0 else { return }
        let last = glyphs - 1
        let line = lm.lineFragmentRect(forGlyphAt: last, effectiveRange: nil)
        let glyphRect = lm.boundingRect(forGlyphRange: NSRange(location: last, length: 1), in: Self.container)
        let font = attr.attribute(.font, at: attr.length - 1, effectiveRange: nil) as? NSFont
            ?? TspPalette.bodyFont()
        let height = round(font.pointSize * 1.15)
        let baseline = line.minY + lm.location(forGlyphAt: last).y
        let top = baseline - font.ascender + (font.ascender - font.descender - height) / 2
        let rect = NSRect(x: glyphRect.maxX + 2, y: top, width: 2, height: height)
        caret.frame = label.isFlipped
            ? label.convert(rect, to: self)
            : label.convert(NSRect(x: rect.minX, y: label.bounds.height - rect.maxY, width: 2, height: height), to: self)
    }
}

// MARK: - Flat Hairline Data Grid (`table` kind and markdown tables)

/// Scroll view for a table wider than its pane: pans on horizontal wheel gestures, passes vertical
/// ones to the transcript, and shows its scroller while hovered (`isPointerInside`) or panning.
final class TspHorizontalScrollView: NSScrollView {
    private var latch = TspScrollAxisLatch()
    private var isPanning = false
    private var panningTimer: Timer?

    /// Set by `TspSurfaceView`'s shared pointer tracking.
    var isPointerInside = false {
        didSet { if oldValue != isPointerInside { updateScroller() } }
    }

    /// The pointer is over the visible part of the table right now.
    var containsPointer: Bool {
        guard let window else { return false }
        return visibleRect.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil))
    }

    /// Legacy style keeps `TspTableScroller` in a reserved strip, fully drawn by it (overlay
    /// scrollers fade on their own and only appear once scrolling starts).
    override var scrollerStyle: NSScroller.Style {
        get { .legacy }
        set { super.scrollerStyle = .legacy }
    }

    override func scrollWheel(with event: NSEvent) {
        let maxX = max(0, (documentView?.frame.width ?? 0) - contentView.bounds.width)
        let route = latch.route(event, canPan: maxX > 0.5)
        if let dx = route.panX { pan(by: dx, maxX: maxX) }
        if route.forward { nextResponder?.scrollWheel(with: event) }
    }

    private func pan(by dx: CGFloat, maxX: CGFloat) {
        let clip = contentView
        let x = min(max(0, clip.bounds.origin.x - dx), maxX)
        if x != clip.bounds.origin.x {
            clip.scroll(to: NSPoint(x: x, y: clip.bounds.origin.y))
            reflectScrolledClipView(clip)
        }
        isPanning = true
        updateScroller()
        panningTimer?.invalidate()
        panningTimer = Timer.scheduledTimer(withTimeInterval: 0.9, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.isPanning = false
                self?.updateScroller()
            }
        }
    }

    private func updateScroller() {
        (horizontalScroller as? TspTableScroller)?.isRevealed = isPointerInside || isPanning
    }
}

/// Track-less pill knob, drawn only while revealed; still draggable like any scroller.
final class TspTableScroller: NSScroller {
    static let thickness: CGFloat = 9

    var isRevealed = false {
        didSet { if oldValue != isRevealed { needsDisplay = true } }
    }

    override class func scrollerWidth(for controlSize: NSControl.ControlSize, scrollerStyle: NSScroller.Style) -> CGFloat {
        thickness
    }

    override var isOpaque: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        guard isRevealed, knobProportion < 1 else { return }
        let track = bounds.insetBy(dx: 2, dy: 2)
        let width = max(24, track.width * knobProportion)
        let knob = NSRect(
            x: track.minX + (track.width - width) * doubleValue,
            y: track.minY,
            width: width,
            height: track.height
        )
        TspPalette.muted.withAlphaComponent(0.6).setFill()
        NSBezierPath(roundedRect: knob, xRadius: knob.height / 2, yRadius: knob.height / 2).fill()
    }
}

/// One axis per wheel gesture: a trackpad gesture (and its momentum) keeps the axis its first
/// `decisionDistance` points of travel lean to, so a noisy or slightly diagonal start neither
/// misroutes a sideways swipe nor splits a gesture between a nested pane and the transcript,
/// which would drop the transcript's momentum mid-gesture.
struct TspScrollAxisLatch {
    /// One wheel event's handling: pan the nested pane by `panX` and/or pass it on to the transcript.
    struct Route {
        var panX: CGFloat?
        var forward: Bool

        static let vertical = Route(panX: nil, forward: true)
    }

    private enum State: Equatable {
        case idle
        case deciding(dx: CGFloat, dy: CGFloat)
        case horizontal
        case vertical
        /// A horizontal gesture lifted; its momentum (if any) follows.
        case endedHorizontal
    }

    /// Points of trackpad travel before a gesture picks its axis; until then events go to the transcript.
    static let decisionDistance: CGFloat = 4
    /// Points per line of a discrete mouse-wheel tick.
    static let lineStep: CGFloat = 12

    private var state = State.idle
    /// The transcript got this gesture's `began`, so it also gets its end.
    private var forwardedBegin = false

    mutating func route(_ event: NSEvent, canPan: Bool) -> Route {
        let dx = event.scrollingDeltaX
        let dy = event.scrollingDeltaY
        let momentum = event.momentumPhase
        if !momentum.isEmpty {
            // Only momentum that starts right after this view's own horizontal gesture pans it;
            // momentum of a gesture begun elsewhere passes through.
            if momentum.contains(.began) { state = state == .endedHorizontal ? .horizontal : .idle }
            let horizontal = state == .horizontal
            if momentum.contains(.ended) || momentum.contains(.cancelled) { state = .idle }
            return horizontal ? Route(panX: dx, forward: false) : .vertical
        }
        let phase = event.phase
        if phase.isEmpty {
            // Discrete mouse-wheel tick (Shift turns it horizontal), decided on its own.
            state = .idle
            guard canPan, abs(dx) > abs(dy) else { return .vertical }
            return Route(panX: dx * (event.hasPreciseScrollingDeltas ? 1 : Self.lineStep), forward: false)
        }
        if phase.contains(.mayBegin) {
            state = .idle
            return .vertical
        }
        if phase.contains(.began) {
            state = canPan ? .deciding(dx: 0, dy: 0) : .vertical
            forwardedBegin = false
        }
        var route = Route.vertical
        switch state {
        case let .deciding(ax, ay):
            let x = ax + dx
            let y = ay + dy
            if hypot(x, y) < Self.decisionDistance {
                state = .deciding(dx: x, dy: y)
            } else if abs(x) > abs(y) {
                state = .horizontal
                route = Route(panX: x, forward: false)
            } else {
                state = .vertical
            }
        case .horizontal:
            route = Route(panX: dx, forward: false)
        case .idle, .vertical, .endedHorizontal:
            break
        }
        if phase.contains(.began), route.forward { forwardedBegin = true }
        if phase.contains(.ended) || phase.contains(.cancelled) {
            if state == .horizontal {
                state = .endedHorizontal
                // Close the transcript's gesture opened while the axis was undecided.
                route.forward = forwardedBegin
            } else {
                state = .idle
            }
            forwardedBegin = false
        }
        return route
    }
}

/// Flat table (no box, no vertical rules): header hairline, hairlines between rows, laid out by
/// frame for the current width. `.prose` (markdown) wraps cells, shrinking the widest columns to a
/// floor and then scrolling horizontally; `.data` (`table` kind) keeps cells on one line, hides
/// lowest-priority columns when narrow and shares spare width among `grow` columns.
final class TspGridTableView: NSView {
    enum Mode { case prose, data }

    struct Column {
        var header: NSAttributedString?
        var alignment: NSTextAlignment = .left
        var lineBreak: NSLineBreakMode = .byTruncatingTail
        var priority: Double = 0
        var grow: Double = 0
    }

    override var isFlipped: Bool { true }

    let mode: Mode
    private let columns: [Column]
    private let hasHeader: Bool
    private let floorEm: CGFloat
    private let scroll = TspHorizontalScrollView()
    private let content = FlippedView()
    private var headerLabels: [NSTextField?] = []
    private var cellLabels: [[NSTextField]] = []
    private var rules: [NSView] = []
    private var natural: [CGFloat] = []
    private var laidOutWidth: CGFloat = -1
    private var contentHeight: CGFloat = 0
    /// Indices of the columns shown at the current width, and their widths (tests read these).
    private(set) var visibleColumns: [Int] = []
    private(set) var columnWidths: [CGFloat] = []
    private(set) var contentWidth: CGFloat = 0

    private var gap: CGFloat { mode == .prose ? 12 : 10 }
    private var verticalPad: CGFloat { mode == .prose ? 4 : 2.5 }

    init(mode: Mode, columns: [Column], rows: [[NSAttributedString]], floorEm: CGFloat) {
        self.mode = mode
        self.columns = columns
        self.floorEm = floorEm
        hasHeader = columns.contains { ($0.header?.length ?? 0) > 0 }
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setContentCompressionResistancePriority(.init(1), for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)

        scroll.identifier = NSUserInterfaceItemIdentifier(ViewLayoutAudit.horizontalScrollExemptIdentifier)
        scroll.drawsBackground = false
        scroll.contentView.drawsBackground = false
        scroll.horizontalScroller = TspTableScroller()
        scroll.hasHorizontalScroller = false
        scroll.hasVerticalScroller = false
        scroll.autohidesScrollers = false
        scroll.verticalScrollElasticity = .none
        scroll.horizontalScrollElasticity = .none
        scroll.documentView = content
        addSubview(scroll)

        func makeCell(_ text: NSAttributedString, column: Column) -> NSTextField {
            let attr = NSMutableAttributedString(attributedString: text)
            let full = NSRange(location: 0, length: attr.length)
            attr.enumerateAttribute(.paragraphStyle, in: full) { value, range, _ in
                let style = ((value as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
                style.alignment = column.alignment
                if mode == .data { style.lineBreakMode = column.lineBreak }
                attr.addAttribute(.paragraphStyle, value: style, range: range)
            }
            if attr.length > 0, attr.attribute(.paragraphStyle, at: 0, effectiveRange: nil) == nil {
                let style = NSMutableParagraphStyle()
                style.alignment = column.alignment
                if mode == .data { style.lineBreakMode = column.lineBreak }
                attr.addAttribute(.paragraphStyle, value: style, range: full)
            }
            let label = TspSelectableLabel(labelWithAttributedString: attr)
            label.isSelectable = true
            label.allowsEditingTextAttributes = true
            label.drawsBackground = false
            label.isBordered = false
            label.alignment = column.alignment
            if mode == .prose {
                label.lineBreakMode = .byWordWrapping
                label.maximumNumberOfLines = 0
            } else {
                label.usesSingleLineMode = true
                label.cell?.wraps = false
                label.cell?.truncatesLastVisibleLine = true
                label.maximumNumberOfLines = 1
                label.lineBreakMode = mode == .data ? column.lineBreak : .byTruncatingTail
            }
            content.addSubview(label)
            return label
        }

        func singleLineWidth(_ label: NSTextField, fallback: NSAttributedString?) -> CGFloat {
            let cellWidth = label.cell?.cellSize(
                forBounds: NSRect(x: 0, y: 0, width: 100_000, height: 100_000)
            ).width
            let measured = cellWidth ?? ((fallback?.size().width ?? 0) + 4)
            return ceil(measured) + 1
        }

        natural = Array(repeating: 0, count: columns.count)
        headerLabels = columns.enumerated().map { c, column in
            guard hasHeader else { return nil }
            let label = makeCell(column.header ?? NSAttributedString(), column: column)
            natural[c] = max(natural[c], singleLineWidth(label, fallback: column.header))
            return label
        }
        cellLabels = rows.map { row in
            columns.indices.map { c in
                let text = c < row.count ? row[c] : NSAttributedString()
                let label = makeCell(text, column: columns[c])
                natural[c] = max(natural[c], singleLineWidth(label, fallback: text))
                return label
            }
        }
        let ruleCount = rows.isEmpty ? 0 : (hasHeader ? rows.count : rows.count - 1)
        rules = (0..<ruleCount).map { index in
            let rule = NSView()
            rule.wantsLayer = true
            let isHeaderRule = hasHeader && index == 0
            rule.layer?.backgroundColor = (isHeaderRule ? TspPalette.border : TspPalette.borderMuted).cgColor
            content.addSubview(rule)
            return rule
        }
        relayout(width: 640)
        laidOutWidth = -1
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// Width that shows every column (`grow` columns at their floor) so
    /// content-sized overlays grow to fit the table; narrow panes still win (low compression resistance).
    override var intrinsicContentSize: NSSize {
        let floor = mode == .data ? Self.dataFloor : floorEm
        let needed = zip(natural, columns).reduce(CGFloat(0)) { sum, pair in
            sum + (pair.1.grow > 0 || mode == .prose ? min(pair.0, floor) : pair.0)
        }
        let width = needed + gap * CGFloat(max(0, natural.count - 1))
        return NSSize(width: ceil(width), height: contentHeight)
    }

    /// 24 cells of the body font: the narrowest a `grow` column gets before columns hide.
    private static let dataFloor: CGFloat = 24 * ("0" as NSString).size(withAttributes: [
        .font: TspPalette.bodyFont(size: 12.5),
    ]).width

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if abs(newSize.width - laidOutWidth) > 0.5 { needsLayout = true }
    }

    override func layout() {
        super.layout()
        scroll.frame = bounds
        let width = bounds.width
        guard width > 0, abs(width - laidOutWidth) > 0.5 else { return }
        relayout(width: width)
    }

    /// Column fit for `available` points: the visible column indices and their content widths.
    static func fitColumns(
        mode: Mode,
        natural: [CGFloat],
        priority: [Double],
        grow: [Double],
        available: CGFloat,
        gap: CGFloat,
        floor: CGFloat
    ) -> (visible: [Int], widths: [CGFloat]) {
        let count = natural.count
        guard count > 0 else { return ([], []) }
        switch mode {
        case .prose:
            let avail = available - gap * CGFloat(count - 1)
            if natural.reduce(0, +) <= avail { return (Array(0..<count), natural) }
            let floors = natural.map { min($0, floor) }
            if floors.reduce(0, +) >= avail { return (Array(0..<count), floors) }
            // Water-fill: the widest columns shrink to a common width first.
            var lo: CGFloat = 0
            var hi = natural.max() ?? 0
            for _ in 0..<40 {
                let mid = (lo + hi) / 2
                let total = zip(natural, floors).reduce(CGFloat(0)) { $0 + max($1.1, min($1.0, mid)) }
                if total > avail { hi = mid } else { lo = mid }
            }
            return (Array(0..<count), zip(natural, floors).map { max($0.1, min($0.0, lo)) })
        case .data:
            let need = natural.indices.map { grow[$0] > 0 ? min(natural[$0], floor) : natural[$0] }
            var visible = Array(0..<count)
            func required() -> CGFloat {
                visible.reduce(0) { $0 + need[$1] } + gap * CGFloat(visible.count - 1)
            }
            while visible.count > 1, required() > available {
                // Lowest priority hides first; ties hide the rightmost column.
                let victim = visible.min { a, b in
                    priority[a] != priority[b] ? priority[a] < priority[b] : a > b
                }!
                visible.removeAll { $0 == victim }
            }
            let avail = available - gap * CGFloat(visible.count - 1)
            var widths = visible.map { natural[$0] }
            let spare = avail - widths.reduce(0, +)
            let growSum = visible.reduce(0) { $0 + grow[$1] }
            if spare > 0, growSum > 0 {
                for (i, col) in visible.enumerated() { widths[i] += spare * CGFloat(grow[col] / growSum) }
            } else if spare < 0 {
                var overflow = -spare
                let room = visible.map { grow[$0] > 0 ? max(0, natural[$0] - floor) : 0 }
                let roomSum = room.reduce(0, +)
                if roomSum > 0 {
                    let take = min(overflow, roomSum)
                    for i in widths.indices { widths[i] -= take * room[i] / roomSum }
                    overflow -= take
                }
                let total = widths.reduce(0, +)
                if overflow > 0, total > 0 {
                    for i in widths.indices { widths[i] -= overflow * widths[i] / total }
                }
            }
            return (visible, widths)
        }
    }

    private func labelHeight(_ label: NSTextField, width: CGFloat) -> CGFloat {
        let size = label.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: max(1, width), height: 100_000))
        return ceil(size?.height ?? 16) + (mode == .prose ? 2 : 0)
    }

    private func relayout(width: CGFloat) {
        laidOutWidth = width
        let floor = mode == .prose ? min(floorEm, width * 0.45) : Self.dataFloor
        let fit = Self.fitColumns(
            mode: mode,
            natural: natural,
            priority: columns.map(\.priority),
            grow: columns.map(\.grow),
            available: width,
            gap: gap,
            floor: floor
        )
        visibleColumns = fit.visible
        columnWidths = fit.widths
        var xs: [Int: (x: CGFloat, w: CGFloat)] = [:]
        var x: CGFloat = 0
        for (i, col) in fit.visible.enumerated() {
            xs[col] = (x, fit.widths[i])
            x += fit.widths[i] + gap
        }
        let totalWidth = max(0, x - gap)
        contentWidth = totalWidth

        func place(_ labels: [NSTextField?], y: CGFloat) -> CGFloat {
            var rowHeight: CGFloat = 0
            var heights: [CGFloat] = Array(repeating: 0, count: labels.count)
            for (c, label) in labels.enumerated() {
                guard let label else { continue }
                guard let slot = xs[c] else {
                    label.isHidden = true
                    continue
                }
                label.isHidden = false
                heights[c] = labelHeight(label, width: slot.w)
                rowHeight = max(rowHeight, heights[c])
            }
            let fullHeight = rowHeight + 2 * verticalPad
            for (c, label) in labels.enumerated() {
                guard let label, let slot = xs[c] else { continue }
                let top = mode == .prose ? y + verticalPad : y + (fullHeight - heights[c]) / 2
                label.frame = NSRect(x: slot.x, y: top, width: slot.w, height: heights[c])
            }
            return fullHeight
        }

        var y: CGFloat = 0
        var ruleIndex = 0
        func addRule() {
            guard ruleIndex < rules.count else { return }
            rules[ruleIndex].frame = NSRect(x: 0, y: y, width: totalWidth, height: 1)
            ruleIndex += 1
            y += 1
        }
        if hasHeader {
            y += max(mode == .data ? 24 : 0, place(headerLabels, y: y))
            if !cellLabels.isEmpty { addRule() }
        }
        for (r, row) in cellLabels.enumerated() {
            y += place(row, y: y)
            if r < cellLabels.count - 1 { addRule() }
        }
        content.frame = NSRect(x: 0, y: 0, width: max(totalWidth, width), height: y)
        // An overflowing table reserves a strip below its last row for the scroller.
        let overflows = totalWidth > width + 0.5
        scroll.hasHorizontalScroller = overflows
        let height = y + (overflows ? TspTableScroller.thickness : 0)
        scroll.frame = NSRect(x: 0, y: 0, width: width, height: height)
        if abs(height - contentHeight) > 0.5 {
            contentHeight = height
            invalidateIntrinsicContentSize()
        }
    }
}

/// Editable text view inside a composer paste-chip popover: ⌘↵ commits, Esc cancels.
private final class TspPastePopoverTextView: NSTextView {
    var onCommit: (() -> Void)?
    var onCancel: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if event.keyCode == 53 { // Escape
            onCancel?()
            return
        }
        if (event.keyCode == 36 || event.keyCode == 76), mods.contains(.command) {
            onCommit?()
            return
        }
        super.keyDown(with: event)
    }
}
