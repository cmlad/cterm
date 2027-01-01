import SwiftUI
import UIKit

// MARK: - Live Clock, Braille Spinner & Live Elapsed Timer

/// Shared braille spinner (`⠋…⠏`) matching macOS `buildSpinner`, replacing chunky native iOS wheels.
struct TspIosBrailleSpinnerView: View {
    let tone: String?
    var size: CGFloat = 13

    private static let frames = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.1)) { timeline in
            let idx = Int(timeline.date.timeIntervalSinceReferenceDate * 10) % Self.frames.count
            Text(Self.frames[abs(idx)])
                .font(TspIosPalette.monoFont(size: size, weight: .regular))
                .foregroundStyle(TspIosPalette.color(forTone: tone ?? "accent"))
                .lineLimit(1)
        }
    }
}

/// Live-ticking `elapsed` view matching macOS `buildElapsed`: honors `stopped`, `displayedAgeMs(nowMs:)`,
/// `age`, `since`, and `format: "clock"`.
struct TspIosElapsedView: View {
    let node: TspNode
    var size: CGFloat = 12
    var color: Color = TspIosPalette.dim

    private var isStopped: Bool {
        node.props["stopped"]?.numberValue != nil
    }

    private var isClock: Bool {
        node.props["format"]?.stringValue == "clock"
    }

    static func formattedText(for node: TspNode, nowMs: Double = ProcessInfo.processInfo.systemUptime * 1000) -> String {
        let isClock = node.props["format"]?.stringValue == "clock"
        if let stopped = node.props["stopped"]?.numberValue {
            return TspTextFormatter.formatDuration(stopped, clock: isClock)
        }
        if let displayed = node.displayedAgeMs(nowMs: nowMs) {
            return TspTextFormatter.formatDuration(displayed, clock: isClock)
        }
        if let age = node.props["age"]?.numberValue {
            return TspTextFormatter.formatDuration(age, clock: isClock)
        }
        if let sinceMs = node.props["since"]?.numberValue {
            let elapsed = max(0, Date().timeIntervalSince1970 * 1000 - sinceMs)
            return TspTextFormatter.formatDuration(elapsed, clock: isClock)
        }
        return node.props["text"]?.textValue ?? ""
    }

    var body: some View {
        if isStopped {
            let text = Self.formattedText(for: node)
            if !text.isEmpty {
                Text(text)
                    .font(TspIosPalette.digitFont(size: size, weight: .regular))
                    .foregroundStyle(color)
                    .lineLimit(1)
            }
        } else {
            TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                let text = Self.formattedText(for: node, nowMs: ProcessInfo.processInfo.systemUptime * 1000)
                if !text.isEmpty {
                    Text(text)
                        .font(TspIosPalette.digitFont(size: size, weight: .regular))
                        .foregroundStyle(color)
                        .lineLimit(1)
                }
            }
        }
    }
}

// MARK: - Wrapping Horizontal Flow Layout (`row` with `wrap: true`)

struct TspIosFlowLayout: Layout {
    var horizontalSpacing: CGFloat = 6
    var verticalSpacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .greatestFiniteMagnitude
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var usedWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(ProposedViewSize(width: maxWidth.isFinite ? maxWidth : nil, height: nil))
            if x > 0 && x + size.width > maxWidth {
                x = 0
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
            x += size.width
            usedWidth = max(usedWidth, x)
            rowHeight = max(rowHeight, size.height)
            x += horizontalSpacing
        }
        return CGSize(width: maxWidth.isFinite ? min(maxWidth, usedWidth) : usedWidth, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
            if x > bounds.minX && x + size.width > bounds.maxX + 0.5 {
                x = bounds.minX
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + horizontalSpacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

// MARK: - Diff View (`diff`, `omp.app.git.diff`, markdown ```diff fences)

struct TspIosDiffView: View {
    let diffText: String
    var path: String? = nil
    var previewLines: Int? = nil
    var nodeID: String = ""
    var session: TspSession? = nil

    @State private var copied = false

    var body: some View {
        let allLines = diffText.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let isExpanded = (previewLines != nil && session != nil && !nodeID.isEmpty)
            ? session!.isPreviewExpanded(nodeId: nodeID, lines: previewLines!)
            : true
        let shownLines: [String] = {
            if let limit = previewLines, limit > 0, !isExpanded, allLines.count > limit {
                return Array(allLines.prefix(limit))
            }
            return allLines
        }()

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "doc.text")
                    .font(.system(size: 11))
                    .foregroundStyle(TspIosPalette.dim)
                if let path, !path.isEmpty {
                    Text(path)
                        .font(TspIosPalette.monoFont(size: 11.5, weight: .medium))
                        .foregroundStyle(TspIosPalette.fg)
                        .lineLimit(1)
                        .truncationMode(.middle)
                } else {
                    Text("diff")
                        .font(TspIosPalette.monoFont(size: 11.5))
                        .foregroundStyle(TspIosPalette.muted)
                }
                Spacer()
                Button {
                    UIPasteboard.general.string = diffText
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(TspIosPalette.bodyFont(size: 11, weight: .medium))
                        .foregroundStyle(copied ? TspIosPalette.success : TspIosPalette.muted)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.white.opacity(0.03))

            Divider().overlay(TspIosPalette.borderMuted)

            ScrollView(.horizontal, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(shownLines.enumerated()), id: \.offset) { _, line in
                        diffLineView(line)
                    }
                }
                .padding(.vertical, 6)
            }

            if let limit = previewLines, limit > 0, allLines.count > limit, let session, !nodeID.isEmpty {
                Divider().overlay(TspIosPalette.borderMuted)
                Button {
                    session.togglePreviewExpanded(nodeId: nodeID, lines: limit)
                } label: {
                    Text(isExpanded ? "Show less" : "Show all \(allLines.count) lines")
                        .font(TspIosPalette.bodyFont(size: 12, weight: .medium))
                        .foregroundStyle(TspIosPalette.link)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.plain)
            }
        }
        .background(TspIosPalette.codeBg)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(TspIosPalette.borderMuted, lineWidth: 1)
        )
    }

    @ViewBuilder
    private func diffLineView(_ line: String) -> some View {
        let style: (fg: Color, bg: Color) = {
            if line.hasPrefix("@@") {
                return (TspIosPalette.link, TspIosPalette.link.opacity(0.09))
            }
            if line.hasPrefix("+++") || line.hasPrefix("---") {
                return (TspIosPalette.muted, .clear)
            }
            if line.hasPrefix("+") {
                return (TspIosPalette.success, TspIosPalette.success.opacity(0.11))
            }
            if line.hasPrefix("-") {
                return (TspIosPalette.error, TspIosPalette.error.opacity(0.11))
            }
            return (TspIosPalette.muted, .clear)
        }()
        Text(line.isEmpty ? " " : line)
            .font(TspIosPalette.monoFont(size: 11.5, weight: .regular))
            .foregroundStyle(style.fg)
            .padding(.horizontal, 10)
            .padding(.vertical, 1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(style.bg)
    }
}

// MARK: - ANSI Terminal Output View (`ansi`)

struct TspIosAnsiView: View {
    let node: TspNode
    let session: TspSession

    private var rawText: String {
        node.props["text"]?.textValue ?? ""
    }

    private var previewLines: Int? {
        node.props["preview"]?["lines"]?.intValue
    }

    private var previewTail: Int? {
        node.props["preview"]?["tail"]?.intValue ?? (node.props["follow"]?.boolValue == true ? 12 : nil)
    }

    var body: some View {
        let allLines = rawText.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let limit = previewLines ?? previewTail
        let isTail = previewLines == nil && previewTail != nil
        let isExpanded = limit.map { session.isPreviewExpanded(nodeId: node.id, lines: $0) } ?? true
        let shownText: String = {
            guard let limit, limit > 0, !isExpanded, allLines.count > limit else { return rawText }
            let slice = isTail ? allLines.suffix(limit) : allLines.prefix(limit)
            return slice.joined(separator: "\n")
        }()
        let attr = TspTextFormatter.attributedString(forAnsi: shownText, size: 11.5)

        VStack(alignment: .leading, spacing: 4) {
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
                TspIosAttributedText(attributedString: attr)
            }
            .padding(8)
            .background(TspIosPalette.codeBg)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(TspIosPalette.borderMuted, lineWidth: 1)
            )

            if let limit, limit > 0, allLines.count > limit, !isTail {
                Button {
                    session.togglePreviewExpanded(nodeId: node.id, lines: limit)
                } label: {
                    Text(isExpanded ? "Show less" : "Show all \(allLines.count) lines")
                        .font(TspIosPalette.bodyFont(size: 12, weight: .medium))
                        .foregroundStyle(TspIosPalette.link)
                }
                .buttonStyle(.plain)
            }
        }
    }
}

// MARK: - Thinking (`omp.thinking`, `omp.thinking.live`) with Step Rail

struct TspIosThinkingView: View {
    let node: TspNode
    let document: TspDocument
    let surfaceID: String
    let session: TspSession
    let isBusy: Bool
    let widgetState: TspIosWidgetState?

    private var headNode: TspNode? {
        TspIosNodeView.sectionHeadNode(node, in: document)
    }

    private var headID: String? {
        headNode?.id ?? node.props["head"]?.stringValue
    }

    private var bodyNodes: [TspNode] {
        node.children
            .filter { $0 != headID }
            .compactMap { document.node($0) }
            .filter { TspIosNodeView.hasVisibleContent($0, in: document, inDock: false) }
    }

    private var canToggle: Bool {
        let isLazyCollapsible = (node.props["collapsible"]?.boolValue == true)
            && (node.props["collapsed"]?.boolValue == true)
        return ((node.props["collapsible"]?.boolValue ?? true) && !bodyNodes.isEmpty) || isLazyCollapsible
    }

    private var isCollapsed: Bool {
        guard canToggle else { return false }
        let defaultCollapsed = node.props["collapsed"]?.boolValue ?? false
        return session.effectiveCollapsed(node: node, defaultValue: defaultCollapsed)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            thinkingHeader

            if !isCollapsed && !bodyNodes.isEmpty {
                HStack(alignment: .top, spacing: 0) {
                    RoundedRectangle(cornerRadius: 0.5)
                        .fill(TspIosPalette.border)
                        .frame(width: 1)
                        .padding(.leading, 4)
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(bodyNodes, id: \.id) { child in
                            if child.kind == "md" {
                                TspIosMarkdownView(
                                    text: child.props["text"]?.textValue ?? "",
                                    marks: child.props["marks"]?.arrayValue ?? [],
                                    cwd: child.props["cwd"]?.stringValue,
                                    nodeID: child.id,
                                    surfaceID: surfaceID,
                                    session: session,
                                    thinking: true,
                                    widgetState: widgetState
                                )
                            } else {
                                TspIosNodeView(
                                    nodeID: child.id,
                                    subtreeVersion: child.subtreeVersion,
                                    document: document,
                                    surfaceID: surfaceID,
                                    session: session,
                                    isBusy: isBusy,
                                    widgetState: widgetState
                                )
                                .opacity(0.82)
                            }
                        }
                    }
                    .padding(.leading, 10)
                }
            }
        }
    }

    @ViewBuilder
    private var thinkingHeader: some View {
        let headContent = HStack(alignment: .center, spacing: 6) {
            if let spans = node.props["head"]?.arrayValue, !spans.isEmpty {
                TspIosPalette.styledSpansText(spans, baseSize: 12.5, baseColor: TspIosPalette.muted)
                    .italic()
            } else if let headNode {
                if headNode.kind == "row" {
                    let items = headNode.children.compactMap { document.node($0) }.filter {
                        TspIosNodeView.hasVisibleContent($0, in: document, inDock: false)
                    }
                    ForEach(items, id: \.id) { item in
                        thinkingHeadItem(item)
                    }
                } else {
                    thinkingHeadItem(headNode)
                }
            }
            if canToggle {
                Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(TspIosPalette.muted.opacity(0.75))
            }
            Spacer(minLength: 0)
        }
        .frame(minHeight: 22)

        if canToggle {
            Button {
                session.toggleFold(
                    surfaceId: surfaceID,
                    nodeId: node.id,
                    key: node.siblingKey,
                    currentlyCollapsed: isCollapsed
                )
            } label: {
                headContent.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        } else {
            headContent
        }
    }

    @ViewBuilder
    private func thinkingHeadItem(_ item: TspNode) -> some View {
        if item.kind == "text" {
            if let spans = item.props["spans"]?.arrayValue, !spans.isEmpty {
                TspIosPalette.styledSpansText(spans, baseSize: 12.5, baseColor: TspIosPalette.muted)
                    .italic()
                    .lineLimit(1)
            } else {
                TspIosPalette.richText(
                    item.props["text"]?.textValue ?? "",
                    font: TspIosPalette.bodyFont(size: 12.5, weight: .regular).italic(),
                    color: TspIosPalette.muted
                )
                .lineLimit(1)
            }
        } else if item.kind == "spinner" {
            TspIosBrailleSpinnerView(tone: item.props["tone"]?.stringValue ?? "muted", size: 12)
        } else if item.kind == "elapsed" {
            TspIosElapsedView(node: item, size: 11.5, color: TspIosPalette.dim)
        } else if item.kind == "rate" {
            Text(TspIosNodeView.formattedRate(item))
                .font(TspIosPalette.digitFont(size: 11.5))
                .foregroundStyle(TspIosPalette.dim)
                .lineLimit(1)
        } else {
            TspIosNodeView(
                nodeID: item.id,
                subtreeVersion: item.subtreeVersion,
                document: document,
                surfaceID: surfaceID,
                session: session,
                isBusy: isBusy,
                widgetState: widgetState
            )
        }
    }
}

// MARK: - HUD Activity, Todo Pill & Background Jobs (`omp.hud.*`)

/// Background jobs / subagents / fleet HUD pill (`omp.hud.seg`).
/// The job widget's glance leaves its metric name in the desktop tooltip, so show only the running count here.
struct TspIosHudSegView: View {
    let node: TspNode
    let document: TspDocument
    let surfaceID: String
    let session: TspSession

    static func resolvedLabel(for node: TspNode, in document: TspDocument) -> String {
        let children = node.children.compactMap { document.node($0) }.filter { !$0.isHidden }
        let iconChild = children.first { $0.kind == "icon" }
        let countChild = children.first { $0.kind == "text" && $0.role != "omp.hud.glance" }
        let aria = (node.props["aria"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !aria.isEmpty {
            return aria
        }
        if let countChild {
            let raw = TspIosNodeView.plainText(of: countChild).trimmingCharacters(in: .whitespacesAndNewlines)
            if !raw.isEmpty {
                let iconName = iconChild?.props["name"]?.stringValue
                if iconName == "job" {
                    return raw == "1" ? "1 job running" : "\(raw) jobs running"
                }
                if iconName == "users" || iconName == "agents" {
                    return raw == "1" ? "1 agent running" : "\(raw) agents running"
                }
                return raw
            }
        }
        let iconName = iconChild?.props["name"]?.stringValue
        if iconName == "users" || iconName == "agents" { return "Agents" }
        if iconName == "job" { return "Jobs" }
        return ""
    }

    /// Returns `true` when this HUD pill carries active status/count/glance (vs an idle bare button
    /// with no running agents/jobs).
    static func hasActiveContent(_ node: TspNode, in document: TspDocument) -> Bool {
        let children = node.children.compactMap { document.node($0) }.filter { !$0.isHidden }
        if children.contains(where: { $0.role == "omp.hud.glance" }) { return true }
        if let countChild = children.first(where: { $0.kind == "text" && $0.role != "omp.hud.glance" }) {
            let raw = TspIosNodeView.plainText(of: countChild).trimmingCharacters(in: .whitespacesAndNewlines)
            if !raw.isEmpty && raw != "0" { return true }
        }
        return false
    }

    var body: some View {
        let children = node.children.compactMap { document.node($0) }.filter { !$0.isHidden }
        let iconChild = children.first { $0.kind == "icon" }
        let labelText = Self.resolvedLabel(for: node, in: document)
        let clickAction = node.props["actions"]?["click"]?.stringValue ?? node.props["action"]?.stringValue

        let pill = HStack(spacing: 5) {
            if let iconChild,
               let name = iconChild.props["name"]?.stringValue,
               let sym = TspPalette.symbolName(forIcon: name) {
                Image(systemName: sym)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(TspIosPalette.iconTint(forIcon: name, tone: iconChild.props["tone"]?.stringValue ?? "muted"))
            }
            if !labelText.isEmpty {
                Text(labelText)
                    .font(TspIosPalette.bodyFont(size: 12))
                    .foregroundStyle(TspIosPalette.muted)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(TspIosPalette.pillBg)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .stroke(TspIosPalette.borderMuted, lineWidth: 1)
        )

        if let clickAction, !clickAction.isEmpty {
            Button {
                session.sendAction(surfaceId: surfaceID, nodeId: node.id, rawAction: clickAction)
            } label: {
                pill
            }
            .buttonStyle(.plain)
        } else {
            pill
        }
    }
}

struct TspIosHudActivityView: View {
    let node: TspNode
    let document: TspDocument
    let surfaceID: String
    let session: TspSession
    let isBusy: Bool
    let widgetState: TspIosWidgetState?

    var body: some View {
        let children = node.children.compactMap { document.node($0) }.filter {
            TspIosNodeView.hasVisibleContent($0, in: document, inDock: true)
        }
        let hasStatus = children.contains { $0.role == "omp.hud.status" }

        if !children.isEmpty {
            HStack(alignment: .center, spacing: 8) {
                if !hasStatus {
                    Spacer(minLength: 0)
                }
                ForEach(children, id: \.id) { child in
                    if child.kind == "checklist" || child.role == "omp.hud.todo" {
                        TspIosHudTodoPillView(node: child, document: document, surfaceID: surfaceID, session: session, widgetState: widgetState)
                            .layoutPriority(1)
                    } else if child.role == "omp.hud.seg" {
                        TspIosHudSegView(node: child, document: document, surfaceID: surfaceID, session: session)
                            .layoutPriority(1)
                    } else {
                        TspIosNodeView(
                            nodeID: child.id,
                            subtreeVersion: child.subtreeVersion,
                            document: document,
                            surfaceID: surfaceID,
                            session: session,
                            isBusy: isBusy,
                            widgetState: widgetState
                        )
                        .layoutPriority(child.role == "omp.hud.status" || child.role == "omp.working" ? -1 : 0)
                    }
                }
            }
            .frame(minHeight: 22)
        }
    }
}

struct TspIosHudTodoPillView: View {
    let node: TspNode
    let document: TspDocument
    let surfaceID: String
    let session: TspSession
    let widgetState: TspIosWidgetState?

    @State private var showSheet = false

    private var summary: (done: Int, total: Int, current: String?) {
        let phases = TspIosFullChecklistView.extractPhases(from: node)
        let allItems = phases.flatMap(\.items)
        let done = allItems.filter { $0.status == "done" }.count
        let active = allItems.first(where: { $0.status == "active" || $0.status == "in_progress" })?.label
            ?? allItems.first(where: { $0.status == "pending" })?.label
        return (done, allItems.count, active)
    }

    var body: some View {
        let s = summary
        if s.total > 0 {
            Button {
                session.sendActivate(surfaceId: surfaceID, nodeId: node.id, item: .string("hud"))
                showSheet = true
            } label: {
                HStack(spacing: 6) {
                    TspIosProgressRingView(
                        fraction: CGFloat(s.done) / CGFloat(max(1, s.total)),
                        diameter: 12,
                        color: s.done == s.total ? TspIosPalette.success : TspIosPalette.accent
                    )
                    Text("\(s.done)/\(s.total)")
                        .font(TspIosPalette.digitFont(size: 11.5, weight: .medium))
                        .foregroundStyle(TspIosPalette.muted)
                    if let current = s.current, !current.isEmpty {
                        Text(current)
                            .font(TspIosPalette.bodyFont(size: 12))
                            .foregroundStyle(TspIosPalette.fg)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(TspIosPalette.pillBg)
                .clipShape(Capsule())
                .overlay(Capsule().stroke(TspIosPalette.border, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .sheet(isPresented: $showSheet) {
                NavigationStack {
                    ScrollView {
                        TspIosFullChecklistView(node: node, widgetState: widgetState)
                            .padding(16)
                    }
                    .background(TspIosPalette.canvasBg)
                    .navigationTitle("Tasks (\(s.done)/\(s.total))")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("Done") { showSheet = false }
                        }
                    }
                }
                .presentationDetents([.medium, .large])
            }
        }
    }
}

struct TspIosHudJobsView: View {
    let node: TspNode
    let document: TspDocument
    let surfaceID: String
    let session: TspSession
    let isBusy: Bool
    let widgetState: TspIosWidgetState?

    var body: some View {
        let lines = node.children.compactMap { document.node($0) }.filter {
            TspIosNodeView.hasVisibleContent($0, in: document, inDock: true)
        }
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(lines.enumerated()), id: \.element.id) { idx, line in
                if line.role == "omp.hud.job" || line.role == "omp.hud.job.more" {
                    jobLine(line, isLast: idx == lines.count - 1)
                } else {
                    TspIosNodeView(
                        nodeID: line.id,
                        subtreeVersion: line.subtreeVersion,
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

    @ViewBuilder
    private func jobLine(_ line: TspNode, isLast: Bool) -> some View {
        let children = line.children.compactMap { document.node($0) }.filter { !$0.isHidden }
        let clickAction = line.props["actions"]?["click"]?.stringValue ?? line.props["action"]?.stringValue
        let row = HStack(alignment: .center, spacing: 7) {
            ForEach(children, id: \.id) { child in
                switch child.role {
                case "omp.hud.job.hook":
                    Text(isLast ? "└" : "├")
                        .font(TspIosPalette.monoFont(size: 11))
                        .foregroundStyle(TspIosPalette.borderAccent)
                case "omp.hud.job.dot":
                    Circle()
                        .fill(TspIosPalette.accent)
                        .frame(width: 6, height: 6)
                case "omp.hud.job.dot.queued":
                    Circle()
                        .stroke(TspIosPalette.dim, lineWidth: 1.2)
                        .frame(width: 6, height: 6)
                case "omp.hud.job.name":
                    Text(TspIosNodeView.plainText(of: child))
                        .font(TspIosPalette.bodyFont(size: 12, weight: .medium))
                        .foregroundStyle(TspIosPalette.footerFg)
                        .lineLimit(1)
                case "omp.hud.job.tail":
                    let tail = TspIosNodeView.plainText(of: child)
                    if !tail.isEmpty {
                        Text(tail)
                            .font(TspIosPalette.bodyFont(size: 12))
                            .foregroundStyle(TspIosPalette.dim)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Spacer(minLength: 4)
                default:
                    if child.kind == "elapsed" {
                        TspIosElapsedView(node: child, size: 11, color: TspIosPalette.dim)
                    } else if child.kind == "text" {
                        let t = TspIosNodeView.plainText(of: child)
                        if !t.isEmpty {
                            Text(t)
                                .font(TspIosPalette.bodyFont(size: 12))
                                .foregroundStyle(TspIosPalette.dim)
                                .lineLimit(1)
                        }
                    }
                }
            }
        }
        .frame(minHeight: 22)

        if let clickAction, !clickAction.isEmpty {
            Button {
                session.sendAction(surfaceId: surfaceID, nodeId: line.id, rawAction: clickAction)
            } label: {
                row.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        } else {
            row
        }
    }
}

// MARK: - Full Tool Card & `omp.run.*` / `omp.tool.*` Roles

struct TspIosToolView: View {
    let node: TspNode
    let subtreeVersion: UInt64
    let document: TspDocument
    let surfaceID: String
    let session: TspSession
    let isBusy: Bool
    let widgetState: TspIosWidgetState?

    private var status: String {
        switch node.props["status"]?.stringValue {
        case "pending": return "pending"
        case "running": return "running"
        case "error", "failed": return "error"
        case "cancelled", "canceled": return "cancelled"
        case "ask": return "ask"
        default: return "done"
        }
    }

    private var foldKey: String? {
        node.props["foldKey"]?.stringValue ?? node.props["key"]?.stringValue
    }

    private var isCollapsed: Bool {
        let defaultCollapsed = node.props["collapsed"]?.boolValue ?? true
        return session.effectiveCollapsed(node: node, defaultValue: defaultCollapsed)
    }

    private var hasConfirm: Bool {
        node.props["confirm"] != nil
    }

    private var isInline: Bool {
        node.props["frame"]?.stringValue == "inline"
    }

    private var title: String {
        node.props["title"]?.textValue ?? node.props["name"]?.textValue ?? "Tool"
    }

    private var targetText: String? {
        node.props["target"]?.textValue ?? node.props["summary"]?.textValue ?? node.props["subtitle"]?.textValue ?? node.props["args"]?.textValue
    }

    private var metaStrings: [String] {
        if let arr = node.props["meta"]?.arrayValue {
            return arr.compactMap(\.textValue).filter { !$0.isEmpty }
        }
        if let s = node.props["meta"]?.textValue, !s.isEmpty {
            return [s]
        }
        return []
    }

    private static func iconName(for toolName: String) -> String {
        switch toolName {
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

    private enum PreviewMode {
        case none
        case children
        case lines(Int)
        case tail(Int)
    }

    private var previewMode: PreviewMode {
        guard let preview = node.props["preview"] else { return .none }
        if preview.boolValue == true { return .children }
        if let obj = preview.objectValue {
            if let n = obj["lines"]?.intValue, n > 0 { return .lines(n) }
            if let n = obj["tail"]?.intValue, n > 0 { return .tail(n) }
            if obj["children"]?.boolValue == true { return .children }
        }
        return .none
    }

    private var statusColor: Color {
        switch status {
        case "error": return TspIosPalette.error
        case "cancelled": return TspIosPalette.dim
        case "running", "pending": return TspIosPalette.accent
        case "ask": return TspIosPalette.warning
        default:
            if let tone = node.props["tone"]?.stringValue {
                return TspIosPalette.color(forTone: tone)
            }
            return TspIosPalette.muted
        }
    }

    var body: some View {
        let _ = subtreeVersion
        let visibleChildren = node.children.compactMap { document.node($0) }.filter {
            TspIosNodeView.hasVisibleContent($0, in: document, inDock: false)
        }
        let showBody = !visibleChildren.isEmpty && (!isCollapsed || {
            if case .none = previewMode { return false }
            return true
        }())
        let isErrorCard = status == "error" || hasConfirm
        let isCompactRow = !showBody && !isErrorCard

        VStack(alignment: .leading, spacing: 6) {
            toolHeader(hasChildren: !visibleChildren.isEmpty, isCompactRow: isCompactRow)

            if hasConfirm {
                HStack(spacing: 8) {
                    ForEach([("Allow", "allow", TspIosPalette.accent), ("Always", "always", TspIosPalette.info), ("Deny", "deny", TspIosPalette.error)], id: \.1) { label, act, color in
                        Button {
                            session.sendAction(surfaceId: surfaceID, nodeId: node.id, rawAction: act)
                        } label: {
                            Text(label)
                                .font(TspIosPalette.bodyFont(size: 13, weight: .semibold))
                                .foregroundStyle(color)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(color.opacity(0.14))
                                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .stroke(color.opacity(0.45), lineWidth: 1)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if showBody {
                let bodyStack = toolBody(visibleChildren: visibleChildren)
                if isInline {
                    HStack(alignment: .top, spacing: 0) {
                        RoundedRectangle(cornerRadius: 0.5)
                            .fill(TspIosPalette.border)
                            .frame(width: 1)
                            .padding(.leading, 6)
                        bodyStack
                            .padding(.leading, 10)
                    }
                } else {
                    bodyStack
                }
            }
        }
        .padding(.horizontal, isErrorCard ? 10 : (isCompactRow ? 2 : 6))
        .padding(.vertical, isErrorCard ? 8 : (isCompactRow ? 1 : 4))
        .background(isErrorCard ? (status == "error" ? TspIosPalette.errorBg : TspIosPalette.cardBg) : Color.clear)
        .clipShape(RoundedRectangle(cornerRadius: isErrorCard ? 8 : 0, style: .continuous))
        .overlay {
            if isErrorCard {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(
                        status == "error" ? TspIosPalette.error.opacity(0.5) : TspIosPalette.borderMuted,
                        lineWidth: 1
                    )
            }
        }
    }

    @ViewBuilder
    private func toolHeader(hasChildren: Bool, isCompactRow: Bool) -> some View {
        let iconKey = node.props["icon"]?.stringValue ?? Self.iconName(for: node.props["name"]?.stringValue ?? "")
        let isRunning = status == "running" || status == "pending"

        let row = HStack(alignment: .center, spacing: 6) {
            if isRunning {
                TspIosBrailleSpinnerView(tone: "accent", size: 12)
                    .frame(width: 13)
            } else if let sym = TspPalette.symbolName(forIcon: iconKey) {
                Image(systemName: sym)
                    .font(.system(size: 11.5, weight: .regular))
                    .foregroundStyle(status == "error" ? TspIosPalette.error : TspIosPalette.iconTint(forIcon: iconKey, tone: node.props["tone"]?.stringValue))
                    .frame(width: 13)
            }

            TspIosPalette.richText(
                title,
                font: TspIosPalette.bodyFont(size: 12.5, weight: .medium),
                color: status == "error" ? TspIosPalette.error : TspIosPalette.fg
            )
            .lineLimit(1)

            if let targetText, !targetText.isEmpty {
                TspIosPalette.richText(
                    targetText,
                    font: TspIosPalette.monoFont(size: 12),
                    color: TspIosPalette.muted
                )
                .lineLimit(1)
                .truncationMode(.middle)
            }

            ForEach(Array(metaStrings.enumerated()), id: \.offset) { _, meta in
                Text("· \(meta)")
                    .font(TspIosPalette.bodyFont(size: 11.5))
                    .foregroundStyle(TspIosPalette.dim)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            if hasChildren {
                Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(TspIosPalette.dim)
            }
        }
        .frame(minHeight: isCompactRow ? 22 : 26)
        .contentShape(Rectangle())

        if hasChildren {
            Button {
                session.toggleFold(
                    surfaceId: surfaceID,
                    nodeId: node.id,
                    key: foldKey,
                    currentlyCollapsed: isCollapsed
                )
            } label: {
                row
            }
            .buttonStyle(.plain)
        } else {
            row
        }
    }

    @ViewBuilder
    private func toolBody(visibleChildren: [TspNode]) -> some View {
        let filtered = visibleChildren.filter { !($0.role == "omp.tool.excerpt" && isCollapsed) }
        let clamp: (lines: Int, isTail: Bool)? = {
            guard isCollapsed else { return nil }
            switch previewMode {
            case let .lines(n): return (n, false)
            case let .tail(n): return (n, true)
            default: return nil
            }
        }()

        let stack = VStack(alignment: .leading, spacing: 6) {
            ForEach(filtered, id: \.id) { child in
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

        if let clamp {
            let maxH = CGFloat(max(2, clamp.lines)) * 18.0
            VStack(alignment: .leading, spacing: 4) {
                if clamp.isTail {
                    Button {
                        session.toggleFold(surfaceId: surfaceID, nodeId: node.id, key: foldKey, currentlyCollapsed: isCollapsed)
                    } label: {
                        Text("Show all")
                            .font(TspIosPalette.bodyFont(size: 12, weight: .medium))
                            .foregroundStyle(TspIosPalette.link)
                    }
                    .buttonStyle(.plain)
                }
                stack
                    .frame(maxHeight: maxH, alignment: clamp.isTail ? .bottom : .top)
                    .clipped()
                if !clamp.isTail {
                    Button {
                        session.toggleFold(surfaceId: surfaceID, nodeId: node.id, key: foldKey, currentlyCollapsed: isCollapsed)
                    } label: {
                        Text("Show all")
                            .font(TspIosPalette.bodyFont(size: 12, weight: .medium))
                            .foregroundStyle(TspIosPalette.link)
                    }
                    .buttonStyle(.plain)
                }
            }
        } else {
            stack
        }
    }
}

// MARK: - Charts (`chart`: `spark`, `bars`, `heatmap`, `scatter`) & Usage Overlay (`omp.usage.*`)

struct TspIosChartMarkItem: Identifiable {
    let id: Int
    let value: Double
    let color: Color
    let title: String?
}

struct TspIosChartView: View {
    let node: TspNode
    var surfaceID: String = ""
    var session: TspSession? = nil

    var body: some View {
        let kind = node.props["kind"]?.stringValue ?? ""
        let token = node.props["token"]?.stringValue ?? "accent"
        let tint = TspIosPalette.color(forTone: token)
        let marks: [TspIosChartMarkItem] = (node.props["marks"]?.arrayValue ?? []).enumerated().compactMap { idx, entry in
            guard let value = entry["value"]?.numberValue else { return nil }
            let tone = entry["tone"]?.stringValue ?? "muted"
            return TspIosChartMarkItem(
                id: idx,
                value: value,
                color: TspIosPalette.color(forTone: tone),
                title: entry["title"]?.stringValue
            )
        }
        let minVal = node.props["min"]?.numberValue
        let maxVal = node.props["max"]?.numberValue

        VStack(alignment: .leading, spacing: 4) {
            switch kind {
            case "spark":
                let series = node.props["series"]?.arrayValue ?? []
                let values = series.map { $0["value"]?.numberValue ?? 0 }
                let titles = series.map { $0["title"]?.stringValue }
                let tones: [Color?] = series.map { entry in
                    entry["tone"]?.stringValue.map { TspIosPalette.color(forTone: $0) }
                }
                TspIosSparkChartView(
                    values: values,
                    titles: titles,
                    tones: tones,
                    marks: marks,
                    minValue: minVal,
                    maxValue: maxVal,
                    tint: tint
                )

            case "bars":
                let series = node.props["series"]?.arrayValue ?? []
                let bars: [TspIosBarsChartView.Bar] = series.enumerated().map { idx, entry in
                    TspIosBarsChartView.Bar(
                        id: idx,
                        label: entry["label"]?.stringValue,
                        value: entry["value"]?.numberValue ?? 0,
                        title: entry["title"]?.stringValue,
                        color: entry["tone"]?.stringValue.map { TspIosPalette.color(forTone: $0) }
                    )
                }
                let sizeStr = node.props["size"]?.stringValue ?? "md"
                let plotH: CGFloat = sizeStr == "sm" ? 56 : (sizeStr == "lg" ? 128 : 88)
                TspIosBarsChartView(
                    bars: bars,
                    marks: marks,
                    minValue: minVal,
                    maxValue: maxVal,
                    tint: tint,
                    plotHeight: plotH
                )

            case "heatmap":
                let rawCells = node.props["cells"]?.arrayValue ?? []
                let cells: [[Double?]] = rawCells.map { row in
                    (row.arrayValue ?? []).map { cell in
                        if case .null = cell { return nil }
                        return cell.numberValue
                    }
                }
                let rowLabels = (node.props["rows"]?.arrayValue ?? []).map { $0.stringValue ?? "" }
                let colLabels: [(at: Int, label: String)] = (node.props["cols"]?.arrayValue ?? []).compactMap { col in
                    guard let at = col["at"]?.intValue, let label = col["label"]?.stringValue else { return nil }
                    return (at, label)
                }
                let tips: [[String?]] = (node.props["tips"]?.arrayValue ?? []).map { row in
                    (row.arrayValue ?? []).map { $0.stringValue }
                }
                TspIosHeatmapChartView(cells: cells, rowLabels: rowLabels, colLabels: colLabels, tips: tips, tint: tint)

            case "scatter":
                let rawPoints = node.props["points"]?.arrayValue ?? []
                let points: [TspIosScatterChartView.Point] = rawPoints.compactMap { entry in
                    guard let id = entry["id"]?.stringValue,
                          let x = entry["x"]?.numberValue,
                          let y = entry["y"]?.numberValue else { return nil }
                    return TspIosScatterChartView.Point(
                        id: id,
                        x: x,
                        y: y,
                        size: entry["size"]?.numberValue,
                        label: entry["label"]?.stringValue ?? id,
                        title: entry["title"]?.stringValue,
                        group: entry["group"]?.stringValue
                    )
                }
                let sizeStr = node.props["size"]?.stringValue
                let preferredH: CGFloat = (sizeStr == "lg") ? 176 : 150
                let scatterTint = node.props["token"]?.stringValue != nil ? tint : TspIosPalette.link
                TspIosScatterChartView(
                    points: points,
                    selectedID: node.props["selected"]?.stringValue,
                    xLog: node.props["xLog"]?.boolValue == true,
                    xLabel: node.props["xLabel"]?.stringValue ?? "",
                    yLabel: node.props["yLabel"]?.stringValue ?? "",
                    preferredHeight: preferredH,
                    tint: scatterTint,
                    onSelect: { itemID in
                        if !surfaceID.isEmpty, let session {
                            session.sendSelect(surfaceId: surfaceID, nodeId: node.id, item: .string(itemID))
                        }
                    }
                )

            default:
                EmptyView()
            }

            if let summary = node.props["summary"] {
                if let spans = summary.arrayValue, !spans.isEmpty {
                    TspIosPalette.styledSpansText(spans, baseSize: 11.5, baseColor: TspIosPalette.muted)
                } else if let str = summary.stringValue, !str.isEmpty {
                    Text(str)
                        .font(TspIosPalette.bodyFont(size: 11.5))
                        .foregroundStyle(TspIosPalette.muted)
                }
            }
        }
    }
}

struct TspIosSparkChartView: View {
    let values: [Double]
    let titles: [String?]
    var tones: [Color?] = []
    var marks: [TspIosChartMarkItem] = []
    var minValue: Double? = nil
    var maxValue: Double? = nil
    let tint: Color

    @State private var selectedIdx: Int?

    var body: some View {
        let lo = minValue ?? 0
        let dataHi = max(values.max() ?? lo, marks.map(\.value).max() ?? lo)
        let hi = max(maxValue ?? dataHi, lo + 1e-9)
        let span = hi - lo

        VStack(alignment: .leading, spacing: 4) {
            if let idx = selectedIdx, idx < titles.count, let tip = titles[idx], !tip.isEmpty {
                Text(tip)
                    .font(TspIosPalette.digitFont(size: 11.5))
                    .foregroundStyle(TspIosPalette.muted)
            }
            GeometryReader { geo in
                let count = max(1, values.count)
                let spacing: CGFloat = geo.size.width / CGFloat(count) >= 4 ? 2 : 1
                let barW = max(1.5, (geo.size.width - CGFloat(count - 1) * spacing) / CGFloat(count))
                ZStack(alignment: .bottomLeading) {
                    HStack(alignment: .bottom, spacing: spacing) {
                        ForEach(Array(values.enumerated()), id: \.offset) { idx, val in
                            let frac = max(0, min(1, (val - lo) / span))
                            let isSel = selectedIdx == idx
                            let baseColor = (idx < tones.count ? tones[idx] : nil) ?? tint
                            RoundedRectangle(cornerRadius: min(2, barW * 0.4), style: .continuous)
                                .fill(isSel ? TspIosPalette.fg : (frac <= 0 ? Color.white.opacity(0.08) : baseColor.opacity(0.4 + 0.6 * frac)))
                                .frame(width: barW, height: frac > 0 ? max(2, geo.size.height * frac) : 1.5)
                                .onTapGesture {
                                    selectedIdx = (selectedIdx == idx) ? nil : idx
                                }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)

                    ForEach(marks) { mark in
                        let frac = (mark.value - lo) / span
                        if frac >= 0 && frac <= 1 {
                            let y = geo.size.height * CGFloat(1 - frac)
                            Path { p in
                                p.move(to: CGPoint(x: 0, y: y))
                                p.addLine(to: CGPoint(x: geo.size.width, y: y))
                            }
                            .stroke(mark.color.opacity(0.75), style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
                            .allowsHitTesting(false)
                        }
                    }
                }
            }
            .frame(height: 54)
        }
    }
}

struct TspIosBarsChartView: View {
    struct Bar: Identifiable {
        let id: Int
        let label: String?
        let value: Double
        let title: String?
        let color: Color?
    }

    let bars: [Bar]
    let marks: [TspIosChartMarkItem]
    let minValue: Double?
    let maxValue: Double?
    let tint: Color
    let plotHeight: CGFloat

    @State private var selectedIdx: Int?

    private static func formatValue(_ v: Double) -> String {
        if v.isFinite, v.rounded() == v { return String(Int(v)) }
        return String(format: "%.2f", v)
    }

    var body: some View {
        let lo = minValue ?? 0
        let dataHi = max(bars.map(\.value).max() ?? lo, marks.map(\.value).max() ?? lo)
        let hi = max(maxValue ?? dataHi, lo + 1e-9)
        let span = hi - lo
        let hasLabels = bars.contains { !($0.label ?? "").isEmpty }

        VStack(alignment: .leading, spacing: 4) {
            if let idx = selectedIdx, idx < bars.count {
                let b = bars[idx]
                let tip = (b.title?.isEmpty == false ? b.title! : nil)
                    ?? (b.label?.isEmpty == false ? "\(b.label!): \(Self.formatValue(b.value))" : Self.formatValue(b.value))
                Text(tip)
                    .font(TspIosPalette.digitFont(size: 11.5))
                    .foregroundStyle(TspIosPalette.muted)
            }

            GeometryReader { geo in
                let count = max(1, bars.count)
                let gap: CGFloat = geo.size.width / CGFloat(count) >= 12 ? 4 : (geo.size.width / CGFloat(count) >= 5 ? 2 : 1)
                let barW = max(2, (geo.size.width - CGFloat(count - 1) * gap) / CGFloat(count))
                VStack(alignment: .leading, spacing: 0) {
                    ZStack(alignment: .bottomLeading) {
                        HStack(alignment: .bottom, spacing: gap) {
                            ForEach(bars) { bar in
                                let frac = max(0, min(1, (bar.value - lo) / span))
                                let isSel = selectedIdx == bar.id
                                let baseColor = bar.color ?? tint
                                RoundedRectangle(cornerRadius: min(2.5, barW * 0.35), style: .continuous)
                                    .fill(isSel ? TspIosPalette.fg : (frac <= 0 ? Color.white.opacity(0.08) : baseColor.opacity(0.8)))
                                    .frame(width: barW, height: frac > 0 ? max(2, plotHeight * frac) : 1.5)
                                    .onTapGesture {
                                        selectedIdx = (selectedIdx == bar.id) ? nil : bar.id
                                    }
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)

                        ForEach(marks) { mark in
                            let frac = (mark.value - lo) / span
                            if frac >= 0 && frac <= 1 {
                                let y = plotHeight * CGFloat(1 - frac)
                                Path { p in
                                    p.move(to: CGPoint(x: 0, y: y))
                                    p.addLine(to: CGPoint(x: geo.size.width, y: y))
                                }
                                .stroke(mark.color.opacity(0.78), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                                .allowsHitTesting(false)
                            }
                        }
                    }
                    .frame(height: plotHeight)

                    Rectangle()
                        .fill(TspIosPalette.borderMuted.opacity(0.6))
                        .frame(height: 1)

                    if hasLabels {
                        HStack(spacing: gap) {
                            ForEach(bars) { bar in
                                Text(bar.label ?? "")
                                    .font(TspIosPalette.monoFont(size: 9.5))
                                    .foregroundStyle(TspIosPalette.dim)
                                    .lineLimit(1)
                                    .frame(width: barW, alignment: .center)
                            }
                        }
                        .padding(.top, 2)
                    }
                }
            }
            .frame(height: plotHeight + (hasLabels ? 18 : 2))
        }
    }
}

struct TspIosScatterChartView: View {
    struct Point: Identifiable {
        let id: String
        let x: Double
        let y: Double
        let size: Double?
        let label: String
        let title: String?
        let group: String?
    }

    let points: [Point]
    let selectedID: String?
    let xLog: Bool
    let xLabel: String
    let yLabel: String
    let preferredHeight: CGFloat
    let tint: Color
    let onSelect: (String) -> Void

    @State private var tappedTip: String?

    private func tx(_ x: Double) -> Double {
        xLog ? log10(max(x, 1e-6)) : x
    }

    var body: some View {
        let xs = points.map { tx($0.x) }
        let ys = points.map(\.y)
        let xLo = xs.min() ?? 0
        let xHi = max(xs.max() ?? 1, xLo + 1e-9)
        let yLo = ys.min() ?? 0
        let yHi = max(ys.max() ?? 1, yLo + 1e-9)

        VStack(alignment: .leading, spacing: 4) {
            if let tappedTip, !tappedTip.isEmpty {
                Text(tappedTip)
                    .font(TspIosPalette.digitFont(size: 11.5))
                    .foregroundStyle(TspIosPalette.muted)
            }
            GeometryReader { geo in
                let pad: CGFloat = 12
                let w = max(1, geo.size.width - pad * 2)
                let h = max(1, geo.size.height - pad * 2)
                ZStack(alignment: .topLeading) {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.white.opacity(0.02))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .stroke(TspIosPalette.borderMuted, lineWidth: 1)
                        )
                    ForEach(points) { pt in
                        let fx = CGFloat((tx(pt.x) - xLo) / (xHi - xLo))
                        let fy = CGFloat((pt.y - yLo) / (yHi - yLo))
                        let px = pad + fx * w
                        let py = pad + (1 - fy) * h
                        let isSel = pt.id == selectedID
                        let r: CGFloat = isSel ? 9 : 6.5
                        Circle()
                            .fill(isSel ? TspIosPalette.fg : tint.opacity(0.8))
                            .frame(width: r, height: r)
                            .position(x: px, y: py)
                            .onTapGesture {
                                tappedTip = pt.title ?? pt.label
                                onSelect(pt.id)
                            }
                    }
                }
            }
            .frame(height: preferredHeight)

            if !xLabel.isEmpty || !yLabel.isEmpty {
                HStack {
                    if !yLabel.isEmpty {
                        Text(yLabel)
                            .font(TspIosPalette.bodyFont(size: 10.5))
                            .foregroundStyle(TspIosPalette.dim)
                    }
                    Spacer()
                    if !xLabel.isEmpty {
                        Text(xLabel)
                            .font(TspIosPalette.bodyFont(size: 10.5))
                            .foregroundStyle(TspIosPalette.dim)
                    }
                }
            }
        }
    }
}

struct TspIosHeatmapChartView: View {
    let cells: [[Double?]]
    let rowLabels: [String]
    let colLabels: [(at: Int, label: String)]
    let tips: [[String?]]
    let tint: Color

    @State private var selectedTip: String?

    var body: some View {
        let flatVals = cells.flatMap { $0.compactMap { $0 } }
        let maxVal = max(flatVals.max() ?? 1, 0.0001)
        let cellSize: CGFloat = 11
        let gap: CGFloat = 2.5

        VStack(alignment: .leading, spacing: 6) {
            if let selectedTip, !selectedTip.isEmpty {
                Text(selectedTip)
                    .font(TspIosPalette.digitFont(size: 11.5))
                    .foregroundStyle(TspIosPalette.muted)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 4) {
                    if !colLabels.isEmpty {
                        ZStack(alignment: .leading) {
                            Color.clear.frame(height: 14)
                            ForEach(Array(colLabels.enumerated()), id: \.offset) { _, col in
                                Text(col.label)
                                    .font(TspIosPalette.bodyFont(size: 10))
                                    .foregroundStyle(TspIosPalette.dim)
                                    .offset(x: 28 + CGFloat(col.at) * (cellSize + gap))
                            }
                        }
                    }
                    ForEach(Array(cells.enumerated()), id: \.offset) { rIdx, row in
                        HStack(spacing: gap) {
                            Text(rIdx < rowLabels.count ? rowLabels[rIdx] : "")
                                .font(TspIosPalette.bodyFont(size: 10))
                                .foregroundStyle(TspIosPalette.dim)
                                .frame(width: 24, alignment: .trailing)
                            ForEach(Array(row.enumerated()), id: \.offset) { cIdx, val in
                                let fill: Color = {
                                    guard let val else { return Color.clear }
                                    if val <= 0 { return Color.white.opacity(0.05) }
                                    let frac = min(1, val / maxVal)
                                    return tint.opacity(0.2 + 0.8 * frac)
                                }()
                                RoundedRectangle(cornerRadius: 2, style: .continuous)
                                    .fill(fill)
                                    .frame(width: cellSize, height: cellSize)
                                    .onTapGesture {
                                        if rIdx < tips.count, cIdx < tips[rIdx].count {
                                            selectedTip = tips[rIdx][cIdx]
                                        }
                                    }
                            }
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Interactive Foldable JSON Tree (`json`)

struct TspIosJsonTreeView: View {
    let node: TspNode
    let widgetState: TspIosWidgetState?

    @State private var localOverrides: [String: Bool] = [:]

    private static let inlineLimit = 60
    private static let maxArrayRows = 100

    private enum TokenStyle {
        case key, index, string, number, literal, punct
    }

    private struct Row: Identifiable {
        let id: String
        let depth: Int
        let togglePath: String?
        let isOpen: Bool
        let spans: [(String, TokenStyle)]
    }

    private var rootValue: TspValue {
        if let val = node.props["value"] { return val }
        if let text = node.props["text"]?.stringValue,
           let data = text.data(using: .utf8),
           let parsed = try? TspValue.parseJSON(data) {
            return parsed
        }
        return .null
    }

    private var openDepth: Int {
        max(0, node.props["open"]?.intValue ?? 0)
    }

    private var overrides: [String: Bool] {
        widgetState?.jsonFolds[node.id] ?? localOverrides
    }

    private func toggle(_ path: String, currentlyOpen: Bool) {
        if let state = widgetState {
            var map = state.jsonFolds[node.id] ?? [:]
            map[path] = !currentlyOpen
            state.jsonFolds[node.id] = map
        } else {
            localOverrides[path] = !currentlyOpen
        }
    }

    var body: some View {
        let rows = buildRows()
        ScrollView(.horizontal, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(rows) { row in
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        if let path = row.togglePath {
                            Button {
                                toggle(path, currentlyOpen: row.isOpen)
                            } label: {
                                HStack(alignment: .firstTextBaseline, spacing: 4) {
                                    Image(systemName: row.isOpen ? "chevron.down" : "chevron.right")
                                        .font(.system(size: 8.5, weight: .semibold))
                                        .foregroundStyle(TspIosPalette.muted)
                                        .frame(width: 10)
                                    styledRowText(row.spans)
                                }
                            }
                            .buttonStyle(.plain)
                        } else {
                            Color.clear.frame(width: 10, height: 1)
                            styledRowText(row.spans)
                                .textSelection(.enabled)
                        }
                    }
                    .padding(.leading, CGFloat(row.depth) * 14)
                }
            }
            .padding(8)
        }
        .background(TspIosPalette.codeBg)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(TspIosPalette.borderMuted, lineWidth: 1)
        )
    }

    private func styledRowText(_ spans: [(String, TokenStyle)]) -> Text {
        var out = Text("")
        let font = TspIosPalette.monoFont(size: 12)
        for (piece, style) in spans {
            let color: Color = switch style {
            case .key: TspIosPalette.accent
            case .index: TspIosPalette.dim
            case .string: TspIosPalette.success
            case .number: TspIosPalette.number
            case .literal: TspIosPalette.warning
            case .punct: TspIosPalette.muted
            }
            if style == .string {
                out = out + TspIosPalette.linkifiedText(piece, font: font, color: color, preserveColor: true)
            } else {
                out = out + Text(piece).font(font).foregroundStyle(color)
            }
        }
        return out
    }

    private func inlineForm(_ value: TspValue) -> String? {
        switch value {
        case .null: return "null"
        case let .bool(b): return b ? "true" : "false"
        case let .number(n): return n.rounded() == n && abs(n) < 1e15 ? String(Int64(n)) : String(n)
        case let .string(s):
            if s.contains("\n") || s.count > Self.inlineLimit { return nil }
            return "\"\(s)\""
        case let .array(arr):
            if arr.isEmpty { return "[]" }
            var parts: [String] = []
            var total = 2
            for item in arr {
                guard let piece = inlineForm(item) else { return nil }
                total += piece.count + (parts.isEmpty ? 0 : 2)
                if total > Self.inlineLimit { return nil }
                parts.append(piece)
            }
            return "[\(parts.joined(separator: ", "))]"
        case let .object(dict):
            if dict.isEmpty { return "{}" }
            var parts: [String] = []
            var total = 2
            for key in dict.keys.sorted() {
                guard let piece = inlineForm(dict[key]!) else { return nil }
                let entry = "\"\(key)\": \(piece)"
                total += entry.count + (parts.isEmpty ? 0 : 2)
                if total > Self.inlineLimit { return nil }
                parts.append(entry)
            }
            return "{\(parts.joined(separator: ", "))}"
        }
    }

    private func buildRows() -> [Row] {
        var out: [Row] = []
        let ov = overrides
        let openLimit = openDepth

        func emit(prefix: [(String, TokenStyle)], value: TspValue, path: String, depth: Int) {
            if let inline = inlineForm(value) {
                var spans = prefix
                let style: TokenStyle = switch value {
                case .string: .string
                case .number: .number
                case .bool, .null: .literal
                case .array, .object: .punct
                }
                spans.append((inline, style))
                out.append(Row(id: "\(path)#\(out.count)", depth: depth, togglePath: nil, isOpen: false, spans: spans))
                return
            }

            let isOpen = ov[path] ?? (depth < openLimit)
            switch value {
            case let .object(dict):
                let keys = dict.keys.sorted()
                var spans = prefix
                spans.append((isOpen ? "{" : "{ … \(keys.count) keys }", .punct))
                out.append(Row(id: "\(path)#\(out.count)", depth: depth, togglePath: path, isOpen: isOpen, spans: spans))
                if isOpen {
                    for k in keys {
                        emit(prefix: [(k, .key), (": ", .punct)], value: dict[k]!, path: "\(path).\(k)", depth: depth + 1)
                    }
                }
            case let .array(arr):
                var spans = prefix
                spans.append((isOpen ? "[" : "[ … \(arr.count) items ]", .punct))
                out.append(Row(id: "\(path)#\(out.count)", depth: depth, togglePath: path, isOpen: isOpen, spans: spans))
                if isOpen {
                    let count = min(arr.count, Self.maxArrayRows)
                    for i in 0..<count {
                        emit(prefix: [("\(i)", .index), (": ", .punct)], value: arr[i], path: "\(path)[\(i)]", depth: depth + 1)
                    }
                    if arr.count > Self.maxArrayRows {
                        out.append(Row(
                            id: "\(path)#more",
                            depth: depth + 1,
                            togglePath: nil,
                            isOpen: false,
                            spans: [("… \(arr.count - Self.maxArrayRows) more", .punct)]
                        ))
                    }
                }
            case let .string(s):
                let firstLine = s.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? s
                let preview = firstLine.count > 48 ? String(firstLine.prefix(48)) + "…" : firstLine
                var spans = prefix
                spans.append((isOpen ? "\"\(s)\"" : "\"\(preview)\"", .string))
                out.append(Row(id: "\(path)#\(out.count)", depth: depth, togglePath: path, isOpen: isOpen, spans: spans))
            default:
                break
            }
        }

        switch rootValue {
        case let .object(dict) where !dict.isEmpty:
            for k in dict.keys.sorted() {
                emit(prefix: [(k, .key), (": ", .punct)], value: dict[k]!, path: k, depth: 0)
            }
        case let .array(arr) where !arr.isEmpty:
            let count = min(arr.count, Self.maxArrayRows)
            for i in 0..<count {
                emit(prefix: [("\(i)", .index), (": ", .punct)], value: arr[i], path: "[\(i)]", depth: 0)
            }
        default:
            emit(prefix: [], value: rootValue, path: "$", depth: 0)
        }
        return out
    }
}

// MARK: - Full Checklist with Phases & Progress Ring (`checklist`)

struct TspIosProgressRingView: View {
    let fraction: CGFloat
    var diameter: CGFloat = 14
    var color: Color = TspIosPalette.accent

    var body: some View {
        ZStack {
            Circle()
                .stroke(Color.white.opacity(0.12), lineWidth: 2)
            Circle()
                .trim(from: 0, to: max(0, min(1, fraction)))
                .stroke(color, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: diameter, height: diameter)
    }
}

struct TspIosFullChecklistView: View {
    let node: TspNode
    let widgetState: TspIosWidgetState?

    struct ChecklistItem: Identifiable {
        let id: String
        let label: String
        let status: String
        let note: String?
    }

    struct ChecklistPhase: Identifiable {
        let id: String
        let title: String?
        let items: [ChecklistItem]
    }

    static func extractPhases(from node: TspNode) -> [ChecklistPhase] {
        func parseItem(_ raw: TspValue, idx: Int) -> ChecklistItem {
            let status: String = {
                if let s = raw["status"]?.stringValue { return s }
                if raw["done"]?.boolValue == true { return "done" }
                return "pending"
            }()
            let label = raw["label"]?.textValue ?? raw["text"]?.textValue ?? raw["title"]?.textValue ?? ""
            let note = raw["note"]?.textValue ?? raw["detail"]?.textValue
            return ChecklistItem(
                id: raw["id"]?.stringValue ?? "\(idx):\(label)",
                label: label,
                status: status,
                note: note
            )
        }
        if let rawPhases = node.props["phases"]?.arrayValue, !rawPhases.isEmpty {
            return rawPhases.enumerated().compactMap { idx, phase in
                let items = (phase["items"]?.arrayValue ?? []).enumerated().map { parseItem($0.element, idx: $0.offset) }
                guard !items.isEmpty else { return nil }
                let title = phase["title"]?.textValue ?? phase["name"]?.textValue ?? phase["phase"]?.textValue
                return ChecklistPhase(id: phase["id"]?.stringValue ?? "p:\(idx)", title: title, items: items)
            }
        }
        let items = (node.props["items"]?.arrayValue ?? []).enumerated().map { parseItem($0.element, idx: $0.offset) }
        return items.isEmpty ? [] : [ChecklistPhase(id: "default", title: node.props["title"]?.textValue, items: items)]
    }

    var body: some View {
        let phases = Self.extractPhases(from: node)
        VStack(alignment: .leading, spacing: 8) {
            ForEach(phases) { phase in
                let doneCount = phase.items.filter { $0.status == "done" }.count
                let key = "\(node.id):\(phase.id)"
                let folded = widgetState?.phaseFolds[key] ?? false

                VStack(alignment: .leading, spacing: 5) {
                    if let title = phase.title, !title.isEmpty {
                        Button {
                            widgetState?.phaseFolds[key] = !folded
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: folded ? "chevron.right" : "chevron.down")
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundStyle(TspIosPalette.dim)
                                TspIosProgressRingView(
                                    fraction: CGFloat(doneCount) / CGFloat(max(1, phase.items.count)),
                                    diameter: 12,
                                    color: doneCount == phase.items.count ? TspIosPalette.success : TspIosPalette.accent
                                )
                                Text(title)
                                    .font(TspIosPalette.bodyFont(size: 12.5, weight: .semibold))
                                    .foregroundStyle(TspIosPalette.muted)
                                Text("\(doneCount)/\(phase.items.count)")
                                    .font(TspIosPalette.digitFont(size: 11))
                                    .foregroundStyle(TspIosPalette.dim)
                                Spacer(minLength: 0)
                            }
                        }
                        .buttonStyle(.plain)
                    }

                    if !folded {
                        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 7, verticalSpacing: 5) {
                            ForEach(Array(phase.items.enumerated()), id: \.element.id) { index, item in
                                checklistRow(item, number: index + 1)
                            }
                        }
                        .padding(.leading, phase.title?.isEmpty == false ? 22 : 0)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func checklistRow(_ item: ChecklistItem, number: Int) -> some View {
        let (icon, color, textColor, strikethrough): (String, Color, Color, Bool) = switch item.status {
        case "done": ("checkmark.circle.fill", TspIosPalette.success, TspIosPalette.muted, false)
        case "active", "in_progress", "running": ("circle.inset.filled", TspIosPalette.accent, TspIosPalette.fg, false)
        case "dropped", "cancelled", "skipped": ("minus.circle", TspIosPalette.dim, TspIosPalette.dim, true)
        case "blocked", "error", "failed": ("exclamationmark.circle", TspIosPalette.error, TspIosPalette.error, false)
        default: ("circle", TspIosPalette.dim, TspIosPalette.fg, false)
        }
        GridRow {
            Image(systemName: icon)
                .font(.system(size: 12.5))
                .foregroundStyle(color)
            Text("\(number).")
                .font(TspIosPalette.digitFont(size: 11.5))
                .foregroundStyle(TspIosPalette.dim)
            VStack(alignment: .leading, spacing: 2) {
                TspIosPalette.richText(item.label, font: TspIosPalette.bodyFont(size: 13.5), color: textColor)
                    .strikethrough(strikethrough, color: TspIosPalette.dim)
                if let note = item.note, !note.isEmpty {
                    Text(note)
                        .font(TspIosPalette.bodyFont(size: 11.5))
                        .foregroundStyle(TspIosPalette.dim)
                }
            }
        }
    }
}

// MARK: - Full Agent Row (`agent` kind)

struct TspIosFullAgentCardView: View {
    let node: TspNode
    let subtreeVersion: UInt64
    let document: TspDocument
    let surfaceID: String
    let session: TspSession
    let isBusy: Bool
    let widgetState: TspIosWidgetState?

    private var status: String {
        node.props["status"]?.stringValue ?? node.props["state"]?.stringValue ?? "pending"
    }

    private var isCollapsible: Bool {
        node.props["collapsible"]?.boolValue == true
    }

    private var isCollapsed: Bool {
        guard isCollapsible else { return false }
        let defaultCollapsed = node.props["collapsed"]?.boolValue ?? false
        return session.effectiveCollapsed(node: node, defaultValue: defaultCollapsed)
    }

    private var depthIndent: CGFloat {
        CGFloat(min(6, max(0, node.props["depth"]?.intValue ?? 0))) * 16
    }

    private static func shortModelName(_ model: String) -> String {
        let stripped = model.split(separator: "/").last.map(String.init) ?? model
        return stripped.split(separator: "@").first.map(String.init) ?? stripped
    }

    private static func formatCost(_ cost: Double) -> String {
        cost < 0.01 ? String(format: "$%.3f", cost) : String(format: "$%.2f", cost)
    }

    private static func compactCount(_ count: Double) -> String {
        if count >= 1_000_000 { return String(format: "%.1fM", count / 1_000_000) }
        if count >= 1_000 { return String(format: "%.1fK", count / 1_000) }
        return String(Int(count))
    }

    var body: some View {
        let _ = subtreeVersion
        let visibleChildren = node.children.compactMap { document.node($0) }.filter {
            TspIosNodeView.hasVisibleContent($0, in: document, inDock: false)
        }
        let headerRow = VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .center, spacing: 7) {
                statusGlyph
                Text(node.props["name"]?.textValue ?? node.props["title"]?.textValue ?? "Agent")
                    .font(TspIosPalette.bodyFont(size: 13.5, weight: .semibold))
                    .foregroundStyle(TspIosPalette.fg)
                    .lineLimit(1)
                if let agentKind = node.props["agent"]?.stringValue, !agentKind.isEmpty {
                    Text(agentKind)
                        .font(TspIosPalette.bodyFont(size: 11, weight: .medium))
                        .foregroundStyle(TspIosPalette.muted)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(TspIosPalette.pillBg)
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                }
                Spacer(minLength: 4)
                statsRow
                if isCollapsible {
                    Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(TspIosPalette.dim)
                }
            }

            if let task = node.props["task"]?.textValue, !task.isEmpty {
                TspIosPalette.richText(task, font: TspIosPalette.bodyFont(size: 12.5), color: TspIosPalette.muted)
                    .lineLimit(2)
                    .padding(.leading, 19)
            }
        }
        .padding(.vertical, 6)

        VStack(alignment: .leading, spacing: 6) {
            if isCollapsible {
                Button {
                    session.toggleFold(
                        surfaceId: surfaceID,
                        nodeId: node.id,
                        key: node.siblingKey,
                        currentlyCollapsed: isCollapsed
                    )
                } label: {
                    headerRow.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else {
                headerRow
            }

            if !isCollapsed && !visibleChildren.isEmpty {
                HStack(alignment: .top, spacing: 0) {
                    RoundedRectangle(cornerRadius: 0.5)
                        .fill(TspIosPalette.border)
                        .frame(width: 1)
                        .padding(.leading, 5)
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(visibleChildren, id: \.id) { child in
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
                    .padding(.leading, 12)
                }
            }
        }
        .padding(.leading, depthIndent)
    }

    @ViewBuilder
    private var statusGlyph: some View {
        switch status {
        case "running":
            TspIosBrailleSpinnerView(tone: "accent", size: 12)
                .frame(width: 12)
        case "done":
            Image(systemName: "checkmark")
                .font(.system(size: 10.5, weight: .bold))
                .foregroundStyle(TspIosPalette.success)
                .frame(width: 12)
        case "failed", "error":
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10.5))
                .foregroundStyle(TspIosPalette.error)
                .frame(width: 12)
        case "aborted", "stopped", "cancelled":
            Image(systemName: "stop.fill")
                .font(.system(size: 9))
                .foregroundStyle(TspIosPalette.dim)
                .frame(width: 12)
        default:
            Circle()
                .stroke(TspIosPalette.dim, lineWidth: 1.4)
                .frame(width: 8, height: 8)
                .frame(width: 12)
        }
    }

    @ViewBuilder
    private var statsRow: some View {
        let s = node.props["stats"]
        HStack(spacing: 7) {
            if let model = node.props["model"]?.stringValue, !model.isEmpty {
                HStack(spacing: 4) {
                    if let thinking = node.props["thinking"]?.stringValue {
                        Circle()
                            .fill(TspIosPalette.tokenColor(thinking) ?? TspIosPalette.dim)
                            .frame(width: 5, height: 5)
                    }
                    Text(Self.shortModelName(model))
                        .font(TspIosPalette.bodyFont(size: 11.5))
                        .foregroundStyle(TspIosPalette.muted)
                        .lineLimit(1)
                }
            }
            if let tools = s?["tools"]?.numberValue, tools > 0 {
                HStack(spacing: 2) {
                    Image(systemName: "wrench.adjustable")
                        .font(.system(size: 9.5))
                        .foregroundStyle(TspIosPalette.dim)
                    Text("\(Int(tools))")
                        .font(TspIosPalette.digitFont(size: 11.5))
                        .foregroundStyle(TspIosPalette.muted)
                }
            }
            if let tokens = s?["tokens"]?.numberValue, tokens > 0 {
                Text(Self.compactCount(tokens))
                    .font(TspIosPalette.digitFont(size: 11.5))
                    .foregroundStyle(TspIosPalette.muted)
            }
            if let cost = s?["cost"]?.numberValue, cost > 0 {
                Text(Self.formatCost(cost))
                    .font(TspIosPalette.digitFont(size: 11.5))
                    .foregroundStyle(TspIosPalette.muted)
            }
            if let took = s?["took"]?.numberValue ?? s?["age"]?.numberValue, took > 0 {
                Text(TspTextFormatter.formatDuration(took))
                    .font(TspIosPalette.digitFont(size: 11.5))
                    .foregroundStyle(TspIosPalette.dim)
            }
        }
    }
}

// MARK: - Recap, Compaction, Error Card, Rewound, Secret Paste & Usage Overlay

struct TspIosRecapView: View {
    let node: TspNode
    let document: TspDocument

    var body: some View {
        let children = node.children.compactMap { document.node($0) }.filter { !$0.isHidden }
        let textNode = children.first { $0.kind == "text" || $0.kind == "md" }
        let recapText = (textNode.map(TspIosNodeView.plainText) ?? node.props["text"]?.stringValue ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !recapText.isEmpty {
            let display = recapText.lowercased().hasPrefix("recap:") ? recapText : "Recap: \(recapText)"
            let attr = TspTextFormatter.inlineMarkdown(display, sans: true, size: 12.5, weight: .regular, color: TspPalette.dim)
            TspIosAttributedText(attributedString: attr) { url, _ in
                UIApplication.shared.open(url)
                return true
            }
                .padding(.vertical, 3)
        }
    }
}

struct TspIosFleetReceiptView: View {
    let node: TspNode
    let document: TspDocument
    let surfaceID: String
    let session: TspSession

    private static func filteredMeta(_ raw: String) -> String {
        let parts = raw
            .components(separatedBy: "·")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let kept = parts.filter { part in
            if part.hasPrefix("$") || part.hasPrefix("<$") { return false }
            var s = part[...]
            if s.hasPrefix("<") { s = s.dropFirst() }
            guard !s.isEmpty else { return true }
            var matchedUnit = false
            while !s.isEmpty {
                var seenDigit = false
                var seenDot = false
                while let ch = s.first {
                    if ch.isASCII && ch.isNumber {
                        seenDigit = true
                        s = s.dropFirst()
                    } else if ch == "." && !seenDot {
                        seenDot = true
                        s = s.dropFirst()
                    } else {
                        break
                    }
                }
                guard seenDigit else { return true }
                if s.hasPrefix("ms") {
                    s = s.dropFirst(2)
                    matchedUnit = true
                } else if let u = s.first, u == "s" || u == "m" || u == "h" || u == "d" {
                    s = s.dropFirst()
                    matchedUnit = true
                } else {
                    return true
                }
            }
            return !matchedUnit
        }
        return kept.joined(separator: " · ")
    }

    var body: some View {
        let children = node.children.compactMap { document.node($0) }.filter { !$0.isHidden }
        let headNode = children.first { $0.role == "omp.fleet.receipt.head" }
        let lineNode = children.first { $0.role == "omp.fleet.receipt.line" }
        let actsNode = children.first { $0.role == "omp.fleet.receipt.acts" }
        let headChildren = headNode?.children.compactMap { document.node($0) }.filter { !$0.isHidden } ?? []

        let name = headChildren.first { $0.role == "omp.fleet.receipt.name" }
            .map { TspIosNodeView.plainText(of: $0).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
        let verb = headChildren.first { $0.role == "omp.fleet.receipt.verb" }
            .map { TspIosNodeView.plainText(of: $0).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
        let rawMeta = headChildren.first { $0.role == "omp.fleet.receipt.meta" }
            .map { TspIosNodeView.plainText(of: $0).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
        let meta = Self.filteredMeta(rawMeta)
        let summary = lineNode.map { TspIosNodeView.plainText(of: $0).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
        let hasSummary = !summary.isEmpty

        let status: String = {
            if let s = node.props["status"]?.stringValue, !s.isEmpty { return s }
            switch verb.lowercased() {
            case "failed": return "failed"
            case "stopped": return "stopped"
            default: return "done"
            }
        }()

        let (symbol, statusColor, verbColor, railColor): (String, Color, Color, Color) = {
            switch status {
            case "failed":
                return ("exclamationmark.triangle.fill", TspIosPalette.error, TspIosPalette.error, TspIosPalette.error.opacity(0.8))
            case "stopped":
                return ("stop.fill", TspIosPalette.warning, TspIosPalette.warning, TspIosPalette.warning.opacity(0.75))
            default:
                return ("checkmark", TspIosPalette.success, TspIosPalette.muted, TspIosPalette.success.opacity(0.45))
            }
        }()

        let buttons: [TspNode] = actsNode?.children.compactMap { document.node($0) }.filter { !$0.isHidden } ?? []

        HStack(alignment: .top, spacing: 8) {
            RoundedRectangle(cornerRadius: 1)
                .fill(railColor)
                .frame(width: 2)
                .padding(.vertical, 2)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Image(systemName: symbol)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(statusColor)
                    if !name.isEmpty {
                        Text(name)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle((hasSummary || status == "failed") ? TspIosPalette.fg : TspIosPalette.muted)
                            .lineLimit(1)
                    }
                    if !verb.isEmpty {
                        Text(verb)
                            .font(.system(size: 12.5, weight: status == "done" ? .regular : .medium))
                            .foregroundStyle(verbColor)
                            .lineLimit(1)
                    }
                    if !meta.isEmpty {
                        Text(meta)
                            .font(.system(size: 11.5))
                            .foregroundStyle(TspIosPalette.dim)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 6)
                    ForEach(buttons, id: \.id) { btn in
                        let title = btn.props["label"]?.stringValue ?? btn.props["text"]?.stringValue ?? TspIosNodeView.plainText(of: btn)
                        let act = btn.props["actions"]?["click"]?.stringValue ?? btn.props["act"]?.stringValue
                        let isPrimary = btn.props["variant"]?.stringValue == "primary"
                        if !title.isEmpty {
                            Button {
                                if let act {
                                    session.sendAction(surfaceId: surfaceID, nodeId: btn.id, rawAction: act)
                                }
                            } label: {
                                Text(title)
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(isPrimary ? TspIosPalette.link : TspIosPalette.footerFg)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(isPrimary ? TspIosPalette.link.opacity(0.14) : TspIosPalette.pillBg)
                                    .clipShape(RoundedRectangle(cornerRadius: 5))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 5)
                                            .stroke(isPrimary ? TspIosPalette.link.opacity(0.4) : TspIosPalette.border, lineWidth: 1)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                if hasSummary {
                    Text(summary)
                        .font(.system(size: 12.5))
                        .foregroundStyle(TspIosPalette.muted)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
        }
        .padding(.vertical, 4)
    }
}

struct TspIosFleetSentView: View {
    let node: TspNode
    let document: TspDocument

    var body: some View {
        let children = node.children.compactMap { document.node($0) }.filter { !$0.isHidden }
        let toNode = children.first { $0.role == "omp.fleet.sent.to" }
        let msgNode = children.first { $0.id != toNode?.id }
        let toText = toNode.map { TspIosNodeView.plainText(of: $0).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
        let msgText = msgNode.map { TspIosNodeView.plainText(of: $0).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            if !toText.isEmpty {
                Text(toText)
                    .font(.system(size: 12.5))
                    .foregroundStyle(TspIosPalette.dim)
            }
            if !msgText.isEmpty {
                Text(msgText)
                    .font(.system(size: 12.5))
                    .foregroundStyle(TspIosPalette.muted)
            }
        }
        .padding(.vertical, 2)
    }
}

struct TspIosCompactionView: View {
    let node: TspNode
    let document: TspDocument

    static func strippedDecorativeSymbols(_ raw: String) -> String {
        let filteredScalars = raw.unicodeScalars.filter { scalar in
            let v = scalar.value
            if v >= 0xE000 && v <= 0xF8FF { return false }
            if v >= 0xF0000 && v <= 0xFFFFD { return false }
            if v >= 0x100000 && v <= 0x10FFFD { return false }
            if v == 0xFE0E || v == 0xFE0F { return false }
            if v >= 0x2720 && v <= 0x274F { return false }
            if v == 0x2299 || v == 0x25C6 || v == 0x25C7 || v == 0x273B || v == 0x273D { return false }
            return true
        }
        let str = String(String.UnicodeScalarView(filteredScalars)).replacingOccurrences(of: "·", with: " · ")
        return str.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    static func isCompactionNode(_ node: TspNode, in doc: TspDocument) -> Bool {
        if let role = node.role {
            if role == "omp.compaction"
                || role.hasPrefix("omp.compaction.")
                || role.contains("snapcompact")
                || role == "omp.handoff"
                || role == "omp.branch"
                || role == "omp.task.context" {
                return true
            }
        }
        return false
    }

    var body: some View {
        let raw: String = {
            if let spans = node.props["head"]?.arrayValue, !spans.isEmpty {
                return spans.compactMap { $0["t"]?.stringValue }.joined()
            }
            if let head = node.props["head"]?.stringValue, !head.isEmpty { return head }
            if let text = node.props["text"]?.textValue, !text.isEmpty { return text }
            return node.children.compactMap { document.node($0) }.map(TspIosNodeView.plainText).joined(separator: " ")
        }()
        let cleaned = Self.strippedDecorativeSymbols(raw)
        if !cleaned.isEmpty {
            HStack(spacing: 8) {
                Rectangle().fill(TspIosPalette.borderMuted).frame(height: 1)
                Text(cleaned)
                    .font(TspIosPalette.bodyFont(size: 11.5))
                    .foregroundStyle(TspIosPalette.dim)
                    .lineLimit(1)
                    .fixedSize()
                Rectangle().fill(TspIosPalette.borderMuted).frame(height: 1)
            }
            .padding(.vertical, 6)
        }
    }
}

struct TspIosErrorCardView: View {
    let node: TspNode
    let document: TspDocument
    let surfaceID: String
    let session: TspSession
    let isBusy: Bool
    let widgetState: TspIosWidgetState?

    var body: some View {
        let children = node.children.compactMap { document.node($0) }.filter {
            TspIosNodeView.hasVisibleContent($0, in: document, inDock: false)
        }
        VStack(alignment: .leading, spacing: 8) {
            ForEach(children, id: \.id) { child in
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
        .padding(11)
        .background(TspIosPalette.errorBg)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(TspIosPalette.error.opacity(0.45), lineWidth: 1)
        )
    }
}

struct TspIosSecretPasteView: View {
    let node: TspNode
    let document: TspDocument

    var body: some View {
        let children = node.children.compactMap { document.node($0) }
        var out = Text("")
        for (idx, child) in children.enumerated() {
            guard let spans = child.props["spans"]?.arrayValue else { continue }
            if idx > 0 {
                out = out + Text("…").font(TspIosPalette.monoFont(size: 13)).foregroundStyle(TspIosPalette.muted)
            }
            let baseColor = child.role == "omp.secret-paste.censor" ? TspIosPalette.muted : TspIosPalette.fg
            out = out + TspIosPalette.styledSpansText(spans, baseSize: 13, baseColor: baseColor)
        }
        return out
    }
}

struct TspIosUsageOverlayView: View {
    let node: TspNode
    let document: TspDocument
    let surfaceID: String
    let session: TspSession
    let isBusy: Bool
    let widgetState: TspIosWidgetState?

    var body: some View {
        let topChildren = node.children.compactMap { document.node($0) }.filter {
            TspIosNodeView.hasVisibleContent($0, in: document, inDock: false)
        }
        let items: [TspNode] = (topChildren.count == 1 && topChildren[0].kind == "col")
            ? topChildren[0].children.compactMap { document.node($0) }.filter { TspIosNodeView.hasVisibleContent($0, in: document, inDock: false) }
            : topChildren

        VStack(alignment: .leading, spacing: 12) {
            ForEach(items, id: \.id) { item in
                if item.role == "omp.usage.body" {
                    ScrollView(.vertical) {
                        VStack(alignment: .leading, spacing: 14) {
                            ForEach(item.children.compactMap { document.node($0) }.filter { TspIosNodeView.hasVisibleContent($0, in: document, inDock: false) }, id: \.id) { child in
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
                    .frame(maxHeight: 420)
                } else {
                    TspIosNodeView(
                        nodeID: item.id,
                        subtreeVersion: item.subtreeVersion,
                        document: document,
                        surfaceID: surfaceID,
                        session: session,
                        isBusy: isBusy,
                        widgetState: widgetState
                    )
                }
            }
        }
        .padding(14)
        .background(TspIosPalette.overlayBg)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(TspIosPalette.borderAccent, lineWidth: 1)
        )
    }
}

struct TspIosMeterBarView: View {
    let node: TspNode

    var body: some View {
        let value = max(0, min(1, node.props["value"]?.numberValue ?? 0))
        let style = node.props["style"]?.stringValue
        let label = node.props["label"]?.textValue ?? ""
        let total = node.props["total"]?.textValue

        if style == "ring" {
            HStack(spacing: 6) {
                TspIosProgressRingView(
                    fraction: CGFloat(value),
                    diameter: 14,
                    color: value < 0.2 ? TspIosPalette.warning : TspIosPalette.muted
                )
                if !label.isEmpty {
                    Text(label)
                        .font(TspIosPalette.digitFont(size: 12))
                        .foregroundStyle(TspIosPalette.muted)
                }
            }
        } else if style == "wave" {
            let tint = node.props["tone"]?.stringValue == "error" ? TspIosPalette.error : TspIosPalette.accent
            HStack(spacing: 2.5) {
                ForEach(0..<5, id: \.self) { idx in
                    let weight: CGFloat = [0.45, 0.85, 1.0, 0.75, 0.4][idx]
                    Capsule()
                        .fill(tint)
                        .frame(width: 2.5, height: max(4, 16 * CGFloat(value) * weight))
                }
            }
            .frame(height: 18)
        } else {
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
                        .font(TspIosPalette.digitFont(size: 12))
                        .foregroundStyle(fill)
                        .lineLimit(1)
                }
            }
        }
    }
}

// MARK: - Composer Attachment & Editable Paste Chips (`omp.composer.chip`)

struct TspIosComposerChipView: View {
    let node: TspNode
    let subtreeVersion: UInt64
    let blobVersion: UInt64
    let document: TspDocument
    let surfaceID: String
    let session: TspSession
    let isBusy: Bool
    let widgetState: TspIosWidgetState?

    @State private var showLightbox = false

    private var visibleChildren: [TspNode] {
        node.children.compactMap { document.node($0) }.filter { !$0.isHidden }
    }

    private var isPasteChip: Bool {
        node.props["kind"]?.stringValue == "paste" || node.props["expansion"]?.stringValue != nil
    }

    var body: some View {
        let _ = (subtreeVersion, blobVersion)
        if isPasteChip {
            pasteChipView
        } else if let imageNode = visibleChildren.first(where: { $0.kind == "image" }) {
            imageChipView(imageNode: imageNode)
        } else {
            TspIosNodeView(
                nodeID: node.id,
                subtreeVersion: node.subtreeVersion,
                document: document,
                surfaceID: surfaceID,
                session: session,
                isBusy: isBusy,
                widgetState: widgetState
            )
        }
    }

    private var pasteChipView: some View {
        let tone = node.props["tone"]?.stringValue
        let headTitle: String = {
            if let spans = node.props["head"]?.arrayValue, !spans.isEmpty {
                return spans.compactMap { $0["t"]?.stringValue }.joined()
            }
            let s = node.props["head"]?.stringValue ?? "Paste"
            return s.isEmpty ? "Paste" : s
        }()
        let bodyChildren = visibleChildren.filter {
            TspIosNodeView.hasVisibleContent($0, in: document, inDock: true)
        }
        let metaText = node.props["meta"]?.textValue

        let card = VStack(alignment: .leading, spacing: 4) {
            if let headSpans = node.props["head"]?.arrayValue, !headSpans.isEmpty {
                TspIosPalette.styledSpansText(headSpans, baseSize: 12, baseColor: TspIosPalette.fg, defaultWeight: .semibold)
                    .lineLimit(1)
            } else {
                Text(headTitle)
                    .font(TspIosPalette.bodyFont(size: 12, weight: .semibold))
                    .foregroundStyle(TspIosPalette.fg)
                    .lineLimit(1)
            }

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

            if bodyChildren.isEmpty, let metaText, !metaText.isEmpty {
                Text(metaText)
                    .font(TspIosPalette.bodyFont(size: 11))
                    .foregroundStyle(TspIosPalette.muted)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(TspIosPalette.cardBackground(forTone: tone))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(TspIosPalette.cardBorder(forTone: tone), lineWidth: 1)
        )

        return Group {
            if let expansion = node.props["expansion"]?.stringValue {
                Button {
                    widgetState?.pasteEditorRequest = TspIosWidgetState.PasteEditorRequest(
                        id: "\(surfaceID):\(node.id):\(node.version)",
                        nodeID: node.id,
                        surfaceID: surfaceID,
                        title: headTitle,
                        text: expansion
                    )
                } label: {
                    card.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else if let clickAction = node.props["actions"]?["click"]?.stringValue, !clickAction.isEmpty {
                Button {
                    session.sendAction(surfaceId: surfaceID, nodeId: node.id, rawAction: clickAction)
                } label: {
                    card.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else {
                card
            }
        }
    }

    private func resolvedImage(for imageNode: TspNode) -> UIImage? {
        if let blobID = imageNode.props["blob"]?.stringValue ?? imageNode.props["src"]?.stringValue,
           !blobID.isEmpty,
           let data = session.blobData(for: blobID.lowercased()) ?? session.blobData(for: blobID),
           let image = UIImage(data: data) {
            return image
        }
        return nil
    }

    @ViewBuilder
    private func imageChipView(imageNode: TspNode) -> some View {
        let uiImage = resolvedImage(for: imageNode)
        let textChildren = visibleChildren.filter { $0.kind != "image" }

        HStack(spacing: 10) {
            Group {
                if let uiImage {
                    Image(uiImage: uiImage)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 56, height: 56)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .onTapGesture { showLightbox = true }
                        .fullScreenCover(isPresented: $showLightbox) {
                            TspIosImageLightbox(image: uiImage)
                        }
                } else {
                    ZStack {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(TspIosPalette.pillBg)
                        Image(systemName: "photo")
                            .font(.system(size: 16))
                            .foregroundStyle(TspIosPalette.dim)
                    }
                    .frame(width: 56, height: 56)
                }
            }

            VStack(alignment: .leading, spacing: 2) {
                if let headSpans = node.props["head"]?.arrayValue, !headSpans.isEmpty {
                    TspIosPalette.styledSpansText(headSpans, baseSize: 12.5, baseColor: TspIosPalette.accent)
                        .lineLimit(1)
                } else if let head = node.props["head"]?.stringValue, !head.isEmpty {
                    Text(head)
                        .font(TspIosPalette.bodyFont(size: 12.5, weight: .medium))
                        .foregroundStyle(TspIosPalette.accent)
                        .lineLimit(1)
                }
                ForEach(textChildren, id: \.id) { tc in
                    let dims = TspIosNodeView.plainText(of: tc)
                    if !dims.isEmpty {
                        Text(dims)
                            .font(TspIosPalette.bodyFont(size: 11.5))
                            .foregroundStyle(TspIosPalette.muted)
                            .lineLimit(1)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(6)
        .frame(maxWidth: 200)
        .background(TspIosPalette.cardBg)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(TspIosPalette.border, lineWidth: 1)
        )
    }
}

/// Editable monospace text sheet for `omp.composer.chip` (`kind: "paste"` / `expansion`).
struct TspIosPasteEditorSheetView: View {
    let request: TspIosWidgetState.PasteEditorRequest
    let onSave: (String) -> Void
    let onCancel: () -> Void

    @State private var draft: String

    init(
        request: TspIosWidgetState.PasteEditorRequest,
        onSave: @escaping (String) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.request = request
        self.onSave = onSave
        self.onCancel = onCancel
        self._draft = State(initialValue: request.text)
    }

    var body: some View {
        let lineCount = draft.isEmpty ? 0 : draft.split(separator: "\n", omittingEmptySubsequences: false).count
        NavigationStack {
            VStack(spacing: 0) {
                HStack {
                    Text("\(lineCount) \(lineCount == 1 ? "line" : "lines") · \(draft.count) chars")
                        .font(TspIosPalette.monoFont(size: 11.5))
                        .foregroundStyle(TspIosPalette.muted)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(TspIosPalette.cardBg)
                Divider().overlay(TspIosPalette.borderMuted)
                TextEditor(text: $draft)
                    .font(TspIosPalette.monoFont(size: 13))
                    .foregroundStyle(TspIosPalette.fg)
                    .scrollContentBackground(.hidden)
                    .background(TspIosPalette.canvasBg)
                    .padding(8)
            }
            .background(TspIosPalette.canvasBg)
            .navigationTitle(request.title.isEmpty ? "Pasted Text" : request.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { onCancel() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Save") {
                        onSave(draft)
                    }
                    .fontWeight(.semibold)
                }
            }
        }
    }
}
