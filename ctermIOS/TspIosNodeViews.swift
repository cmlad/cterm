import SwiftUI
import UIKit

struct TspIosNodeView: View {
    let nodeID: String
    let document: TspDocument
    let surfaceID: String
    let session: TspSession
    let isBusy: Bool

    var body: some View {
        if let node = document.node(nodeID), !node.isHidden {
            render(node)
        }
    }

    @ViewBuilder
    private func render(_ node: TspNode) -> some View {
        switch node.kind {
        case "col", "section", "scroll":
            VStack(alignment: .leading, spacing: 6) {
                if let title = node.props["title"]?.textValue, !title.isEmpty {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(TspIosPalette.muted)
                }
                renderChildren(node)
            }

        case "row":
            if let clickAction = node.props["actions"]?["click"]?.stringValue, !clickAction.isEmpty {
                HStack(alignment: .center, spacing: 6) {
                    renderChildren(node)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(TspIosPalette.cardBg)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
                .onTapGesture {
                    TspIosInteractions.triggerButton(node: node, surfaceID: surfaceID, session: session)
                }
            } else {
                HStack(alignment: .center, spacing: 8) {
                    renderChildren(node)
                }
            }

        case "card":
            let isUser = node.role == "user" || node.props["tone"]?.stringValue == "user"
            VStack(alignment: .leading, spacing: 6) {
                if let title = node.props["title"]?.textValue, !title.isEmpty {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(TspIosPalette.fg)
                }
                renderChildren(node)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(isUser ? TspIosPalette.userCardBg : TspIosPalette.cardBg)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(TspIosPalette.border, lineWidth: 1)
            )

        case "rule":
            Divider().background(TspIosPalette.border)

        case "spacer":
            Spacer(minLength: 4)

        case "empty":
            EmptyView()

        case "text":
            let text = node.props["text"]?.textValue ?? ""
            let tone = node.props["tone"]?.stringValue
            let isBold = node.props["bold"]?.boolValue == true
            let isMono = node.props["mono"]?.boolValue == true
            Text(text)
                .font(isMono ? .system(size: 13, design: .monospaced) : .system(size: 15, weight: isBold ? .semibold : .regular))
                .foregroundStyle(TspIosPalette.color(forTone: tone))
                .textSelection(.enabled)

        case "md":
            let raw = node.props["text"]?.textValue ?? ""
            TspIosMarkdownView(text: raw)

        case "code", "shell", "diff", "ansi":
            TspIosCodeBlockView(node: node, session: session)

        case "tool":
            TspIosToolCardView(node: node, document: document, surfaceID: surfaceID, session: session, isBusy: isBusy)

        case "checklist":
            TspIosChecklistView(node: node)

        case "agent":
            TspIosAgentCardView(node: node, document: document, surfaceID: surfaceID, session: session, isBusy: isBusy)

        case "spinner", "shimmer", "elapsed", "progress", "status", "seg":
            TspIosStatusView(node: node, document: document, surfaceID: surfaceID, session: session, isBusy: isBusy)

        case "badge":
            let label = node.props["text"]?.textValue ?? node.props["label"]?.textValue ?? ""
            let tone = node.props["tone"]?.stringValue
            Text(label)
                .font(.caption.weight(.medium))
                .foregroundStyle(TspIosPalette.color(forTone: tone))
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(TspIosPalette.color(forTone: tone).opacity(0.16))
                .clipShape(Capsule())

        case "image":
            TspIosImageView(node: node, session: session)

        case "list":
            TspIosListView(node: node, document: document, surfaceID: surfaceID, session: session)

        case "item":
            TspIosItemView(node: node, document: document, surfaceID: surfaceID, session: session)

        case "tabs":
            TspIosTabsView(node: node, surfaceID: surfaceID, session: session)

        case "button":
            TspIosButtonView(node: node, surfaceID: surfaceID, session: session)

        case "buttons":
            HStack(spacing: 8) {
                if let items = node.props["items"]?.arrayValue {
                    ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                        let label = item["label"]?.textValue ?? item["text"]?.textValue ?? "Action"
                        let action = item["action"]?.stringValue ?? item["id"]?.stringValue ?? label
                        let tone = item["tone"]?.stringValue
                        Button(label) {
                            session.sendAction(surfaceId: surfaceID, nodeId: node.id, rawAction: action, item: item)
                        }
                        .font(.subheadline.weight(.medium))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(TspIosPalette.color(forTone: tone).opacity(0.2))
                        .foregroundStyle(TspIosPalette.color(forTone: tone))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                }
                renderChildren(node)
            }

        case "editor", "input":
            TspIosComposerView(surfaceID: surfaceID, node: node, session: session, isBusy: isBusy)

        case "picker":
            TspIosPickerView(node: node, surfaceID: surfaceID, session: session)

        case "overlay":
            VStack(alignment: .leading, spacing: 8) {
                if let title = node.props["title"]?.textValue, !title.isEmpty {
                    HStack {
                        Text(title)
                            .font(.headline)
                            .foregroundStyle(TspIosPalette.fg)
                        Spacer()
                        Button {
                            session.sendRawPty(Data([0x1B]))
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(TspIosPalette.muted)
                        }
                    }
                }
                renderChildren(node)
            }
            .padding(14)
            .background(TspIosPalette.overlayBg)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .stroke(TspIosPalette.border, lineWidth: 1)
            )
            .shadow(radius: 16)

        case "toast":
            let text = node.props["text"]?.textValue ?? node.props["message"]?.textValue ?? ""
            let tone = node.props["tone"]?.stringValue
            Text(text)
                .font(.footnote.weight(.medium))
                .foregroundStyle(TspIosPalette.fg)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(TspIosPalette.overlayBg)
                .clipShape(Capsule())
                .overlay(Capsule().stroke(TspIosPalette.color(forTone: tone).opacity(0.6), lineWidth: 1))

        default:
            TspIosFallbackNodeView(node: node, document: document, surfaceID: surfaceID, session: session, isBusy: isBusy)
        }
    }

    @ViewBuilder
    private func renderChildren(_ node: TspNode) -> some View {
        ForEach(node.children, id: \.self) { childID in
            TspIosNodeView(
                nodeID: childID,
                document: document,
                surfaceID: surfaceID,
                session: session,
                isBusy: isBusy
            )
        }
    }
}

// MARK: - Specialized Node Views

private struct TspIosMarkdownView: View {
    let text: String

    var body: some View {
        if let attributed = try? AttributedString(
            markdown: text,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            Text(attributed)
                .font(.system(size: 15))
                .foregroundStyle(TspIosPalette.fg)
                .textSelection(.enabled)
        } else {
            Text(text)
                .font(.system(size: 15))
                .foregroundStyle(TspIosPalette.fg)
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
        node.props["lang"]?.stringValue ?? node.props["language"]?.stringValue
    }

    private var previewLines: Int? {
        node.props["preview"]?["lines"]?.intValue
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(language ?? node.kind)
                    .font(.caption2.monospaced())
                    .foregroundStyle(TspIosPalette.muted)
                Spacer()
                Button {
                    UIPasteboard.general.string = codeText
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption2)
                        .foregroundStyle(TspIosPalette.muted)
                }
            }

            let allLines = codeText.split(separator: "\n", omittingEmptySubsequences: false)
            let isExpanded = previewLines.map { session.isPreviewExpanded(nodeId: node.id, lines: $0) } ?? false
            let shownText: String = {
                if let limit = previewLines, limit > 0, !isExpanded, allLines.count > limit {
                    return allLines.prefix(limit).joined(separator: "\n")
                }
                return codeText
            }()

            ScrollView(.horizontal, showsIndicators: true) {
                Text(shownText)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(TspIosPalette.fg)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if let limit = previewLines, limit > 0, allLines.count > limit {
                Button(isExpanded ? "Show less" : "Show all \(allLines.count) lines") {
                    session.togglePreviewExpanded(nodeId: node.id, lines: limit)
                }
                .font(.caption)
                .foregroundStyle(TspIosPalette.accent)
            }
        }
        .padding(8)
        .background(TspIosPalette.codeBg)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(TspIosPalette.border, lineWidth: 1))
    }
}

private struct TspIosToolCardView: View {
    let node: TspNode
    let document: TspDocument
    let surfaceID: String
    let session: TspSession
    let isBusy: Bool

    private var foldKey: String? {
        node.props["foldKey"]?.stringValue ?? node.props["key"]?.stringValue
    }

    private var isCollapsed: Bool {
        let defaultCollapsed = node.props["collapsed"]?.boolValue ?? true
        return session.effectiveCollapsed(node: node, defaultValue: defaultCollapsed)
    }

    private var title: String {
        node.props["title"]?.textValue ?? node.props["name"]?.textValue ?? "Tool"
    }

    private var summary: String? {
        node.props["summary"]?.textValue ?? node.props["subtitle"]?.textValue
    }

    private var statusTone: String? {
        node.props["tone"]?.stringValue ?? node.props["status"]?.stringValue
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                session.toggleFold(
                    surfaceId: surfaceID,
                    nodeId: node.id,
                    key: foldKey,
                    currentlyCollapsed: isCollapsed
                )
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(TspIosPalette.muted)
                    Text(title)
                        .font(.subheadline.weight(.semibold).monospaced())
                        .foregroundStyle(TspIosPalette.color(forTone: statusTone))
                        .lineLimit(1)
                    if let summary, !summary.isEmpty {
                        Text(summary)
                            .font(.caption)
                            .foregroundStyle(TspIosPalette.muted)
                            .lineLimit(1)
                    }
                    Spacer()
                }
            }
            .buttonStyle(.plain)

            if !isCollapsed {
                ForEach(node.children, id: \.self) { childID in
                    TspIosNodeView(
                        nodeID: childID,
                        document: document,
                        surfaceID: surfaceID,
                        session: session,
                        isBusy: isBusy
                    )
                }
            }
        }
        .padding(9)
        .background(TspIosPalette.cardBg)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(TspIosPalette.border, lineWidth: 1))
    }
}

private struct TspIosChecklistView: View {
    let node: TspNode

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let title = node.props["title"]?.textValue, !title.isEmpty {
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(TspIosPalette.muted)
            }
            if let items = node.props["items"]?.arrayValue {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    let done = item["done"]?.boolValue == true || item["status"]?.stringValue == "done"
                    let label = item["label"]?.textValue ?? item["text"]?.textValue ?? ""
                    HStack(spacing: 6) {
                        Image(systemName: done ? "checkmark.circle.fill" : "circle")
                            .font(.caption)
                            .foregroundStyle(done ? TspIosPalette.success : TspIosPalette.muted)
                        Text(label)
                            .font(.footnote)
                            .foregroundStyle(done ? TspIosPalette.muted : TspIosPalette.fg)
                    }
                }
            }
        }
    }
}

private struct TspIosAgentCardView: View {
    let node: TspNode
    let document: TspDocument
    let surfaceID: String
    let session: TspSession
    let isBusy: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(node.props["name"]?.textValue ?? node.props["title"]?.textValue ?? "Agent")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(TspIosPalette.accent)
                Spacer()
                if let state = node.props["state"]?.textValue ?? node.props["status"]?.textValue {
                    Text(state)
                        .font(.caption)
                        .foregroundStyle(TspIosPalette.muted)
                }
            }
            ForEach(node.children, id: \.self) { childID in
                TspIosNodeView(
                    nodeID: childID,
                    document: document,
                    surfaceID: surfaceID,
                    session: session,
                    isBusy: isBusy
                )
            }
        }
        .padding(9)
        .background(TspIosPalette.cardBg)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(TspIosPalette.accent.opacity(0.35), lineWidth: 1))
    }
}

private struct TspIosStatusView: View {
    let node: TspNode
    let document: TspDocument
    let surfaceID: String
    let session: TspSession
    let isBusy: Bool

    var body: some View {
        HStack(spacing: 6) {
            if node.kind == "spinner" || node.kind == "shimmer" {
                ProgressView()
                    .controlSize(.mini)
            }
            if let text = node.props["text"]?.textValue ?? node.props["label"]?.textValue, !text.isEmpty {
                Text(text)
                    .font(.caption)
                    .foregroundStyle(TspIosPalette.color(forTone: node.props["tone"]?.stringValue ?? "muted"))
            }
            if node.kind == "progress", let value = node.props["value"]?.numberValue {
                ProgressView(value: max(0, min(1, value)))
                    .frame(maxWidth: 120)
            }
            ForEach(node.children, id: \.self) { childID in
                TspIosNodeView(
                    nodeID: childID,
                    document: document,
                    surfaceID: surfaceID,
                    session: session,
                    isBusy: isBusy
                )
            }
        }
    }
}

private struct TspIosImageView: View {
    let node: TspNode
    let session: TspSession

    var body: some View {
        if let blobID = node.props["blob"]?.stringValue ?? node.props["src"]?.stringValue,
           let data = session.blobData(for: blobID),
           let uiImage = UIImage(data: data) {
            Image(uiImage: uiImage)
                .resizable()
                .scaledToFit()
                .frame(maxHeight: 280)
                .clipShape(RoundedRectangle(cornerRadius: 8))
        }
    }
}

private struct TspIosListView: View {
    let node: TspNode
    let document: TspDocument
    let surfaceID: String
    let session: TspSession

    private var selectedValue: TspValue? {
        node.props["selected"]
    }

    var body: some View {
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
                                Text(label)
                                    .font(.subheadline)
                                    .foregroundStyle(TspIosPalette.fg)
                                if let subtitle, !subtitle.isEmpty {
                                    Text(subtitle)
                                        .font(.caption)
                                        .foregroundStyle(TspIosPalette.muted)
                                }
                            }
                            Spacer()
                            if isSelected {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(TspIosPalette.accent)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(isSelected ? TspIosPalette.accent.opacity(0.18) : TspIosPalette.cardBg)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)
                }
            }
            ForEach(node.children, id: \.self) { childID in
                TspIosNodeView(
                    nodeID: childID,
                    document: document,
                    surfaceID: surfaceID,
                    session: session,
                    isBusy: false
                )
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
        if node.props["selected"] == itemID {
            session.sendActivate(surfaceId: surfaceID, nodeId: node.id, item: itemID)
        } else {
            session.sendSelect(surfaceId: surfaceID, nodeId: node.id, item: itemID)
        }
    }

    static func pickerConfirm(node: TspNode, surfaceID: String, session: TspSession) {
        let act = node.props["confirm"]?["act"]?.stringValue ?? "confirm"
        session.sendAction(surfaceId: surfaceID, nodeId: node.id, rawAction: act)
    }

    static func pickerCloseAction(for node: TspNode) -> String {
        for act in node.props["actions"]?.arrayValue ?? [] {
            let keys = act["keys"]?.arrayValue?.compactMap(\.stringValue) ?? []
            if keys.contains(where: { $0.lowercased() == "esc" || $0.lowercased() == "escape" }),
               let id = act["id"]?.stringValue, !id.isEmpty {
                return id
            }
        }
        return "close"
    }

    static func pickerClose(node: TspNode, surfaceID: String, session: TspSession) {
        session.sendAction(
            surfaceId: surfaceID,
            nodeId: node.id,
            rawAction: pickerCloseAction(for: node)
        )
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
                .font(.subheadline)
                .foregroundStyle(isChosen ? TspIosPalette.accent : TspIosPalette.muted)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(label)
                        .font(.subheadline)
                        .foregroundStyle(TspIosPalette.fg)
                    if let tag, !tag.isEmpty {
                        Text(tag)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(TspIosPalette.accent)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(TspIosPalette.accent.opacity(0.16))
                            .clipShape(Capsule())
                    }
                }
                if let detail, !detail.isEmpty {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(TspIosPalette.muted)
                }
            }
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(isHighlighted ? TspIosPalette.accent.opacity(0.18) : TspIosPalette.cardBg)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(isHighlighted ? TspIosPalette.accent.opacity(0.5) : TspIosPalette.border, lineWidth: 1)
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
                    Button(label) {
                        TspIosInteractions.selectTab(itemID: itemID, node: node, surfaceID: surfaceID, session: session)
                    }
                    .font(.caption.weight(isActive ? .semibold : .regular))
                    .lineLimit(1)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(isActive ? TspIosPalette.accent.opacity(0.22) : TspIosPalette.cardBg)
                    .foregroundStyle(isActive ? TspIosPalette.accent : TspIosPalette.fg)
                    .clipShape(Capsule())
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
        Button(label) {
            TspIosInteractions.triggerButton(node: node, surfaceID: surfaceID, session: session)
        }
        .font(.subheadline.weight(.medium))
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(TspIosPalette.color(forTone: tone).opacity(0.22))
        .foregroundStyle(TspIosPalette.color(forTone: tone))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

private struct TspIosPickerView: View {
    let node: TspNode
    let surfaceID: String
    let session: TspSession
    @State private var query = ""

    private var orderedItems: [TspValue] {
        let items = node.props["items"]?.arrayValue ?? []
        if let order = node.props["order"]?.arrayValue, !order.isEmpty {
            let byID = Dictionary(uniqueKeysWithValues: items.compactMap { item -> (String, TspValue)? in
                guard let id = item["id"]?.stringValue else { return nil }
                return (id, item)
            })
            let mapped = order.compactMap { key -> TspValue? in
                if let idx = key.intValue, idx >= 0, idx < items.count { return items[idx] }
                if let s = key.stringValue { return byID[s] }
                return nil
            }
            if !mapped.isEmpty { return mapped }
        }
        return items
    }

    private var isInlineAutocomplete: Bool {
        !TspSession.isModalOverlayNode(node)
    }

    private var filteredItems: [(originalIndex: Int, item: TspValue)] {
        let indexed = orderedItems.enumerated().map { (originalIndex: $0.offset, item: $0.element) }
        guard !isInlineAutocomplete else { return indexed }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return indexed }
        return indexed.filter { entry in
            let label = (entry.item["label"]?.textValue ?? entry.item["title"]?.textValue ?? entry.item["text"]?.textValue ?? "").lowercased()
            let sub = (entry.item["subtitle"]?.textValue ?? entry.item["desc"]?.textValue ?? "").lowercased()
            return label.contains(trimmed) || sub.contains(trimmed)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: isInlineAutocomplete ? 6 : 10) {
            if !isInlineAutocomplete {
                HStack {
                    Text(node.props["title"]?.textValue ?? "Select")
                        .font(.headline)
                        .foregroundStyle(TspIosPalette.fg)
                    Spacer()
                    Button("Close") {
                        TspIosInteractions.pickerClose(node: node, surfaceID: surfaceID, session: session)
                    }
                    .font(.subheadline)
                    .foregroundStyle(TspIosPalette.muted)
                }
            }

            if let confirmObj = node.props["confirm"]?.objectValue,
               let confirmText = confirmObj["text"]?.stringValue, !confirmText.isEmpty {
                HStack(spacing: 10) {
                    Text(confirmText)
                        .font(.footnote)
                        .foregroundStyle(TspIosPalette.fg)
                    Spacer()
                    Button(confirmObj["label"]?.stringValue ?? "Confirm") {
                        TspIosInteractions.pickerConfirm(node: node, surfaceID: surfaceID, session: session)
                    }
                    .font(.footnote.weight(.semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(TspIosPalette.error.opacity(0.25))
                    .foregroundStyle(TspIosPalette.error)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                }
                .padding(8)
                .background(TspIosPalette.cardBg)
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }

            if !isInlineAutocomplete {
                TextField("Filter…", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(filteredItems, id: \.originalIndex) { entry in
                        let item = entry.item
                        let itemID = item["id"] ?? item["value"] ?? .number(Double(entry.originalIndex))
                        let label = item["label"]?.textValue ?? item["title"]?.textValue ?? item["text"]?.textValue ?? "Option"
                        let subtitle = item["subtitle"]?.textValue ?? item["desc"]?.textValue
                        let isSelected = node.props["selected"] == itemID
                        Button {
                            TspIosInteractions.pickerTap(itemID: itemID, node: node, surfaceID: surfaceID, session: session)
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(label)
                                        .font(.subheadline)
                                        .foregroundStyle(TspIosPalette.fg)
                                    if let subtitle, !subtitle.isEmpty {
                                        Text(subtitle)
                                            .font(.caption)
                                            .foregroundStyle(TspIosPalette.muted)
                                    }
                                }
                                Spacer()
                                if isSelected {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(TspIosPalette.accent)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(isSelected ? TspIosPalette.accent.opacity(0.2) : TspIosPalette.cardBg)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(maxHeight: isInlineAutocomplete ? 180 : 320)

            if let actionDefs = node.props["actions"]?.arrayValue, !actionDefs.isEmpty {
                Divider().background(TspIosPalette.border)
                HStack(spacing: 8) {
                    ForEach(Array(actionDefs.enumerated()), id: \.offset) { _, act in
                        if let actID = act["id"]?.stringValue,
                           let label = act["label"]?.stringValue {
                            let isPrimary = act["primary"]?.boolValue == true
                            Button(label) {
                                TspIosInteractions.pickerFooterAction(
                                    actID: actID,
                                    node: node,
                                    surfaceID: surfaceID,
                                    session: session
                                )
                            }
                            .font(.footnote.weight(isPrimary ? .semibold : .regular))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(isPrimary ? TspIosPalette.accent.opacity(0.22) : TspIosPalette.cardBg)
                            .foregroundStyle(isPrimary ? TspIosPalette.accent : TspIosPalette.fg)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                        }
                    }
                }
            }
        }
        .padding(14)
        .background(TspIosPalette.overlayBg)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(TspIosPalette.border, lineWidth: 1))
    }
}

/// Interactive fallback for unspecialized TSP node kinds so required `omp` interactions are never stranded.
private struct TspIosFallbackNodeView: View {
    let node: TspNode
    let document: TspDocument
    let surfaceID: String
    let session: TspSession
    let isBusy: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            let summary = node.props["title"]?.textValue
                ?? node.props["label"]?.textValue
                ?? node.props["summary"]?.textValue
                ?? node.props["text"]?.textValue
            if let summary, !summary.isEmpty {
                let clickAction = node.props["actions"]?["click"]?.stringValue ?? node.props["action"]?.stringValue
                if let action = clickAction, !action.isEmpty {
                    Button(summary) {
                        session.sendAction(surfaceId: surfaceID, nodeId: node.id, rawAction: action)
                    }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(TspIosPalette.accent)
                } else {
                    Text(summary)
                        .font(.subheadline)
                        .foregroundStyle(TspIosPalette.fg)
                }
            }

            if let items = node.props["items"]?.arrayValue, !items.isEmpty {
                let selectOnly = node.props["actions"]?["click"]?.stringValue == "select"
                ForEach(Array(items.enumerated()), id: \.offset) { idx, item in
                    let itemID = item["id"] ?? item["value"] ?? .number(Double(idx))
                    let label = item["label"]?.textValue ?? item["title"]?.textValue ?? item["text"]?.textValue ?? item.textValue ?? "Item \(idx + 1)"
                    Button(label) {
                        session.sendSelect(surfaceId: surfaceID, nodeId: node.id, item: itemID)
                        if !selectOnly {
                            session.sendActivate(surfaceId: surfaceID, nodeId: node.id, item: itemID)
                        }
                    }
                    .font(.subheadline)
                    .foregroundStyle(TspIosPalette.accent)
                }
            }

            if node.props["editable"]?.boolValue == true {
                TspIosComposerView(surfaceID: surfaceID, node: node, session: session, isBusy: isBusy)
            }

            ForEach(node.children, id: \.self) { childID in
                TspIosNodeView(
                    nodeID: childID,
                    document: document,
                    surfaceID: surfaceID,
                    session: session,
                    isBusy: isBusy
                )
            }
        }
    }
}
