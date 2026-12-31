import SwiftUI
import UIKit

// MARK: - Agents Tray (`omp.tray`) & Steering Pill (`omp.composer.to`)

struct TspIosTrayCardDescriptor: Identifiable, Equatable {
    let ref: String
    let nodeID: String
    let item: String
    let status: String
    let tone: String?
    let muted: Bool
    let switchModel: Bool
    let look: Bool
    let hasStopMenuAction: Bool
    let menuActions: [(id: String, label: String, tone: String?)]

    var id: String { ref }

    var isBatchEligible: Bool {
        item == "agent" && (status == "queued" || status == "running")
    }

    var isDismissible: Bool {
        item == "done" || status == "done" || status == "failed" || status == "stopped"
    }

    static func parseMenuActions(from card: TspNode) -> [(id: String, label: String, tone: String?)] {
        let actionsObj = card.props["actions"]?.objectValue
        let rawList = actionsObj?["menu"]?.arrayValue ?? actionsObj?["hold"]?.arrayValue ?? []
        var out: [(id: String, label: String, tone: String?)] = []
        for entry in rawList {
            if let s = entry.stringValue, !s.isEmpty {
                out.append((id: s, label: s, tone: nil))
            } else if let obj = entry.objectValue,
                      let id = obj["id"]?.stringValue ?? obj["act"]?.stringValue, !id.isEmpty {
                let label = obj["label"]?.stringValue ?? obj["text"]?.stringValue ?? id
                let tone = obj["tone"]?.stringValue
                out.append((id: id, label: label, tone: tone))
            }
        }
        return out
    }

    static func == (lhs: TspIosTrayCardDescriptor, rhs: TspIosTrayCardDescriptor) -> Bool {
        lhs.ref == rhs.ref
            && lhs.nodeID == rhs.nodeID
            && lhs.item == rhs.item
            && lhs.status == rhs.status
            && lhs.tone == rhs.tone
            && lhs.muted == rhs.muted
            && lhs.switchModel == rhs.switchModel
            && lhs.look == rhs.look
            && lhs.hasStopMenuAction == rhs.hasStopMenuAction
    }
}

struct TspIosTrayView: View {
    let node: TspNode
    let subtreeVersion: UInt64
    let document: TspDocument
    let surfaceID: String
    let session: TspSession
    let isBusy: Bool
    let widgetState: TspIosWidgetState?

    @State private var selectedRefs: Set<String> = []

    private var children: [TspNode] {
        node.children.compactMap { document.node($0) }.filter { !$0.isHidden }
    }

    private var cardNodes: [TspNode] {
        children.filter { $0.role == "omp.tray.card" }
    }

    private var peekNode: TspNode? {
        children.first { $0.role == "omp.tray.peek" }
    }

    private var batchEnabled: Bool {
        node.props["batch"]?.boolValue == true
    }

    private var peekRef: String? {
        node.props["peek"]?.stringValue ?? peekNode?.props["ref"]?.stringValue
    }

    private var descriptors: [TspIosTrayCardDescriptor] {
        cardNodes.map { card in
            let ref = card.props["ref"]?.stringValue ?? card.id
            let item = card.props["item"]?.stringValue ?? "agent"
            let status = card.props["status"]?.stringValue ?? (item == "done" ? "done" : "running")
            let tone = card.props["tone"]?.stringValue
            let muted = item == "done" || tone == "muted" || node.props["quiet"]?.boolValue == true
            let switchModel = card.props["switchModel"]?.boolValue == true
            let look = card.props["look"]?.boolValue != false
            let menuActions = TspIosTrayCardDescriptor.parseMenuActions(from: card)
            let hasStop = menuActions.contains { entry in
                let verb = entry.id.split(separator: "=", maxSplits: 1).first.map(String.init) ?? entry.id
                return verb == "tray.stop"
            }
            return TspIosTrayCardDescriptor(
                ref: ref,
                nodeID: card.id,
                item: item,
                status: status,
                tone: tone,
                muted: muted,
                switchModel: switchModel,
                look: look,
                hasStopMenuAction: hasStop,
                menuActions: menuActions
            )
        }
    }

    var body: some View {
        let _ = subtreeVersion
        let descs = descriptors
        let eligibleRefs = Set(descs.filter(\.isBatchEligible).map(\.ref))
        let effectiveSelected = batchEnabled ? selectedRefs.intersection(eligibleRefs) : []

        VStack(alignment: .leading, spacing: 6) {
            trayHeader(descriptors: descs)

            if !cardNodes.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 8) {
                        ForEach(Array(zip(cardNodes, descs)), id: \.1.ref) { card, desc in
                            trayCardView(
                                card: card,
                                descriptor: desc,
                                isSelected: effectiveSelected.contains(desc.ref),
                                isPeeked: peekRef == desc.ref
                            )
                        }
                    }
                    .padding(.vertical, 1)
                }
            }

            if batchEnabled && !effectiveSelected.isEmpty {
                trayBatchBar(descriptors: descs, selected: effectiveSelected)
            }

            if let peekNode {
                trayPeekView(peekNode)
            }
        }
    }

    @ViewBuilder
    private func trayHeader(descriptors: [TspIosTrayCardDescriptor]) -> some View {
        let activeCount = descriptors.filter { $0.item == "agent" && ($0.status == "running" || $0.status == "queued") }.count
        let titleText = activeCount > 0 ? "Agents · \(activeCount) active" : "Agents"

        HStack(spacing: 6) {
            Text(titleText)
                .font(TspIosPalette.bodyFont(size: 11.5, weight: .medium))
                .foregroundStyle(TspIosPalette.footerFg)
                .lineLimit(1)

            if let mainState = node.props["main"]?.stringValue, !mainState.isEmpty {
                let hasHudStatus = document.dockNode.flatMap { dock in
                    TspIosNodeView.findDescendant(in: document, root: dock) { $0.role == "omp.hud.status" && !$0.isHidden }
                } != nil
                if !hasHudStatus {
                    let tone: String? = mainState == "working" ? "accent" : (mainState == "waiting" ? "warning" : "muted")
                    let color = TspIosPalette.color(forTone: tone)
                    Text("main: \(mainState)")
                        .font(TspIosPalette.bodyFont(size: 10.5, weight: .medium))
                        .foregroundStyle(color)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(color.opacity(0.14))
                        .clipShape(Capsule())
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)

            if descriptors.contains(where: \.isDismissible) {
                trayRailButton(title: "Clear done", tone: nil, enabled: true) {
                    session.sendAction(surfaceId: surfaceID, nodeId: node.id, rawAction: "tray.dismiss_all")
                }
            }

            if node.props["hub"]?.boolValue != false {
                trayRailButton(title: "Hub", tone: nil, enabled: true) {
                    session.sendAction(surfaceId: surfaceID, nodeId: node.id, rawAction: "agents.open")
                }
            }

            trayRailButton(title: "Work Tape", tone: "accent", enabled: true) {
                session.sendAction(surfaceId: surfaceID, nodeId: node.id, rawAction: "fleet.tape=on")
            }
        }
        .padding(.horizontal, 2)
    }

    @ViewBuilder
    private func trayCardView(
        card: TspNode,
        descriptor: TspIosTrayCardDescriptor,
        isSelected: Bool,
        isPeeked: Bool
    ) -> some View {
        let cardChildren = card.children.compactMap { document.node($0) }.filter { !$0.isHidden }
        let cardWidth: CGFloat = descriptor.item == "done" ? 168 : 210
        let clickAction = card.props["actions"]?["click"]?.stringValue

        let bg: Color = {
            if isSelected { return Color(red: 0.10, green: 0.145, blue: 0.205) }
            if isPeeked { return Color(red: 0.105, green: 0.115, blue: 0.135) }
            if descriptor.status == "failed" || descriptor.tone == "error" { return TspIosPalette.errorBg }
            if descriptor.muted { return Color(red: 0.055, green: 0.057, blue: 0.062) }
            if descriptor.status == "running" || descriptor.tone == "accent" { return Color(red: 0.085, green: 0.088, blue: 0.096) }
            return TspIosPalette.cardBg
        }()
        let border: Color = {
            if isSelected || isPeeked { return TspIosPalette.link.opacity(0.85) }
            if descriptor.status == "failed" || descriptor.tone == "error" { return TspIosPalette.error.opacity(0.45) }
            if descriptor.muted { return TspIosPalette.borderMuted }
            if descriptor.status == "running" || descriptor.tone == "accent" { return TspIosPalette.borderAccent }
            return TspIosPalette.border
        }()

        VStack(alignment: .leading, spacing: 4) {
            let headNode = cardChildren.first { $0.role == "omp.tray.head" }
            if let headNode {
                trayCardHead(headNode, descriptor: descriptor, isSelected: isSelected)
            } else {
                HStack(spacing: 5) {
                    trayStatusGlyph(status: descriptor.status, tone: descriptor.tone, isSelected: isSelected)
                    Text(card.props["title"]?.stringValue ?? descriptor.ref)
                        .font(TspIosPalette.bodyFont(size: 12, weight: .medium))
                        .foregroundStyle(TspIosPalette.fg)
                        .lineLimit(1)
                }
            }

            ForEach(cardChildren.filter { $0.role != "omp.tray.head" }, id: \.id) { child in
                switch child.role {
                case "omp.tray.doing":
                    let text = Self.joinedTrayText(child, in: document)
                    if !text.isEmpty {
                        Text(text)
                            .font(TspIosPalette.bodyFont(size: 11.5))
                            .foregroundStyle(descriptor.status == "failed" ? TspIosPalette.error : TspIosPalette.muted)
                            .lineLimit(1)
                    }
                case "omp.tray.why":
                    let text = Self.joinedTrayText(child, in: document)
                    if !text.isEmpty {
                        Text(text)
                            .font(TspIosPalette.bodyFont(size: 11))
                            .foregroundStyle(TspIosPalette.warning)
                            .lineLimit(1)
                    }
                case "omp.tray.meta":
                    let text = Self.formattedTrayMeta(child, card: card, in: document)
                    if !text.isEmpty {
                        Text(text)
                            .font(TspIosPalette.bodyFont(size: 10.5))
                            .foregroundStyle(TspIosPalette.dim)
                            .lineLimit(1)
                            .padding(.top, -2)
                            .padding(.bottom, 3)
                    }
                case "omp.tray.acts":
                    trayActionButtonsRow(child)
                case "omp.tray.effort":
                    EmptyView()
                default:
                    if child.kind != "effort", TspIosNodeView.hasVisibleContent(child, in: document, inDock: true) {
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
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .frame(width: cardWidth, alignment: .topLeading)
        .background(bg)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(border, lineWidth: (isSelected || isPeeked) ? 1.25 : 1)
        )
        .contentShape(Rectangle())
        .onTapGesture {
            if let clickAction, !clickAction.isEmpty {
                session.sendAction(surfaceId: surfaceID, nodeId: card.id, rawAction: clickAction)
            } else if descriptor.look {
                let nextPeek = (peekRef == descriptor.ref) ? "" : descriptor.ref
                session.sendAction(surfaceId: surfaceID, nodeId: node.id, rawAction: "tray.peek=\(nextPeek)")
            }
        }
        .contextMenu {
            if batchEnabled && descriptor.isBatchEligible {
                Button {
                    if selectedRefs.contains(descriptor.ref) {
                        selectedRefs.remove(descriptor.ref)
                    } else {
                        selectedRefs.insert(descriptor.ref)
                    }
                } label: {
                    Label(isSelected ? "Deselect" : "Select for Batch", systemImage: isSelected ? "checkmark.circle.fill" : "circle")
                }
            }
            ForEach(Array(descriptor.menuActions.enumerated()), id: \.offset) { _, act in
                Button(role: act.tone == "error" ? .destructive : nil) {
                    session.sendAction(surfaceId: surfaceID, nodeId: card.id, rawAction: act.id)
                } label: {
                    Text(act.label)
                }
            }
        }
    }

    @ViewBuilder
    private func trayCardHead(
        _ head: TspNode,
        descriptor: TspIosTrayCardDescriptor,
        isSelected: Bool
    ) -> some View {
        let headChildren = head.children.compactMap { document.node($0) }.filter { !$0.isHidden }
        HStack(spacing: 5) {
            if batchEnabled && descriptor.isBatchEligible {
                Button {
                    if selectedRefs.contains(descriptor.ref) {
                        selectedRefs.remove(descriptor.ref)
                    } else {
                        selectedRefs.insert(descriptor.ref)
                    }
                } label: {
                    trayStatusGlyph(status: descriptor.status, tone: descriptor.tone, isSelected: isSelected)
                }
                .buttonStyle(.plain)
            } else {
                trayStatusGlyph(status: descriptor.status, tone: descriptor.tone, isSelected: isSelected)
            }

            ForEach(headChildren, id: \.id) { child in
                switch child.role {
                case "omp.tray.dot":
                    EmptyView()
                case "omp.tray.name":
                    Text(TspIosNodeView.plainText(of: child))
                        .font(TspIosPalette.bodyFont(size: 12, weight: descriptor.muted ? .regular : .medium))
                        .foregroundStyle(descriptor.muted ? TspIosPalette.muted : TspIosPalette.fg)
                        .lineLimit(1)
                case "omp.tray.unread":
                    let text = TspIosNodeView.plainText(of: child)
                    if !text.isEmpty {
                        Text(text)
                            .font(TspIosPalette.digitFont(size: 10, weight: .semibold))
                            .foregroundStyle(TspIosPalette.link)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(TspIosPalette.link.opacity(0.22))
                            .clipShape(Capsule())
                    }
                case "omp.tray.time":
                    if child.kind == "elapsed" {
                        TspIosElapsedView(node: child, size: 11, color: TspIosPalette.dim)
                    } else {
                        let text = TspIosNodeView.plainText(of: child)
                        if !text.isEmpty {
                            Text(text)
                                .font(TspIosPalette.digitFont(size: 11))
                                .foregroundStyle(TspIosPalette.dim)
                                .lineLimit(1)
                        }
                    }
                case "omp.tray.tools":
                    let text = TspIosNodeView.plainText(of: child)
                    if !text.isEmpty {
                        Text(text)
                            .font(TspIosPalette.digitFont(size: 10.5))
                            .foregroundStyle(TspIosPalette.dim)
                            .lineLimit(1)
                    }
                default:
                    if child.kind == "elapsed" {
                        TspIosElapsedView(node: child, size: 11, color: TspIosPalette.dim)
                    } else {
                        let text = TspIosNodeView.plainText(of: child)
                        if !text.isEmpty {
                            Text(text)
                                .font(TspIosPalette.bodyFont(size: 11))
                                .foregroundStyle(TspIosPalette.muted)
                                .lineLimit(1)
                        }
                    }
                }
            }

            Spacer(minLength: 2)

            if !descriptor.menuActions.isEmpty {
                Menu {
                    ForEach(Array(descriptor.menuActions.enumerated()), id: \.offset) { _, act in
                        Button(role: act.tone == "error" ? .destructive : nil) {
                            session.sendAction(surfaceId: surfaceID, nodeId: descriptor.nodeID, rawAction: act.id)
                        } label: {
                            Text(act.label)
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(TspIosPalette.muted)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 2)
                        .background(TspIosPalette.pillBg)
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                }
            }
        }
    }

    @ViewBuilder
    private func trayActionButtonsRow(_ actsNode: TspNode) -> some View {
        let buttons = actsNode.children.compactMap { document.node($0) }.filter { !$0.isHidden }
        HStack(spacing: 5) {
            ForEach(buttons, id: \.id) { btn in
                if let parsed = Self.parsedTrayButton(btn, in: document), !parsed.label.isEmpty {
                    trayRailButton(title: parsed.label, tone: parsed.tone, enabled: parsed.enabled) {
                        if let act = parsed.action {
                            session.sendAction(surfaceId: surfaceID, nodeId: parsed.nodeID, rawAction: act)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func trayBatchBar(
        descriptors: [TspIosTrayCardDescriptor],
        selected: Set<String>
    ) -> some View {
        let ordered = descriptors.filter { selected.contains($0.ref) }
        let selectedRefsList = ordered.map(\.ref)
        let canSwitchModel = !ordered.isEmpty && ordered.allSatisfy(\.switchModel)
        let canStopTurn = ordered.contains(where: \.hasStopMenuAction)

        let emitBatch: (String) -> Void = { op in
            guard let json = Self.encodeRefArrayJSON(selectedRefsList) else { return }
            session.sendAction(surfaceId: surfaceID, nodeId: node.id, rawAction: "tray.batch.\(op)=\(json)")
        }

        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                Text("\(ordered.count) selected")
                    .font(TspIosPalette.bodyFont(size: 11.5, weight: .medium))
                    .foregroundStyle(TspIosPalette.link)
                trayRailButton(title: "Steer", tone: "accent", enabled: true) { emitBatch("steer") }
                trayRailButton(title: "Switch model", tone: nil, enabled: canSwitchModel) { emitBatch("model") }
                trayRailButton(title: "Stop turn", tone: "warning", enabled: canStopTurn) { emitBatch("stop") }
                trayRailButton(title: "Kill", tone: "error", enabled: true) { emitBatch("kill") }
                trayRailButton(title: "Clear", tone: nil, enabled: true) { selectedRefs.removeAll() }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
        }
        .background(Color(red: 0.09, green: 0.13, blue: 0.185))
        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .stroke(TspIosPalette.link.opacity(0.45), lineWidth: 1)
        )
    }

    @ViewBuilder
    private func trayPeekView(_ peek: TspNode) -> some View {
        let peekChildren = peek.children.compactMap { document.node($0) }.filter { !$0.isHidden }
        let headNode = peekChildren.first { $0.role == "omp.tray.peek.head" }
        let bodyNodes = peekChildren.filter { $0.role != "omp.tray.peek.head" }

        VStack(alignment: .leading, spacing: 0) {
            if let headNode {
                trayPeekHead(headNode)
                Divider().overlay(TspIosPalette.borderMuted)
            }

            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(bodyNodes, id: \.id) { child in
                        trayPeekBodyNode(child)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
            }
            .frame(maxHeight: 160)
        }
        .background(TspIosPalette.overlayBg)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(TspIosPalette.borderAccent, lineWidth: 1)
        )
    }

    @ViewBuilder
    private func trayPeekHead(_ head: TspNode) -> some View {
        let headChildren = head.children.compactMap { document.node($0) }.filter { !$0.isHidden }
        let leftNodes = headChildren.filter { $0.kind != "button" && $0.kind != "buttons" && $0.role != "omp.tray.acts" }
        let rightNodes = headChildren.filter { $0.kind == "button" || $0.kind == "buttons" || $0.role == "omp.tray.acts" }

        HStack(spacing: 6) {
            if let status = head.props["status"]?.stringValue {
                trayStatusGlyph(status: status, tone: head.props["tone"]?.stringValue, isSelected: false)
            }
            ForEach(Array(leftNodes.enumerated()), id: \.element.id) { idx, child in
                if child.kind == "elapsed" {
                    TspIosElapsedView(node: child, size: 11, color: TspIosPalette.dim)
                } else {
                    let text = TspIosNodeView.plainText(of: child)
                    if !text.isEmpty {
                        let isMeta = child.role == "omp.tray.peek.meta" || child.role == "omp.tray.time"
                        Text(text)
                            .font(TspIosPalette.bodyFont(size: (idx == 0 && !isMeta) ? 12 : 11, weight: (idx == 0 && !isMeta) ? .medium : .regular))
                            .foregroundStyle(isMeta ? TspIosPalette.dim : (idx == 0 ? TspIosPalette.fg : TspIosPalette.muted))
                            .lineLimit(1)
                    }
                }
            }
            Spacer(minLength: 4)
            ForEach(rightNodes, id: \.id) { child in
                if child.kind == "button" {
                    if let parsed = Self.parsedTrayButton(child, in: document), !parsed.label.isEmpty {
                        trayRailButton(title: parsed.label, tone: parsed.tone, enabled: parsed.enabled) {
                            if let act = parsed.action {
                                session.sendAction(surfaceId: surfaceID, nodeId: parsed.nodeID, rawAction: act)
                            }
                        }
                    }
                } else {
                    trayActionButtonsRow(child)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private func trayPeekBodyNode(_ child: TspNode) -> some View {
        switch child.role {
        case "omp.tray.peek.task":
            let text = Self.joinedTrayText(child, in: document)
            if !text.isEmpty {
                Text(text)
                    .font(TspIosPalette.bodyFont(size: 12))
                    .foregroundStyle(TspIosPalette.fg)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case "omp.tray.tail":
            VStack(alignment: .leading, spacing: 3) {
                ForEach(child.children.compactMap { document.node($0) }.filter { !$0.isHidden }, id: \.id) { ev in
                    let text = Self.joinedTrayText(ev, in: document)
                    if !text.isEmpty {
                        let color = ev.props["tone"]?.stringValue.map { TspIosPalette.color(forTone: $0) } ?? TspIosPalette.muted
                        Text(text)
                            .font(TspIosPalette.monoFont(size: 11))
                            .foregroundStyle(color)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        case "omp.tray.done":
            VStack(alignment: .leading, spacing: 3) {
                ForEach(child.children.compactMap { document.node($0) }.filter { !$0.isHidden }, id: \.id) { item in
                    if item.role == "omp.tray.done.more" {
                        Text(TspIosNodeView.plainText(of: item))
                            .font(TspIosPalette.bodyFont(size: 11))
                            .foregroundStyle(TspIosPalette.dim)
                            .lineLimit(1)
                    } else {
                        let status = item.props["status"]?.stringValue ?? "done"
                        let text = Self.joinedTrayText(item, in: document)
                        let clickAct = item.props["actions"]?["click"]?.stringValue ?? item.props["action"]?.stringValue
                        let row = HStack(spacing: 6) {
                            trayStatusGlyph(status: status, tone: item.props["tone"]?.stringValue, isSelected: false)
                            Text(text)
                                .font(TspIosPalette.bodyFont(size: 11.5))
                                .foregroundStyle(TspIosPalette.fg)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)

                        if let clickAct, !clickAct.isEmpty {
                            Button {
                                session.sendAction(surfaceId: surfaceID, nodeId: item.id, rawAction: clickAct)
                            } label: {
                                row.contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        } else {
                            row
                        }
                    }
                }
            }
        default:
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

    @ViewBuilder
    private func trayRailButton(
        title: String,
        tone: String?,
        enabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        let style: (fg: Color, bg: Color, border: Color) = {
            if !enabled {
                return (TspIosPalette.dim.opacity(0.55), Color.white.opacity(0.02), TspIosPalette.borderMuted.opacity(0.6))
            }
            switch tone {
            case "error":
                return (TspIosPalette.error, TspIosPalette.error.opacity(0.12), TspIosPalette.error.opacity(0.4))
            case "warning":
                return (TspIosPalette.warning, TspIosPalette.warning.opacity(0.10), TspIosPalette.warning.opacity(0.35))
            case "accent":
                return (TspIosPalette.link, TspIosPalette.link.opacity(0.12), TspIosPalette.link.opacity(0.4))
            default:
                return (TspIosPalette.footerFg, TspIosPalette.pillBg, TspIosPalette.border)
            }
        }()

        Button(action: action) {
            Text(title)
                .font(TspIosPalette.bodyFont(size: 11, weight: .medium))
                .foregroundStyle(style.fg)
                .lineLimit(1)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(style.bg)
                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .stroke(style.border, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }

    @ViewBuilder
    private func trayStatusGlyph(status: String, tone: String?, isSelected: Bool) -> some View {
        if isSelected {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 11.5))
                .foregroundStyle(TspIosPalette.link)
        } else {
            switch status {
            case "running":
                Circle()
                    .fill(TspIosPalette.link)
                    .frame(width: 7, height: 7)
            case "queued":
                Circle()
                    .stroke(TspIosPalette.pending, lineWidth: 1.4)
                    .frame(width: 7, height: 7)
            case "done":
                Image(systemName: "checkmark")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(tone == "muted" ? TspIosPalette.muted : TspIosPalette.success)
            case "failed":
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(TspIosPalette.error)
            case "stopped":
                Image(systemName: "stop.fill")
                    .font(.system(size: 8.5))
                    .foregroundStyle(TspIosPalette.muted)
            default:
                Circle()
                    .fill(TspIosPalette.color(forTone: tone))
                    .frame(width: 6, height: 6)
            }
        }
    }

    static func parsedTrayButton(
        _ btn: TspNode,
        in doc: TspDocument
    ) -> (nodeID: String, label: String, action: String?, tone: String?, enabled: Bool)? {
        guard !btn.isHidden else { return nil }
        let label = btn.props["label"]?.stringValue
            ?? btn.props["text"]?.stringValue
            ?? joinedTrayText(btn, in: doc)
        let act = btn.props["actions"]?["click"]?.stringValue
            ?? btn.props["act"]?.stringValue
            ?? btn.props["action"]?.stringValue
        let tone = btn.props["tone"]?.stringValue
        let disabled = btn.props["disabled"]?.boolValue == true
        return (nodeID: btn.id, label: label, action: act, tone: tone, enabled: !disabled && act != nil)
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

    static func joinedTrayText(_ node: TspNode, in doc: TspDocument) -> String {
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

    static func encodeRefArrayJSON(_ refs: [String]) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: refs, options: []),
              let str = String(data: data, encoding: .utf8) else { return nil }
        return str
    }
}

/// Steering target banner pill above composer (`omp.composer.to`).
struct TspIosComposerToView: View {
    let node: TspNode
    let document: TspDocument
    let session: TspSession

    var body: some View {
        let status = node.props["status"]?.stringValue ?? "running"
        let children = node.children.compactMap { document.node($0) }.filter { !$0.isHidden }
        let nameChild = children.first { $0.role == "omp.composer.to.name" }
        let doingChild = children.first { $0.role == "omp.composer.to.doing" }
        let nameText = nameChild.map(TspIosNodeView.plainText) ?? node.props["title"]?.stringValue ?? ""
        let doingText = doingChild.map(TspIosNodeView.plainText) ?? ""

        HStack(spacing: 6) {
            Circle()
                .fill(status == "queued" ? TspIosPalette.pending : TspIosPalette.link)
                .frame(width: 7, height: 7)
            Text("To")
                .font(TspIosPalette.bodyFont(size: 11.5))
                .foregroundStyle(TspIosPalette.muted)
            if !nameText.isEmpty {
                Text(nameText)
                    .font(TspIosPalette.bodyFont(size: 11.5, weight: .medium))
                    .foregroundStyle(TspIosPalette.fg)
                    .lineLimit(1)
            }
            if !doingText.isEmpty {
                Text(doingText)
                    .font(TspIosPalette.bodyFont(size: 11))
                    .foregroundStyle(TspIosPalette.muted)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Button {
                session.sendRawPty(Data([0x1B]))
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(TspIosPalette.dim)
                    .padding(4)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Cancel steering")
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(Color(red: 0.085, green: 0.12, blue: 0.17))
        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .stroke(TspIosPalette.link.opacity(0.35), lineWidth: 1)
        )
    }
}

// MARK: - Work Tape Timeline Overlay (`omp.overlay.tape` / `omp.tape`)

struct TspIosTapeModel: Equatable {
    struct Cmd: Equatable, Identifiable {
        let id: Int
        let t0: Double
        let t1: Double?
        let state: String
        let label: String
    }

    struct Span: Equatable, Identifiable {
        let id: Int
        let t0: Double
        let t1: Double?
        let state: String
        let label: String
        let target: String?
        let tool: String?
        let cmds: [Cmd]
    }

    struct Lane: Equatable, Identifiable {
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

    static func parse(tapeNode: TspNode, in doc: TspDocument) -> TspIosTapeModel {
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

            let spans: [Span] = spanNodes.enumerated().map { sIdx, spanNode in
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

                let cmds: [Cmd] = cmdNodes.enumerated().map { cIdx, cmdNode in
                    let ct0 = finiteNumber(cmdNode.props["t0"]?.numberValue, fallback: t0)
                    let rawCt1 = cmdNode.props["t1"]?.numberValue
                    let ct1 = (rawCt1?.isFinite == true) ? rawCt1 : nil
                    let cstate = cmdNode.props["state"]?.stringValue ?? (ct1 == nil ? "run" : "ok")
                    let clabel = cmdNode.props["label"]?.stringValue
                        ?? cmdNode.props["text"]?.stringValue
                        ?? ""
                    return Cmd(id: cIdx, t0: ct0, t1: ct1, state: cstate, label: clabel)
                }

                return Span(
                    id: sIdx,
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

        return TspIosTapeModel(startMs: startMs, nowMs: nowMs, lanes: lanes)
    }
}

struct TspIosTapeOverlayView: View {
    let overlayNode: TspNode
    let tapeNode: TspNode
    let document: TspDocument
    let surfaceID: String
    let session: TspSession

    @State private var inspectedText: String?

    var body: some View {
        let model = TspIosTapeModel.parse(tapeNode: tapeNode, in: document)
        let elapsedMs = max(0, model.nowMs - model.startMs)
        let laneWord = model.lanes.count == 1 ? "lane" : "lanes"
        let activeCount = model.lanes.filter { $0.status == "running" || $0.status == "queued" }.count
        let activePart = activeCount > 0 ? " · \(activeCount) active" : ""
        let summary = "\(model.lanes.count) \(laneWord)\(activePart) · \(TspIosTapeModel.safeDurationText(elapsedMs))"

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text("Work Tape")
                    .font(TspIosPalette.bodyFont(size: 14, weight: .semibold))
                    .foregroundStyle(TspIosPalette.fg)
                    .lineLimit(1)
                Text(summary)
                    .font(TspIosPalette.bodyFont(size: 11.5))
                    .foregroundStyle(TspIosPalette.muted)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button {
                    session.sendAction(surfaceId: surfaceID, nodeId: overlayNode.id, rawAction: "fleet.tape=off")
                } label: {
                    Text("Close")
                        .font(TspIosPalette.bodyFont(size: 12, weight: .medium))
                        .foregroundStyle(TspIosPalette.footerFg)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(TspIosPalette.pillBg)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(TspIosPalette.border, lineWidth: 1))
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(Color(red: 0.075, green: 0.078, blue: 0.085))

            Divider().overlay(TspIosPalette.border)

            if let inspectedText, !inspectedText.isEmpty {
                HStack(spacing: 6) {
                    Text(inspectedText)
                        .font(TspIosPalette.monoFont(size: 11))
                        .foregroundStyle(TspIosPalette.fg)
                        .lineLimit(2)
                    Spacer(minLength: 4)
                    Button {
                        self.inspectedText = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(TspIosPalette.dim)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(Color.white.opacity(0.03))
                Divider().overlay(TspIosPalette.borderMuted)
            }

            if model.lanes.isEmpty {
                Text("No active or recent agent/job lanes yet.")
                    .font(TspIosPalette.bodyFont(size: 12.5))
                    .foregroundStyle(TspIosPalette.muted)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 32)
            } else {
                tapeRuler(model: model)
                Divider().overlay(TspIosPalette.border)
                ScrollView(.vertical) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(model.lanes.enumerated()), id: \.element.id) { idx, lane in
                            tapeLaneRow(lane: lane, index: idx, model: model)
                            Divider().overlay(TspIosPalette.borderMuted)
                        }
                    }
                }
                .frame(maxHeight: 360)
            }
        }
        .background(TspIosPalette.overlayBg)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(TspIosPalette.borderAccent, lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.45), radius: 18, y: 8)
    }

    @ViewBuilder
    private func tapeRuler(model: TspIosTapeModel) -> some View {
        let spanMs = max(0, model.nowMs - model.startMs)
        HStack(spacing: 0) {
            Text("LANES")
                .font(TspIosPalette.bodyFont(size: 10, weight: .medium))
                .foregroundStyle(TspIosPalette.dim)
                .frame(width: 112, alignment: .leading)
                .padding(.leading, 10)
            Divider().overlay(TspIosPalette.border)
            HStack {
                Text(TspIosTapeModel.safeDurationText(0))
                Spacer()
                if spanMs > 0 {
                    Text(TspIosTapeModel.safeDurationText(spanMs * 0.5))
                    Spacer()
                }
                Text(TspIosTapeModel.safeDurationText(spanMs))
            }
            .font(TspIosPalette.monoFont(size: 9.5))
            .foregroundStyle(TspIosPalette.dim)
            .padding(.horizontal, 8)
        }
        .frame(height: 24)
        .background(Color(red: 0.065, green: 0.068, blue: 0.074))
    }

    @ViewBuilder
    private func tapeLaneRow(lane: TspIosTapeModel.Lane, index: Int, model: TspIosTapeModel) -> some View {
        let spanMs = max(0, model.nowMs - model.startMs)
        HStack(spacing: 0) {
            Button {
                session.sendAction(surfaceId: surfaceID, nodeId: tapeNode.id, rawAction: "fleet.open=\(lane.ref)")
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(Self.statusColor(lane.status))
                            .frame(width: 6.5, height: 6.5)
                        Text(lane.name)
                            .font(TspIosPalette.bodyFont(size: 11.5, weight: .medium))
                            .foregroundStyle(TspIosPalette.fg)
                            .lineLimit(1)
                    }
                    HStack(spacing: 4) {
                        Text(lane.kind == "job" ? "job" : "agent")
                            .font(TspIosPalette.monoFont(size: 9))
                            .foregroundStyle(lane.kind == "job" ? TspIosPalette.warning : TspIosPalette.muted)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(TspIosPalette.pillBg)
                            .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
                        if let meta = lane.meta, !meta.isEmpty {
                            Text(meta)
                                .font(TspIosPalette.bodyFont(size: 10))
                                .foregroundStyle(TspIosPalette.dim)
                                .lineLimit(1)
                        }
                    }
                }
                .padding(.horizontal, 8)
                .frame(width: 122, height: 46, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Divider().overlay(TspIosPalette.border)

            GeometryReader { geo in
                let trackW = max(1, geo.size.width - 12)
                let trackLeft: CGFloat = 6
                ZStack(alignment: .topLeading) {
                    // Subtle midpoint gridline
                    Rectangle()
                        .fill(Color.white.opacity(0.045))
                        .frame(width: 1, height: geo.size.height)
                        .offset(x: trackLeft + trackW * 0.5)

                    // Spans
                    ForEach(lane.spans) { span in
                        let geom = Self.barGeometry(
                            t0: span.t0,
                            t1: span.t1,
                            startMs: model.startMs,
                            nowMs: model.nowMs,
                            spanMs: spanMs,
                            trackLeft: trackLeft,
                            trackWidth: trackW
                        )
                        let colors = Self.spanColors(state: span.state)
                        ZStack(alignment: .bottomLeading) {
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(colors.fill)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                                        .stroke(colors.stroke, lineWidth: 1)
                                )
                            if geom.width >= 28 && !span.label.isEmpty {
                                Text(span.label)
                                    .font(TspIosPalette.bodyFont(size: 10, weight: .medium))
                                    .foregroundStyle(Color.white.opacity(0.95))
                                    .lineLimit(1)
                                    .padding(.horizontal, 4)
                                    .padding(.bottom, 5)
                            }
                            ForEach(span.cmds) { cmd in
                                let cGeom = Self.barGeometry(
                                    t0: cmd.t0,
                                    t1: cmd.t1,
                                    startMs: model.startMs,
                                    nowMs: model.nowMs,
                                    spanMs: spanMs,
                                    trackLeft: trackLeft,
                                    trackWidth: trackW
                                )
                                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                                    .fill(Self.cmdColor(state: cmd.state))
                                    .frame(width: max(3, cGeom.width), height: 4.5)
                                    .offset(x: max(0, cGeom.x - geom.x))
                            }
                        }
                        .frame(width: geom.width, height: 24)
                        .offset(x: geom.x, y: 11)
                        .onTapGesture {
                            let dur = TspIosTapeModel.safeDurationText(max(0, (span.t1 ?? model.nowMs) - span.t0))
                            var parts: [String] = []
                            if !span.label.isEmpty { parts.append(span.label) }
                            if let target = span.target, !target.isEmpty { parts.append(target) }
                            parts.append("\(span.state) · \(dur)")
                            inspectedText = parts.joined(separator: " — ")
                        }
                    }

                    // Wire-`now` playhead
                    Rectangle()
                        .fill(TspIosPalette.link.opacity(0.85))
                        .frame(width: 1.5, height: geo.size.height)
                        .offset(x: trackLeft + (spanMs > 0 ? trackW : 1))
                }
            }
            .frame(height: 46)
        }
        .background(index % 2 == 1 ? Color.white.opacity(0.02) : Color.clear)
    }

    static func barGeometry(
        t0: Double,
        t1: Double?,
        startMs: Double,
        nowMs: Double,
        spanMs: Double,
        trackLeft: CGFloat,
        trackWidth: CGFloat
    ) -> (x: CGFloat, width: CGFloat) {
        let trackRight = trackLeft + trackWidth
        let minW = min(4, trackWidth)
        guard spanMs > 0 else { return (trackLeft, minW) }
        func xPos(_ ms: Double) -> CGFloat {
            let clamped = min(max(ms, startMs), nowMs)
            return trackLeft + CGFloat((clamped - startMs) / spanMs) * trackWidth
        }
        let x0 = xPos(t0)
        let x1 = t1.map(xPos) ?? trackRight
        let rawW = max(minW, x1 - x0)
        let clampedX = min(max(trackLeft, x0), max(trackLeft, trackRight - minW))
        let clampedW = min(rawW, trackRight - clampedX)
        return (clampedX, max(minW, clampedW))
    }

    private static func statusColor(_ status: String) -> Color {
        switch status {
        case "running": return TspIosPalette.link
        case "queued": return TspIosPalette.pending
        case "done": return TspIosPalette.success
        case "failed": return TspIosPalette.error
        default: return TspIosPalette.muted
        }
    }

    private static func spanColors(state: String) -> (fill: Color, stroke: Color) {
        switch state {
        case "run":
            return (TspIosPalette.link.opacity(0.28), TspIosPalette.link.opacity(0.75))
        case "err":
            return (TspIosPalette.error.opacity(0.30), TspIosPalette.error.opacity(0.80))
        default:
            return (TspIosPalette.success.opacity(0.24), TspIosPalette.success.opacity(0.68))
        }
    }

    private static func cmdColor(state: String) -> Color {
        switch state {
        case "run": return TspIosPalette.link.opacity(0.85)
        case "err": return TspIosPalette.error.opacity(0.85)
        default: return TspIosPalette.success.opacity(0.85)
        }
    }
}
