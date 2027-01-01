import AppKit

// MARK: - Agents Tray (`omp.tray`) & Steering Pill (`omp.composer.to`)

struct TspTrayCardDescriptor {
    let ref: String
    let nodeId: String
    let item: String
    let status: String
    let tone: String?
    let muted: Bool
    let switchModel: Bool
    let look: Bool
    let primaryAction: (nodeId: String, action: String)?
    let hasStopMenuAction: Bool

    var isBatchEligible: Bool {
        item == "agent" && (status == "queued" || status == "running")
    }

    var isDismissible: Bool {
        item != "done" && (status == "done" || status == "failed" || status == "stopped")
    }
}

/// Flipped card container whose border and fill update in place on arrow navigation or mode exit
/// without tearing down the dock.
final class TspTrayCardView: NSView {
    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.masksToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func applyHighlight(focused: Bool, selected: Bool, tone: String?, status: String, muted: Bool) {
        let bg: NSColor
        let border: NSColor
        let borderWidth: CGFloat

        if focused && selected {
            bg = TspPalette.srgb(0.11, 0.16, 0.23, 1)
            border = TspPalette.srgb(0.46, 0.74, 0.98, 0.95)
            borderWidth = 1.5
        } else if focused {
            bg = status == "failed" || tone == "error"
                ? TspPalette.srgb(0.16, 0.08, 0.09, 1)
                : TspPalette.srgb(0.105, 0.115, 0.135, 1)
            border = TspPalette.srgb(0.46, 0.74, 0.98, 0.95)
            borderWidth = 1.5
        } else if selected {
            bg = TspPalette.srgb(0.10, 0.145, 0.205, 1)
            border = TspPalette.link.withAlphaComponent(0.75)
            borderWidth = 1.25
        } else if status == "failed" || tone == "error" {
            bg = TspPalette.errorBg
            border = TspPalette.error.withAlphaComponent(0.45)
            borderWidth = 1
        } else if muted {
            bg = TspPalette.srgb(0.055, 0.057, 0.062, 1)
            border = TspPalette.borderMuted
            borderWidth = 1
        } else if status == "running" || tone == "accent" {
            bg = TspPalette.srgb(0.085, 0.088, 0.096, 1)
            border = TspPalette.borderAccent
            borderWidth = 1
        } else {
            bg = TspPalette.cardBg
            border = TspPalette.border
            borderWidth = 1
        }

        layer?.backgroundColor = bg.cgColor
        layer?.borderColor = border.cgColor
        layer?.borderWidth = borderWidth
    }
}

/// Scroll view that deterministically restores a saved clip origin once layout gives its document
/// view concrete bounds (surviving dock rebuilds cleanly in both live panes and offscreen tests).
final class TspTrayScrollView: NSScrollView {
    var pendingRestoreOrigin: NSPoint?
    weak var pendingRevealView: NSView?

    override func layout() {
        super.layout()
        applyPendingRestoreIfPossible()
    }

    func applyPendingRestoreIfPossible() {
        guard pendingRestoreOrigin != nil || pendingRevealView != nil,
              let docView = documentView else { return }
        docView.layoutSubtreeIfNeeded()
        let clipBounds = contentView.bounds
        guard clipBounds.width > 0, clipBounds.height > 0,
              docView.frame.width > 0, docView.frame.height > 0 else { return }
        let maxX = max(0, docView.frame.width - clipBounds.width)
        let maxY = max(0, docView.frame.height - clipBounds.height)
        var nextOrigin = contentView.bounds.origin
        if let target = pendingRestoreOrigin {
            nextOrigin = NSPoint(
                x: min(max(0, target.x), maxX),
                y: min(max(0, target.y), maxY)
            )
            pendingRestoreOrigin = nil
        }
        if let reveal = pendingRevealView, reveal.isDescendant(of: docView) {
            let frameInDoc = reveal.convert(reveal.bounds, to: docView)
            let padded = frameInDoc.insetBy(dx: -8, dy: 0)
            let visibleMinX = nextOrigin.x
            let visibleMaxX = nextOrigin.x + clipBounds.width
            if padded.minX < visibleMinX {
                nextOrigin.x = min(max(0, padded.minX), maxX)
            } else if padded.maxX > visibleMaxX {
                nextOrigin.x = min(max(0, padded.maxX - clipBounds.width), maxX)
            }
            pendingRevealView = nil
        }
        if abs(contentView.bounds.origin.x - nextOrigin.x) > 0.5 || abs(contentView.bounds.origin.y - nextOrigin.y) > 0.5 {
            contentView.scroll(to: nextOrigin)
            reflectScrolledClipView(contentView)
        }
    }
}

extension TspSurfaceView {
    // MARK: - `omp.tray`

    func buildTray(
        _ node: TspNode,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double
    ) -> NSView {
        agentUi.trayRenderedInCurrentDock = true

        let children = node.children.compactMap { doc.node($0) }.filter { !$0.isHidden }
        let cardNodes = children.filter { $0.role == "omp.tray.card" }
        let peekNode = children.first { $0.role == "omp.tray.peek" }

        let descriptors: [TspTrayCardDescriptor] = cardNodes.map { card in
            let ref = card.props["ref"]?.stringValue ?? card.id
            let item = card.props["item"]?.stringValue ?? "agent"
            let status = card.props["status"]?.stringValue ?? (item == "done" ? "done" : "running")
            let tone = card.props["tone"]?.stringValue
            let muted = item == "done" || tone == "muted" || node.props["quiet"]?.boolValue == true
            let switchModel = card.props["switchModel"]?.boolValue == true
            let look = card.props["look"]?.boolValue != false
            let actionsObj = card.props["actions"]?.objectValue
            let primaryAction: (nodeId: String, action: String)? =
                actionsObj?["click"]?.stringValue.map { (nodeId: card.id, action: $0) }
                ?? Self.firstTrayButtonAction(in: card, doc: doc)
            let menuItems = actionsObj?["menu"]?.arrayValue ?? actionsObj?["hold"]?.arrayValue ?? []
            let hasStop = menuItems.contains { entry in
                let raw: String?
                if let s = entry.stringValue {
                    raw = s
                } else {
                    raw = entry.objectValue?["id"]?.stringValue
                }
                guard let raw else { return false }
                let verb = raw.split(separator: "=", maxSplits: 1).first.map(String.init) ?? raw
                return verb == "tray.stop"
            }
            return TspTrayCardDescriptor(
                ref: ref,
                nodeId: card.id,
                item: item,
                status: status,
                tone: tone,
                muted: muted,
                switchModel: switchModel,
                look: look,
                primaryAction: primaryAction,
                hasStopMenuAction: hasStop
            )
        }

        let batchEnabled = node.props["batch"]?.boolValue == true
        let peekRef = node.props["peek"]?.stringValue ?? peekNode?.props["ref"]?.stringValue
        let validRefs = Set(descriptors.map(\.ref))
        let eligibleRefs = Set(descriptors.filter(\.isBatchEligible).map(\.ref))
        let previousFocusedRef = agentUi.trayFocusedRef
        let previousFocusedIndex = previousFocusedRef.flatMap { ref in
            agentUi.trayCardDescriptors.firstIndex { $0.ref == ref }
        }

        agentUi.trayNodeId = node.id
        agentUi.traySurfaceId = surface.id
        agentUi.trayBatchEnabled = batchEnabled
        agentUi.trayPeekRef = peekRef
        agentUi.trayCardDescriptors = descriptors
        agentUi.trayCardViewsByRef.removeAll()

        if batchEnabled {
            agentUi.traySelectedRefs = agentUi.traySelectedRefs.intersection(eligibleRefs)
        } else {
            agentUi.traySelectedRefs.removeAll()
        }

        let focusCount = node.props["focus"]?.intValue ?? 0
        if focusCount > agentUi.trayFocusCounter {
            agentUi.trayFocusCounter = focusCount
            if let existing = agentUi.trayFocusedRef, validRefs.contains(existing) {
                // Keep existing focused card.
            } else if let peekRef, validRefs.contains(peekRef) {
                agentUi.trayFocusedRef = peekRef
            } else {
                agentUi.trayFocusedRef = descriptors.first?.ref
            }
            agentUi.trayPendingFocusHandoff = (agentUi.trayFocusedRef != nil)
        } else if let existing = agentUi.trayFocusedRef, !validRefs.contains(existing) {
            agentUi.trayFocusedRef = descriptors.first?.ref
            if agentUi.trayFocusedRef == nil {
                agentUi.trayModeActive = false
            }
        }

        let root = agentStack(.vertical, spacing: 6)
        root.identifier = NSUserInterfaceItemIdentifier("tsp:\(node.id)")

        // 1. Compact conditional header rail.
        let header = buildTrayHeader(node, descriptors: descriptors, doc: doc, surface: surface, sans: sans)
        root.addArrangedSubview(header)
        header.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true

        // 2. Horizontal scrollable card strip.
        let newFocusedIndex = agentUi.trayFocusedRef.flatMap { ref in
            descriptors.firstIndex { $0.ref == ref }
        }
        let focusedCardDisplaced = agentUi.trayModeActive && (
            agentUi.trayFocusedRef != previousFocusedRef || newFocusedIndex != previousFocusedIndex
        )
        if !cardNodes.isEmpty {
            let strip = buildTrayCardStrip(
                cardNodes,
                descriptors: descriptors,
                trayNode: node,
                revealFocused: focusedCardDisplaced,
                doc: doc,
                surface: surface,
                sans: sans,
                nowMs: nowMs
            )
            root.addArrangedSubview(strip)
            strip.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
        }

        // 3. Contextual batch bar (only when `batch: true` and >= 1 eligible agent selected).
        if batchEnabled && !agentUi.traySelectedRefs.isEmpty {
            let batchBar = buildTrayBatchBar(
                trayNode: node,
                descriptors: descriptors,
                surface: surface,
                sans: sans
            )
            root.addArrangedSubview(batchBar)
            batchBar.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
        }

        // 4. Inline peek drawer (height-yielding scrollable body).
        if let peekNode {
            let peek = buildTrayPeek(peekNode, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
            root.addArrangedSubview(peek)
            peek.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
        } else {
            agentUi.trayPeekScrollView = nil
            agentUi.trayPeekScrollRef = nil
            agentUi.trayPeekScrollY = 0
        }

        return root
    }

    private func buildTrayHeader(
        _ node: TspNode,
        descriptors: [TspTrayCardDescriptor],
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool
    ) -> NSView {
        let row = agentStack(.horizontal, spacing: 6)
        row.edgeInsets = NSEdgeInsets(top: 0, left: 2, bottom: 0, right: 2)

        let activeCount = descriptors.filter { $0.item == "agent" && ($0.status == "running" || $0.status == "queued") }.count
        let titleText = activeCount > 0 ? "Agents · \(activeCount) active" : "Agents"
        let title = agentLabel(titleText, sans: sans, size: 11.5, weight: .medium, color: TspPalette.footerFg, compression: 600)
        row.addArrangedSubview(TspLabelAlignment.inkCenteredWrapper(for: title))

        // Show `main` state pill only when no visible `omp.hud.status` exists in the dock.
        if let mainState = node.props["main"]?.stringValue, !mainState.isEmpty {
            let hasHudStatus = doc.dockNode.flatMap { dock in
                findDescendant(in: doc, root: dock) { $0.role == "omp.hud.status" && !$0.isHidden }
            } != nil
            if !hasHudStatus {
                let mainTone: String? = mainState == "working" ? "accent" : (mainState == "waiting" ? "warning" : "muted")
                let pill = agentPill("main: \(mainState)", tone: mainTone, sans: sans)
                pill.setContentCompressionResistancePriority(.init(350), for: .horizontal)
                row.addArrangedSubview(pill)
            }
        }

        let hintText = agentUi.trayBatchEnabled ? "←→ · Space · ↵ · Esc" : "←→ · ↵ · Esc"
        let hint = agentLabel(hintText, sans: sans, size: 10.5, weight: .regular, color: TspPalette.link, compression: 150)
        let hintView = TspLabelAlignment.inkCenteredWrapper(for: hint)
        hintView.isHidden = !agentUi.trayModeActive
        agentUi.trayModeHintLabel = hintView
        row.addArrangedSubview(hintView)

        row.addArrangedSubview(agentFlexSpacer())

        if descriptors.contains(where: \.isDismissible) {
            row.addArrangedSubview(makeTrayRailButton(
                title: "Clear done",
                tone: nil,
                sans: sans,
                enabled: true
            ) { [weak self] in
                self?.session.sendAction(surfaceId: surface.id, nodeId: node.id, rawAction: "tray.dismiss_all")
            })
        }

        if node.props["hub"]?.boolValue != false {
            row.addArrangedSubview(makeTrayRailButton(
                title: "Hub",
                tone: nil,
                sans: sans,
                enabled: true
            ) { [weak self] in
                self?.session.sendAction(surfaceId: surface.id, nodeId: node.id, rawAction: "agents.open")
            })
        }

        row.addArrangedSubview(makeTrayRailButton(
            title: "Work Tape",
            tone: "accent",
            sans: sans,
            enabled: true
        ) { [weak self] in
            self?.session.sendAction(surfaceId: surface.id, nodeId: node.id, rawAction: "fleet.tape=on")
        })

        return row
    }

    private func buildTrayCardStrip(
        _ cardNodes: [TspNode],
        descriptors: [TspTrayCardDescriptor],
        trayNode: TspNode,
        revealFocused: Bool,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double
    ) -> NSView {
        let scroll = TspTrayScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasHorizontalScroller = true
        scroll.hasVerticalScroller = false
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsetsZero

        let docView = FlippedView()
        docView.translatesAutoresizingMaskIntoConstraints = false

        let strip = NSStackView()
        strip.translatesAutoresizingMaskIntoConstraints = false
        strip.orientation = .horizontal
        strip.alignment = .top
        strip.spacing = 8
        strip.edgeInsets = NSEdgeInsets(top: 1, left: 1, bottom: 2, right: 1)

        var cardRowViews: [NSView] = []
        for (card, descriptor) in zip(cardNodes, descriptors) {
            let view = buildTrayCard(
                card,
                descriptor: descriptor,
                trayNode: trayNode,
                doc: doc,
                surface: surface,
                sans: sans,
                nowMs: nowMs
            )
            strip.addArrangedSubview(view)
            cardRowViews.append(view)
        }
        if let firstCard = cardRowViews.first, cardRowViews.count > 1 {
            for other in cardRowViews.dropFirst() {
                other.heightAnchor.constraint(equalTo: firstCard.heightAnchor).isActive = true
            }
        }

        docView.addSubview(strip)
        NSLayoutConstraint.activate([
            strip.leadingAnchor.constraint(equalTo: docView.leadingAnchor),
            strip.trailingAnchor.constraint(equalTo: docView.trailingAnchor),
            strip.topAnchor.constraint(equalTo: docView.topAnchor),
            strip.bottomAnchor.constraint(equalTo: docView.bottomAnchor),
        ])

        scroll.documentView = docView
        let heightConstraint = scroll.heightAnchor.constraint(equalTo: docView.heightAnchor)
        heightConstraint.priority = .init(900)
        heightConstraint.isActive = true
        scroll.setContentHuggingPriority(.required, for: .vertical)
        scroll.setContentCompressionResistancePriority(.required, for: .vertical)

        if agentUi.trayStripScrollX > 0 {
            scroll.pendingRestoreOrigin = NSPoint(x: agentUi.trayStripScrollX, y: 0)
        }
        if revealFocused,
           let focusedRef = agentUi.trayFocusedRef,
           let focusedCard = agentUi.trayCardViewsByRef[focusedRef] {
            scroll.pendingRevealView = focusedCard
        }
        agentUi.trayStripScrollView = scroll
        return scroll
    }

    private func buildTrayCard(
        _ card: TspNode,
        descriptor: TspTrayCardDescriptor,
        trayNode: TspNode,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double
    ) -> NSView {
        let cardView = TspTrayCardView()
        cardView.identifier = NSUserInterfaceItemIdentifier("tsp:\(card.id)")
        if let aria = card.props["aria"]?.stringValue, !aria.isEmpty {
            cardView.setAccessibilityLabel(aria)
        }

        let cardWidth: CGFloat = descriptor.item == "done" ? 168 : 216
        cardView.widthAnchor.constraint(equalToConstant: cardWidth).isActive = true

        let body = agentStack(.vertical, spacing: 4)
        body.edgeInsets = NSEdgeInsets(top: 7, left: 9, bottom: 7, right: 9)

        // Wrap once with `attachActionsIfNeeded` (or a single `TspInteractiveBox` for peek-on-click)
        // so we never nest wrappers or parse `actions.menu` twice.
        let wrapped = attachActionsIfNeeded(cardView, node: card, surface: surface)
        let actionBox: TspInteractiveBox?
        let resultView: NSView
        if let existingBox = wrapped as? TspInteractiveBox {
            actionBox = existingBox
            resultView = existingBox
            if existingBox.onClick == nil && descriptor.look {
                let ref = descriptor.ref
                let trayNodeId = trayNode.id
                existingBox.onClick = { [weak self] _ in
                    guard let self else { return }
                    let nextPeek = (self.agentUi.trayPeekRef == ref) ? "" : ref
                    self.session.sendAction(surfaceId: surface.id, nodeId: trayNodeId, rawAction: "tray.peek=\(nextPeek)")
                }
            }
        } else if descriptor.look {
            let box = TspInteractiveBox()
            box.translatesAutoresizingMaskIntoConstraints = false
            box.onFocusTerminal = { [weak self] in self?.restoreAppropriateFirstResponder() }
            let ref = descriptor.ref
            let trayNodeId = trayNode.id
            box.onClick = { [weak self] _ in
                guard let self else { return }
                let nextPeek = (self.agentUi.trayPeekRef == ref) ? "" : ref
                self.session.sendAction(surfaceId: surface.id, nodeId: trayNodeId, rawAction: "tray.peek=\(nextPeek)")
            }
            box.addSubview(cardView)
            NSLayoutConstraint.activate([
                cardView.leadingAnchor.constraint(equalTo: box.leadingAnchor),
                cardView.trailingAnchor.constraint(equalTo: box.trailingAnchor),
                cardView.topAnchor.constraint(equalTo: box.topAnchor),
                cardView.bottomAnchor.constraint(equalTo: box.bottomAnchor),
            ])
            actionBox = box
            resultView = box
        } else {
            actionBox = nil
            resultView = cardView
        }

        let children = card.children.compactMap { doc.node($0) }.filter { !$0.isHidden }
        var renderedHead = false
        var lastBodyRole: String?
        var lastBodyView: NSView?

        func appendBodyRow(_ rowView: NSView, role: String?) {
            if role == "omp.tray.meta",
               let prev = lastBodyView,
               lastBodyRole == "omp.tray.doing" || lastBodyRole == "omp.tray.why" {
                body.setCustomSpacing(1.5, after: prev)
            } else if role == "omp.tray.acts",
                      let prev = lastBodyView,
                      lastBodyRole == "omp.tray.meta" {
                body.setCustomSpacing(7, after: prev)
            }
            body.addArrangedSubview(rowView)
            rowView.widthAnchor.constraint(equalTo: body.widthAnchor, constant: -18).isActive = true
            lastBodyRole = role
            lastBodyView = rowView
        }

        for child in children {
            switch child.role {
            case "omp.tray.head":
                renderedHead = true
                let headRow = buildTrayCardHead(
                    child,
                    descriptor: descriptor,
                    actionBox: actionBox,
                    doc: doc,
                    surface: surface,
                    sans: sans,
                    nowMs: nowMs
                )
                appendBodyRow(headRow, role: child.role)

            case "omp.tray.doing":
                let text = Self.joinedTrayText(child, in: doc)
                if !text.isEmpty {
                    let color = descriptor.status == "failed" ? TspPalette.error : TspPalette.muted
                    let label = agentLabel(text, sans: sans, size: 11.5, weight: .regular, color: color, compression: 100)
                    label.lineBreakMode = .byTruncatingTail
                    appendBodyRow(label, role: child.role)
                }

            case "omp.tray.why":
                let text = Self.joinedTrayText(child, in: doc)
                if !text.isEmpty {
                    let label = agentLabel(text, sans: sans, size: 11, weight: .regular, color: TspPalette.warning, compression: 100)
                    label.lineBreakMode = .byTruncatingTail
                    appendBodyRow(label, role: child.role)
                }

            case "omp.tray.meta":
                let text = Self.formattedTrayMeta(child, card: card, in: doc)
                if !text.isEmpty {
                    let label = agentLabel(text, sans: sans, size: 10.5, weight: .regular, color: TspPalette.dim, compression: 100)
                    label.lineBreakMode = .byTruncatingTail
                    appendBodyRow(label, role: child.role)
                }

            case "omp.tray.acts":
                let actsRow = buildTrayActionButtons(child, doc: doc, surface: surface, sans: sans)
                if !actsRow.arrangedSubviews.isEmpty {
                    appendBodyRow(actsRow, role: child.role)
                }

            case "omp.tray.effort":
                // Effort is folded into `omp.tray.meta`.
                break

            default:
                if child.kind == "effort" { break }
                if hasVisibleContent(child, in: doc) {
                    let fallback = buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs)
                    appendBodyRow(fallback, role: child.role)
                }
            }
        }

        if !renderedHead {
            let fallbackRow = agentStack(.horizontal, spacing: 6)
            fallbackRow.addArrangedSubview(Self.trayStatusGlyph(status: descriptor.status, tone: descriptor.tone))
            let name = card.props["title"]?.stringValue ?? descriptor.ref
            let nameLabel = agentLabel(name, sans: sans, size: 12, weight: .medium, color: TspPalette.fg, compression: 200)
            nameLabel.lineBreakMode = .byTruncatingTail
            fallbackRow.addArrangedSubview(TspLabelAlignment.inkCenteredWrapper(for: nameLabel))
            body.addArrangedSubview(fallbackRow)
            fallbackRow.widthAnchor.constraint(equalTo: body.widthAnchor, constant: -18).isActive = true
        }

        cardView.addSubview(body)
        let bodyBottomFit = body.bottomAnchor.constraint(equalTo: cardView.bottomAnchor)
        bodyBottomFit.priority = .defaultLow
        NSLayoutConstraint.activate([
            body.leadingAnchor.constraint(equalTo: cardView.leadingAnchor),
            body.trailingAnchor.constraint(equalTo: cardView.trailingAnchor),
            body.topAnchor.constraint(equalTo: cardView.topAnchor),
            body.bottomAnchor.constraint(lessThanOrEqualTo: cardView.bottomAnchor),
            bodyBottomFit,
        ])

        let isFocused = agentUi.trayModeActive && agentUi.trayFocusedRef == descriptor.ref
        let isSelected = agentUi.traySelectedRefs.contains(descriptor.ref)
        cardView.applyHighlight(
            focused: isFocused,
            selected: isSelected,
            tone: descriptor.tone,
            status: descriptor.status,
            muted: descriptor.muted
        )
        agentUi.trayCardViewsByRef[descriptor.ref] = cardView

        return resultView
    }

    private func buildTrayCardHead(
        _ head: TspNode,
        descriptor: TspTrayCardDescriptor,
        actionBox: TspInteractiveBox?,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double
    ) -> NSView {
        let row = agentStack(.horizontal, spacing: 5)
        let children = head.children.compactMap { doc.node($0) }.filter { !$0.isHidden }

        if agentUi.traySelectedRefs.contains(descriptor.ref) {
            let check = TspGlyphView(.itemDone, color: TspPalette.link, side: 13)
            row.addArrangedSubview(check)
        } else {
            row.addArrangedSubview(Self.trayStatusGlyph(status: descriptor.status, tone: descriptor.tone))
        }

        var hasName = false
        for child in children {
            switch child.role {
            case "omp.tray.dot":
                // Replaced by our crisp vector status glyph above.
                continue

            case "omp.tray.name":
                hasName = true
                let text = plainText(of: child)
                let nameLabel = agentLabel(
                    text,
                    sans: sans,
                    size: 12,
                    weight: descriptor.muted ? .regular : .medium,
                    color: descriptor.muted ? TspPalette.muted : TspPalette.fg,
                    compression: 200
                )
                nameLabel.lineBreakMode = .byTruncatingTail
                nameLabel.setContentHuggingPriority(.init(1), for: .horizontal)
                row.addArrangedSubview(TspLabelAlignment.inkCenteredWrapper(for: nameLabel))

            case "omp.tray.unread":
                let text = plainText(of: child)
                if !text.isEmpty {
                    let badge = makeTrayUnreadBadge(text, sans: sans)
                    row.addArrangedSubview(badge)
                }

            case "omp.tray.time":
                if child.kind == "elapsed" {
                    let elapsed = buildElapsed(child, nowMs: nowMs)
                    let arranged = (elapsed as? NSTextField).map { TspLabelAlignment.inkCenteredWrapper(for: $0, kind: "elapsed") } ?? elapsed
                    row.addArrangedSubview(arranged)
                } else {
                    let text = plainText(of: child)
                    if !text.isEmpty {
                        let lbl = agentLabel(text, sans: sans, size: 11, weight: .regular, color: TspPalette.dim, compression: 650)
                        row.addArrangedSubview(TspLabelAlignment.inkCenteredWrapper(for: lbl))
                    }
                }

            case "omp.tray.tools":
                let text = plainText(of: child)
                if !text.isEmpty {
                    let lbl = agentLabel(text, sans: sans, size: 10.5, weight: .regular, color: TspPalette.dim, compression: 550)
                    row.addArrangedSubview(TspLabelAlignment.inkCenteredWrapper(for: lbl))
                }

            default:
                if child.kind == "elapsed" {
                    let elapsed = buildElapsed(child, nowMs: nowMs)
                    let arranged = (elapsed as? NSTextField).map { TspLabelAlignment.inkCenteredWrapper(for: $0, kind: "elapsed") } ?? elapsed
                    row.addArrangedSubview(arranged)
                } else if hasVisibleContent(child, in: doc) {
                    let text = plainText(of: child)
                    if !text.isEmpty {
                        let lbl = agentLabel(text, sans: sans, size: 11, weight: .regular, color: TspPalette.muted, compression: 300)
                        lbl.lineBreakMode = .byTruncatingTail
                        row.addArrangedSubview(TspLabelAlignment.inkCenteredWrapper(for: lbl))
                    }
                }
            }
        }

        if !hasName {
            let lbl = agentLabel(descriptor.ref, sans: sans, size: 12, weight: .medium, color: TspPalette.fg, compression: 200)
            lbl.lineBreakMode = .byTruncatingTail
            lbl.setContentHuggingPriority(.init(1), for: .horizontal)
            row.addArrangedSubview(TspLabelAlignment.inkCenteredWrapper(for: lbl))
        }

        if let actionBox, !actionBox.contextMenuItems.isEmpty {
            let dots = agentLabel("⋯", sans: true, size: 11, weight: .medium, color: TspPalette.muted, compression: 900)
            dots.alignment = .center
            let overflow = TspLabelAlignment.makePill(
                label: dots,
                background: TspPalette.pillBg,
                cornerRadius: 4,
                horizontalPadding: 4,
                verticalPadding: 1.5,
                interactive: true,
                accessibilityLabel: "More actions",
                compression: 900,
                sample: "⋯"
            )
            if let interactiveOverflow = overflow as? TspInteractiveBox {
                interactiveOverflow.onClick = { [weak actionBox, weak interactiveOverflow] _ in
                    guard let actionBox, let interactiveOverflow else { return }
                    actionBox.popUpContextMenu(anchoredTo: interactiveOverflow)
                }
            }
            row.addArrangedSubview(overflow)
        }

        return row
    }

    private func buildTrayActionButtons(
        _ node: TspNode,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool
    ) -> NSStackView {
        let row = agentStack(.horizontal, spacing: 5)
        let buttons = node.children.compactMap { doc.node($0) }.filter { !$0.isHidden }
        for btn in buttons {
            guard let parsed = Self.parsedTrayButton(btn, in: doc), !parsed.label.isEmpty else { continue }
            let pill = makeTrayRailButton(
                title: parsed.label,
                tone: parsed.tone,
                sans: sans,
                enabled: parsed.enabled
            ) { [weak self] in
                guard let act = parsed.action else { return }
                self?.session.sendAction(surfaceId: surface.id, nodeId: parsed.nodeId, rawAction: act)
            }
            pill.identifier = NSUserInterfaceItemIdentifier("tsp:\(parsed.nodeId)")
            row.addArrangedSubview(pill)
        }
        return row
    }

    private func buildTrayBatchBar(
        trayNode: TspNode,
        descriptors: [TspTrayCardDescriptor],
        surface: TspSurface,
        sans: Bool
    ) -> NSView {
        let orderedSelected = descriptors.filter { agentUi.traySelectedRefs.contains($0.ref) }
        let selectedRefs = orderedSelected.map(\.ref)
        let canSwitchModel = !orderedSelected.isEmpty && orderedSelected.allSatisfy(\.switchModel)
        let canStopTurn = orderedSelected.contains(where: \.hasStopMenuAction)

        let container = FlippedView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.wantsLayer = true
        container.layer?.cornerRadius = 7
        container.layer?.backgroundColor = TspPalette.srgb(0.09, 0.13, 0.185, 1).cgColor
        container.layer?.borderColor = TspPalette.link.withAlphaComponent(0.45).cgColor
        container.layer?.borderWidth = 1

        let row = agentStack(.horizontal, spacing: 6)
        row.edgeInsets = NSEdgeInsets(top: 5, left: 9, bottom: 5, right: 9)

        let countLabel = agentLabel(
            "\(orderedSelected.count) selected",
            sans: sans,
            size: 11.5,
            weight: .medium,
            color: TspPalette.link,
            compression: 500
        )
        row.addArrangedSubview(TspLabelAlignment.inkCenteredWrapper(for: countLabel))
        row.addArrangedSubview(agentFlexSpacer())

        let surfaceId = surface.id
        let trayNodeId = trayNode.id
        let emitBatch: (String) -> Void = { [weak self] op in
            guard let self, let json = Self.encodeRefArrayJSON(selectedRefs) else { return }
            self.session.sendAction(surfaceId: surfaceId, nodeId: trayNodeId, rawAction: "tray.batch.\(op)=\(json)")
        }

        row.addArrangedSubview(makeTrayRailButton(title: "Steer", tone: "accent", sans: sans, enabled: true) {
            emitBatch("steer")
        })
        row.addArrangedSubview(makeTrayRailButton(title: "Switch model", tone: nil, sans: sans, enabled: canSwitchModel) {
            emitBatch("model")
        })
        row.addArrangedSubview(makeTrayRailButton(title: "Stop turn", tone: "warning", sans: sans, enabled: canStopTurn) {
            emitBatch("stop")
        })
        row.addArrangedSubview(makeTrayRailButton(title: "Kill", tone: "error", sans: sans, enabled: true) {
            emitBatch("kill")
        })
        row.addArrangedSubview(makeTrayRailButton(title: "Clear", tone: nil, sans: sans, enabled: true) { [weak self] in
            guard let self else { return }
            self.agentUi.traySelectedRefs.removeAll()
            self.invalidateDockForChromeUpdate()
        })

        container.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            row.topAnchor.constraint(equalTo: container.topAnchor),
            row.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        return container
    }

    private func buildTrayPeek(
        _ peekNode: TspNode,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double
    ) -> NSView {
        let peekRef = peekNode.props["ref"]?.stringValue ?? peekNode.id
        if agentUi.trayPeekScrollRef != peekRef {
            agentUi.trayPeekScrollRef = peekRef
            agentUi.trayPeekScrollY = 0
        }

        let container = FlippedView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.identifier = NSUserInterfaceItemIdentifier("tsp:\(peekNode.id)")
        container.wantsLayer = true
        container.layer?.cornerRadius = 8
        container.layer?.backgroundColor = TspPalette.overlayBg.cgColor
        container.layer?.borderColor = TspPalette.borderAccent.cgColor
        container.layer?.borderWidth = 1

        let outer = agentStack(.vertical, spacing: 0)
        let children = peekNode.children.compactMap { doc.node($0) }.filter { !$0.isHidden }
        let headNode = children.first { $0.role == "omp.tray.peek.head" }
        let bodyNodes = children.filter { $0.role != "omp.tray.peek.head" }

        if let headNode {
            let headView = buildTrayPeekHead(headNode, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
            outer.addArrangedSubview(headView)
            headView.widthAnchor.constraint(equalTo: outer.widthAnchor).isActive = true
            let divider = agentHairline()
            outer.addArrangedSubview(divider)
            divider.widthAnchor.constraint(equalTo: outer.widthAnchor).isActive = true
        }

        // Scrollable peek body whose height yields first under `dockMaxHeightConstraint` (745).
        let scroll = TspTrayScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsetsZero

        let docView = FlippedView()
        docView.translatesAutoresizingMaskIntoConstraints = false

        let bodyStack = agentStack(.vertical, spacing: 4)
        bodyStack.edgeInsets = NSEdgeInsets(top: 7, left: 10, bottom: 7, right: 10)

        for child in bodyNodes {
            let view = buildTrayPeekBodyNode(child, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
            bodyStack.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: bodyStack.widthAnchor, constant: -20).isActive = true
        }

        docView.addSubview(bodyStack)
        NSLayoutConstraint.activate([
            bodyStack.leadingAnchor.constraint(equalTo: docView.leadingAnchor),
            bodyStack.trailingAnchor.constraint(equalTo: docView.trailingAnchor),
            bodyStack.topAnchor.constraint(equalTo: docView.topAnchor),
            bodyStack.bottomAnchor.constraint(equalTo: docView.bottomAnchor),
        ])

        scroll.documentView = docView
        docView.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor).isActive = true

        let fitHeight = scroll.heightAnchor.constraint(equalTo: docView.heightAnchor)
        fitHeight.priority = .init(400)
        let minVisible = scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
        minVisible.priority = .init(600)
        let maxDoc = scroll.heightAnchor.constraint(lessThanOrEqualTo: docView.heightAnchor)
        maxDoc.priority = .init(800)
        let maxCap = scroll.heightAnchor.constraint(lessThanOrEqualToConstant: 200)
        maxCap.priority = .init(900)
        NSLayoutConstraint.activate([fitHeight, minVisible, maxDoc, maxCap])

        if agentUi.trayPeekScrollY > 0 {
            scroll.pendingRestoreOrigin = NSPoint(x: 0, y: agentUi.trayPeekScrollY)
        }
        agentUi.trayPeekScrollView = scroll

        outer.addArrangedSubview(scroll)
        scroll.widthAnchor.constraint(equalTo: outer.widthAnchor).isActive = true

        container.addSubview(outer)
        NSLayoutConstraint.activate([
            outer.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            outer.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            outer.topAnchor.constraint(equalTo: container.topAnchor),
            outer.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        return container
    }

    private func buildTrayPeekHead(
        _ head: TspNode,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double
    ) -> NSView {
        let row = agentStack(.horizontal, spacing: 6)
        row.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)

        let children = head.children.compactMap { doc.node($0) }.filter { !$0.isHidden }
        var leftViews: [NSView] = []
        var rightViews: [NSView] = []

        if let status = head.props["status"]?.stringValue {
            leftViews.append(Self.trayStatusGlyph(status: status, tone: head.props["tone"]?.stringValue))
        }

        for child in children {
            if child.kind == "button" || child.role == "omp.tray.acts" || child.kind == "buttons" {
                if child.kind == "button" {
                    if let parsed = Self.parsedTrayButton(child, in: doc), !parsed.label.isEmpty {
                        let btn = makeTrayRailButton(title: parsed.label, tone: parsed.tone, sans: sans, enabled: parsed.enabled) { [weak self] in
                            guard let act = parsed.action else { return }
                            self?.session.sendAction(surfaceId: surface.id, nodeId: parsed.nodeId, rawAction: act)
                        }
                        btn.identifier = NSUserInterfaceItemIdentifier("tsp:\(parsed.nodeId)")
                        rightViews.append(btn)
                    }
                } else {
                    let acts = buildTrayActionButtons(child, doc: doc, surface: surface, sans: sans)
                    rightViews.append(acts)
                }
                continue
            }

            switch child.role {
            case "omp.tray.peek.meta":
                let text = plainText(of: child)
                if !text.isEmpty {
                    let lbl = agentLabel(text, sans: sans, size: 11, weight: .regular, color: TspPalette.dim, compression: 150)
                    lbl.lineBreakMode = .byTruncatingTail
                    leftViews.append(TspLabelAlignment.inkCenteredWrapper(for: lbl))
                }
            case "omp.tray.time":
                if child.kind == "elapsed" {
                    let elapsed = buildElapsed(child, nowMs: nowMs)
                    leftViews.append((elapsed as? NSTextField).map { TspLabelAlignment.inkCenteredWrapper(for: $0, kind: "elapsed") } ?? elapsed)
                } else {
                    let text = plainText(of: child)
                    if !text.isEmpty {
                        let lbl = agentLabel(text, sans: sans, size: 11, weight: .regular, color: TspPalette.dim, compression: 600)
                        leftViews.append(TspLabelAlignment.inkCenteredWrapper(for: lbl))
                    }
                }
            default:
                if child.kind == "elapsed" {
                    let elapsed = buildElapsed(child, nowMs: nowMs)
                    leftViews.append((elapsed as? NSTextField).map { TspLabelAlignment.inkCenteredWrapper(for: $0, kind: "elapsed") } ?? elapsed)
                } else {
                    let text = plainText(of: child)
                    if !text.isEmpty {
                        let isFirstText = leftViews.isEmpty || (leftViews.count == 1 && leftViews[0] is TspGlyphView)
                        let lbl = agentLabel(
                            text,
                            sans: sans,
                            size: isFirstText ? 12 : 11,
                            weight: isFirstText ? .medium : .regular,
                            color: isFirstText ? TspPalette.fg : TspPalette.muted,
                            compression: isFirstText ? 350 : 150
                        )
                        lbl.lineBreakMode = .byTruncatingTail
                        leftViews.append(TspLabelAlignment.inkCenteredWrapper(for: lbl))
                    }
                }
            }
        }

        for v in leftViews {
            row.addArrangedSubview(v)
        }
        row.addArrangedSubview(agentFlexSpacer())
        for v in rightViews {
            row.addArrangedSubview(v)
        }
        return row
    }

    private func buildTrayPeekBodyNode(
        _ node: TspNode,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double
    ) -> NSView {
        switch node.role {
        case "omp.tray.peek.task":
            let text = Self.joinedTrayText(node, in: doc)
            let label = makeLabel(NSAttributedString(string: text, attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 12, weight: .regular),
                .foregroundColor: TspPalette.fg,
            ]), selectable: false, wraps: true)
            return label

        case "omp.tray.tail":
            let stack = agentStack(.vertical, spacing: 3)
            for ev in node.children.compactMap({ doc.node($0) }) where !ev.isHidden {
                let text = Self.joinedTrayText(ev, in: doc)
                guard !text.isEmpty else { continue }
                let tone = ev.props["tone"]?.stringValue
                let color = tone.map { TspPalette.color(forTone: $0) } ?? TspPalette.muted
                let lbl = makeLabel(NSAttributedString(string: text, attributes: [
                    .font: TspPalette.monoFont(size: 11),
                    .foregroundColor: color,
                ]), selectable: false, wraps: true)
                stack.addArrangedSubview(lbl)
                lbl.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            }
            return stack

        case "omp.tray.done":
            let stack = agentStack(.vertical, spacing: 3)
            for item in node.children.compactMap({ doc.node($0) }) where !item.isHidden {
                if item.role == "omp.tray.done.more" {
                    let lbl = agentLabel(plainText(of: item), sans: sans, size: 11, weight: .regular, color: TspPalette.dim, compression: 100)
                    lbl.lineBreakMode = .byTruncatingTail
                    stack.addArrangedSubview(lbl)
                    lbl.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
                } else {
                    let row = agentStack(.horizontal, spacing: 6)
                    row.edgeInsets = NSEdgeInsets(top: 3, left: 6, bottom: 3, right: 6)
                    let status = item.props["status"]?.stringValue ?? "done"
                    row.addArrangedSubview(Self.trayStatusGlyph(status: status, tone: item.props["tone"]?.stringValue))
                    let text = Self.joinedTrayText(item, in: doc)
                    let lbl = agentLabel(text, sans: sans, size: 11.5, weight: .regular, color: TspPalette.fg, compression: 100)
                    lbl.lineBreakMode = .byTruncatingTail
                    lbl.setContentHuggingPriority(.init(1), for: .horizontal)
                    row.addArrangedSubview(lbl)
                    let wrapped = attachActionsIfNeeded(row, node: item, surface: surface)
                    wrapped.identifier = NSUserInterfaceItemIdentifier("tsp:\(item.id)")
                    stack.addArrangedSubview(wrapped)
                    wrapped.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
                }
            }
            return stack

        default:
            return buildView(for: node, in: doc, surface: surface, sans: sans, nowMs: nowMs)
        }
    }

    // MARK: - `omp.composer.to`

    func buildComposerTo(
        _ node: TspNode,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double
    ) -> NSView {
        let container = FlippedView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.identifier = NSUserInterfaceItemIdentifier("tsp:\(node.id)")
        container.wantsLayer = true
        container.layer?.cornerRadius = 6
        container.layer?.backgroundColor = TspPalette.srgb(0.085, 0.12, 0.17, 1).cgColor
        container.layer?.borderColor = TspPalette.link.withAlphaComponent(0.35).cgColor
        container.layer?.borderWidth = 1

        let row = agentStack(.horizontal, spacing: 6)
        row.edgeInsets = NSEdgeInsets(top: 4, left: 8, bottom: 4, right: 8)

        let status = node.props["status"]?.stringValue ?? "running"
        row.addArrangedSubview(Self.trayStatusGlyph(status: status, tone: "accent"))

        let prefix = agentLabel("To", sans: sans, size: 11.5, weight: .regular, color: TspPalette.muted, compression: 800)
        row.addArrangedSubview(TspLabelAlignment.inkCenteredWrapper(for: prefix))

        let children = node.children.compactMap { doc.node($0) }.filter { !$0.isHidden }
        var addedName = false
        for child in children {
            switch child.role {
            case "omp.composer.to.name":
                addedName = true
                let lbl = agentLabel(plainText(of: child), sans: sans, size: 11.5, weight: .medium, color: TspPalette.fg, compression: 450)
                lbl.lineBreakMode = .byTruncatingTail
                row.addArrangedSubview(TspLabelAlignment.inkCenteredWrapper(for: lbl))
            case "omp.composer.to.doing":
                let text = plainText(of: child)
                if !text.isEmpty {
                    let lbl = agentLabel(text, sans: sans, size: 11, weight: .regular, color: TspPalette.muted, compression: 100)
                    lbl.lineBreakMode = .byTruncatingTail
                    lbl.setContentHuggingPriority(.init(1), for: .horizontal)
                    row.addArrangedSubview(TspLabelAlignment.inkCenteredWrapper(for: lbl))
                }
            default:
                let text = plainText(of: child)
                if !text.isEmpty {
                    let lbl = agentLabel(text, sans: sans, size: 11, weight: .regular, color: TspPalette.muted, compression: 150)
                    lbl.lineBreakMode = .byTruncatingTail
                    row.addArrangedSubview(TspLabelAlignment.inkCenteredWrapper(for: lbl))
                }
            }
        }

        if !addedName, let title = node.props["title"]?.stringValue, !title.isEmpty {
            let lbl = agentLabel(title, sans: sans, size: 11.5, weight: .medium, color: TspPalette.fg, compression: 450)
            lbl.lineBreakMode = .byTruncatingTail
            row.addArrangedSubview(TspLabelAlignment.inkCenteredWrapper(for: lbl))
        }

        row.addArrangedSubview(agentFlexSpacer())
        let escHint = agentLabel("Esc", sans: true, size: 10, weight: .medium, color: TspPalette.dim, compression: 700)
        row.addArrangedSubview(TspLabelAlignment.inkCenteredWrapper(for: escHint))

        container.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            row.topAnchor.constraint(equalTo: container.topAnchor),
            row.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        return container
    }

    // MARK: - Scroll Preservation, Highlights & Keyboard Navigation

    func captureTrayScrollOffset() {
        if let strip = agentUi.trayStripScrollView {
            agentUi.trayStripScrollX = strip.contentView.bounds.origin.x
        }
        if let peek = agentUi.trayPeekScrollView {
            agentUi.trayPeekScrollY = peek.contentView.bounds.origin.y
        }
        agentUi.trayStripScrollView = nil
        agentUi.trayPeekScrollView = nil
    }

    func updateTrayCardHighlights() {
        agentUi.trayModeHintLabel?.isHidden = !agentUi.trayModeActive
        for desc in agentUi.trayCardDescriptors {
            guard let cardView = agentUi.trayCardViewsByRef[desc.ref] else { continue }
            let isFocused = agentUi.trayModeActive && agentUi.trayFocusedRef == desc.ref
            let isSelected = agentUi.traySelectedRefs.contains(desc.ref)
            cardView.applyHighlight(
                focused: isFocused,
                selected: isSelected,
                tone: desc.tone,
                status: desc.status,
                muted: desc.muted
            )
        }
    }

    func scrollTrayCardIntoView(ref: String) {
        guard let scroll = agentUi.trayStripScrollView,
              let docView = scroll.documentView,
              let cardView = agentUi.trayCardViewsByRef[ref],
              cardView.isDescendant(of: docView) else { return }
        let frameInDoc = cardView.convert(cardView.bounds, to: docView)
        let padded = frameInDoc.insetBy(dx: -8, dy: 0)
        let clip = scroll.contentView
        let visible = clip.bounds
        var nextX = visible.origin.x
        if padded.minX < visible.minX {
            nextX = padded.minX
        } else if padded.maxX > visible.maxX {
            nextX = padded.maxX - visible.width
        }
        let maxX = max(0, docView.frame.width - visible.width)
        let clampedX = min(max(0, nextX), maxX)
        if abs(clampedX - visible.origin.x) > 0.5 {
            clip.scroll(to: NSPoint(x: clampedX, y: 0))
            scroll.reflectScrolledClipView(clip)
        }
        agentUi.trayStripScrollX = clampedX
    }

    func exitTrayMode() {
        guard agentUi.trayModeActive else { return }
        agentUi.trayModeActive = false
        updateTrayCardHighlights()
    }

    func handleTrayKeyDown(_ event: NSEvent) -> Bool {
        guard agentUi.trayModeActive,
              let activeSurface = session.activeSurface,
              activeSurface === session.inputSurface,
              agentUi.traySurfaceId == activeSurface.id,
              !session.hasModalLayerOverlay,
              !session.hasCaretAnchoredOverlay else {
            return false
        }

        let mods = event.modifierFlags.intersection([.shift, .control, .option, .command])
        let lowerChar = event.charactersIgnoringModifiers?.lowercased()

        // Allow Alt+A and Ctrl+S to continue forwarding to omp while tray mode is active.
        if (mods == .option && lowerChar == "a") || (mods == .control && lowerChar == "s") {
            return false
        }

        let descriptors = agentUi.trayCardDescriptors
        guard !descriptors.isEmpty else {
            exitTrayMode()
            return false
        }

        // Left / Right arrow: move card focus in place + reveal offscreen card.
        if mods.isEmpty && (event.keyCode == 0x7B || event.keyCode == 0x7C) {
            let currentIdx = descriptors.firstIndex { $0.ref == agentUi.trayFocusedRef } ?? 0
            let nextIdx: Int
            if event.keyCode == 0x7B {
                nextIdx = max(0, currentIdx - 1)
            } else {
                nextIdx = min(descriptors.count - 1, currentIdx + 1)
            }
            let nextRef = descriptors[nextIdx].ref
            agentUi.trayFocusedRef = nextRef
            updateTrayCardHighlights()
            scrollTrayCardIntoView(ref: nextRef)
            return true
        }

        // Space: batch-gated multi-select toggle (swallowed as no-op on ineligible cards or when !batch).
        if mods.isEmpty && event.keyCode == 0x31 {
            if agentUi.trayBatchEnabled,
               let focusedRef = agentUi.trayFocusedRef,
               let desc = descriptors.first(where: { $0.ref == focusedRef }),
               desc.isBatchEligible {
                if agentUi.traySelectedRefs.contains(focusedRef) {
                    agentUi.traySelectedRefs.remove(focusedRef)
                } else {
                    agentUi.traySelectedRefs.insert(focusedRef)
                }
                invalidateDockForChromeUpdate()
            }
            return true
        }

        // Enter / Return: toggle peek if lookable, else invoke primary action if present.
        if mods.isEmpty && (event.keyCode == 0x24 || event.keyCode == 0x4C) {
            if let focusedRef = agentUi.trayFocusedRef,
               let desc = descriptors.first(where: { $0.ref == focusedRef }),
               let trayNodeId = agentUi.trayNodeId {
                if desc.look {
                    let nextPeek = (agentUi.trayPeekRef == focusedRef) ? "" : focusedRef
                    session.sendAction(surfaceId: activeSurface.id, nodeId: trayNodeId, rawAction: "tray.peek=\(nextPeek)")
                } else if let primary = desc.primaryAction {
                    session.sendAction(surfaceId: activeSurface.id, nodeId: primary.nodeId, rawAction: primary.action)
                }
            }
            return true
        }

        // Esc: layered unwind (selection -> peek -> tray mode).
        if mods.isEmpty && event.keyCode == 0x35 {
            if !agentUi.traySelectedRefs.isEmpty {
                agentUi.traySelectedRefs.removeAll()
                invalidateDockForChromeUpdate()
                return true
            }
            if agentUi.trayPeekRef != nil, let trayNodeId = agentUi.trayNodeId {
                session.sendAction(surfaceId: activeSurface.id, nodeId: trayNodeId, rawAction: "tray.peek=")
                return true
            }
            exitTrayMode()
            return true
        }

        // Ordinary printable typing exits tray mode and lets the character enter the composer.
        if mods.isDisjoint(with: [.command, .control, .option]),
           let chars = event.characters,
           chars.unicodeScalars.contains(where: { $0.value >= 0x20 && $0.value != 0x7F && !(0xF700...0xF8FF).contains($0.value) }) {
            exitTrayMode()
            return false
        }

        return false
    }

    // MARK: - Tray Helpers

    func makeTrayRailButton(
        title: String,
        tone: String?,
        sans: Bool,
        enabled: Bool,
        onClick: @escaping () -> Void
    ) -> NSView {
        let fg: NSColor
        let bg: NSColor
        let border: NSColor

        if !enabled {
            fg = TspPalette.dim.withAlphaComponent(0.55)
            bg = TspPalette.srgb(1, 1, 1, 0.02)
            border = TspPalette.borderMuted.withAlphaComponent(0.6)
        } else if tone == "error" {
            fg = TspPalette.error
            bg = TspPalette.error.withAlphaComponent(0.12)
            border = TspPalette.error.withAlphaComponent(0.4)
        } else if tone == "warning" {
            fg = TspPalette.warning
            bg = TspPalette.warning.withAlphaComponent(0.10)
            border = TspPalette.warning.withAlphaComponent(0.35)
        } else if tone == "accent" {
            fg = TspPalette.link
            bg = TspPalette.link.withAlphaComponent(0.12)
            border = TspPalette.link.withAlphaComponent(0.4)
        } else {
            fg = TspPalette.footerFg
            bg = TspPalette.pillBg
            border = TspPalette.border
        }

        let lbl = agentLabel(title, sans: sans, size: 11, weight: .medium, color: fg, compression: 750)
        let box = TspLabelAlignment.makePill(
            label: lbl,
            background: bg,
            border: border,
            cornerRadius: 5,
            horizontalPadding: 7,
            verticalPadding: 2.5,
            interactive: true,
            accessibilityLabel: title,
            compression: 750
        )
        if enabled, let interactive = box as? TspInteractiveBox {
            interactive.onFocusTerminal = { [weak self] in self?.restoreAppropriateFirstResponder() }
            interactive.onClick = { _ in onClick() }
        }
        return box
    }

    private func makeTrayUnreadBadge(_ text: String, sans: Bool) -> NSView {
        let lbl = agentLabel(text, sans: sans, size: 10, weight: .semibold, color: TspPalette.link, compression: 850)
        return TspLabelAlignment.makePill(
            label: lbl,
            background: TspPalette.link.withAlphaComponent(0.22),
            cornerRadius: 6,
            horizontalPadding: 5,
            verticalPadding: 1.5,
            compression: 850
        )
    }

    private static func trayStatusGlyph(status: String, tone: String?) -> TspGlyphView {
        switch status {
        case "running":
            return TspGlyphView(.pulseDot, color: TspPalette.link, side: 12)
        case "queued":
            return TspGlyphView(.ring(8), color: TspPalette.pending, side: 12)
        case "done":
            return TspGlyphView(.check, color: tone == "muted" ? TspPalette.muted : TspPalette.success, side: 12)
        case "failed":
            return TspGlyphView(.triangle, color: TspPalette.error, side: 12)
        case "stopped":
            return TspGlyphView(.square, color: TspPalette.muted, side: 12)
        default:
            return TspGlyphView(.dot(6), color: TspPalette.color(forTone: tone), side: 12)
        }
    }

    static func parsedTrayButton(
        _ btn: TspNode,
        in doc: TspDocument
    ) -> (nodeId: String, label: String, action: String?, tone: String?, enabled: Bool)? {
        guard !btn.isHidden else { return nil }
        let label = btn.props["label"]?.stringValue
            ?? btn.props["text"]?.stringValue
            ?? joinedTrayText(btn, in: doc)
        let act = btn.props["actions"]?["click"]?.stringValue
            ?? btn.props["act"]?.stringValue
            ?? btn.props["action"]?.stringValue
        let tone = btn.props["tone"]?.stringValue
        let disabled = btn.props["disabled"]?.boolValue == true
        return (nodeId: btn.id, label: label, action: act, tone: tone, enabled: !disabled && act != nil)
    }

    private static func firstTrayButtonAction(in card: TspNode, doc: TspDocument) -> (nodeId: String, action: String)? {
        for cid in card.children {
            guard let child = doc.node(cid), !child.isHidden else { continue }
            if child.role == "omp.tray.acts" || child.kind == "buttons" {
                for bid in child.children {
                    guard let btn = doc.node(bid),
                          let parsed = parsedTrayButton(btn, in: doc),
                          parsed.enabled,
                          let act = parsed.action else { continue }
                    return (nodeId: parsed.nodeId, action: act)
                }
            }
        }
        return nil
    }

    static func isTrayMetaTokenOrCostSegment(_ raw: String) -> Bool {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return true }
        let lower = s.lowercased()
        if lower.hasPrefix("$") || lower.hasPrefix("~$") {
            let digits = lower.drop { $0 == "~" || $0 == "$" }
            if let first = digits.first, first.isNumber { return true }
        }
        if lower.hasSuffix(" tok") || lower.hasSuffix(" tokens") || lower.hasSuffix(" token") {
            return true
        }
        return false
    }

    static func trayCardEffort(metaNode: TspNode, card: TspNode, in doc: TspDocument) -> String? {
        for candidate in [
            metaNode.props["effort"]?.stringValue,
            card.props["effort"]?.stringValue,
            card.props["thinking"]?.stringValue,
        ] {
            if let s = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                return s
            }
        }
        for container in [metaNode, card] {
            for cid in container.children {
                guard let child = doc.node(cid), !child.isHidden else { continue }
                if child.kind == "effort",
                   let level = child.props["level"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !level.isEmpty {
                    return level
                }
                if child.role == "omp.tray.effort" {
                    let s = joinedTrayText(child, in: doc).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !s.isEmpty { return s }
                }
            }
        }
        return nil
    }

    static func formattedTrayMeta(_ metaNode: TspNode, card: TspNode, in doc: TspDocument) -> String {
        let raw = joinedTrayText(metaNode, in: doc)
        var kept = raw
            .components(separatedBy: "·")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !isTrayMetaTokenOrCostSegment($0) }
        if let effort = trayCardEffort(metaNode: metaNode, card: card, in: doc) {
            let lowerEffort = effort.lowercased()
            let alreadyShown = kept.contains { seg in
                let lower = seg.lowercased()
                return lower == lowerEffort || lower.hasSuffix(":\(lowerEffort)")
            }
            if !alreadyShown {
                kept.append(effort)
            }
        }
        return kept.joined(separator: " · ")
    }

    private static func joinedTrayText(_ node: TspNode, in doc: TspDocument) -> String {
        if let text = node.props["text"]?.stringValue, !text.isEmpty {
            return text
        }
        if let spans = node.props["spans"]?.arrayValue {
            let joined = spans.compactMap { $0["t"]?.stringValue }.joined()
            if !joined.isEmpty { return joined }
        }
        let parts = node.children.compactMap { cid -> String? in
            guard let child = doc.node(cid), !child.isHidden else { return nil }
            let s = joinedTrayText(child, in: doc).trimmingCharacters(in: .whitespacesAndNewlines)
            return s.isEmpty ? nil : s
        }
        return parts.joined(separator: " · ")
    }

    private static func encodeRefArrayJSON(_ refs: [String]) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: refs, options: []),
              let str = String(data: data, encoding: .utf8) else { return nil }
        return str
    }
}
