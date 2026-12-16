import AppKit

// MARK: - Markdown (`md`): blocks, directives, chips and links

extension TspSurfaceView {
    func buildMarkdown(_ node: TspNode, sans: Bool) -> NSView {
        let marks = node.props["marks"]?.arrayValue ?? []
        // Marks place by UTF-16 offsets into the source as sent, so they go in before normalizing.
        // Pasted prompts may carry `\r` / `\r\n`; AppKit would draw each `\r` as an extra paragraph.
        let text = TspTextFormatter.placingMarks(marks, in: node.props["text"]?.stringValue ?? "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        return TspTextFormatter.withMarkdownContext(markdownContext(for: node, marks: marks)) {
            let streamState = markdownStreamState
            streamState.noteMarkdownPass(surfaceKey: activeSurfaceStreamKey, version: activeDocumentVersion)
            if node.props["stream"]?.boolValue == true, !node.id.isEmpty {
                return streamingMarkdownView(for: node, source: text, sans: sans)
            }
            streamState.views.removeObject(forKey: node.id as NSString)
            return buildMarkdownContent(text.trimmingCharacters(in: .whitespacesAndNewlines), sans: sans)
        }
    }

    /// The node's marks, the folder its file locations resolve under (its `cwd`, a relative one
    /// under the pane's, else the pane's) and the ids its chips act on.
    func markdownContext(for node: TspNode, marks: [TspValue]) -> TspTextFormatter.MarkdownContext {
        let pane = rawWorkingDirectoryProvider?() ?? ""
        var cwd = node.props["cwd"]?.stringValue ?? pane
        if cwd.hasPrefix("~") {
            cwd = (cwd as NSString).expandingTildeInPath
        } else if !cwd.isEmpty, !cwd.hasPrefix("/"), !pane.isEmpty {
            cwd = (pane as NSString).appendingPathComponent(cwd)
        }
        return TspTextFormatter.MarkdownContext(
            marks: marks,
            cwd: cwd.hasPrefix("/") ? cwd : nil,
            nodeId: node.id,
            surfaceId: session.activeSurface?.id
        )
    }

    /// One rendered markdown block plus what the stack needs to space it from its neighbours.
    struct MarkdownBlockItem {
        let view: NSView
        let headingLevel: Int?
        /// Quotes, callouts, directives and footnote lists take a wider gap on both sides.
        let isBoxed: Bool
        /// Level of the heading on a prose block's last line (streaming paragraph splits only).
        let endsWithHeadingLevel: Int?
        let isProse: Bool
    }

    func buildMarkdownContent(_ text: String, sans: Bool) -> NSView {
        let blocks = TspTextFormatter.parseMarkdownBlocks(text)
        if blocks.count == 1, case let .prose(prose, list) = blocks[0] {
            return makeLabel(TspTextFormatter.attributedString(forMarkdown: prose, sans: sans, list: list))
        }
        guard !blocks.isEmpty else {
            return makeLabel(NSAttributedString())
        }
        let stack = makeMarkdownStack()
        var previous: MarkdownBlockItem?
        for block in blocks {
            let item = buildMarkdownBlock(block, sans: sans)
            appendMarkdownBlock(item, to: stack, after: previous)
            previous = item
        }
        return stack
    }

    func makeMarkdownStack() -> NSStackView {
        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.setClippingResistancePriority(.init(1), for: .horizontal)
        stack.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        stack.setHuggingPriority(.required, for: .vertical)
        return stack
    }

    func appendMarkdownBlock(_ item: MarkdownBlockItem, to stack: NSStackView, after previous: MarkdownBlockItem?) {
        if let previous {
            if let headingLevel = item.headingLevel {
                stack.setCustomSpacing(TspTextFormatter.headingSpacing(level: headingLevel).before, after: previous.view)
            } else if item.isBoxed || previous.isBoxed {
                stack.setCustomSpacing(10, after: previous.view)
            } else if let level = previous.endsWithHeadingLevel {
                stack.setCustomSpacing(TspTextFormatter.headingSpacing(level: level).after + 2, after: previous.view)
            } else if item.isProse && previous.isProse {
                // Paragraphs split apart while streaming keep the in-label paragraph gap.
                stack.setCustomSpacing(10, after: previous.view)
            }
        }
        stack.addArrangedSubview(item.view)
        item.view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    func buildMarkdownBlock(_ block: TspTextFormatter.MarkdownBlock, sans: Bool) -> MarkdownBlockItem {
        var v: NSView
        var startsWithHeadingLevel: Int?
        var endsWithHeadingLevel: Int?
        var isBlockquote = false
        var isProse = false
        var indent: CGFloat = 0
        switch block {
        case let .prose(prose, list):
            isProse = true
            let lines = prose.split(separator: "\n", omittingEmptySubsequences: true)
            if let firstLine = lines.first,
               let h = TspTextFormatter.parseHeadingLine(String(firstLine).trimmingCharacters(in: .whitespaces)) {
                startsWithHeadingLevel = h.level
            }
            if let lastLine = lines.last,
               let h = TspTextFormatter.parseHeadingLine(String(lastLine).trimmingCharacters(in: .whitespaces)) {
                endsWithHeadingLevel = h.level
            }
            v = makeLabel(TspTextFormatter.attributedString(forMarkdown: prose, sans: sans, list: list))
        case let .blockquote(quoteText, quoteIndent):
            isBlockquote = true
            indent = quoteIndent
            v = buildBlockquote(quoteText, sans: sans)
        case let .callout(kind, title, body, calloutIndent):
            isBlockquote = true
            indent = calloutIndent
            v = buildCallout(kind: kind, title: title, body: body, sans: sans)
        case let .directive(directive, directiveIndent):
            isBlockquote = true
            indent = directiveIndent
            v = buildMarkdownDirective(directive, sans: sans)
        case let .footnotes(items, notesIndent):
            isBlockquote = true
            indent = notesIndent
            v = buildFootnoteList(items, sans: sans)
        case let .code(lang, rawCode, codeIndent):
            indent = codeIndent
            let codeText = TspTextFormatter.restoringMarkPlaceholders(rawCode)
            let info = lang?.split(separator: " ") ?? []
            let diffFiles: [TspTextFormatter.MarkdownDiffFile] = ["diff", "patch"].contains(info.first?.lowercased() ?? "")
                ? TspTextFormatter.markdownDiffFiles(path: info.count > 1 ? String(info[1]) : nil, text: codeText)
                : []
            if !diffFiles.isEmpty {
                v = buildMarkdownDiff(diffFiles, sans: sans)
            } else if TspSvgRenderer.isSvg(lang: lang, text: codeText),
                      let rendered = TspSvgRenderer.renderImage(svgSource: codeText) {
                v = TspSvgContainerView(svgSource: codeText, image: rendered.image, intrinsicSize: rendered.size)
            } else if TspMermaidRenderer.isMermaid(lang: lang, text: codeText) {
                var props: [String: TspValue] = ["text": .string(codeText)]
                if let lang { props["lang"] = .string(lang) }
                let codeNode = TspNode(id: "", kind: "code", props: props, parentId: nil, version: 0, nowMs: 0)
                let fallback = buildCode(codeNode, allowRichDiagram: false, fence: true)
                v = TspMermaidContainerView(mermaidSource: codeText, fallbackView: fallback) { [weak self] in
                    self?.handleAsyncDiagramRendered()
                }
            } else {
                var props: [String: TspValue] = ["text": .string(codeText)]
                if let lang { props["lang"] = .string(lang) }
                let codeNode = TspNode(id: "", kind: "code", props: props, parentId: nil, version: 0, nowMs: 0)
                v = buildCode(codeNode, allowRichDiagram: false, fence: true)
            }
        case let .table(headers, alignments, rows, tableIndent):
            indent = tableIndent
            v = buildNativeTableView(headers: headers, alignments: alignments, rows: rows, sans: sans)
        case .rule:
            v = buildRule()
        }
        if indent > 0 {
            // Nested inside a list item: keep the block under the item's text, not the bullet.
            v = Self.markdownInset(v, leading: indent)
        }
        return MarkdownBlockItem(
            view: v,
            headingLevel: startsWithHeadingLevel,
            isBoxed: isBlockquote,
            endsWithHeadingLevel: endsWithHeadingLevel,
            isProse: isProse
        )
    }

    /// `inner` in a flipped wrapper, `leading` points in from its left edge.
    static func markdownInset(_ inner: NSView, leading: CGFloat) -> NSView {
        let wrapper = FlippedView()
        wrapper.translatesAutoresizingMaskIntoConstraints = false
        wrapper.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        wrapper.setContentHuggingPriority(.required, for: .vertical)
        inner.translatesAutoresizingMaskIntoConstraints = false
        wrapper.addSubview(inner)
        NSLayoutConstraint.activate([
            inner.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor, constant: leading),
            inner.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor),
            inner.topAnchor.constraint(equalTo: wrapper.topAnchor),
            inner.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor),
        ])
        return wrapper
    }

    /// Inline Markdown `text` (a title) with its prose runs in `font`, code runs kept.
    func markdownTitle(_ text: String, sans: Bool, font: NSFont, color: NSColor) -> NSAttributedString {
        let attr = NSMutableAttributedString(attributedString: TspTextFormatter.inlineMarkdown(
            text, sans: sans, size: font.pointSize - TspPalette.sizeBump, weight: .regular, color: color
        ))
        attr.enumerateAttribute(.font, in: NSRange(location: 0, length: attr.length)) { value, range, _ in
            if let runFont = value as? NSFont, !runFont.isFixedPitch {
                attr.addAttribute(.font, value: font, range: range)
            }
        }
        return attr
    }

    // MARK: Callouts

    /// Callout box: icon + title (the written title, else the kind's label) over the body, with a
    /// tinted fill and leading bar in the kind's tone.
    func buildCallout(kind: String, title: String, body: String, sans: Bool) -> NSView {
        let style = Self.calloutStyle(kind)
        let tone = style.color
        let box = FlippedView()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.wantsLayer = true
        box.layer?.backgroundColor = tone.withAlphaComponent(0.07).cgColor
        box.layer?.cornerRadius = 6
        box.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        box.setContentHuggingPriority(.required, for: .vertical)

        let bar = NSView()
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.wantsLayer = true
        bar.layer?.backgroundColor = tone.withAlphaComponent(0.7).cgColor
        bar.layer?.cornerRadius = 1

        let head = NSMutableAttributedString()
        let titleFont = TspPalette.bodyFont(sans: sans, size: 12.5, weight: .medium)
        if let symbol = NSImage(systemSymbolName: style.symbol, accessibilityDescription: style.title) {
            let cfg = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
                .applying(.init(paletteColors: [tone]))
            let image = symbol.withSymbolConfiguration(cfg) ?? symbol
            let attachment = NSTextAttachment()
            attachment.image = image
            let h: CGFloat = 13
            let w = image.size.height > 0 ? image.size.width / image.size.height * h : h
            attachment.bounds = NSRect(x: 0, y: titleFont.descender + 1, width: w, height: h)
            head.append(NSAttributedString(attachment: attachment))
            head.append(NSAttributedString(string: "  ", attributes: [.font: titleFont]))
        }
        head.append(markdownTitle(title.isEmpty ? style.title : title, sans: sans, font: titleFont, color: tone))
        let titleLabel = makeLabel(head, selectable: !title.isEmpty, wraps: !title.isEmpty)

        let trimmedBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
        box.addSubview(bar)
        box.addSubview(titleLabel)
        var constraints = [
            bar.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            bar.topAnchor.constraint(equalTo: box.topAnchor),
            bar.bottomAnchor.constraint(equalTo: box.bottomAnchor),
            bar.widthAnchor.constraint(equalToConstant: 2),
            titleLabel.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 14),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: box.trailingAnchor, constant: -12),
            titleLabel.topAnchor.constraint(equalTo: box.topAnchor, constant: 9),
        ]
        if trimmedBody.isEmpty {
            constraints.append(titleLabel.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -9))
        } else {
            let content = buildMarkdownContent(trimmedBody, sans: sans)
            box.addSubview(content)
            constraints += [
                content.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 14),
                content.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -12),
                content.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 4),
                content.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -10),
            ]
        }
        NSLayoutConstraint.activate(constraints)
        return box
    }

    /// A callout kind's label, icon and tone: note info, tip green, important violet, warning
    /// amber, caution red, insight teal.
    static func calloutStyle(_ kind: String) -> (title: String, symbol: String, color: NSColor) {
        switch kind {
        case "tip": return ("Tip", "lightbulb", TspPalette.success)
        case "important": return ("Important", "exclamationmark.bubble", TspPalette.skill)
        case "warning": return ("Warning", "exclamationmark.triangle", TspPalette.warning)
        case "caution": return ("Caution", "exclamationmark.octagon", TspPalette.error)
        case "insight": return ("Insight", "star", NSColor(srgbRed: 0.33, green: 0.78, blue: 0.74, alpha: 1))
        default: return ("Note", "info.circle", TspPalette.info)
        }
    }

    // MARK: Directives

    func buildMarkdownDirective(_ directive: TspTextFormatter.MarkdownDirectiveBlock, sans: Bool) -> NSView {
        let nodeId = TspTextFormatter.markdownContext.nodeId
        switch directive {
        case let .details(summary, body):
            let key = "\(nodeId)\u{1}details\u{1}\(summary)"
            let state = markdownWidgetState
            let summaryText = markdownTitle(
                summary.isEmpty ? "Details" : summary,
                sans: sans,
                font: TspPalette.bodyFont(sans: sans, size: 13, weight: .medium),
                color: TspPalette.fg
            )
            let context = TspTextFormatter.markdownContext
            let view = TspMarkdownDetailsView(
                summary: makeLabel(summaryText, selectable: false, wraps: true),
                open: state.openDetails.contains(key)
            ) { [weak self] in
                guard let self else { return NSView() }
                return TspTextFormatter.withMarkdownContext(context) {
                    self.buildMarkdownContent(body.trimmingCharacters(in: .whitespacesAndNewlines), sans: sans)
                }
            }
            view.header.onFocusTerminal = { [weak self] in self?.restoreAppropriateFirstResponder() }
            view.onToggle = { [weak state] open in
                if open { state?.openDetails.insert(key) } else { state?.openDetails.remove(key) }
            }
            return view
        case let .panes(.tab, panes):
            let key = "\(nodeId)\u{1}tabs\u{1}\(panes.first?.title ?? "")"
            let state = markdownWidgetState
            let titles = panes.enumerated().map { index, pane in pane.title.isEmpty ? "Tab \(index + 1)" : pane.title }
            let context = TspTextFormatter.markdownContext
            let view = TspMarkdownTabsView(
                titles: titles.map { title in
                    { [weak self] (selected: Bool) -> NSAttributedString in
                        let font = TspPalette.bodyFont(sans: sans, size: 12, weight: selected ? .semibold : .regular)
                        return TspTextFormatter.withMarkdownContext(context) {
                            self?.markdownTitle(title, sans: sans, font: font, color: selected ? TspPalette.fg : TspPalette.muted)
                                ?? NSAttributedString(string: title)
                        }
                    }
                },
                selected: min(state.selectedTabs[key] ?? 0, panes.count - 1),
                makeLabel: { [weak self] attr in self?.makeLabel(attr, selectable: false, wraps: false) ?? NSTextField() }
            ) { [weak self] index in
                guard let self else { return NSView() }
                return TspTextFormatter.withMarkdownContext(context) {
                    self.buildMarkdownContent(panes[index].body, sans: sans)
                }
            }
            view.onFocusTerminal = { [weak self] in self?.restoreAppropriateFirstResponder() }
            view.onSelect = { [weak state] index in state?.selectedTabs[key] = index }
            return view
        case let .panes(.column, panes):
            let items = panes.map { pane in buildMarkdownPane(pane, sans: sans, card: false) }
            return TspMarkdownGridView(items: items, minItemWidth: 200, spacing: 16, allOrOne: true)
        case let .panes(.card, panes):
            let items = panes.map { pane in buildMarkdownPane(pane, sans: sans, card: true) }
            return TspMarkdownGridView(items: items, minItemWidth: 220, spacing: 10, allOrOne: false)
        case let .steps(parts):
            return buildMarkdownSteps(parts, sans: sans)
        case let .stats(before, tiles, after):
            let grid = TspMarkdownGridView(
                items: tiles.map { buildMarkdownStatTile($0, sans: sans) },
                minItemWidth: 140,
                spacing: 10,
                allOrOne: false
            )
            return markdownAround(grid, before: before, after: after, sans: sans)
        case let .tree(before, nodes, after):
            return markdownAround(buildMarkdownTree(nodes, sans: sans), before: before, after: after, sans: sans)
        }
    }

    /// `view` with the Markdown before and after it stacked around it.
    func markdownAround(_ view: NSView, before: String, after: String, sans: Bool) -> NSView {
        guard !before.isEmpty || !after.isEmpty else { return view }
        let stack = makeMarkdownStack()
        for part in [before.isEmpty ? nil : buildMarkdownContent(before, sans: sans), view,
                     after.isEmpty ? nil : buildMarkdownContent(after, sans: sans)] {
            guard let part else { continue }
            stack.addArrangedSubview(part)
            part.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        return stack
    }

    /// A column (title over body) or a card (the same in a bordered box).
    func buildMarkdownPane(_ pane: TspTextFormatter.MarkdownPane, sans: Bool, card: Bool) -> NSView {
        let stack = makeMarkdownStack()
        stack.spacing = 6
        if !pane.title.isEmpty {
            let title = makeLabel(markdownTitle(
                pane.title, sans: sans, font: TspPalette.bodyFont(sans: sans, size: 13, weight: .semibold), color: TspPalette.fg
            ))
            stack.addArrangedSubview(title)
            title.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        let body = pane.body.trimmingCharacters(in: .whitespacesAndNewlines)
        if !body.isEmpty {
            let content = buildMarkdownContent(body, sans: sans)
            stack.addArrangedSubview(content)
            content.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        guard card else { return stack }
        let box = FlippedView()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.wantsLayer = true
        box.layer?.backgroundColor = NSColor(white: 1, alpha: 0.025).cgColor
        box.layer?.borderColor = TspPalette.border.cgColor
        box.layer?.borderWidth = 1
        box.layer?.cornerRadius = 8
        box.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        box.setContentHuggingPriority(.required, for: .vertical)
        box.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -12),
            stack.topAnchor.constraint(equalTo: box.topAnchor, constant: 10),
            stack.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -10),
        ])
        return box
    }

    // MARK: Steps, stats, tree

    func buildMarkdownSteps(_ parts: [TspTextFormatter.MarkdownStepsPart], sans: Bool) -> NSView {
        let stack = makeMarkdownStack()
        stack.spacing = 7
        var number = 0
        for part in parts {
            let views: [NSView]
            switch part {
            case let .markdown(text):
                views = [buildMarkdownContent(text, sans: sans)]
            case let .steps(steps):
                views = steps.map { step in
                    number += 1
                    return buildMarkdownStep(step, number: number, sans: sans)
                }
            }
            for view in views {
                stack.addArrangedSubview(view)
                view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            }
        }
        return stack
    }

    /// One stepper row: a status badge (✓ done, ✗ failed, the step's number pending) and its text.
    func buildMarkdownStep(_ step: TspTextFormatter.MarkdownStep, number: Int, sans: Bool) -> NSView {
        let (tone, glyph): (NSColor, String) = switch step.status {
        case .done: (TspPalette.success, "✓")
        case .failed: (TspPalette.error, "✗")
        case .pending: (TspPalette.dim, "\(number)")
        }
        let row = FlippedView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        row.setContentHuggingPriority(.required, for: .vertical)
        let badge = FlippedView()
        badge.translatesAutoresizingMaskIntoConstraints = false
        badge.wantsLayer = true
        badge.layer?.cornerRadius = 9
        badge.layer?.borderWidth = 1
        badge.layer?.borderColor = tone.withAlphaComponent(0.6).cgColor
        badge.layer?.backgroundColor = tone.withAlphaComponent(step.status == .pending ? 0.04 : 0.14).cgColor
        let glyphLabel = makeLabel(NSAttributedString(string: glyph, attributes: [
            .font: TspPalette.bodyFont(sans: sans, size: glyph.count > 1 ? 9 : 10.5, weight: .semibold),
            .foregroundColor: tone,
        ]), selectable: false, wraps: false)
        glyphLabel.alignment = .center
        badge.addSubview(glyphLabel)
        let content = buildMarkdownContent(step.text, sans: sans)
        row.addSubview(badge)
        row.addSubview(content)
        NSLayoutConstraint.activate([
            badge.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            badge.topAnchor.constraint(equalTo: row.topAnchor, constant: 1),
            badge.widthAnchor.constraint(equalToConstant: 18),
            badge.heightAnchor.constraint(equalToConstant: 18),
            badge.bottomAnchor.constraint(lessThanOrEqualTo: row.bottomAnchor),
            glyphLabel.centerXAnchor.constraint(equalTo: badge.centerXAnchor),
            glyphLabel.centerYAnchor.constraint(equalTo: badge.centerYAnchor),
            content.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 10),
            content.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            content.topAnchor.constraint(equalTo: row.topAnchor),
            content.bottomAnchor.constraint(equalTo: row.bottomAnchor),
        ])
        return row
    }

    /// A stat tile: `before → value` with the change in percent, its label under it.
    func buildMarkdownStatTile(_ tile: TspTextFormatter.MarkdownTile, sans: Bool) -> NSView {
        let stack = makeMarkdownStack()
        stack.spacing = 3
        let value = NSMutableAttributedString()
        if let from = tile.from {
            value.append(markdownTitle(from, sans: sans, font: TspPalette.bodyFont(sans: sans, size: 13), color: TspPalette.muted))
            value.append(NSAttributedString(string: " → ", attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 13), .foregroundColor: TspPalette.dim,
            ]))
        }
        value.append(markdownTitle(
            tile.value ?? "–", sans: sans, font: TspPalette.bodyFont(sans: sans, size: 18, weight: .semibold), color: TspPalette.fg
        ))
        if let delta = tile.delta {
            value.append(NSAttributedString(string: "  \(delta > 0 ? "+" : "−")\(abs(delta))%", attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 11.5, weight: .medium),
                .foregroundColor: delta > 0 ? TspPalette.success : TspPalette.error,
            ]))
        }
        var views: [NSView] = [makeLabel(value)]
        if let label = tile.label {
            views.append(makeLabel(markdownTitle(label, sans: sans, font: TspPalette.bodyFont(sans: sans, size: 11.5), color: TspPalette.muted)))
        }
        if !tile.body.isEmpty { views.append(buildMarkdownContent(tile.body, sans: sans)) }
        for view in views {
            stack.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        let box = FlippedView()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.wantsLayer = true
        box.layer?.backgroundColor = NSColor(white: 1, alpha: 0.025).cgColor
        box.layer?.borderColor = TspPalette.borderMuted.cgColor
        box.layer?.borderWidth = 1
        box.layer?.cornerRadius = 8
        box.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        box.setContentHuggingPriority(.required, for: .vertical)
        box.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -12),
            stack.topAnchor.constraint(equalTo: box.topAnchor, constant: 9),
            stack.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -9),
        ])
        return box
    }

    /// A file tree: one line per node, indented by depth, a folder or file icon before its label.
    func buildMarkdownTree(_ nodes: [TspTextFormatter.MarkdownTreeNode], sans: Bool) -> NSView {
        let size: CGFloat = 12.5
        let font = TspPalette.bodyFont(sans: sans, size: size)
        let out = NSMutableAttributedString()
        func icon(_ directory: Bool) -> NSAttributedString {
            let name = directory ? "folder" : "doc"
            guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil) else {
                return NSAttributedString()
            }
            let tint = directory ? TspPalette.path : TspPalette.dim
            let image = symbol.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11, weight: .regular)
                .applying(.init(paletteColors: [tint]))) ?? symbol
            let attachment = NSTextAttachment()
            attachment.image = image
            let h: CGFloat = 12
            let w = image.size.height > 0 ? image.size.width / image.size.height * h : h
            attachment.bounds = NSRect(x: 0, y: font.descender + 1, width: w, height: h)
            return NSAttributedString(attachment: attachment)
        }
        func add(_ node: TspTextFormatter.MarkdownTreeNode, depth: Int) {
            if out.length > 0 { out.append(NSAttributedString(string: "\n", attributes: [.font: font])) }
            let start = out.length
            out.append(icon(node.isDirectory))
            out.append(NSAttributedString(string: "  ", attributes: [.font: font]))
            out.append(TspTextFormatter.inlineMarkdown(
                node.label, sans: sans, size: size, weight: .regular,
                color: node.isDirectory ? TspPalette.fg : TspPalette.footerFg
            ))
            let paragraph = NSMutableParagraphStyle()
            paragraph.firstLineHeadIndent = CGFloat(depth) * 18
            paragraph.headIndent = CGFloat(depth) * 18 + 20
            paragraph.lineSpacing = 3.5
            out.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: start, length: out.length - start))
            for child in node.children { add(child, depth: depth + 1) }
        }
        for node in nodes { add(node, depth: 0) }
        return makeLabel(out)
    }

    // MARK: Diff fences

    /// A diff fence's file sections: each a path head over cterm's diff view of its hunks.
    func buildMarkdownDiff(_ files: [TspTextFormatter.MarkdownDiffFile], sans: Bool) -> NSView {
        let stack = makeMarkdownStack()
        stack.spacing = 6
        for (index, file) in files.enumerated() {
            if let path = file.path {
                let head = NSMutableAttributedString()
                if let symbol = NSImage(systemSymbolName: "doc.text", accessibilityDescription: nil) {
                    let image = symbol.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11, weight: .regular)
                        .applying(.init(paletteColors: [TspPalette.dim]))) ?? symbol
                    let attachment = NSTextAttachment()
                    attachment.image = image
                    let h: CGFloat = 12
                    let w = image.size.height > 0 ? image.size.width / image.size.height * h : h
                    attachment.bounds = NSRect(x: 0, y: -2, width: w, height: h)
                    head.append(NSAttributedString(attachment: attachment))
                    head.append(NSAttributedString(string: "  "))
                }
                let cut = path.lastIndex(of: "/").map { path.index(after: $0) } ?? path.startIndex
                head.append(NSAttributedString(string: String(path[..<cut]), attributes: [
                    .font: TspPalette.monoFont(size: 12), .foregroundColor: TspPalette.muted,
                ]))
                head.append(NSAttributedString(string: String(path[cut...]), attributes: [
                    .font: TspPalette.monoFont(size: 12, weight: .medium), .foregroundColor: TspPalette.fg,
                ]))
                let label = makeLabel(head, selectable: true, wraps: false)
                if index > 0 { stack.setCustomSpacing(12, after: stack.arrangedSubviews.last ?? label) }
                stack.addArrangedSubview(label)
                label.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            }
            var props: [String: TspValue] = ["text": .string(file.text)]
            if let path = file.path { props["path"] = .string(path) }
            let diff = buildDiff(TspNode(id: "", kind: "diff", props: props, parentId: nil, version: 0, nowMs: 0), doc: nil)
            stack.addArrangedSubview(diff)
            diff.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        return stack
    }

    // MARK: Links (file locations, fleet chips, pasted text)

    /// Handles a link clicked in a markdown label: `cterm-md://fleet` sends `fleet.thread`,
    /// `cterm-md://expand` opens a mark's full text, a file location opens when the file exists on
    /// this Mac (at its `#L…` line) and is copied as written otherwise (`cterm-md://copy` marks one
    /// with no folder to resolve under). Other links fall back to the system (returns `false`).
    func handleMarkdownLink(_ link: Any, in textView: NSTextView?, at charIndex: Int) -> Bool {
        guard let url = (link as? URL) ?? (link as? String).flatMap({ URL(string: $0) }) else { return false }
        if url.scheme == "cterm-md" {
            let query = (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [])
                .reduce(into: [String: String]()) { $0[$1.name] = $1.value ?? "" }
            let surfaceId = query["surface"].flatMap { $0.isEmpty ? nil : $0 } ?? session.activeSurface?.id
            switch url.host {
            case "fleet":
                if let id = query["id"], let nodeId = query["node"], let surfaceId {
                    session.sendAction(surfaceId: surfaceId, nodeId: nodeId, rawAction: "fleet.thread=\(id)")
                }
            case "copy":
                copyLocationChip(in: textView, at: charIndex, fallback: nil)
            case "expand":
                if let nodeId = query["node"], let mark = query["mark"].flatMap({ Int($0) }),
                   let text = markdownExpansion(nodeId: nodeId, mark: mark) {
                    showMarkdownExpansion(text, from: textView, at: charIndex)
                }
            default:
                break
            }
            return true
        }
        if url.isFileURL {
            if FileManager.default.fileExists(atPath: url.path) {
                openFileLocation(url)
            } else {
                // Not on this Mac (a remote host's path): copy it for use where it lives.
                copyLocationChip(in: textView, at: charIndex, fallback: url.path)
            }
            return true
        }
        return false
    }

    /// Copies the location chip at `charIndex` as written (its tooltip) and flashes it green, as a
    /// copied selection does.
    func copyLocationChip(in textView: NSTextView?, at charIndex: Int, fallback: String?) {
        var range = NSRange(location: NSNotFound, length: 0)
        var text = fallback
        if let storage = textView?.textStorage, charIndex < storage.length {
            let whole = NSRange(location: 0, length: storage.length)
            if storage.attribute(.link, at: charIndex, longestEffectiveRange: &range, in: whole) == nil {
                range.location = NSNotFound
            }
            if let tip = storage.attribute(.toolTip, at: charIndex, effectiveRange: nil) as? String {
                text = tip
            } else if range.location != NSNotFound {
                text = TspTextFormatter.removingJoiners((storage.string as NSString).substring(with: range))
            }
        }
        guard let text, !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        guard range.location != NSNotFound, let textView, let layoutManager = textView.layoutManager else { return }
        layoutManager.addTemporaryAttributes([
            .backgroundColor: TspPalette.success.withAlphaComponent(0.28),
            .foregroundColor: TspPalette.success,
        ], forCharacterRange: range)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak textView] in
            guard let textView, let layoutManager = textView.layoutManager,
                  NSMaxRange(range) <= (textView.textStorage?.length ?? 0) else { return }
            layoutManager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: range)
            layoutManager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: range)
        }
    }

    /// The `expansion` of mark `mark` on `md` node `nodeId` in the active surface.
    func markdownExpansion(nodeId: String, mark: Int) -> String? {
        guard let marks = session.activeSurface?.document.node(nodeId)?.props["marks"]?.arrayValue,
              mark >= 0, mark < marks.count else { return nil }
        return marks[mark]["expansion"]?.stringValue
    }

    /// Opens file URL `url`, at the line its `#L12` / `#L12C4` / `#L10-L20` fragment names when it
    /// has one: in the file's editor through its line URL scheme when it has one, else in the
    /// default editor.
    func openFileLocation(_ url: URL) {
        if let hook = onOpenURL {
            hook(url)
            return
        }
        let fileURL = URL(fileURLWithPath: url.path)
        let position = Self.fragmentPosition(url.fragment ?? "")
        let workspace = NSWorkspace.shared
        let app = workspace.urlForApplication(toOpen: fileURL)
            ?? workspace.urlForApplication(toOpen: URL(fileURLWithPath: "/tmp/cterm.txt"))
        if let app, let bundleId = Bundle(url: app)?.bundleIdentifier, let line = position.line,
           let lineURL = Self.editorLineURL(bundleId: bundleId, path: fileURL.path, line: line, column: position.column) {
            workspace.open(lineURL)
            return
        }
        if let app {
            workspace.open([fileURL], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
        } else {
            workspace.open(fileURL)
        }
    }

    /// `L12`, `L12C4`, `L10-L20` → line and column.
    static func fragmentPosition(_ fragment: String) -> (line: Int?, column: Int?) {
        guard fragment.hasPrefix("L") else { return (nil, nil) }
        let digits = fragment.dropFirst().prefix { $0.isNumber }
        let rest = fragment.dropFirst(1 + digits.count)
        let column = rest.hasPrefix("C") ? Int(rest.dropFirst().prefix { $0.isNumber }) : nil
        return (Int(digits), column)
    }

    /// The URL opening `path` at `line` in the editor `bundleId`, when it has a line scheme.
    static func editorLineURL(bundleId: String, path: String, line: Int, column: Int?) -> URL? {
        var components = URLComponents()
        switch bundleId {
        case "com.microsoft.VSCode", "com.microsoft.VSCodeInsiders", "com.vscodium":
            components.scheme = bundleId == "com.microsoft.VSCodeInsiders" ? "vscode-insiders" : (bundleId == "com.vscodium" ? "vscodium" : "vscode")
        case "com.todesktop.230313mzl4w4u92":
            components.scheme = "cursor"
        case "dev.zed.Zed", "dev.zed.Zed-Preview":
            components.scheme = "zed"
        case "com.sublimetext.4", "com.sublimetext.3":
            components.scheme = "subl"
            components.host = "open"
            components.queryItems = [
                URLQueryItem(name: "url", value: URL(fileURLWithPath: path).absoluteString),
                URLQueryItem(name: "line", value: String(line)),
                URLQueryItem(name: "column", value: String(column ?? 1)),
            ]
            return components.url
        default:
            return nil
        }
        components.host = "file"
        components.path = "\(path):\(line):\(column ?? 1)"
        return components.url
    }

    /// Shows a mark's full pasted text read-only in a popover by the clicked chip.
    func showMarkdownExpansion(_ text: String, from textView: NSTextView?, at charIndex: Int) {
        let anchor: NSView = textView ?? self
        var rect = anchor.bounds
        if let textView, let layoutManager = textView.layoutManager, let container = textView.textContainer,
           charIndex < (textView.textStorage?.length ?? 0) {
            let glyphs = layoutManager.glyphRange(forCharacterRange: NSRange(location: charIndex, length: 1), actualCharacterRange: nil)
            rect = layoutManager.boundingRect(forGlyphRange: glyphs, in: container)
                .offsetBy(dx: textView.textContainerOrigin.x, dy: textView.textContainerOrigin.y)
        }
        let width: CGFloat = 560
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: width, height: 340))
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        let reader = NSTextView(frame: NSRect(x: 0, y: 0, width: width, height: 340))
        reader.isEditable = false
        reader.isSelectable = true
        reader.drawsBackground = false
        reader.font = TspPalette.monoFont(size: 12)
        reader.textColor = TspPalette.fg
        reader.textContainerInset = NSSize(width: 10, height: 10)
        reader.isVerticallyResizable = true
        reader.isHorizontallyResizable = false
        reader.autoresizingMask = [.width]
        reader.textContainer?.widthTracksTextView = true
        reader.string = text
        scroll.documentView = reader
        var used: CGFloat = 0
        if let layoutManager = reader.layoutManager, let container = reader.textContainer {
            layoutManager.ensureLayout(for: container)
            used = layoutManager.usedRect(for: container).height
        }
        let controller = NSViewController()
        controller.view = scroll
        let popover = NSPopover()
        popover.behavior = .transient
        popover.appearance = NSAppearance(named: .darkAqua)
        popover.contentViewController = controller
        popover.contentSize = NSSize(width: width, height: min(420, max(80, ceil(used) + 22)))
        markdownWidgetState.expansionPopover = popover
        guard anchor.window != nil else { return }
        popover.show(relativeTo: rect, of: anchor, preferredEdge: anchor.isFlipped ? .maxY : .minY)
    }
}

// MARK: - Interactive state that survives re-renders

private nonisolated(unsafe) var tspMarkdownWidgetStateKey: UInt8 = 0

/// Open folds and selected tabs by `md` node and block (id + summary or first tab title), kept on
/// the surface view so a transcript rebuild or a streamed re-render keeps the reader's choice.
final class TspMarkdownWidgetState {
    var openDetails: Set<String> = []
    /// `json` fold overrides by node id, then entry path.
    var jsonFolds: [String: [String: Bool]] = [:]
    var selectedTabs: [String: Int] = [:]
    var expansionPopover: NSPopover?
}

extension TspSurfaceView {
    var markdownWidgetState: TspMarkdownWidgetState {
        if let state = objc_getAssociatedObject(self, &tspMarkdownWidgetStateKey) as? TspMarkdownWidgetState {
            return state
        }
        let state = TspMarkdownWidgetState()
        objc_setAssociatedObject(self, &tspMarkdownWidgetStateKey, state, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return state
    }
}

extension TspSelectableLabel {
    /// Markdown chips (file locations, fleet chips, pasted text) act through the surface view.
    @objc(textView:clickedOnLink:atIndex:)
    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        var cursor: NSView? = superview
        while let view = cursor {
            if let surface = view as? TspSurfaceView {
                return surface.handleMarkdownLink(link, in: textView, at: charIndex)
            }
            cursor = view.superview
        }
        return false
    }
}

// MARK: - Fold (`:::details`)

/// A closed fold: a chevron and the summary toggling the body, built on first open.
final class TspMarkdownDetailsView: NSView {
    override var isFlipped: Bool { true }
    let header = TspInteractiveBox()
    private let stack = NSStackView()
    private let chevron = NSImageView()
    private let makeBody: @MainActor () -> NSView
    private var body: NSView?
    private(set) var isOpen = false
    var onToggle: ((Bool) -> Void)?

    init(summary: NSTextField, open: Bool, makeBody: @escaping @MainActor () -> NSView) {
        self.makeBody = makeBody
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setContentCompressionResistancePriority(.init(1), for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)

        chevron.translatesAutoresizingMaskIntoConstraints = false
        chevron.contentTintColor = TspPalette.muted
        header.translatesAutoresizingMaskIntoConstraints = false
        header.identifier = NSUserInterfaceItemIdentifier("tsp-md-details")
        header.addSubview(chevron)
        header.addSubview(summary)
        NSLayoutConstraint.activate([
            chevron.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            chevron.centerYAnchor.constraint(equalTo: summary.firstBaselineAnchor, constant: -4),
            chevron.widthAnchor.constraint(equalToConstant: 12),
            summary.leadingAnchor.constraint(equalTo: chevron.trailingAnchor, constant: 6),
            summary.trailingAnchor.constraint(lessThanOrEqualTo: header.trailingAnchor),
            summary.topAnchor.constraint(equalTo: header.topAnchor, constant: 2),
            summary.bottomAnchor.constraint(equalTo: header.bottomAnchor, constant: -2),
        ])
        header.onClick = { [weak self] _ in
            guard let self else { return }
            self.setOpen(!self.isOpen)
            self.onToggle?(self.isOpen)
        }

        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.setClippingResistancePriority(.init(1), for: .horizontal)
        stack.addArrangedSubview(header)
        header.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        setOpen(open)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// The body, once built (first open).
    var bodyView: NSView? { body }

    func setOpen(_ open: Bool) {
        isOpen = open
        let symbol = open ? "chevron.down" : "chevron.right"
        chevron.image = NSImage(systemSymbolName: symbol, accessibilityDescription: open ? "Collapse" : "Expand")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold))
        if open, body == nil {
            let built = TspSurfaceView.markdownInset(makeBody(), leading: 18)
            stack.addArrangedSubview(built)
            built.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            body = built
        }
        body?.isHidden = !open
    }
}

// MARK: - Tabs (`:::tabs`)

/// A tab strip over the selected tab's panel; panels build on first show and are kept.
final class TspMarkdownTabsView: NSView {
    override var isFlipped: Bool { true }
    private let titles: [@MainActor (Bool) -> NSAttributedString]
    private let makeLabel: @MainActor (NSAttributedString) -> NSTextField
    private let makePanel: @MainActor (Int) -> NSView
    private let strip = NSStackView()
    private let panelHost = FlippedView()
    private var pills: [TspInteractiveBox] = []
    private var panels: [Int: NSView] = [:]
    private(set) var selected = 0
    var onSelect: ((Int) -> Void)?
    var onFocusTerminal: (() -> Void)? {
        didSet { pills.forEach { $0.onFocusTerminal = onFocusTerminal } }
    }

    init(
        titles: [@MainActor (Bool) -> NSAttributedString],
        selected: Int,
        makeLabel: @escaping @MainActor (NSAttributedString) -> NSTextField,
        makePanel: @escaping @MainActor (Int) -> NSView
    ) {
        self.titles = titles
        self.makeLabel = makeLabel
        self.makePanel = makePanel
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setContentCompressionResistancePriority(.init(1), for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)

        strip.translatesAutoresizingMaskIntoConstraints = false
        strip.orientation = .horizontal
        strip.alignment = .centerY
        strip.spacing = 6
        strip.setClippingResistancePriority(.init(1), for: .horizontal)
        for index in titles.indices {
            let pill = TspInteractiveBox()
            pill.translatesAutoresizingMaskIntoConstraints = false
            pill.wantsLayer = true
            pill.layer?.cornerRadius = 5
            pill.identifier = NSUserInterfaceItemIdentifier("tsp-md-tab:\(index)")
            pill.onClick = { [weak self] _ in self?.select(index) }
            pill.heightAnchor.constraint(equalToConstant: 22).isActive = true
            pill.setContentCompressionResistancePriority(.init(200), for: .horizontal)
            strip.addArrangedSubview(pill)
            pills.append(pill)
        }
        panelHost.translatesAutoresizingMaskIntoConstraints = false
        panelHost.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        addSubview(strip)
        addSubview(panelHost)
        NSLayoutConstraint.activate([
            strip.leadingAnchor.constraint(equalTo: leadingAnchor),
            strip.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            strip.topAnchor.constraint(equalTo: topAnchor),
            panelHost.leadingAnchor.constraint(equalTo: leadingAnchor),
            panelHost.trailingAnchor.constraint(equalTo: trailingAnchor),
            panelHost.topAnchor.constraint(equalTo: strip.bottomAnchor, constant: 10),
            panelHost.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        show(max(0, min(selected, titles.count - 1)))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// The panel shown now.
    var selectedPanel: NSView? { panels[selected] }

    func select(_ index: Int) {
        guard index != selected, titles.indices.contains(index) else { return }
        show(index)
        onSelect?(index)
    }

    private func show(_ index: Int) {
        selected = index
        for (k, pill) in pills.enumerated() {
            let on = k == index
            pill.layer?.backgroundColor = (on ? TspPalette.selectedBg : TspPalette.pillBg).cgColor
            pill.subviews.forEach { $0.removeFromSuperview() }
            let label = makeLabel(titles[k](on))
            pill.addSubview(label)
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 8),
                label.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -8),
                label.centerYAnchor.constraint(equalTo: pill.centerYAnchor),
            ])
        }
        panelHost.subviews.forEach { $0.removeFromSuperview() }
        let panel = panels[index] ?? makePanel(index)
        panels[index] = panel
        panel.translatesAutoresizingMaskIntoConstraints = false
        panelHost.addSubview(panel)
        NSLayoutConstraint.activate([
            panel.leadingAnchor.constraint(equalTo: panelHost.leadingAnchor),
            panel.trailingAnchor.constraint(equalTo: panelHost.trailingAnchor),
            panel.topAnchor.constraint(equalTo: panelHost.topAnchor),
            panel.bottomAnchor.constraint(equalTo: panelHost.bottomAnchor),
        ])
    }
}

// MARK: - Columns, cards and tiles

/// Items side by side at equal widths, wrapping into rows of as many as fit `minItemWidth`;
/// `allOrOne` (columns) puts them all in one row or stacks them one per row.
final class TspMarkdownGridView: NSView {
    override var isFlipped: Bool { true }
    private let items: [NSView]
    private let minItemWidth: CGFloat
    private let spacing: CGFloat
    private let allOrOne: Bool
    private let rows = NSStackView()
    private(set) var columns = 0

    init(items: [NSView], minItemWidth: CGFloat, spacing: CGFloat, allOrOne: Bool) {
        self.items = items
        self.minItemWidth = minItemWidth
        self.spacing = spacing
        self.allOrOne = allOrOne
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setContentCompressionResistancePriority(.init(1), for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)
        rows.translatesAutoresizingMaskIntoConstraints = false
        rows.orientation = .vertical
        rows.alignment = .leading
        rows.spacing = spacing
        rows.setClippingResistancePriority(.init(1), for: .horizontal)
        addSubview(rows)
        NSLayoutConstraint.activate([
            rows.leadingAnchor.constraint(equalTo: leadingAnchor),
            rows.trailingAnchor.constraint(equalTo: trailingAnchor),
            rows.topAnchor.constraint(equalTo: topAnchor),
            rows.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        for item in items {
            item.translatesAutoresizingMaskIntoConstraints = false
            item.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        }
        arrange(columns: 1)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// How many items share a row at `width`.
    func columnCount(for width: CGFloat) -> Int {
        guard !items.isEmpty else { return 1 }
        let fit = max(1, Int((width + spacing) / (minItemWidth + spacing)))
        if allOrOne { return fit >= items.count ? items.count : 1 }
        return min(items.count, fit)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        guard newSize.width > 0 else { return }
        let count = columnCount(for: newSize.width)
        if count != columns { arrange(columns: count) }
    }

    private func arrange(columns count: Int) {
        columns = count
        for row in rows.arrangedSubviews {
            rows.removeArrangedSubview(row)
            row.removeFromSuperview()
        }
        for item in items { item.removeFromSuperview() }
        var start = 0
        while start < items.count {
            let row = NSStackView()
            row.translatesAutoresizingMaskIntoConstraints = false
            row.orientation = .horizontal
            row.alignment = .top
            row.distribution = .fillEqually
            row.spacing = spacing
            row.setClippingResistancePriority(.init(1), for: .horizontal)
            row.setContentCompressionResistancePriority(.init(1), for: .horizontal)
            let end = min(items.count, start + count)
            for item in items[start..<end] { row.addArrangedSubview(item) }
            for _ in end..<(start + count) {
                let filler = FlippedView()
                filler.translatesAutoresizingMaskIntoConstraints = false
                row.addArrangedSubview(filler)
            }
            rows.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: rows.widthAnchor).isActive = true
            start = end
        }
    }
}
