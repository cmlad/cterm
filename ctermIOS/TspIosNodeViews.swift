import SwiftUI
import UIKit

struct TspIosNodeView: View {
    let nodeID: String
    let subtreeVersion: UInt64
    let document: TspDocument
    let surfaceID: String
    let session: TspSession
    let isBusy: Bool
    let widgetState: TspIosWidgetState?

    init(
        nodeID: String,
        subtreeVersion: UInt64 = 0,
        document: TspDocument,
        surfaceID: String,
        session: TspSession,
        isBusy: Bool,
        widgetState: TspIosWidgetState? = nil
    ) {
        self.nodeID = nodeID
        self.subtreeVersion = subtreeVersion
        self.document = document
        self.surfaceID = surfaceID
        self.session = session
        self.isBusy = isBusy
        self.widgetState = widgetState
    }

    var body: some View {
        let _ = subtreeVersion
        if let node = document.node(nodeID), !node.isHidden {
            render(node)
        }
    }

    @ViewBuilder
    private func render(_ node: TspNode) -> some View {
        let role = node.role ?? ""
        if role == "omp.editor-gap" || role == "omp.swipe.stamp" {
            EmptyView()
        } else if role == "omp.welcome" {
            TspIosWelcomeView(node: node, document: document)
        } else if role.hasPrefix("omp.notice.") {
            TspIosNoticeView(node: node, document: document)
        } else if role == "omp.recap" {
            TspIosRecapView(node: node, document: document)
        } else if TspIosCompactionView.isCompactionNode(node, in: document) {
            TspIosCompactionView(node: node, document: document)
        } else if node.kind == "section" && role.hasPrefix("omp.thinking") {
            TspIosThinkingView(
                node: node,
                document: document,
                surfaceID: surfaceID,
                session: session,
                isBusy: isBusy,
                widgetState: widgetState
            )
        } else if role == "omp.hud.activity" && node.kind == "row" {
            TspIosHudActivityView(
                node: node,
                document: document,
                surfaceID: surfaceID,
                session: session,
                isBusy: isBusy,
                widgetState: widgetState
            )
        } else if role == "omp.hud.seg" {
            TspIosHudSegView(node: node, document: document, surfaceID: surfaceID, session: session)
        } else if role == "omp.hud.jobs" && node.kind == "col" {
            TspIosHudJobsView(
                node: node,
                document: document,
                surfaceID: surfaceID,
                session: session,
                isBusy: isBusy,
                widgetState: widgetState
            )
        } else if role == "omp.error" && node.kind == "card" {
            TspIosErrorCardView(
                node: node,
                document: document,
                surfaceID: surfaceID,
                session: session,
                isBusy: isBusy,
                widgetState: widgetState
            )
        } else if role == "omp.assistant.rewound" {
            renderChildren(node)
                .opacity(0.6)
        } else if role == "omp.secret-paste.value" {
            TspIosSecretPasteView(node: node, document: document)
        } else if role == "omp.tray" {
            TspIosTrayView(
                node: node,
                subtreeVersion: node.subtreeVersion,
                document: document,
                surfaceID: surfaceID,
                session: session,
                isBusy: isBusy,
                widgetState: widgetState
            )
        } else if role == "omp.composer.to" {
            TspIosComposerToView(
                node: node,
                document: document,
                session: session
            )
        } else if role == "omp.fleet.receipt" && node.kind == "col" {
            TspIosFleetReceiptView(
                node: node,
                document: document,
                surfaceID: surfaceID,
                session: session
            )
        } else if role == "omp.fleet.sent" && node.kind == "row" {
            TspIosFleetSentView(
                node: node,
                document: document
            )
        } else if role == "omp.overlay.tape",
                  let tapeNode = Self.findDescendant(in: document, root: node, matching: { $0.role == "omp.tape" }) {
            TspIosTapeOverlayView(
                overlayNode: node,
                tapeNode: tapeNode,
                document: document,
                surfaceID: surfaceID,
                session: session
            )
        } else if role == "omp.composer.chip" {
            TspIosComposerChipView(
                node: node,
                subtreeVersion: node.subtreeVersion,
                blobVersion: session.blobVersion,
                document: document,
                surfaceID: surfaceID,
                session: session,
                isBusy: isBusy,
                widgetState: widgetState
            )
        } else if role == "omp.overlay.usage" {
            TspIosUsageOverlayView(
                node: node,
                document: document,
                surfaceID: surfaceID,
                session: session,
                isBusy: isBusy,
                widgetState: widgetState
            )
        } else if role == "omp.editor.ask" {
            renderAskShell(node)
        } else if role == "omp.ask.preview" && node.kind == "md" {
            TspIosMarkdownView(
                text: node.props["text"]?.textValue ?? "",
                marks: node.props["marks"]?.arrayValue ?? [],
                links: node.props["links"]?.arrayValue ?? [],
                cwd: node.props["cwd"]?.stringValue,
                nodeID: node.id,
                surfaceID: surfaceID,
                session: session,
                widgetState: widgetState
            )
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(Color.white.opacity(0.06))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        } else if role == "omp.ask.open" {
            VStack(alignment: .leading, spacing: 10) {
                renderChildren(node)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(Color(red: 0.10, green: 0.10, blue: 0.105))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color.white.opacity(0.08), lineWidth: 1))
        } else if role == "omp.ask.question" && node.kind == "md" {
            TspIosMarkdownView(
                text: node.props["text"]?.textValue ?? "",
                marks: node.props["marks"]?.arrayValue ?? [],
                links: node.props["links"]?.arrayValue ?? [],
                cwd: node.props["cwd"]?.stringValue,
                nodeID: node.id,
                surfaceID: surfaceID,
                session: session,
                widgetState: widgetState
            )
        } else if role == "omp.tool.chip" && node.kind == "text" {
            Text(Self.plainText(of: node))
                .font(TspIosPalette.monoFont(size: 11.5))
                .foregroundStyle(TspIosPalette.muted)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(TspIosPalette.pillBg)
                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
        } else if role == "omp.tool.error" && node.kind == "text" {
            Text(Self.plainText(of: node))
                .font(TspIosPalette.monoFont(size: 11.5))
                .foregroundStyle(TspIosPalette.error)
                .textSelection(.enabled)
        } else if role == "omp.tool.notice" || role == "omp.tool.context" || role == "omp.tool.elided" || role == "omp.run.caption" {
            TspIosTextView(node: node, defaultSize: 12, defaultColor: TspIosPalette.muted)
        } else if role == "omp.tool.stats" || role == "omp.run.facts" {
            TspIosTextView(node: node, defaultSize: 12, defaultColor: TspIosPalette.dim)
        } else if role == "omp.editor" || role.hasPrefix("omp.editor.") {
            TspIosComposerCardView(
                node: node,
                subtreeVersion: node.subtreeVersion,
                document: document,
                surfaceID: surfaceID,
                session: session,
                isBusy: isBusy,
                widgetState: widgetState
            )
        } else if role == "omp.composer.context" {
            TspIosContextMeterView(node: node, compact: true)
        } else if role == "omp.turn.usage" || role == "omp.user.tools" {
            TspIosTurnMetaRowView(
                node: node,
                document: document,
                surfaceID: surfaceID,
                session: session,
                isBusy: isBusy,
                widgetState: widgetState
            )
        } else {
            renderByKind(node)
        }
    }

    @ViewBuilder
    private func renderAskShell(_ node: TspNode) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            renderChildren(node)
        }
        .padding(12)
        .background(TspIosPalette.editorBg)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(TspIosPalette.border, lineWidth: 1)
        )
    }

    @ViewBuilder
    private func renderByKind(_ node: TspNode) -> some View {
        switch node.kind {
        case "col":
            let spacing = Self.gapPoints(node.props["gap"]?.stringValue)
            if node.role == "omp.assistant" {
                let visible = node.children.compactMap { document.node($0) }.filter {
                    Self.hasVisibleContent($0, in: document, inDock: false)
                }
                let usageChild = visible.first(where: { $0.role == "omp.turn.usage" })
                let bodyChildren = visible.filter { $0.role != "omp.turn.usage" }
                VStack(alignment: .leading, spacing: spacing) {
                    ForEach(bodyChildren, id: \.id) { child in
                        TspIosNodeView(
                            nodeID: child.id,
                            subtreeVersion: child.subtreeVersion,
                            document: document,
                            surfaceID: surfaceID,
                            session: session,
                            isBusy: isBusy,
                            widgetState: widgetState
                        )
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .overlay(alignment: .topTrailing) {
                    if let usageChild {
                        TspIosTurnActionOverlayView(
                            node: usageChild,
                            backgroundColor: TspIosPalette.canvasBg,
                            copyOnly: true,
                            document: document,
                            surfaceID: surfaceID,
                            session: session
                        )
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: spacing) {
                    if let title = node.props["title"]?.textValue, !title.isEmpty {
                        TspIosPalette.richText(title, font: TspIosPalette.bodyFont(size: 13, weight: .semibold), color: TspIosPalette.muted)
                    }
                    renderChildren(node)
                }
            }

        case "scroll":
            let spacing = Self.gapPoints(node.props["gap"]?.stringValue)
            let maxH = node.props["maxHeight"]?.numberValue.map { CGFloat($0) } ?? 320
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: spacing) {
                    renderChildren(node)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: maxH)

        case "section":
            TspIosSectionView(
                node: node,
                subtreeVersion: node.subtreeVersion,
                document: document,
                surfaceID: surfaceID,
                session: session,
                isBusy: isBusy,
                widgetState: widgetState
            )

        case "row":
            let spacing = Self.gapPoints(node.props["gap"]?.stringValue)
            let isJustifyEnd = node.role != "omp.user.badges" && node.props["justify"]?.stringValue == "end"
            let isWrap = node.props["wrap"]?.boolValue == true
            let alignment: VerticalAlignment = switch node.props["align"]?.stringValue {
            case "start": .top
            case "end": .bottom
            default: .center
            }
            if let clickAction = node.props["actions"]?["click"]?.stringValue, !clickAction.isEmpty {
                Button {
                    TspIosInteractions.triggerButton(node: node, surfaceID: surfaceID, session: session)
                } label: {
                    HStack(alignment: alignment, spacing: spacing) {
                        if isJustifyEnd { Spacer(minLength: 0) }
                        renderChildren(node)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(TspIosPalette.pillBg)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
            } else if node.role == "omp.working" {
                renderWorkingRow(node, spacing: spacing)
            } else if isWrap {
                TspIosFlowLayout(horizontalSpacing: spacing, verticalSpacing: 4) {
                    renderChildren(node)
                }
            } else {
                HStack(alignment: alignment, spacing: spacing) {
                    if isJustifyEnd { Spacer(minLength: 0) }
                    renderChildren(node)
                }
            }

        case "card":
            let isUser = node.role == "omp.user" || node.role == "user" || node.props["tone"]?.stringValue == "user"
            let tone = isUser ? "user" : node.props["tone"]?.stringValue
            let isCollapsible = !isUser && (node.props["collapsible"]?.boolValue == true || node.props["collapsed"] != nil)
            let isCollapsed = isCollapsible && session.effectiveCollapsed(node: node, defaultValue: node.props["collapsed"]?.boolValue ?? false)
            let visibleChildren = node.children.compactMap { document.node($0) }.filter {
                Self.hasVisibleContent($0, in: document, inDock: false)
            }
            let bodyChildren = isUser ? visibleChildren.filter { $0.role != "omp.user.tools" } : visibleChildren
            let toolsChild = isUser ? visibleChildren.first(where: { $0.role == "omp.user.tools" }) : nil

            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 6) {
                    if let headSpans = node.props["head"]?.arrayValue, !headSpans.isEmpty {
                        if isCollapsible {
                            Button {
                                session.toggleFold(surfaceId: surfaceID, nodeId: node.id, key: node.siblingKey, currentlyCollapsed: isCollapsed)
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(TspIosPalette.muted)
                                    TspIosPalette.styledSpansText(headSpans, baseSize: 12.5, baseColor: TspIosPalette.muted, defaultWeight: .medium)
                                    Spacer(minLength: 0)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        } else {
                            TspIosPalette.styledSpansText(headSpans, baseSize: 12.5, baseColor: TspIosPalette.muted, defaultWeight: .medium)
                        }
                    } else if let head = node.props["head"]?.stringValue, !head.isEmpty {
                        if isCollapsible {
                            Button {
                                session.toggleFold(surfaceId: surfaceID, nodeId: node.id, key: node.siblingKey, currentlyCollapsed: isCollapsed)
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(TspIosPalette.muted)
                                    TspIosPalette.richText(head, font: TspIosPalette.bodyFont(size: 12.5, weight: .semibold), color: TspIosPalette.muted)
                                    Spacer(minLength: 0)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        } else {
                            TspIosPalette.richText(head, font: TspIosPalette.bodyFont(size: 12.5, weight: .semibold), color: TspIosPalette.muted)
                        }
                    }
                    if !isCollapsed {
                        ForEach(bodyChildren, id: \.id) { child in
                            TspIosNodeView(
                                nodeID: child.id,
                                subtreeVersion: child.subtreeVersion,
                                document: document,
                                surfaceID: surfaceID,
                                session: session,
                                isBusy: isBusy,
                                widgetState: widgetState
                            )
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, isUser ? 10 : 11)
                .padding(.top, isUser ? 9 : 8)
                .padding(.bottom, isUser ? 8 : 8)
                .background(TspIosPalette.cardBackground(forTone: tone))
                .clipShape(RoundedRectangle(cornerRadius: isUser ? 10 : 8, style: .continuous))
                .overlay {
                    if !isUser {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(TspIosPalette.cardBorder(forTone: tone), lineWidth: 1)
                    }
                }

            }
            .overlay(alignment: .topTrailing) {
                if let toolsChild {
                    TspIosTurnActionOverlayView(
                        node: toolsChild,
                        backgroundColor: TspIosPalette.cardBackground(forTone: tone),
                        copyOnly: false,
                        document: document,
                        surfaceID: surfaceID,
                        session: session
                    )
                    .padding(.trailing, 4)
                    .padding(.top, 3)
                }
            }

        case "rule":
            Divider().overlay(TspIosPalette.borderMuted)

        case "spacer":
            EmptyView()

        case "empty":
            let emptyText = (node.props["text"]?.textValue ?? node.props["title"]?.textValue ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !emptyText.isEmpty {
                Text(emptyText)
                    .font(TspIosPalette.bodyFont(size: 13))
                    .foregroundStyle(TspIosPalette.muted)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 12)
            }

        case "text":
            TspIosTextView(node: node)

        case "md":
            TspIosMarkdownView(
                text: node.props["text"]?.textValue ?? "",
                marks: node.props["marks"]?.arrayValue ?? [],
                links: node.props["links"]?.arrayValue ?? [],
                cwd: node.props["cwd"]?.stringValue,
                nodeID: node.id,
                surfaceID: surfaceID,
                session: session,
                widgetState: widgetState
            )

        case "doc":
            TspIosDocView(
                node: node,
                surfaceID: surfaceID,
                session: session,
                widgetState: widgetState
            )

        case "code", "shell":
            TspIosCodeBlockView(node: node, session: session)

        case "diff":
            TspIosDiffView(
                diffText: node.props["text"]?.textValue ?? node.props["code"]?.textValue ?? "",
                path: node.props["path"]?.stringValue,
                previewLines: node.props["preview"]?["lines"]?.intValue,
                nodeID: node.id,
                session: session
            )

        case "ansi":
            TspIosAnsiView(node: node, session: session)

        case "chart":
            TspIosChartView(node: node, surfaceID: surfaceID, session: session)

        case "tool":
            TspIosToolView(
                node: node,
                subtreeVersion: node.subtreeVersion,
                document: document,
                surfaceID: surfaceID,
                session: session,
                isBusy: isBusy,
                widgetState: widgetState
            )

        case "checklist":
            TspIosFullChecklistView(node: node, widgetState: widgetState)

        case "agent":
            TspIosFullAgentCardView(
                node: node,
                subtreeVersion: node.subtreeVersion,
                document: document,
                surfaceID: surfaceID,
                session: session,
                isBusy: isBusy,
                widgetState: widgetState
            )

        case "icon":
            TspIosIconView(node: node)

        case "kbd":
            EmptyView()

        case "effort":
            TspIosEffortGlyphView(node: node)

        case "rate":
            Text(Self.formattedRate(node))
                .font(TspIosPalette.digitFont(size: 12, weight: .regular))
                .foregroundStyle(TspIosPalette.muted)
                .lineLimit(1)

        case "meter", "progress":
            TspIosMeterBarView(node: node)

        case "spinner":
            TspIosBrailleSpinnerView(tone: node.props["tone"]?.stringValue ?? "accent", size: 13)

        case "shimmer":
            TspIosActivityAtomView(node: node)

        case "elapsed":
            TspIosElapsedView(node: node, size: 12, color: TspIosPalette.dim)

        case "status":
            HStack(alignment: .center, spacing: 8) {
                renderChildren(node)
            }

        case "seg":
            TspIosSegView(node: node, widgetState: widgetState)

        case "kv":
            TspIosKVView(node: node)

        case "stats":
            TspIosStatsView(node: node)

        case "rows":
            TspIosRowsView(node: node)

        case "table":
            TspIosTableView(node: node)

        case "tree":
            TspIosTreeView(node: node, surfaceID: surfaceID, session: session)

        case "json":
            TspIosJsonTreeView(node: node, widgetState: widgetState)

        case "badge":
            let label = node.props["text"]?.textValue ?? node.props["label"]?.textValue ?? ""
            let tone = node.props["tone"]?.stringValue
            let color = TspIosPalette.color(forTone: tone)
            TspIosPalette.richText(label, font: TspIosPalette.bodyFont(size: 12, weight: .medium), color: color)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(color.opacity(0.14))
                .clipShape(Capsule())

        case "image":
            TspIosImageView(node: node, blobVersion: session.blobVersion, session: session)

        case "list":
            TspIosListView(
                node: node,
                subtreeVersion: node.subtreeVersion,
                document: document,
                surfaceID: surfaceID,
                session: session
            )

        case "item":
            TspIosItemView(node: node, document: document, surfaceID: surfaceID, session: session)

        case "tabs":
            TspIosTabsView(node: node, surfaceID: surfaceID, session: session)

        case "button":
            TspIosButtonView(node: node, surfaceID: surfaceID, session: session)

        case "menu":
            TspIosMenuView(node: node, surfaceID: surfaceID, session: session)

        case "buttons":
            HStack(spacing: 8) {
                if let items = node.props["items"]?.arrayValue {
                    ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                        let label = item["label"]?.textValue ?? item["text"]?.textValue ?? "Action"
                        let action = item["action"]?.stringValue ?? item["id"]?.stringValue ?? label
                        let tone = item["tone"]?.stringValue
                        let color = TspIosPalette.color(forTone: tone)
                        Button {
                            session.sendAction(surfaceId: surfaceID, nodeId: node.id, rawAction: action, item: item)
                        } label: {
                            TspIosPalette.richText(label, font: TspIosPalette.bodyFont(size: 14, weight: .medium), color: color)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(TspIosPalette.pillBg)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .stroke(TspIosPalette.border, lineWidth: 1)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                renderChildren(node)
            }

        case "editor", "input":
            TspIosComposerView(surfaceID: surfaceID, node: node, session: session, isBusy: isBusy)

        case "picker":
            TspIosPickerView(node: node, version: node.version, surfaceID: surfaceID, session: session)

        case "overlay":
            VStack(alignment: .leading, spacing: 8) {
                if let title = node.props["title"]?.textValue, !title.isEmpty {
                    HStack {
                        TspIosPalette.richText(title, font: TspIosPalette.bodyFont(size: 16, weight: .semibold), color: TspIosPalette.fg)
                        Spacer()
                        Button {
                            session.sendRawPty(Data([0x1B]))
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 18))
                                .foregroundStyle(TspIosPalette.muted)
                        }
                        .buttonStyle(.plain)
                    }
                }
                renderChildren(node)
            }
            .padding(14)
            .background(TspIosPalette.overlayBg)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(TspIosPalette.border, lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.45), radius: 18, y: 8)

        case "toast":
            let text = node.props["text"]?.textValue ?? node.props["message"]?.textValue ?? ""
            let sub = node.props["sub"]?.textValue
            let tone = node.props["tone"]?.stringValue
            let actionLabel = node.props["action"]?["label"]?.textValue
            let actionAct = node.props["action"]?["act"]?.stringValue
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("copied") {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        TspIosPalette.richText(text, font: TspIosPalette.bodyFont(size: 13, weight: .medium), color: TspIosPalette.fg)
                        if let sub, !sub.isEmpty {
                            TspIosPalette.richText(sub, font: TspIosPalette.bodyFont(size: 11.5), color: TspIosPalette.muted)
                        }
                    }
                    if let actionLabel, let actionAct, !actionAct.isEmpty {
                        Button {
                            session.sendAction(surfaceId: surfaceID, nodeId: node.id, rawAction: actionAct)
                        } label: {
                            Text(actionLabel)
                                .font(TspIosPalette.bodyFont(size: 12, weight: .semibold))
                                .foregroundStyle(TspIosPalette.accent)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(TspIosPalette.overlayBg)
                .clipShape(Capsule())
                .overlay(Capsule().stroke(TspIosPalette.color(forTone: tone).opacity(0.55), lineWidth: 1))
            }

        default:
            TspIosFallbackNodeView(
                node: node,
                subtreeVersion: node.subtreeVersion,
                document: document,
                surfaceID: surfaceID,
                session: session,
                isBusy: isBusy,
                widgetState: widgetState
            )
        }
    }

    static func cleanedWorkingChildren(for node: TspNode, in document: TspDocument) -> [TspNode] {
        var rawChildren = node.children.compactMap { document.node($0) }.filter { child in
            Self.hasVisibleContent(child, in: document, inDock: true)
        }
        // Mirror macOS `buildStack`: drop `omp.working.sep` and `omp.working.label` when label is empty.
        let hasWorkingLabel = rawChildren.contains { child in
            child.role == "omp.working.label"
                && !plainText(of: child).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if !hasWorkingLabel {
            rawChildren.removeAll { $0.role == "omp.working.sep" || $0.role == "omp.working.label" }
        }
        // Drop leading, trailing, or consecutive `omp.working.sep` dots, and never put a `·` directly
        // after a bare spinner when there is no elapsed timer between them.
        var cleaned: [TspNode] = []
        for child in rawChildren {
            if child.role == "omp.working.sep" {
                guard let last = cleaned.last,
                      last.role != "omp.working.sep",
                      last.kind != "spinner" else { continue }
            }
            cleaned.append(child)
        }
        while cleaned.last?.role == "omp.working.sep" {
            cleaned.removeLast()
        }
        return cleaned
    }

    @ViewBuilder
    private func renderWorkingRow(_ node: TspNode, spacing: CGFloat) -> some View {
        let cleaned = Self.cleanedWorkingChildren(for: node, in: document)
        HStack(alignment: .center, spacing: spacing) {
            ForEach(cleaned, id: \.id) { child in
                TspIosNodeView(
                    nodeID: child.id,
                    subtreeVersion: child.subtreeVersion,
                    document: document,
                    surfaceID: surfaceID,
                    session: session,
                    isBusy: isBusy,
                    widgetState: widgetState
                )
            }
        }
    }

    @ViewBuilder
    private func renderChildren(_ node: TspNode) -> some View {
        let isHorizontal = node.kind == "row"
        ForEach(node.children, id: \.self) { childID in
            if let child = document.node(childID) {
                if isHorizontal && child.kind == "spacer" && !child.isHidden {
                    Spacer(minLength: 4)
                } else if Self.hasVisibleContent(child, in: document, inDock: false) {
                    TspIosNodeView(
                        nodeID: childID,
                        subtreeVersion: child.subtreeVersion,
                        document: document,
                        surfaceID: surfaceID,
                        session: session,
                        isBusy: isBusy,
                        widgetState: widgetState
                    )
                }
            }
        }
    }

    /// Mirrors macOS `TspSurfaceView.hasVisibleContent` so empty layout containers, collapsed
    /// placeholders, desktop keyboard-shortcut badges, and bare vertical spacers never leave voids.
    static func hasVisibleContent(_ node: TspNode, in doc: TspDocument, inDock: Bool) -> Bool {
        guard !node.isHidden,
              node.role != "omp.editor-gap",
              node.role != "omp.working.stop" else { return false }
        if !inDock && node.role == "omp.composer.context" {
            return false
        }
        if node.kind == "spacer" || node.kind == "kbd" {
            return false
        }
        if node.role == "omp.welcome"
            || node.role == "omp.tray"
            || node.role == "omp.composer.to"
            || node.role == "omp.composer.chip"
            || node.role == "omp.overlay.tape"
            || node.role == "omp.editor"
            || node.role?.hasPrefix("omp.editor.") == true
            || node.role?.hasPrefix("omp.notice.") == true {
            return true
        }
        switch node.kind {
        case "col", "row", "scroll", "buttons", "status":
            if let title = node.props["title"]?.textValue,
               !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               node.role != "omp.assistant" {
                return true
            }
            return node.children.contains { cid in
                guard let child = doc.node(cid) else { return false }
                return hasVisibleContent(child, in: doc, inDock: inDock)
            }
        case "card":
            if let headSpans = node.props["head"]?.arrayValue,
               headSpans.contains(where: { !($0["t"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                return true
            }
            if let head = node.props["head"]?.stringValue, !head.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return true
            }
            if let title = node.props["title"]?.stringValue, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return true
            }
            return node.children.contains { cid in
                guard let child = doc.node(cid) else { return false }
                return hasVisibleContent(child, in: doc, inDock: inDock)
            }
        case "icon":
            let name = node.props["name"]?.stringValue ?? ""
            return TspPalette.symbolName(forIcon: name) != nil
        case "md":
            let t = (node.props["text"]?.textValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return !t.isEmpty
        case "text", "shimmer":
            let t = (node.props["text"]?.textValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let hasSpans = (node.props["spans"]?.arrayValue ?? []).contains {
                !($0["t"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            return !t.isEmpty || hasSpans
        case "elapsed":
            return !TspIosElapsedView.formattedText(for: node).isEmpty
        case "empty":
            let t = (node.props["text"]?.textValue ?? node.props["title"]?.textValue ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return !t.isEmpty
        case "checklist":
            if let items = node.props["items"]?.arrayValue, !items.isEmpty { return true }
            if let phases = node.props["phases"]?.arrayValue {
                return phases.contains { !($0["items"]?.arrayValue ?? []).isEmpty }
            }
            return false
        case "rows":
            let lines = node.props["lines"]?.arrayValue ?? node.props["rows"]?.arrayValue ?? []
            return !lines.isEmpty
        case "kv", "stats":
            let items = node.props["items"]?.arrayValue ?? node.props["entries"]?.arrayValue ?? []
            return !items.isEmpty
        case "section":
            let headNodeID = sectionHeadNode(node, in: doc)?.id
            if headNodeID != nil {
                if let headNode = doc.node(headNodeID!), hasVisibleContent(headNode, in: doc, inDock: inDock) {
                    return true
                }
            } else if let title = node.props["title"]?.textValue ?? node.props["head"]?.textValue,
                      !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return true
            }
            return node.children.contains { cid in
                guard cid != headNodeID, let child = doc.node(cid) else { return false }
                return hasVisibleContent(child, in: doc, inDock: inDock)
            }
        default:
            return true
        }
    }

    static func sectionHeadNode(_ node: TspNode, in doc: TspDocument) -> TspNode? {
        if let headId = node.props["head"]?.stringValue, !headId.isEmpty, let headNode = doc.node(headId) {
            return headNode
        }
        return node.children.compactMap { doc.node($0) }.first { $0.props["key"]?.stringValue == "head" }
    }

    static func gapPoints(_ raw: String?) -> CGFloat {
        switch raw {
        case "none": return 0
        case "xs": return 4
        case "sm": return 6
        case "md": return 10
        case "lg": return 14
        default: return 6
        }
    }

    static func plainText(of node: TspNode) -> String {
        if let spans = node.props["spans"]?.arrayValue, !spans.isEmpty {
            return spans.compactMap { $0["t"]?.stringValue }.joined()
        }
        return node.props["text"]?.stringValue ?? ""
    }

    static func findDescendant(in doc: TspDocument, root: TspNode, matching: (TspNode) -> Bool) -> TspNode? {
        if matching(root) { return root }
        for cid in root.children {
            guard let child = doc.node(cid), !child.isHidden else { continue }
            if let found = findDescendant(in: doc, root: child, matching: matching) {
                return found
            }
        }
        return nil
    }

    static func formattedRate(_ node: TspNode) -> String {
        if let label = node.props["label"]?.textValue, !label.isEmpty { return label }
        if let text = node.props["text"]?.textValue, !text.isEmpty { return text }
        if let value = node.props["value"]?.numberValue {
            let unit = node.props["unit"]?.stringValue ?? "tok/s"
            return value >= 100 ? "\(Int(value.rounded())) \(unit)" : String(format: "%.1f %@", value, unit)
        }
        return ""
    }
}

// MARK: - Unified Mobile omp Welcome & Notice Views

/// Flat, understated welcome header matching macOS `buildWelcome`: `omp <version>` on line 1,
/// inline-markdown tip below, zero giant bordered card or empty SVG box.
private struct TspIosWelcomeView: View {
    let node: TspNode
    let document: TspDocument

    var body: some View {
        let wordmark = TspIosNodeView.findDescendant(in: document, root: node) { $0.role == "omp.welcome.wordmark" }
            .map(TspIosNodeView.plainText) ?? "omp"
        let version = TspIosNodeView.findDescendant(in: document, root: node) { $0.role == "omp.welcome.version" }
            .map(TspIosNodeView.plainText) ?? ""
        let tip = TspIosNodeView.findDescendant(in: document, root: node) { $0.role == "omp.welcome.tip-text" }
            .map(TspIosNodeView.plainText) ?? ""
        let header = version.isEmpty ? wordmark : "\(wordmark) \(version)"

        VStack(alignment: .leading, spacing: 5) {
            Text(header)
                .font(TspIosPalette.bodyFont(size: 13, weight: .medium))
                .foregroundStyle(TspIosPalette.muted)
            if !tip.isEmpty {
                TspIosPalette.inlineMarkdownText(tip, size: 13.5, color: TspIosPalette.dim, weight: .regular)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 4)
        .padding(.vertical, 6)
    }
}

private struct TspIosNoticeView: View {
    let node: TspNode
    let document: TspDocument

    var body: some View {
        let children = node.children.compactMap { document.node($0) }.filter { !$0.isHidden }
        let iconNode = children.first { $0.kind == "icon" }
        let textNode = children.first { $0.kind == "text" || $0.kind == "md" }

        HStack(alignment: .top, spacing: 8) {
            if let iconNode {
                TspIosIconView(node: iconNode, size: 13)
                    .padding(.top, 2)
            }
            if let textNode {
                TspIosTextView(node: textNode, defaultSize: 13, defaultColor: TspIosPalette.muted)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
    }
}

// MARK: - Unified Mobile omp Composer Card

/// Single cohesive floating composer card for `omp.editor` / `omp.editor.*`:
/// - 2pt context hairline along the top edge (like `tern` phone)
/// - Optional mode badges & attachment chips
/// - Growing multiline UITextView
/// - Clean single bottom toolbar row inside the card: [Stop] [Model] [Effort] … [Rate] [Context%] [Cost] [Send]
/// Suppresses duplicate `omp.composer.send` (`Send ↵`) and desktop `kbd` hints (`⇧⇥`).
private struct TspIosComposerCardView: View {
    let node: TspNode
    let subtreeVersion: UInt64
    let document: TspDocument
    let surfaceID: String
    let session: TspSession
    let isBusy: Bool
    var widgetState: TspIosWidgetState? = nil

    @State private var coordinator: TspIosComposerCoordinator?
    @State private var hasLocalText = false

    var body: some View {
        let _ = subtreeVersion
        let directChildren = node.children.compactMap { document.node($0) }.filter { !$0.isHidden }
        let contextNode = directChildren.first { $0.role == "omp.composer.context" }
        let lineNode = directChildren.first { $0.role == "omp.composer.line" }
        let barNode = directChildren.first { $0.role == "omp.composer.bar" }
        let extraTopNodes = directChildren.filter { child in
            child.role != "omp.composer.context"
                && child.role != "omp.composer.line"
                && child.role != "omp.composer.bar"
                && child.role != "omp.editor-gap"
                && child.kind != "spacer"
        }

        let lineChildren = (lineNode?.children ?? []).compactMap { document.node($0) }.filter { !$0.isHidden }
        let modeNodes = lineChildren.filter {
            let r = $0.role ?? ""
            return r == "omp.composer.mode" || r.hasPrefix("omp.composer.mode-")
        }
        let editorNode = lineChildren.first { ($0.kind == "editor" || $0.kind == "input") && $0.role != "omp.composer.dictation" }
            ?? TspIosNodeView.findDescendant(in: document, root: node) { ($0.kind == "editor" || $0.kind == "input") && $0.role != "omp.composer.dictation" }

        let programText = editorNode?.props["text"]?.stringValue ?? editorNode?.props["value"]?.stringValue ?? ""
        let canSend = !programText.isEmpty || hasLocalText

        VStack(alignment: .leading, spacing: 6) {
            ForEach(extraTopNodes, id: \.id) { extra in
                TspIosNodeView(
                    nodeID: extra.id,
                    subtreeVersion: extra.subtreeVersion,
                    document: document,
                    surfaceID: surfaceID,
                    session: session,
                    isBusy: isBusy
                )
            }

            VStack(alignment: .leading, spacing: 0) {
                if !modeNodes.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(modeNodes, id: \.id) { modeNode in
                            TspIosNodeView(
                                nodeID: modeNode.id,
                                subtreeVersion: modeNode.subtreeVersion,
                                document: document,
                                surfaceID: surfaceID,
                                session: session,
                                isBusy: isBusy
                            )
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
                }

                if let editorNode {
                    TspIosComposerView(
                        surfaceID: surfaceID,
                        node: editorNode,
                        session: session,
                        isBusy: isBusy,
                        embedded: true,
                        onCoordinatorReady: { coord in
                            coordinator = coord
                        },
                        onHasTextChanged: { present in
                            hasLocalText = present
                        }
                    )
                    .padding(.horizontal, 6)
                    .padding(.top, 4)
                    .padding(.bottom, 2)
                }

                composerToolbar(
                    barNode: barNode,
                    contextNode: contextNode,
                    canSend: canSend
                )
                .padding(.horizontal, 10)
                .padding(.top, 4)
                .padding(.bottom, 8)
            }
            .background(TspIosPalette.editorBg)
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .stroke(
                        node.role == "omp.editor.btw" ? TspIosPalette.link.opacity(0.6) : TspIosPalette.border,
                        lineWidth: 1
                    )
            )
        }
    }

    @ViewBuilder
    private func composerToolbar(
        barNode: TspNode?,
        contextNode: TspNode?,
        canSend: Bool
    ) -> some View {
        let barChildren = (barNode?.children ?? []).compactMap { document.node($0) }.filter { child in
            !child.isHidden && child.role != "omp.composer.send"
        }
        let modelNode = barChildren.first { $0.role == "omp.composer.model" }
        let effortNode = barChildren.first { $0.role == "omp.composer.effort" }
        let rateNode = barChildren.first { $0.role == "omp.composer.rate" }
        let usageNode = barChildren.first { $0.role == "omp.composer.usage" }

        HStack(alignment: .center, spacing: 8) {
            if isBusy {
                Button {
                    if let coordinator, coordinator.isAttached {
                        coordinator.interrupt()
                    } else {
                        session.interrupt()
                    }
                } label: {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 30, height: 30)
                        .background(TspIosPalette.error)
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Interrupt")
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .center, spacing: 6) {
                    if let modelNode {
                        TspIosComposerModelChip(
                            node: modelNode,
                            subtreeVersion: modelNode.subtreeVersion,
                            document: document,
                            surfaceID: surfaceID,
                            session: session
                        )
                    }
                    if let effortNode {
                        TspIosComposerEffortChip(
                            node: effortNode,
                            document: document,
                            surfaceID: surfaceID,
                            session: session
                        )
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            let rateText = rateNode.map { TspIosNodeView.formattedRate($0) } ?? ""
            let ctxLabel = contextNode?.props["label"]?.textValue ?? ""
            let rawUsage = usageNode.map { TspIosNodeView.plainText(of: $0).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
            HStack(alignment: .center, spacing: 5) {
                if !rateText.isEmpty {
                    Text(rateText)
                        .font(TspIosPalette.digitFont(size: 12, weight: .regular))
                        .foregroundStyle(TspIosPalette.footerFg)
                        .lineLimit(1)
                }

                if !ctxLabel.isEmpty {
                    if !rateText.isEmpty {
                        Text("·")
                            .font(TspIosPalette.digitFont(size: 12, weight: .regular))
                            .foregroundStyle(TspIosPalette.dim)
                    }
                    let val = contextNode?.props["value"]?.numberValue ?? 0
                    let color: Color = val > 0.85 ? TspIosPalette.error : (val > 0.65 ? TspIosPalette.warning : TspIosPalette.muted)
                    Text(ctxLabel)
                        .font(TspIosPalette.digitFont(size: 12, weight: .regular))
                        .foregroundStyle(color)
                        .lineLimit(1)
                }

                if !rawUsage.isEmpty {
                    if !rateText.isEmpty || !ctxLabel.isEmpty {
                        Text("·")
                            .font(TspIosPalette.digitFont(size: 12, weight: .regular))
                            .foregroundStyle(TspIosPalette.dim)
                    }
                    TspIosPalette.richText(
                        TspTextFormatter.formatCostUsageText(rawUsage),
                        font: TspIosPalette.digitFont(size: 12, weight: .regular),
                        color: TspIosPalette.muted
                    )
                    .lineLimit(1)
                }

                Button {
                    if let coordinator, coordinator.isAttached {
                        coordinator.submit()
                    } else if canSend {
                        session.sendRawPty(Data([0x0D]))
                    }
                } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(canSend ? Color.black : TspIosPalette.muted)
                        .frame(width: 30, height: 30)
                        .background(canSend ? TspIosPalette.fg : TspIosPalette.pillBg)
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Send")
            }
            .fixedSize(horizontal: true, vertical: false)
        }
    }
}

private struct TspIosComposerModelChip: View {
    let node: TspNode
    // The retained node and document keep their identity on model-name updates.
    let subtreeVersion: UInt64
    let document: TspDocument
    let surfaceID: String
    let session: TspSession

    var body: some View {
        let _ = subtreeVersion
        let children = node.children.compactMap { document.node($0) }.filter { !$0.isHidden }
        let name = children
            .filter { $0.kind == "text" }
            .map(TspIosNodeView.plainText)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let effortChild = children.first { $0.kind == "effort" }
        let label = name.isEmpty ? "Model" : name

        Button {
            TspIosInteractions.triggerButton(node: node, surfaceID: surfaceID, session: session)
        } label: {
            HStack(spacing: 5) {
                if let effortChild {
                    TspIosEffortGlyphView(node: effortChild)
                } else {
                    Image(systemName: "sparkle")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(TspIosPalette.muted)
                }
                Text(label)
                    .font(TspIosPalette.bodyFont(size: 12.5, weight: .medium))
                    .foregroundStyle(TspIosPalette.fg)
                    .lineLimit(1)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(TspIosPalette.pillBg)
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

private struct TspIosComposerEffortChip: View {
    let node: TspNode
    let document: TspDocument
    let surfaceID: String
    let session: TspSession

    var body: some View {
        let children = node.children.compactMap { document.node($0) }.filter { !$0.isHidden }
        let effortNode = children.first { $0.kind == "effort" }
        let textLabel = children
            .first { $0.kind == "text" }
            .map(TspIosNodeView.plainText)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let levelText = (textLabel?.isEmpty == false ? textLabel : nil)
            ?? effortNode?.props["level"]?.stringValue
            ?? "auto"

        Button {
            TspIosInteractions.triggerButton(node: node, surfaceID: surfaceID, session: session)
        } label: {
            HStack(spacing: 4) {
                if let effortNode {
                    TspIosEffortGlyphView(node: effortNode)
                }
                Text(levelText)
                    .font(TspIosPalette.bodyFont(size: 12.5, weight: .regular))
                    .foregroundStyle(TspIosPalette.accent)
                    .lineLimit(1)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(TspIosPalette.pillBg)
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

private struct TspIosContextHairlineView: View {
    let node: TspNode

    var body: some View {
        let value = max(0, min(1, node.props["value"]?.numberValue ?? 0))
        let fill: Color = value > 0.85 ? TspIosPalette.error : (value > 0.65 ? TspIosPalette.warning : TspIosPalette.fg.opacity(0.38))
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.white.opacity(0.08))
                if value > 0 {
                    Capsule()
                        .fill(fill)
                        .frame(width: max(4, geo.size.width * value))
                }
            }
        }
        .frame(height: 2)
        .padding(.horizontal, 18)
        .padding(.top, 2)
    }
}

private struct TspIosContextMeterView: View {
    let node: TspNode
    let compact: Bool

    var body: some View {
        let value = max(0, min(1, node.props["value"]?.numberValue ?? 0))
        let label = node.props["label"]?.textValue ?? ""
        let total = node.props["total"]?.textValue
        let summary = total.map { label.isEmpty ? $0 : "\(label) / \($0)" } ?? label
        let fill: Color = value > 0.85 ? TspIosPalette.error : (value > 0.65 ? TspIosPalette.warning : TspIosPalette.footerFg)

        HStack(spacing: 8) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.09))
                    if value > 0 {
                        Capsule()
                            .fill(fill)
                            .frame(width: max(3, geo.size.width * value))
                    }
                }
            }
            .frame(height: 3)

            if !summary.isEmpty {
                Text(summary)
                    .font(TspIosPalette.digitFont(size: compact ? 11.5 : 12.5, weight: .regular))
                    .foregroundStyle(fill)
                    .lineLimit(1)
            }
        }
    }
}

// MARK: - Core Text, Markdown & Code Node Views

private struct TspIosTextView: View {
    let node: TspNode
    var defaultSize: CGFloat = 15
    var defaultColor: Color? = nil

    var body: some View {
        let tone = node.props["tone"]?.stringValue
        let color = defaultColor ?? TspIosPalette.color(forTone: tone)
        let isBold = node.props["bold"]?.boolValue == true
        let isMono = node.props["mono"]?.boolValue == true
        let weight: UIFont.Weight = isBold ? .semibold : .regular

        if let spans = node.props["spans"]?.arrayValue, !spans.isEmpty {
            TspIosPalette.styledSpansText(spans, baseSize: defaultSize, baseColor: color, defaultWeight: weight)
                .textSelection(.enabled)
        } else {
            let text = node.props["text"]?.textValue ?? ""
            let font = isMono
                ? TspIosPalette.monoFont(size: max(12, defaultSize - 2), weight: weight)
                : TspIosPalette.bodyFont(size: defaultSize, weight: weight)
            TspIosPalette.richText(text, font: font, color: color)
                .textSelection(.enabled)
        }
    }
}

private struct TspIosCodeBlockView: View {
    let node: TspNode
    let session: TspSession
    @State private var copied = false

    private var codeText: String {
        node.props["text"]?.textValue ?? node.props["code"]?.textValue ?? ""
    }

    private var language: String? {
        node.props["lang"]?.stringValue ?? node.props["language"]?.stringValue ?? (node.kind == "diff" ? "diff" : (node.kind == "shell" ? "bash" : nil))
    }

    private var path: String? {
        node.props["path"]?.stringValue
    }

    private var previewLines: Int? {
        node.props["preview"]?["lines"]?.intValue
    }

    private var previewTail: Int? {
        node.props["preview"]?["tail"]?.intValue
    }

    var body: some View {
        if TspIosSvgHelper.isSvg(lang: language, text: codeText) {
            TspIosDiagramView(kind: .svg, source: codeText, fallbackLang: language)
        } else if TspIosSvgHelper.isMermaid(lang: language, text: codeText) {
            TspIosDiagramView(kind: .mermaid, source: codeText, fallbackLang: language)
        } else {
            codeBody
        }
    }

    private var codeBody: some View {
        let allLines = codeText.split(separator: "\n", omittingEmptySubsequences: false)
        let limit = previewLines ?? previewTail
        let isTail = previewLines == nil && previewTail != nil
        let isExpanded = limit.map { session.isPreviewExpanded(nodeId: node.id, lines: $0) } ?? false
        let shownText: String = {
            if let limit, limit > 0, !isExpanded, allLines.count > limit {
                let slice = isTail ? allLines.suffix(limit) : allLines.prefix(limit)
                return slice.joined(separator: "\n")
            }
            return codeText
        }()

        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(path ?? language ?? node.kind)
                    .font(TspIosPalette.monoFont(size: 11.5, weight: .regular))
                    .foregroundStyle(TspIosPalette.muted)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Button {
                    UIPasteboard.general.string = codeText
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(TspIosPalette.bodyFont(size: 11.5, weight: .medium))
                        .foregroundStyle(copied ? TspIosPalette.success : TspIosPalette.muted)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                }
                .buttonStyle(.plain)
            }

            if let limit, limit > 0, allLines.count > limit, isTail {
                Button {
                    session.togglePreviewExpanded(nodeId: node.id, lines: limit)
                } label: {
                    Text(isExpanded ? "Show tail" : "\(allLines.count - limit) earlier lines · Show all")
                        .font(TspIosPalette.bodyFont(size: 12, weight: .medium))
                        .foregroundStyle(TspIosPalette.link)
                }
                .buttonStyle(.plain)
            }

            ScrollView(.horizontal, showsIndicators: true) {
                Text(TspIosPalette.highlightedCode(shownText, lang: language, path: path, fontSize: 12.5))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if let limit, limit > 0, allLines.count > limit, !isTail {
                Button {
                    session.togglePreviewExpanded(nodeId: node.id, lines: limit)
                } label: {
                    Text(isExpanded ? "Show less" : "Show all \(allLines.count) lines")
                        .font(TspIosPalette.bodyFont(size: 12.5, weight: .medium))
                        .foregroundStyle(TspIosPalette.link)
                        .padding(.vertical, 4)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(10)
        .background(TspIosPalette.codeBg)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(TspIosPalette.borderMuted, lineWidth: 1)
        )
    }
}

// MARK: - Section, Tool, Checklist, Agent Views

private struct TspIosSectionView: View {
    let node: TspNode
    let subtreeVersion: UInt64
    let document: TspDocument
    let surfaceID: String
    let session: TspSession
    let isBusy: Bool
    var widgetState: TspIosWidgetState? = nil

    private var isCollapsible: Bool {
        node.props["collapsed"] != nil || node.props["foldKey"] != nil
    }

    private var isCollapsed: Bool {
        let defaultCollapsed = node.props["collapsed"]?.boolValue ?? false
        return session.effectiveCollapsed(node: node, defaultValue: defaultCollapsed)
    }

    private var headNode: TspNode? {
        TspIosNodeView.sectionHeadNode(node, in: document)
    }

    private var title: String {
        if headNode != nil { return "" }
        return node.props["title"]?.textValue ?? node.props["head"]?.textValue ?? ""
    }

    private var hasHeader: Bool {
        if let headNode, TspIosNodeView.hasVisibleContent(headNode, in: document, inDock: false) {
            return true
        }
        return !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        let _ = subtreeVersion
        let headID = headNode?.id
        VStack(alignment: .leading, spacing: 6) {
            if isCollapsible && hasHeader {
                Button {
                    session.toggleFold(
                        surfaceId: surfaceID,
                        nodeId: node.id,
                        key: node.props["foldKey"]?.stringValue ?? node.props["key"]?.stringValue,
                        currentlyCollapsed: isCollapsed
                    )
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(TspIosPalette.muted)
                        if let headNode {
                            TspIosNodeView(
                                nodeID: headNode.id,
                                subtreeVersion: headNode.subtreeVersion,
                                document: document,
                                surfaceID: surfaceID,
                                session: session,
                                isBusy: isBusy
                            )
                        } else if !title.isEmpty {
                            TspIosPalette.richText(title, font: TspIosPalette.bodyFont(size: 13.5, weight: .medium), color: TspIosPalette.muted)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                    .frame(minHeight: 24)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else if let headNode, TspIosNodeView.hasVisibleContent(headNode, in: document, inDock: false) {
                TspIosNodeView(
                    nodeID: headNode.id,
                    subtreeVersion: headNode.subtreeVersion,
                    document: document,
                    surfaceID: surfaceID,
                    session: session,
                    isBusy: isBusy
                )
            } else if !title.isEmpty {
                TspIosPalette.richText(title, font: TspIosPalette.bodyFont(size: 13.5, weight: .semibold), color: TspIosPalette.muted)
            }

            if !isCollapsible || !isCollapsed {
                ForEach(node.children.filter { $0 != headID }, id: \.self) { childID in
                    if let child = document.node(childID),
                       TspIosNodeView.hasVisibleContent(child, in: document, inDock: false) {
                        TspIosNodeView(
                            nodeID: childID,
                            subtreeVersion: child.subtreeVersion,
                            document: document,
                            surfaceID: surfaceID,
                            session: session,
                            isBusy: isBusy,
                            widgetState: widgetState
                        )
                    }
                }
            }
        }
    }
}

// MARK: - Atom & Data Node Views (Icon, Kbd, Effort, Meter, Seg, KV, Stats, Rows, Table, JSON)

private struct TspIosIconView: View {
    let node: TspNode
    var size: CGFloat = 12

    var body: some View {
        let name = node.props["name"]?.stringValue ?? ""
        let tone = node.props["tone"]?.stringValue
        if let sym = TspPalette.symbolName(forIcon: name) {
            Image(systemName: sym)
                .font(.system(size: size, weight: .regular))
                .foregroundStyle(TspIosPalette.iconTint(forIcon: name, tone: tone))
        }
    }
}

/// Top-right solid action overlay pill for user prompts (`omp.user.tools`: copy + edit)
/// and assistant responses (`omp.turn.usage`: copy only), matching macOS `buildTurnActionOverlay`.
struct TspIosTurnActionOverlayView: View {
    let node: TspNode
    let backgroundColor: Color
    let copyOnly: Bool
    let document: TspDocument
    let surfaceID: String
    let session: TspSession

    @State private var copiedNodeIDs: Set<String> = []

    static func actionChildren(for node: TspNode, copyOnly: Bool, in document: TspDocument) -> [TspNode] {
        node.children.compactMap { document.node($0) }.filter { child in
            guard !child.isHidden, child.kind == "icon" || child.kind == "button" else { return false }
            if copyOnly {
                return child.props["name"]?.stringValue == "copy"
                    || child.props["icon"]?.stringValue == "copy"
                    || child.role == "omp.turn.copy"
                    || child.props["actions"]?["click"]?.stringValue == "copy-answer"
            }
            return true
        }
    }

    var body: some View {
        let items = Self.actionChildren(for: node, copyOnly: copyOnly, in: document)
        if !items.isEmpty {
            HStack(alignment: .center, spacing: 4) {
                ForEach(items, id: \.id) { child in
                    let clickAction = child.props["actions"]?["click"]?.stringValue ?? child.props["action"]?.stringValue
                    if child.kind == "icon",
                       let name = child.props["name"]?.stringValue,
                       let sym = TspPalette.symbolName(forIcon: name) {
                        let isCopied = copiedNodeIDs.contains(child.id)
                        Button {
                            if let clickAction, !clickAction.isEmpty {
                                if clickAction == "copy-answer"
                                    || clickAction == "copy-message"
                                    || clickAction == "btw-copy"
                                    || clickAction == "copy" {
                                    if let md = TspTextFormatter.copyMarkdown(forAction: clickAction, node: child, in: document) {
                                        UIPasteboard.general.string = md
                                    }
                                    copiedNodeIDs.insert(child.id)
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
                                        copiedNodeIDs.remove(child.id)
                                    }
                                }
                                session.sendAction(surfaceId: surfaceID, nodeId: child.id, rawAction: clickAction)
                            }
                        } label: {
                            Image(systemName: isCopied ? "checkmark" : sym)
                                .font(.system(size: 11.5, weight: .regular))
                                .foregroundStyle(isCopied ? TspIosPalette.success : TspIosPalette.muted)
                                .frame(width: 22, height: 22)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    } else if child.kind == "button" {
                        TspIosButtonView(node: child, surfaceID: surfaceID, session: session)
                    }
                }
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
            .background(backgroundColor)
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
    }
}

/// Shared metadata/action footer for both user prompts (`omp.user.tools`) and assistant turns
/// (`omp.turn.usage`), matching macOS `TspSurfaceView.buildTurnMetaRow` (`dim`, `12pt` text, `11.5pt` icons).
struct TspIosTurnMetaRowView: View {
    let node: TspNode
    let document: TspDocument
    let surfaceID: String
    let session: TspSession
    let isBusy: Bool
    var widgetState: TspIosWidgetState? = nil
    @State private var copiedNodeIDs: Set<String> = []

    private static func isSeparator(_ child: TspNode) -> Bool {
        guard child.kind == "text" else { return false }
        let t = (child.props["text"]?.textValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return t == "·" || t == "•" || t == "⋅"
    }

    /// Filters visible children and drops orphan leading, trailing, or consecutive `·` separators
    /// (for instance when a desktop-only `kbd` shortcut badge after `·` is hidden on iOS).
    static func cleanedChildren(for node: TspNode, in document: TspDocument) -> [TspNode] {
        let visible = node.children.compactMap { document.node($0) }.filter { child in
            guard TspIosNodeView.hasVisibleContent(child, in: document, inDock: false) else { return false }
            if child.kind == "text" {
                let text = (child.props["text"]?.textValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                return !text.isEmpty
            }
            return true
        }
        var result: [TspNode] = []
        result.reserveCapacity(visible.count)
        for child in visible {
            if isSeparator(child) {
                if result.isEmpty || isSeparator(result[result.count - 1]) {
                    continue
                }
            }
            result.append(child)
        }
        while let last = result.last, isSeparator(last) {
            result.removeLast()
        }
        return result
    }

    var body: some View {
        let metaColor = TspIosPalette.dim
        let children = Self.cleanedChildren(for: node, in: document)
        HStack(alignment: .center, spacing: 6) {
            ForEach(children, id: \.id) { child in
                let clickAction = child.props["actions"]?["click"]?.stringValue ?? child.props["action"]?.stringValue
                if child.kind == "text" {
                    let text = TspTextFormatter.formatCostUsageText(child.props["text"]?.textValue ?? "")
                    if !text.isEmpty {
                        if let clickAction, !clickAction.isEmpty {
                            Button {
                                session.sendAction(surfaceId: surfaceID, nodeId: child.id, rawAction: clickAction)
                            } label: {
                                TspIosPalette.richText(text, font: TspIosPalette.bodyFont(size: 12), color: metaColor)
                                    .lineLimit(1)
                            }
                            .buttonStyle(.plain)
                        } else {
                            TspIosPalette.richText(text, font: TspIosPalette.bodyFont(size: 12), color: metaColor)
                                .lineLimit(1)
                        }
                    }
                } else if child.kind == "icon" {
                    if let name = child.props["name"]?.stringValue,
                       let sym = TspPalette.symbolName(forIcon: name) {
                        let isCopied = copiedNodeIDs.contains(child.id)
                        let iconImg = Image(systemName: isCopied ? "checkmark" : sym)
                            .font(.system(size: 11.5, weight: .regular))
                            .foregroundStyle(isCopied ? TspIosPalette.success : metaColor)
                        if let clickAction, !clickAction.isEmpty {
                            Button {
                                if clickAction == "copy-answer"
                                    || clickAction == "copy-message"
                                    || clickAction == "btw-copy"
                                    || clickAction == "copy" {
                                    if let md = TspTextFormatter.copyMarkdown(forAction: clickAction, node: child, in: document) {
                                        UIPasteboard.general.string = md
                                    }
                                    copiedNodeIDs.insert(child.id)
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
                                        copiedNodeIDs.remove(child.id)
                                    }
                                }
                                session.sendAction(surfaceId: surfaceID, nodeId: child.id, rawAction: clickAction)
                            } label: {
                                iconImg
                            }
                            .buttonStyle(.plain)
                        } else {
                            iconImg
                        }
                    }
                } else {
                    TspIosNodeView(
                        nodeID: child.id,
                        subtreeVersion: child.subtreeVersion,
                        document: document,
                        surfaceID: surfaceID,
                        session: session,
                        isBusy: isBusy
                    )
                }
            }
        }
    }
}

private struct TspIosEffortGlyphView: View {
    let node: TspNode

    var body: some View {
        let level = (node.props["level"]?.stringValue ?? "").lowercased()
        let tint: Color = {
            switch level {
            case "off", "none": return TspIosPalette.dim
            case "minimal", "low": return TspIosPalette.info
            case "medium": return TspIosPalette.accent
            case "high": return TspIosPalette.warning
            case "xhigh", "max": return TspIosPalette.error
            default: return TspIosPalette.accent
            }
        }()
        Circle()
            .fill(tint)
            .frame(width: 6, height: 6)
    }
}

private struct TspIosActivityAtomView: View {
    let node: TspNode

    private var textValue: String {
        if let text = node.props["text"]?.textValue, !text.isEmpty {
            return text
        }
        if let label = node.props["label"]?.textValue, !label.isEmpty {
            return label
        }
        if let spans = node.props["spans"]?.arrayValue, !spans.isEmpty {
            return spans.compactMap { $0["t"]?.stringValue }.joined()
        }
        return ""
    }

    var body: some View {
        if !textValue.isEmpty {
            TspIosPalette.richText(
                textValue,
                font: TspIosPalette.bodyFont(size: 13),
                color: TspIosPalette.accent.opacity(0.92)
            )
            .lineLimit(1)
        }
    }
}

private struct TspIosSegView: View {
    let node: TspNode
    var widgetState: TspIosWidgetState? = nil

    var body: some View {
        let iconName = node.props["icon"]?.stringValue
        let plain = TspIosNodeView.plainText(of: node).trimmingCharacters(in: .whitespacesAndNewlines)
        let isGitBranch = iconName == "git-branch" || iconName == "branch" || node.role == "omp.git.branch"

        let content = HStack(spacing: 4) {
            if let iconName, let sym = TspPalette.symbolName(forIcon: iconName) {
                Image(systemName: sym)
                    .font(.system(size: 11, weight: .regular))
                    .foregroundStyle(TspIosPalette.iconTint(forIcon: iconName, tone: node.props["tone"]?.stringValue))
            }
            if let spans = node.props["spans"]?.arrayValue, !spans.isEmpty {
                TspIosPalette.styledSpansText(spans, baseSize: 12.5, baseColor: TspIosPalette.footerFg)
                    .lineLimit(1)
            } else if let raw = node.props["text"]?.textValue ?? node.props["label"]?.textValue {
                let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    TspIosPalette.richText(
                        text,
                        font: TspIosPalette.bodyFont(size: 12.5, weight: .regular),
                        color: TspIosPalette.color(forTone: node.props["tone"]?.stringValue ?? "muted")
                    )
                    .lineLimit(1)
                }
            }
        }

        if isGitBranch && !plain.isEmpty {
            Button {
                UIPasteboard.general.string = plain
                widgetState?.flashCopied("Copied \(plain)")
            } label: {
                content
            }
            .buttonStyle(.plain)
        } else {
            content
        }
    }
}

private struct TspIosKVView: View {
    let node: TspNode

    var body: some View {
        let pairs = node.props["items"]?.arrayValue ?? node.props["pairs"]?.arrayValue ?? []
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(pairs.enumerated()), id: \.offset) { _, pair in
                let key = pair["k"]?.textValue ?? pair["key"]?.textValue ?? pair["label"]?.textValue ?? ""
                let val = pair["v"]?.textValue ?? pair["value"]?.textValue ?? ""
                HStack(alignment: .top, spacing: 8) {
                    Text(key)
                        .font(TspIosPalette.bodyFont(size: 12.5, weight: .medium))
                        .foregroundStyle(TspIosPalette.muted)
                    Spacer(minLength: 8)
                    TspIosPalette.richText(val, font: TspIosPalette.monoFont(size: 12.5), color: TspIosPalette.fg)
                        .multilineTextAlignment(.trailing)
                }
            }
        }
    }
}

private struct TspIosStatsView: View {
    let node: TspNode

    var body: some View {
        let items = node.props["items"]?.arrayValue ?? []
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    let val = item["value"]?.textValue ?? item["v"]?.textValue ?? ""
                    let lbl = item["label"]?.textValue ?? item["k"]?.textValue ?? ""
                    let tone = item["tone"]?.stringValue
                    VStack(alignment: .leading, spacing: 2) {
                        Text(val)
                            .font(TspIosPalette.digitFont(size: 15, weight: .semibold))
                            .foregroundStyle(TspIosPalette.color(forTone: tone))
                        if !lbl.isEmpty {
                            Text(lbl)
                                .font(TspIosPalette.bodyFont(size: 11.5))
                                .foregroundStyle(TspIosPalette.muted)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(TspIosPalette.cardBg)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(TspIosPalette.borderMuted, lineWidth: 1))
                }
            }
        }
    }
}

private struct TspIosRowsView: View {
    let node: TspNode

    var body: some View {
        let rows = node.props["rows"]?.arrayValue ?? node.props["items"]?.arrayValue ?? []
        VStack(alignment: .leading, spacing: 3) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                if let spans = row.arrayValue {
                    TspIosPalette.styledSpansText(spans, baseSize: 13, baseColor: TspIosPalette.fg)
                } else if let text = row.textValue {
                    TspIosPalette.richText(text, font: TspIosPalette.monoFont(size: 12.5), color: TspIosPalette.fg)
                }
            }
        }
    }
}

private struct TspIosTableView: View {
    let node: TspNode

    private static func alignment(for raw: String?) -> (frame: Alignment, grid: HorizontalAlignment) {
        switch raw?.lowercased() {
        case "right", "end": return (.trailing, .trailing)
        case "center": return (.center, .center)
        default: return (.leading, .leading)
        }
    }

    var body: some View {
        let cols = node.props["cols"]?.arrayValue ?? node.props["headers"]?.arrayValue ?? []
        let rows = node.props["rows"]?.arrayValue ?? []
        let colCount = max(cols.count, rows.compactMap { $0.arrayValue?.count }.max() ?? 0)
        ScrollView(.horizontal, showsIndicators: true) {
            Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                if !cols.isEmpty {
                    GridRow {
                        ForEach(0..<colCount, id: \.self) { idx in
                            let col = idx < cols.count ? cols[idx] : .null
                            let label = col["label"]?.textValue ?? col["title"]?.textValue ?? col.textValue ?? ""
                            let align = Self.alignment(for: col["align"]?.stringValue)
                            TspIosPalette.inlineMarkdownText(label, size: 12, color: TspIosPalette.muted, weight: .semibold)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .frame(maxWidth: .infinity, alignment: align.frame)
                                .gridColumnAlignment(align.grid)
                        }
                    }
                    .background(TspIosPalette.tableHeaderBg)
                }
                ForEach(Array(rows.enumerated()), id: \.offset) { rowIdx, row in
                    let cells = row.arrayValue ?? []
                    Divider()
                        .overlay(TspIosPalette.borderMuted)
                        .gridCellUnsizedAxes(.horizontal)
                    GridRow {
                        ForEach(0..<colCount, id: \.self) { idx in
                            let col = idx < cols.count ? cols[idx] : .null
                            let align = Self.alignment(for: col["align"]?.stringValue)
                            let cell = idx < cells.count ? cells[idx] : .null
                            Group {
                                if let spans = cell["spans"]?.arrayValue ?? cell.arrayValue, !spans.isEmpty {
                                    TspIosPalette.styledSpansText(spans, baseSize: 13, baseColor: TspIosPalette.fg)
                                } else {
                                    TspIosPalette.inlineMarkdownText(cell.textValue ?? "", size: 13, color: TspIosPalette.fg)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .frame(maxWidth: .infinity, alignment: align.frame)
                        }
                    }
                    .background(rowIdx % 2 == 1 ? Color.white.opacity(0.015) : Color.clear)
                }
            }
        }
        .background(TspIosPalette.cardBg)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(TspIosPalette.borderMuted, lineWidth: 1))
    }
}

private struct TspIosImageView: View {
    let node: TspNode
    let blobVersion: UInt64
    let session: TspSession

    @State private var showLightbox = false

    var body: some View {
        let _ = blobVersion
        if let blobID = node.props["blob"]?.stringValue ?? node.props["src"]?.stringValue,
           let data = session.blobData(for: blobID.lowercased()) ?? session.blobData(for: blobID),
           let uiImage = UIImage(data: data) {
            Image(uiImage: uiImage)
                .resizable()
                .scaledToFit()
                .frame(maxHeight: 280)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .contentShape(Rectangle())
                .onTapGesture {
                    showLightbox = true
                }
                .fullScreenCover(isPresented: $showLightbox) {
                    TspIosImageLightbox(image: uiImage)
                }
        }
    }
}

// MARK: - Interactive List, Item, Tabs, Button, Picker, Fallback Views

private struct TspIosListView: View {
    let node: TspNode
    let subtreeVersion: UInt64
    let document: TspDocument
    let surfaceID: String
    let session: TspSession

    private var selectedValue: TspValue? {
        node.props["selected"]
    }

    var body: some View {
        let _ = subtreeVersion
        VStack(alignment: .leading, spacing: 4) {
            if let items = node.props["items"]?.arrayValue {
                ForEach(Array(items.enumerated()), id: \.offset) { idx, item in
                    let itemKey = item["id"] ?? item["value"] ?? .number(Double(idx))
                    let label = item["label"]?.textValue ?? item["title"]?.textValue ?? item["text"]?.textValue ?? item.textValue ?? "Item \(idx + 1)"
                    let subtitle = item["subtitle"]?.textValue ?? item["desc"]?.textValue
                    let isSelected = selectedValue == itemKey
                    Button {
                        session.sendSelect(surfaceId: surfaceID, nodeId: node.id, item: itemKey)
                        session.sendActivate(surfaceId: surfaceID, nodeId: node.id, item: itemKey)
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                TspIosPalette.richText(label, font: TspIosPalette.bodyFont(size: 14.5), color: TspIosPalette.fg)
                                if let subtitle, !subtitle.isEmpty {
                                    TspIosPalette.richText(subtitle, font: TspIosPalette.bodyFont(size: 12), color: TspIosPalette.muted)
                                }
                            }
                            Spacer()
                            if isSelected {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(TspIosPalette.fg)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(isSelected ? TspIosPalette.selectedBg : TspIosPalette.cardBg)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
            ForEach(node.children, id: \.self) { childID in
                if let child = document.node(childID), !child.isHidden {
                    TspIosNodeView(
                        nodeID: childID,
                        subtreeVersion: child.subtreeVersion,
                        document: document,
                        surfaceID: surfaceID,
                        session: session,
                        isBusy: false
                    )
                }
            }
        }
    }
}

enum TspIosInteractions {
    static func askListID(for node: TspNode, in document: TspDocument) -> String {
        if let parentID = node.parentId, let parent = document.node(parentID), parent.kind == "list" {
            return parent.id
        }
        return node.id
    }

    static func askOptionSelect(node: TspNode, document: TspDocument, surfaceID: String, session: TspSession) {
        guard node.props["disabled"]?.boolValue != true else { return }
        if let clickAction = node.props["actions"]?["click"]?.stringValue {
            session.sendAction(surfaceId: surfaceID, nodeId: node.id, rawAction: clickAction)
            return
        }
        let listID = askListID(for: node, in: document)
        session.sendSelect(surfaceId: surfaceID, nodeId: listID, item: .string(node.id))
    }

    static func askOptionActivate(node: TspNode, document: TspDocument, surfaceID: String, session: TspSession) {
        guard node.props["disabled"]?.boolValue != true else { return }
        if let dblAction = node.props["actions"]?["dblclick"]?.stringValue {
            session.sendAction(surfaceId: surfaceID, nodeId: node.id, rawAction: dblAction)
            return
        }
        let listID = askListID(for: node, in: document)
        session.sendActivate(surfaceId: surfaceID, nodeId: listID, item: .string(node.id))
    }

    static func pickerTap(itemID: TspValue, node: TspNode, surfaceID: String, session: TspSession) {
        let noun = node.props["noun"]?.stringValue
        // omp's composer model picker can activate the tapped row directly. Select
        // only changes its highlight, while other pickers may need that preview step.
        let isModelPicker = node.props["anchor"]?.stringValue == "composer" && (noun == "models" || noun == "roles")
        if isModelPicker || node.props["selected"] == itemID {
            session.sendActivate(surfaceId: surfaceID, nodeId: node.id, item: itemID)
        } else {
            session.sendSelect(surfaceId: surfaceID, nodeId: node.id, item: itemID)
        }
    }

    static func pickerConfirm(node: TspNode, surfaceID: String, session: TspSession) {
        let act = node.props["confirm"]?["act"]?.stringValue ?? "confirm"
        session.sendAction(surfaceId: surfaceID, nodeId: node.id, rawAction: act)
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

    static func pickerClose(node: TspNode, surfaceID: String, session: TspSession) {
        session.sendAction(
            surfaceId: surfaceID,
            nodeId: node.id,
            rawAction: pickerCloseAction(for: node)
        )
    }

    /// Mirrors macOS outside-click dismissal precedence for modal overlays:
    /// `actions.outside` (with explicit opt-out when empty/null) -> `esc` action -> picker `close` ->
    /// `omp.overlay.tape` (`fleet.tape=off`) -> raw Esc (`0x1B`).
    static func dismissModalOverlay(
        top: TspNode,
        document: TspDocument? = nil,
        surfaceID: String,
        session: TspSession
    ) {
        if let outsideProp = top.props["actions"]?["outside"] {
            if let outsideAct = outsideProp.stringValue, !outsideAct.isEmpty {
                session.sendAction(surfaceId: surfaceID, nodeId: top.id, rawAction: outsideAct)
            }
            return
        }
        if let escAct = escapeAction(for: top) {
            session.sendAction(surfaceId: surfaceID, nodeId: top.id, rawAction: escAct)
        } else if top.kind == "picker" {
            session.sendAction(surfaceId: surfaceID, nodeId: top.id, rawAction: "close")
        } else if top.role == "omp.overlay.tape" {
            let targetID = document.flatMap {
                TspIosNodeView.findDescendant(in: $0, root: top, matching: { $0.role == "omp.tape" })?.id
            } ?? top.id
            session.sendAction(surfaceId: surfaceID, nodeId: targetID, rawAction: "fleet.tape=off")
        } else if TspSession.isModalOverlayNode(top) {
            session.sendRawPty(Data([0x1B]))
        }
    }

    static func pickerFooterAction(actID: String, node: TspNode, surfaceID: String, session: TspSession) {
        session.sendAction(surfaceId: surfaceID, nodeId: node.id, rawAction: actID)
    }

    static func buttonAction(for node: TspNode) -> String {
        if let click = node.props["actions"]?["click"]?.stringValue, !click.isEmpty {
            return click
        }
        if let action = node.props["action"]?.stringValue, !action.isEmpty {
            return action
        }
        return node.id
    }

    static func triggerButton(node: TspNode, surfaceID: String, session: TspSession) {
        session.sendAction(
            surfaceId: surfaceID,
            nodeId: node.id,
            rawAction: buttonAction(for: node)
        )
    }

    static func selectTab(itemID: TspValue, node: TspNode, surfaceID: String, session: TspSession) {
        session.sendSelect(surfaceId: surfaceID, nodeId: node.id, item: itemID)
    }
}

private struct TspIosItemView: View {
    let node: TspNode
    let document: TspDocument
    let surfaceID: String
    let session: TspSession

    var body: some View {
        let parent = node.parentId.flatMap { document.node($0) }
        let role = node.role ?? ""
        let isCheck = role == "omp.ask.check" || role == "omp.ask.other.check"
        let tone = node.props["tone"]?.stringValue
        let isChosen = tone == "accent" || tone == "success"
        let isHighlighted = parent?.props["selected"] == .string(node.id) || node.props["selected"]?.boolValue == true
        let isDisabled = node.props["disabled"]?.boolValue == true
        let label = node.props["label"]?.textValue ?? node.props["text"]?.textValue ?? node.props["title"]?.textValue ?? ""
        let tag = node.props["value"]?.textValue
        let detail = node.props["detail"]?.textValue ?? node.props["desc"]?.textValue

        HStack(alignment: .center, spacing: 8) {
            Image(systemName: isCheck
                ? (isChosen ? "checkmark.square.fill" : "square")
                : (isChosen ? "largecircle.fill.circle" : "circle"))
                .font(.system(size: 15))
                .foregroundStyle(isChosen ? TspIosPalette.fg : TspIosPalette.muted)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    TspIosPalette.richText(label, font: TspIosPalette.bodyFont(size: 14.5), color: TspIosPalette.fg)
                    if let tag, !tag.isEmpty {
                        Text(tag)
                            .font(TspIosPalette.bodyFont(size: 11, weight: .medium))
                            .foregroundStyle(TspIosPalette.accent)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(TspIosPalette.pillBg)
                            .clipShape(Capsule())
                    }
                }
                if let detail, !detail.isEmpty {
                    TspIosPalette.richText(detail, font: TspIosPalette.bodyFont(size: 12), color: TspIosPalette.muted)
                }
            }
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(isHighlighted ? TspIosPalette.selectedBg : TspIosPalette.cardBg)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(isHighlighted ? TspIosPalette.borderAccent : TspIosPalette.borderMuted, lineWidth: 1)
        )
        .opacity(isDisabled ? 0.45 : 1)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            TspIosInteractions.askOptionActivate(node: node, document: document, surfaceID: surfaceID, session: session)
        }
        .onTapGesture(count: 1) {
            TspIosInteractions.askOptionSelect(node: node, document: document, surfaceID: surfaceID, session: session)
        }
    }
}

private struct TspIosTabsView: View {
    let node: TspNode
    let surfaceID: String
    let session: TspSession

    var body: some View {
        let items = node.props["items"]?.arrayValue ?? []
        let activeID = node.props["active"]?.stringValue
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(Array(items.enumerated()), id: \.offset) { idx, item in
                    let itemID = item["id"] ?? item["value"] ?? .number(Double(idx))
                    let isActive = itemID.stringValue == activeID
                    let label = item["label"]?.textValue ?? item["title"]?.textValue ?? item["text"]?.textValue ?? "Tab \(idx + 1)"
                    Button {
                        TspIosInteractions.selectTab(itemID: itemID, node: node, surfaceID: surfaceID, session: session)
                    } label: {
                        TspIosPalette.richText(
                            label,
                            font: TspIosPalette.bodyFont(size: 13, weight: isActive ? .semibold : .regular),
                            color: isActive ? TspIosPalette.fg : TspIosPalette.muted
                        )
                        .lineLimit(1)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(isActive ? TspIosPalette.selectedBg : TspIosPalette.cardBg)
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}

private struct TspIosButtonView: View {
    let node: TspNode
    let surfaceID: String
    let session: TspSession

    var body: some View {
        let label = node.props["label"]?.textValue ?? node.props["text"]?.textValue ?? "Button"
        let tone = node.props["tone"]?.stringValue
        let color = TspIosPalette.color(forTone: tone)
        Button {
            TspIosInteractions.triggerButton(node: node, surfaceID: surfaceID, session: session)
        } label: {
            TspIosPalette.richText(label, font: TspIosPalette.bodyFont(size: 14, weight: .medium), color: color)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(TspIosPalette.pillBg)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(TspIosPalette.border, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
    }
}

struct TspIosPickerView: View {
    enum PickerEntry: Identifiable {
        case group(id: String, label: String, count: Int?)
        case item(index: Int, id: TspValue, item: TspValue)
        case placeholder(index: Int)

        var id: String {
            switch self {
            case let .group(id, _, _): return "g:\(id)"
            case let .item(index, itemID, _): return "i:\(index):\(itemID.stringValue ?? "")"
            case let .placeholder(index): return "p:\(index)"
            }
        }
    }

    let node: TspNode
    let version: UInt64
    let surfaceID: String
    let session: TspSession

    @State private var query = ""
    @State private var lastRequestedRange: (from: Int, to: Int)?

    private var isInlineAutocomplete: Bool {
        !TspSession.isModalOverlayNode(node)
    }

    private var activeWindow: (at: Int, size: Int)? {
        guard node.props["layout"]?.stringValue != "tiles",
              node.props["flow"]?.stringValue != "up",
              let w = node.props["window"]?.objectValue,
              let at = w["at"]?.intValue,
              let size = w["size"]?.intValue,
              at >= 0, size >= 0 else { return nil }
        return (at: at, size: size)
    }

    private var currentIDs: Set<String> {
        Set((node.props["current"]?.arrayValue ?? []).compactMap(\.stringValue))
    }

    private var columnDefs: [(id: String, label: String)] {
        (node.props["columns"]?.arrayValue ?? []).compactMap { col in
            guard let id = col["id"]?.stringValue else { return nil }
            return (id: id, label: col["label"]?.stringValue ?? id)
        }
    }

    static func buildEntries(for node: TspNode, filterQuery: String, isInlineAutocomplete: Bool) -> [PickerEntry] {
        let items = node.props["items"]?.arrayValue ?? []
        let order = node.props["order"]?.arrayValue
        let byID = Dictionary(uniqueKeysWithValues: items.compactMap { item -> (String, TspValue)? in
            guard let id = item["id"]?.stringValue else { return nil }
            return (id, item)
        })

        // Windowed picker (`picker.p.window`)
        if node.props["layout"]?.stringValue != "tiles",
           node.props["flow"]?.stringValue != "up",
           let w = node.props["window"]?.objectValue,
           let at = w["at"]?.intValue,
           let total = w["size"]?.intValue,
           at >= 0, total >= 0,
           filterQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let slice = order ?? []
            let start = min(at, total)
            let loaded = min(slice.count, max(0, total - start))
            var out: [PickerEntry] = []
            out.reserveCapacity(total)
            for idx in 0..<total {
                let offset = idx - start
                if offset >= 0, offset < loaded,
                   let idStr = slice[offset].stringValue,
                   let item = byID[idStr] {
                    out.append(.item(index: idx, id: .string(idStr), item: item))
                } else {
                    out.append(.placeholder(index: idx))
                }
            }
            return out
        }

        let trimmed = isInlineAutocomplete ? "" : filterQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        func matchesFilter(_ item: TspValue) -> Bool {
            guard !trimmed.isEmpty else { return true }
            let label = (item["label"]?.textValue ?? item["title"]?.textValue ?? item["text"]?.textValue ?? "").lowercased()
            let sub = (item["detail"]?.textValue ?? item["subtitle"]?.textValue ?? item["desc"]?.textValue ?? "").lowercased()
            return label.contains(trimmed) || sub.contains(trimmed)
        }

        var out: [PickerEntry] = []
        if let order, !order.isEmpty {
            var itemIdx = 0
            for (oIdx, entry) in order.enumerated() {
                if let obj = entry.objectValue, let groupLabel = obj["group"]?.stringValue {
                    if trimmed.isEmpty {
                        out.append(.group(id: "\(oIdx):\(groupLabel)", label: groupLabel, count: obj["count"]?.intValue))
                    }
                } else if let idx = entry.intValue, idx >= 0, idx < items.count {
                    let item = items[idx]
                    if matchesFilter(item) {
                        let itemID = item["id"] ?? item["value"] ?? .number(Double(idx))
                        out.append(.item(index: itemIdx, id: itemID, item: item))
                        itemIdx += 1
                    }
                } else if let idStr = entry.stringValue, let item = byID[idStr] {
                    if matchesFilter(item) {
                        out.append(.item(index: itemIdx, id: .string(idStr), item: item))
                        itemIdx += 1
                    }
                }
            }
            if !out.isEmpty || !trimmed.isEmpty { return out }
        }

        var lastGroup: String?
        for (idx, item) in items.enumerated() {
            guard matchesFilter(item) else { continue }
            if trimmed.isEmpty, let g = item["group"]?.stringValue, !g.isEmpty, g != lastGroup {
                out.append(.group(id: "\(idx):\(g)", label: g, count: nil))
                lastGroup = g
            }
            let itemID = item["id"] ?? item["value"] ?? .number(Double(idx))
            out.append(.item(index: idx, id: itemID, item: item))
        }
        return out
    }

    var body: some View {
        let _ = version
        let entries = Self.buildEntries(for: node, filterQuery: query, isInlineAutocomplete: isInlineAutocomplete)
        let itemsArray = node.props["items"]?.arrayValue ?? []
        let totalCount = node.props["total"]?.intValue ?? activeWindow?.size ?? itemsArray.count
        let noun = node.props["noun"]?.stringValue ?? "items"
        let countText = totalCount == 1 && noun.hasSuffix("s") ? "1 \(noun.dropLast())" : "\(totalCount) \(noun)"
        let stateStr = node.props["state"]?.stringValue
        let tabItems = node.props["tabs"]?.arrayValue ?? []
        let scopeItems = node.props["scopes"]?.arrayValue ?? []
        let stripObj = node.props["strip"]?.objectValue
        let levelObj = node.props["level"]?.objectValue

        VStack(alignment: .leading, spacing: isInlineAutocomplete ? 6 : 9) {
            if !isInlineAutocomplete {
                HStack(alignment: .center, spacing: 8) {
                    TspIosPalette.richText(
                        node.props["title"]?.textValue ?? "Select",
                        font: TspIosPalette.bodyFont(size: 15.5, weight: .semibold),
                        color: TspIosPalette.fg
                    )
                    .lineLimit(1)
                    if totalCount > 0 {
                        Text(countText)
                            .font(TspIosPalette.digitFont(size: 11.5))
                            .foregroundStyle(TspIosPalette.dim)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Button {
                        TspIosInteractions.pickerClose(node: node, surfaceID: surfaceID, session: session)
                    } label: {
                        Text("Close")
                            .font(TspIosPalette.bodyFont(size: 13.5, weight: .medium))
                            .foregroundStyle(TspIosPalette.muted)
                    }
                    .buttonStyle(.plain)
                }
            }

            if !tabItems.isEmpty {
                pickerChipStrip(
                    items: tabItems,
                    activeID: node.props["tab"]?.stringValue,
                    actionPrefix: "tab"
                )
            } else if !scopeItems.isEmpty {
                pickerChipStrip(
                    items: scopeItems,
                    activeID: node.props["scope"]?.stringValue,
                    actionPrefix: "scope"
                )
            }

            if let stripObj {
                pickerInteractiveStrip(stripObj)
            } else if let levelObj {
                pickerLevelBar(levelObj)
            }

            if let confirmObj = node.props["confirm"]?.objectValue,
               let confirmText = confirmObj["text"]?.stringValue, !confirmText.isEmpty {
                HStack(spacing: 10) {
                    Text(confirmText)
                        .font(TspIosPalette.bodyFont(size: 13))
                        .foregroundStyle(TspIosPalette.fg)
                    Spacer()
                    Button {
                        TspIosInteractions.pickerConfirm(node: node, surfaceID: surfaceID, session: session)
                    } label: {
                        Text(confirmObj["label"]?.stringValue ?? "Confirm")
                            .font(TspIosPalette.bodyFont(size: 13, weight: .semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(TspIosPalette.error.opacity(0.22))
                            .foregroundStyle(TspIosPalette.error)
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
                .padding(8)
                .background(TspIosPalette.cardBg)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            if !isInlineAutocomplete {
                if let subtitle = node.props["subtitle"]?.textValue, !subtitle.isEmpty {
                    TspIosPalette.richText(subtitle, font: TspIosPalette.bodyFont(size: 12), color: TspIosPalette.muted)
                }
                TextField(node.props["placeholder"]?.textValue ?? "Filter…", text: $query)
                    .font(TspIosPalette.bodyFont(size: 14))
                    .foregroundStyle(TspIosPalette.fg)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(TspIosPalette.cardBg)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(TspIosPalette.border, lineWidth: 1))
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
            }

            if entries.isEmpty {
                let emptyText: String = {
                    if stateStr == "loading" { return "Loading…" }
                    return node.props["message"]?.stringValue
                        ?? node.props["empty"]?.stringValue
                        ?? "No matching items"
                }()
                Text(emptyText)
                    .font(TspIosPalette.bodyFont(size: 13))
                    .foregroundStyle(TspIosPalette.muted)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 20)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(entries) { entry in
                            switch entry {
                            case let .group(_, label, count):
                                HStack(spacing: 6) {
                                    Text(label.uppercased())
                                        .font(TspIosPalette.bodyFont(size: 10.5, weight: .semibold))
                                        .foregroundStyle(TspIosPalette.dim)
                                    if let count {
                                        Text("\(count)")
                                            .font(TspIosPalette.digitFont(size: 10.5))
                                            .foregroundStyle(TspIosPalette.dim.opacity(0.75))
                                    }
                                }
                                .padding(.horizontal, 4)
                                .padding(.top, 6)
                                .padding(.bottom, 2)

                            case let .item(_, itemID, item):
                                pickerRowView(itemID: itemID, item: item)

                            case let .placeholder(idx):
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .fill(TspIosPalette.pillBg.opacity(0.7))
                                    .frame(width: 170, height: 11)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 12)
                                    .background(TspIosPalette.cardBg.opacity(0.5))
                                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    .onAppear {
                                        requestWindowRange(around: idx)
                                    }
                            }
                        }
                    }
                }
                .frame(maxHeight: isInlineAutocomplete ? 180 : 320)
            }

            if let actionDefs = node.props["actions"]?.arrayValue, !actionDefs.isEmpty {
                Divider().overlay(TspIosPalette.borderMuted)
                TspIosFlowLayout(horizontalSpacing: 8, verticalSpacing: 8) {
                    ForEach(Array(actionDefs.enumerated()), id: \.offset) { _, act in
                        if let actID = act["id"]?.stringValue,
                           let label = act["label"]?.stringValue {
                            let isOn = act["on"]?.boolValue == true
                            let isEmphasized = isOn || act["primary"]?.boolValue == true
                            Button {
                                TspIosInteractions.pickerFooterAction(
                                    actID: actID,
                                    node: node,
                                    surfaceID: surfaceID,
                                    session: session
                                )
                            } label: {
                                Text(label)
                                    .font(TspIosPalette.bodyFont(size: 13, weight: isEmphasized ? .semibold : .regular))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
                                    .background(isEmphasized ? TspIosPalette.selectedBg : TspIosPalette.cardBg)
                                    .foregroundStyle(TspIosPalette.fg)
                                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(isOn ? .isSelected : [])
                        }
                    }
                }
            }
        }
        .padding(14)
        .background(TspIosPalette.overlayBg)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(TspIosPalette.border, lineWidth: 1))
        .onChange(of: version) { _, _ in
            lastRequestedRange = nil
        }
    }

    private func requestWindowRange(around index: Int) {
        guard let w = activeWindow, w.size > 0 else { return }
        let pad = 20
        let reqFrom = max(0, index - pad)
        let reqTo = min(w.size, index + pad)
        if let last = lastRequestedRange, last.from == reqFrom, last.to == reqTo { return }
        lastRequestedRange = (reqFrom, reqTo)
        session.sendRange(surfaceId: surfaceID, nodeId: node.id, from: reqFrom, to: reqTo)
    }

    @ViewBuilder
    private func pickerChipStrip(items: [TspValue], activeID: String?, actionPrefix: String) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(Array(items.enumerated()), id: \.offset) { idx, item in
                    let id = item["id"]?.stringValue ?? "\(idx)"
                    let label = item["label"]?.textValue ?? item["title"]?.textValue ?? id
                    let count = item["count"]?.intValue
                    let isActive = (id == activeID)
                    Button {
                        session.sendAction(surfaceId: surfaceID, nodeId: node.id, rawAction: "\(actionPrefix)=\(id)")
                    } label: {
                        HStack(spacing: 4) {
                            Text(count.map { "\(label) \($0)" } ?? label)
                                .font(TspIosPalette.bodyFont(size: 12, weight: isActive ? .semibold : .regular))
                                .foregroundStyle(isActive ? TspIosPalette.fg : TspIosPalette.muted)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(isActive ? TspIosPalette.selectedBg : TspIosPalette.pillBg)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .stroke(isActive ? TspIosPalette.borderAccent : TspIosPalette.borderMuted, lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    @ViewBuilder
    private func pickerInteractiveStrip(_ stripObj: [String: TspValue]) -> some View {
        let stripItems = stripObj["items"]?.arrayValue ?? []
        let stripSelected = stripObj["selected"]?.stringValue
        let stripLabel = stripObj["label"]?.textValue ?? ""
        VStack(alignment: .leading, spacing: 6) {
            if !stripLabel.isEmpty {
                Text(stripLabel)
                    .font(TspIosPalette.bodyFont(size: 12.5, weight: .medium))
                    .foregroundStyle(TspIosPalette.fg)
            }
            if !stripItems.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Array(stripItems.enumerated()), id: \.offset) { _, item in
                            if let itemID = item["id"]?.stringValue, let label = item["label"]?.stringValue {
                                let isOn = item["on"]?.boolValue == true
                                let isSel = (stripSelected == itemID)
                                Button {
                                    session.sendAction(surfaceId: surfaceID, nodeId: node.id, rawAction: "strip=\(itemID)")
                                } label: {
                                    HStack(spacing: 4) {
                                        if let dot = item["dot"]?.stringValue, !dot.isEmpty {
                                            Circle()
                                                .fill(TspIosPalette.color(forTone: dot))
                                                .frame(width: 6, height: 6)
                                        }
                                        Text(label)
                                            .font(TspIosPalette.bodyFont(size: 12, weight: (isSel || isOn) ? .semibold : .regular))
                                            .foregroundStyle((isSel || isOn) ? TspIosPalette.fg : TspIosPalette.muted)
                                            .lineLimit(1)
                                    }
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 5)
                                    .background((isSel || isOn) ? TspIosPalette.selectedBg : TspIosPalette.pillBg)
                                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .stroke(isSel ? TspIosPalette.link : TspIosPalette.borderMuted, lineWidth: 1)
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
        }
        .padding(8)
        .background(TspIosPalette.cardBg)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    @ViewBuilder
    private func pickerLevelBar(_ levelObj: [String: TspValue]) -> some View {
        let lblText = levelObj["label"]?.stringValue ?? "Thinking"
        let activeVal = levelObj["value"]?.stringValue
        let steps = levelObj["steps"]?.arrayValue ?? []
        HStack(spacing: 6) {
            Text(lblText)
                .font(TspIosPalette.bodyFont(size: 12, weight: .medium))
                .foregroundStyle(TspIosPalette.muted)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    ForEach(Array(steps.enumerated()), id: \.offset) { _, step in
                        if let stepID = step["id"]?.stringValue, let stepLabel = step["label"]?.stringValue {
                            let isSel = (stepID == activeVal)
                            Button {
                                session.sendAction(surfaceId: surfaceID, nodeId: node.id, rawAction: "level=\(stepID)")
                            } label: {
                                Text(stepLabel)
                                    .font(TspIosPalette.bodyFont(size: 11.5, weight: isSel ? .semibold : .regular))
                                    .foregroundStyle(isSel ? TspIosPalette.fg : TspIosPalette.muted)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(isSel ? TspIosPalette.selectedBg : TspIosPalette.pillBg)
                                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func pickerRowView(itemID: TspValue, item: TspValue) -> some View {
        let plainLabel = item["label"]?.textValue ?? item["title"]?.textValue ?? item["text"]?.textValue ?? "Option"
        let detail = item["detail"]?.textValue ?? item["subtitle"]?.textValue ?? item["desc"]?.textValue
        let isSelected = node.props["selected"] == itemID
        let isCurrent = itemID.stringValue.map { currentIDs.contains($0) } ?? false
        let rawChips = item["chips"]?.arrayValue ?? []
        let badgeList = item["badges"]?.arrayValue ?? []
        let factsList = item["facts"]?.arrayValue ?? []
        let colsObj = item["cols"]?.objectValue

        Button {
            TspIosInteractions.pickerTap(itemID: itemID, node: node, surfaceID: surfaceID, session: session)
        } label: {
            HStack(alignment: .center, spacing: 8) {
                if let iconName = item["icon"]?.stringValue,
                   let sym = TspPalette.symbolName(forIcon: iconName) {
                    Image(systemName: sym)
                        .font(.system(size: 13))
                        .foregroundStyle(TspIosPalette.iconTint(forIcon: iconName, isSelected: isSelected))
                        .frame(width: 16)
                } else if let dotTone = item["dot"]?.stringValue, !dotTone.isEmpty {
                    Circle()
                        .fill(TspIosPalette.color(forTone: dotTone))
                        .frame(width: 6, height: 6)
                } else if isCurrent {
                    Circle()
                        .fill(TspIosPalette.accent)
                        .frame(width: 6, height: 6)
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        pickerTitleText(item: item, plainLabel: plainLabel)
                            .lineLimit(1)
                        ForEach(Array(badgeList.enumerated()), id: \.offset) { _, b in
                            if let bText = b["text"]?.stringValue, !bText.isEmpty {
                                Text(bText)
                                    .font(TspIosPalette.bodyFont(size: 10.5, weight: .medium))
                                    .foregroundStyle(TspIosPalette.color(forTone: b["tone"]?.stringValue ?? "muted"))
                                    .lineLimit(1)
                            }
                        }
                    }

                    if !rawChips.isEmpty {
                        HStack(spacing: 4) {
                            ForEach(Array(rawChips.prefix(4).enumerated()), id: \.offset) { _, chip in
                                if let text = chip["text"]?.stringValue, !text.isEmpty {
                                    let isOn = chip["on"]?.boolValue == true
                                    Text(text)
                                        .font(TspIosPalette.bodyFont(size: 10.5))
                                        .foregroundStyle(isOn ? TspIosPalette.fg : TspIosPalette.dim)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1.5)
                                        .background(isOn ? TspIosPalette.pillBg : Color.clear)
                                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                                .stroke(TspIosPalette.borderMuted, lineWidth: 0.75)
                                        )
                                }
                            }
                            if rawChips.count > 4 {
                                Text("+\(rawChips.count - 4)")
                                    .font(TspIosPalette.bodyFont(size: 10.5))
                                    .foregroundStyle(TspIosPalette.dim)
                            }
                        }
                    } else if let detail, !detail.isEmpty, detail.caseInsensitiveCompare(plainLabel) != .orderedSame {
                        TspIosPalette.richText(detail, font: TspIosPalette.bodyFont(size: 12), color: TspIosPalette.muted)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 4)

                if let colsObj, !columnDefs.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(columnDefs.prefix(2), id: \.id) { col in
                            if let val = colsObj[col.id]?.textValue, !val.isEmpty {
                                Text(val)
                                    .font(TspIosPalette.monoFont(size: 11))
                                    .foregroundStyle(TspIosPalette.muted)
                                    .lineLimit(1)
                            }
                        }
                    }
                } else if !factsList.isEmpty {
                    let factsText = factsList.compactMap(\.textValue).filter { !$0.isEmpty }.joined(separator: " · ")
                    if !factsText.isEmpty {
                        Text(factsText)
                            .font(TspIosPalette.digitFont(size: 11))
                            .foregroundStyle(TspIosPalette.dim)
                            .lineLimit(1)
                    }
                }

                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(TspIosPalette.fg)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(isSelected ? TspIosPalette.selectedBg : TspIosPalette.cardBg)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func pickerTitleText(item: TspValue, plainLabel: String) -> Text {
        if let spans = item["label"]?.arrayValue, !spans.isEmpty {
            return TspIosPalette.styledSpansText(spans, baseSize: 14, baseColor: TspIosPalette.fg)
        }
        if item["mark"]?.objectValue != nil, let slashIdx = plainLabel.firstIndex(of: "/") {
            let after = plainLabel.index(after: slashIdx)
            let prefix = String(plainLabel[..<after])
            let suffix = String(plainLabel[after...])
            if !suffix.isEmpty {
                return Text(prefix).font(TspIosPalette.bodyFont(size: 14)).foregroundStyle(TspIosPalette.dim)
                    + TspIosPalette.richText(suffix, font: TspIosPalette.bodyFont(size: 14), color: TspIosPalette.fg)
            }
        }
        return TspIosPalette.richText(plainLabel, font: TspIosPalette.bodyFont(size: 14), color: TspIosPalette.fg)
    }
}

/// Interactive fallback for unspecialized TSP node kinds.
/// Never renders `props["title"]` (which in TSP is a desktop hover tooltip) as visible button text.
private struct TspIosFallbackNodeView: View {
    let node: TspNode
    let subtreeVersion: UInt64
    let document: TspDocument
    let surfaceID: String
    let session: TspSession
    let isBusy: Bool
    var widgetState: TspIosWidgetState? = nil

    var body: some View {
        let _ = subtreeVersion
        VStack(alignment: .leading, spacing: 6) {
            let summary = node.props["label"]?.textValue
                ?? node.props["summary"]?.textValue
                ?? node.props["text"]?.textValue
            if let summary, !summary.isEmpty {
                let clickAction = node.props["actions"]?["click"]?.stringValue ?? node.props["action"]?.stringValue
                if let action = clickAction, !action.isEmpty {
                    Button {
                        session.sendAction(surfaceId: surfaceID, nodeId: node.id, rawAction: action)
                    } label: {
                        TspIosPalette.richText(summary, font: TspIosPalette.bodyFont(size: 14, weight: .medium), color: TspIosPalette.fg)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(TspIosPalette.pillBg)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)
                } else {
                    TspIosPalette.richText(summary, font: TspIosPalette.bodyFont(size: 14), color: TspIosPalette.fg)
                }
            }

            if let items = node.props["items"]?.arrayValue, !items.isEmpty {
                let selectOnly = node.props["actions"]?["click"]?.stringValue == "select"
                ForEach(Array(items.enumerated()), id: \.offset) { idx, item in
                    let itemID = item["id"] ?? item["value"] ?? .number(Double(idx))
                    let label = item["label"]?.textValue ?? item["title"]?.textValue ?? item["text"]?.textValue ?? item.textValue ?? "Item \(idx + 1)"
                    Button {
                        session.sendSelect(surfaceId: surfaceID, nodeId: node.id, item: itemID)
                        if !selectOnly {
                            session.sendActivate(surfaceId: surfaceID, nodeId: node.id, item: itemID)
                        }
                    } label: {
                        TspIosPalette.richText(label, font: TspIosPalette.bodyFont(size: 14), color: TspIosPalette.fg)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(TspIosPalette.pillBg)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }

            if node.props["editable"]?.boolValue == true {
                TspIosComposerView(surfaceID: surfaceID, node: node, session: session, isBusy: isBusy)
            }

            ForEach(node.children, id: \.self) { childID in
                if let child = document.node(childID), !child.isHidden {
                    TspIosNodeView(
                        nodeID: childID,
                        subtreeVersion: child.subtreeVersion,
                        document: document,
                        surfaceID: surfaceID,
                        session: session,
                        isBusy: isBusy
                    )
                }
            }
        }
    }
}

// MARK: - Document (`doc`), Menu (`menu`), and Tree (`tree`)

private struct TspIosDocView: View {
    let node: TspNode
    let surfaceID: String
    let session: TspSession
    let widgetState: TspIosWidgetState?

    @State private var isEditing = false
    @State private var draftText = ""
    @State private var editingCommentID: String?
    @State private var isAddingComment = false
    @State private var commentQuote = ""
    @State private var commentNote = ""

    private static func utf16Offset(of quote: String, in source: String) -> Int {
        guard !quote.isEmpty, let range = source.range(of: quote) else { return 0 }
        return source.utf16.distance(from: source.utf16.startIndex, to: range.lowerBound)
    }

    var body: some View {
        let text = node.props["text"]?.stringValue ?? ""
        let comments = node.props["comments"]?.arrayValue ?? []
        let canEdit = node.props["edit"]?.boolValue == true
        let canComment = node.props["comment"]?.boolValue == true

        VStack(alignment: .leading, spacing: 10) {
            if (canEdit || canComment) && !isEditing && !isAddingComment && editingCommentID == nil {
                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    if canComment {
                        Button {
                            let firstLine = text.split(separator: "\n", omittingEmptySubsequences: true).first.map(String.init) ?? ""
                            commentQuote = String(firstLine.prefix(80))
                            commentNote = ""
                            editingCommentID = nil
                            isAddingComment = true
                            session.sendEditing(surfaceId: surfaceID, nodeId: node.id, on: true)
                        } label: {
                            Label("Add note", systemImage: "text.bubble")
                                .font(TspIosPalette.bodyFont(size: 12, weight: .medium))
                                .foregroundStyle(TspIosPalette.muted)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(TspIosPalette.pillBg)
                                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                    if canEdit {
                        Button {
                            draftText = text
                            isEditing = true
                            session.sendEditing(surfaceId: surfaceID, nodeId: node.id, on: true)
                        } label: {
                            Label("Edit", systemImage: "pencil")
                                .font(TspIosPalette.bodyFont(size: 12, weight: .medium))
                                .foregroundStyle(TspIosPalette.muted)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(TspIosPalette.pillBg)
                                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if isEditing {
                TextEditor(text: $draftText)
                    .font(TspIosPalette.monoFont(size: 13))
                    .foregroundStyle(TspIosPalette.fg)
                    .frame(minHeight: 140)
                    .padding(8)
                    .background(TspIosPalette.editorBg)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(TspIosPalette.accent.opacity(0.6), lineWidth: 1)
                    )
                HStack(spacing: 8) {
                    Button("Save") {
                        isEditing = false
                        session.sendDocChange(surfaceId: surfaceID, nodeId: node.id, text: draftText)
                        session.sendEditing(surfaceId: surfaceID, nodeId: node.id, on: false)
                    }
                    .buttonStyle(.borderedProminent)
                    Button("Cancel") {
                        isEditing = false
                        session.sendEditing(surfaceId: surfaceID, nodeId: node.id, on: false)
                    }
                    .buttonStyle(.bordered)
                }
            } else {
                TspIosMarkdownView(
                    text: text,
                    marks: [],
                    links: [],
                    cwd: node.props["cwd"]?.stringValue,
                    nodeID: node.id,
                    surfaceID: surfaceID,
                    session: session,
                    widgetState: widgetState
                )
            }

            if isAddingComment || editingCommentID != nil {
                VStack(alignment: .leading, spacing: 8) {
                    if editingCommentID == nil {
                        TextField("Quoted excerpt", text: $commentQuote)
                            .font(TspIosPalette.bodyFont(size: 12))
                            .textFieldStyle(.roundedBorder)
                    }
                    TextField("Write a note…", text: $commentNote)
                        .font(TspIosPalette.bodyFont(size: 13))
                        .textFieldStyle(.roundedBorder)
                    HStack(spacing: 8) {
                        Button("Save note") {
                            let trimmedNote = commentNote.trimmingCharacters(in: .whitespacesAndNewlines)
                            let trimmedQuote = commentQuote.trimmingCharacters(in: .whitespacesAndNewlines)
                            if let existingID = editingCommentID {
                                if trimmedNote.isEmpty {
                                    session.sendUncomment(surfaceId: surfaceID, nodeId: node.id, commentId: existingID)
                                } else {
                                    session.sendCommentNote(surfaceId: surfaceID, nodeId: node.id, commentId: existingID, note: trimmedNote)
                                }
                            } else if !trimmedNote.isEmpty {
                                let at = Self.utf16Offset(of: trimmedQuote, in: text)
                                session.sendComment(surfaceId: surfaceID, nodeId: node.id, quote: trimmedQuote, at: at, note: trimmedNote)
                            }
                            isAddingComment = false
                            editingCommentID = nil
                            session.sendEditing(surfaceId: surfaceID, nodeId: node.id, on: false)
                        }
                        .buttonStyle(.borderedProminent)
                        Button("Cancel") {
                            isAddingComment = false
                            editingCommentID = nil
                            session.sendEditing(surfaceId: surfaceID, nodeId: node.id, on: false)
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding(10)
                .background(TspIosPalette.cardBg)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(TspIosPalette.accent.opacity(0.5), lineWidth: 1)
                )
            }

            if !comments.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(comments.enumerated()), id: \.offset) { idx, item in
                        if let obj = item.objectValue {
                            let commentID = obj["id"]?.stringValue ?? "c\(idx)"
                            let quote = (obj["quote"]?.stringValue ?? "")
                                .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                                .trimmingCharacters(in: .whitespacesAndNewlines)
                            let note = obj["note"]?.stringValue ?? ""
                            HStack(alignment: .top, spacing: 8) {
                                RoundedRectangle(cornerRadius: 1)
                                    .fill(TspIosPalette.accent.opacity(0.7))
                                    .frame(width: 2)
                                VStack(alignment: .leading, spacing: 3) {
                                    if !quote.isEmpty {
                                        Text(quote)
                                            .font(TspIosPalette.bodyFont(size: 12))
                                            .foregroundStyle(TspIosPalette.muted)
                                    }
                                    HStack(alignment: .center, spacing: 6) {
                                        Image(systemName: "pencil")
                                            .font(.system(size: 11, weight: .medium))
                                            .foregroundStyle(TspIosPalette.accent)
                                        Text(note)
                                            .font(TspIosPalette.bodyFont(size: 13))
                                            .foregroundStyle(TspIosPalette.fg)
                                        Spacer(minLength: 4)
                                        if canComment {
                                            Button {
                                                commentQuote = quote
                                                commentNote = note
                                                editingCommentID = commentID
                                                isAddingComment = false
                                                isEditing = false
                                                session.sendEditing(surfaceId: surfaceID, nodeId: node.id, on: true)
                                            } label: {
                                                Image(systemName: "pencil")
                                                    .font(.system(size: 11, weight: .medium))
                                                    .foregroundStyle(TspIosPalette.muted)
                                            }
                                            .buttonStyle(.plain)
                                            Button {
                                                session.sendUncomment(surfaceId: surfaceID, nodeId: node.id, commentId: commentID)
                                            } label: {
                                                Image(systemName: "trash")
                                                    .font(.system(size: 11, weight: .medium))
                                                    .foregroundStyle(TspIosPalette.muted)
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    }
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(TspIosPalette.cardBg)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .stroke(TspIosPalette.border, lineWidth: 1)
                            )
                        }
                    }
                }
            }
        }
    }
}

private struct TspIosMenuView: View {
    let node: TspNode
    let surfaceID: String
    let session: TspSession

    var body: some View {
        let text = node.props["text"]?.textValue ?? node.props["label"]?.textValue
        let icon = node.props["icon"]?.stringValue
        let resolvedSymbol = icon.flatMap { TspPalette.symbolName(forIcon: $0) }
        let showCaret = node.props["caret"]?.boolValue == true
        let isPrimary = node.props["trigger"]?.stringValue == "primary" || node.props["variant"]?.stringValue == "primary"
        let disabled = node.props["disabled"]?.boolValue == true
            || (node.props["disabled"]?.stringValue?.isEmpty == false)
        let rawItems = node.props["items"]?.arrayValue ?? []

        Menu {
            ForEach(Array(rawItems.enumerated()), id: \.offset) { _, item in
                if let str = item.stringValue {
                    if str == "-" {
                        Divider()
                    } else {
                        Text(str)
                    }
                } else if let obj = item.objectValue {
                    if let header = obj["header"]?.stringValue {
                        Text(header)
                    } else if let id = obj["id"]?.stringValue, !id.isEmpty {
                        let hasSubmenu = obj["items"]?.arrayValue != nil
                        let label = obj["label"]?.textValue ?? obj["label"]?.stringValue ?? id
                        let itemDisabled = hasSubmenu
                            || obj["disabled"]?.boolValue == true
                            || (obj["disabled"]?.stringValue?.isEmpty == false)
                        let danger = obj["danger"]?.boolValue == true
                        let hasRadio = (obj["radio"]?.stringValue?.isEmpty == false) || (obj["radio"]?.boolValue == true)
                        let checkedProp = obj["checked"]?.boolValue
                        let isCurrent = checkedProp == true
                        let nextChecked: Bool? = hasRadio ? true : checkedProp.map { !$0 }
                        Button(role: danger ? .destructive : nil) {
                            session.sendAction(
                                surfaceId: surfaceID,
                                nodeId: node.id,
                                rawAction: id,
                                checked: nextChecked,
                                splitRawAction: false
                            )
                        } label: {
                            if isCurrent {
                                Label(label, systemImage: "checkmark")
                            } else {
                                Text(hasSubmenu ? "\(label) ▸" : label)
                            }
                        }
                        .disabled(itemDisabled)
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                if let resolvedSymbol {
                    Image(systemName: resolvedSymbol)
                        .font(.system(size: 12, weight: .medium))
                }
                if let text, !text.isEmpty {
                    Text(text)
                        .font(TspIosPalette.bodyFont(size: 14, weight: .medium))
                } else if resolvedSymbol == nil {
                    Text("⋯")
                        .font(TspIosPalette.bodyFont(size: 14, weight: .medium))
                }
                if showCaret {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                }
            }
            .foregroundStyle(isPrimary ? Color.black : TspIosPalette.fg)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(isPrimary ? TspIosPalette.accent : TspIosPalette.pillBg)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(isPrimary ? Color.clear : TspIosPalette.border, lineWidth: 1)
            )
        }
        .disabled(disabled)
    }
}

private struct TspIosTreeView: View {
    let node: TspNode
    let surfaceID: String
    let session: TspSession
    @State private var openOverrides: [String: (base: Bool, value: Bool)] = [:]

    private struct FlatTreeRow: Identifiable {
        let id: String
        let itemID: String
        let depth: Int
        let label: String
        let hasChildren: Bool
        let propOpen: Bool
        let isOpen: Bool
    }

    private func flatten(_ items: [TspValue], depth: Int) -> [FlatTreeRow] {
        var out: [FlatTreeRow] = []
        for (idx, raw) in items.enumerated() {
            guard let obj = raw.objectValue else { continue }
            let itemID = obj["id"]?.stringValue ?? "\(depth):\(idx)"
            let children = obj["children"]?.arrayValue ?? []
            let hasChildren = !children.isEmpty
            let propOpen = obj["open"]?.boolValue ?? false
            let override = openOverrides[itemID]
            let isOpen = (override?.base == propOpen) ? (override?.value ?? propOpen) : propOpen
            let label = obj["label"]?.textValue ?? obj["label"]?.stringValue ?? itemID
            out.append(FlatTreeRow(
                id: "\(depth)-\(idx)-\(itemID)",
                itemID: itemID,
                depth: depth,
                label: label,
                hasChildren: hasChildren,
                propOpen: propOpen,
                isOpen: isOpen
            ))
            if hasChildren && isOpen {
                out.append(contentsOf: flatten(children, depth: depth + 1))
            }
        }
        return out
    }

    var body: some View {
        let rows = flatten(node.props["nodes"]?.arrayValue ?? [], depth: 0)
        VStack(alignment: .leading, spacing: 4) {
            ForEach(rows) { row in
                HStack(spacing: 6) {
                    Image(systemName: row.hasChildren ? (row.isOpen ? "chevron.down" : "chevron.right") : "circle.fill")
                        .font(.system(size: row.hasChildren ? 10 : 4, weight: .semibold))
                        .foregroundStyle(row.hasChildren ? TspIosPalette.muted : TspIosPalette.dim)
                    Text(row.label)
                        .font(TspIosPalette.bodyFont(size: 13))
                        .foregroundStyle(TspIosPalette.fg)
                    Spacer(minLength: 0)
                }
                .padding(.leading, CGFloat(row.depth) * 16)
                .contentShape(Rectangle())
                .onTapGesture {
                    guard row.hasChildren else { return }
                    let next = !row.isOpen
                    openOverrides[row.itemID] = (base: row.propOpen, value: next)
                    session.sendToggleOpen(surfaceId: surfaceID, nodeId: node.id, open: next, item: row.itemID)
                }
            }
        }
    }
}
