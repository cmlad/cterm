import Observation
import SwiftUI
import UIKit

/// Persistent local UI state for markdown directives (`:::details`, `:::tabs`), `json` folds,
/// `checklist` phase folds, and `omp.thinking` step folds that survives streaming re-renders.
@MainActor
@Observable
final class TspIosWidgetState {
    var openDetails: Set<String> = []
    var selectedTabs: [String: Int] = [:]
    var jsonFolds: [String: [String: Bool]] = [:]
    var phaseFolds: [String: Bool] = [:]
    var thinkingStepOpen: [String: Bool] = [:]
    struct PasteEditorRequest: Identifiable, Equatable {
        let id: String
        let nodeID: String
        let surfaceID: String
        let title: String
        let text: String
    }

    var expandedMarkText: String?
    var selectableTextSheet: String?
    var pasteEditorRequest: PasteEditorRequest?
    var copiedFeedbackText: String?

    private var copiedTask: Task<Void, Never>?

    func flashCopied(_ label: String) {
        copiedFeedbackText = label
        copiedTask?.cancel()
        copiedTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled else { return }
            self?.copiedFeedbackText = nil
        }
    }
}

/// Full macOS-parity Markdown renderer on iOS backed by the shared `TspTextFormatter` block & inline
/// parser: headings, GFM tables, callouts (`:::note`..`:::insight`, `> [!NOTE]`), directives
/// (`:::details`, `:::tabs`, `:::columns`, `:::cards`, `:::steps`, `:::stats`, `:::tree`),
/// blockquotes, fenced code/diff/SVG/Mermaid, footnotes, lists, location chips, and fleet chips.
struct TspIosMarkdownView: View {
    let text: String
    var marks: [TspValue] = []
    var links: [TspValue] = []
    var cwd: String? = nil
    var nodeID: String = ""
    var surfaceID: String = ""
    var session: TspSession? = nil
    var thinking: Bool = false
    var widgetState: TspIosWidgetState? = nil

    var body: some View {
        let prepared = TspTextFormatter.placingMarks(marks, in: text)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let linkSchemes = Set(
            links.compactMap { $0.stringValue?.lowercased() }.filter { !$0.isEmpty }
        )
        let context = TspTextFormatter.MarkdownContext(
            marks: marks,
            cwd: cwd,
            nodeId: nodeID,
            surfaceId: surfaceID.isEmpty ? nil : surfaceID,
            linkSchemes: linkSchemes
        )
        TspIosMarkdownContentView(
            text: prepared,
            context: context,
            session: session,
            thinking: thinking,
            widgetState: widgetState
        )
    }
}

struct TspIosMarkdownContentView: View {
    let text: String
    let context: TspTextFormatter.MarkdownContext
    let session: TspSession?
    let thinking: Bool
    let widgetState: TspIosWidgetState?

    var body: some View {
        let blocks = TspIosMarkdownCache.parsedBlocks(for: text, context: context)
        if blocks.isEmpty {
            EmptyView()
        } else {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(blocks.enumerated()), id: \.offset) { idx, block in
                    let topGap = idx == 0 ? 0 : Self.spacingBefore(block, after: blocks[idx - 1])
                    blockView(block)
                        .padding(.top, topGap)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private static func isBoxed(_ block: TspTextFormatter.MarkdownBlock) -> Bool {
        switch block {
        case .blockquote, .callout, .directive, .footnotes: return true
        default: return false
        }
    }

    private static func startsWithHeadingLevel(_ block: TspTextFormatter.MarkdownBlock) -> Int? {
        guard case let .prose(prose, _) = block else { return nil }
        let first = prose.split(separator: "\n", omittingEmptySubsequences: true).first
        return first.flatMap { TspTextFormatter.parseHeadingLine(String($0).trimmingCharacters(in: .whitespaces))?.level }
    }

    private static func endsWithHeadingLevel(_ block: TspTextFormatter.MarkdownBlock) -> Int? {
        guard case let .prose(prose, _) = block else { return nil }
        let last = prose.split(separator: "\n", omittingEmptySubsequences: true).last
        return last.flatMap { TspTextFormatter.parseHeadingLine(String($0).trimmingCharacters(in: .whitespaces))?.level }
    }

    private static func spacingBefore(
        _ block: TspTextFormatter.MarkdownBlock,
        after previous: TspTextFormatter.MarkdownBlock
    ) -> CGFloat {
        if let level = startsWithHeadingLevel(block) {
            return TspTextFormatter.headingSpacing(level: level).before
        }
        if isBoxed(block) || isBoxed(previous) {
            return 10
        }
        if let level = endsWithHeadingLevel(previous) {
            return TspTextFormatter.headingSpacing(level: level).after + 2
        }
        if case .prose = block, case .prose = previous {
            return 10
        }
        return 8
    }

    @ViewBuilder
    private func blockView(_ block: TspTextFormatter.MarkdownBlock) -> some View {
        switch block {
        case let .prose(prose, list):
            let attr = TspIosMarkdownCache.proseAttributedString(
                prose: prose,
                list: list,
                thinking: thinking,
                context: context,
                restyleForThinking: Self.restyledForThinking
            )
            TspIosAttributedText(
                attributedString: attr,
                onLinkTap: handleLink
            )
            .contextMenu {
                Button {
                    UIPasteboard.general.string = TspTextFormatter.removingJoiners(attr.string)
                    widgetState?.flashCopied("Copied")
                } label: {
                    Label("Copy Text", systemImage: "doc.on.doc")
                }
                Button {
                    widgetState?.selectableTextSheet = TspTextFormatter.removingJoiners(attr.string)
                } label: {
                    Label("Select Text", systemImage: "text.cursor")
                }
            }

        case let .blockquote(quoteText, indent):
            blockquoteView(quoteText)
                .padding(.leading, indent)

        case let .callout(kind, title, body, indent):
            calloutView(kind: kind, title: title, body: body)
                .padding(.leading, indent)

        case let .directive(directive, indent):
            directiveView(directive)
                .padding(.leading, indent)

        case let .footnotes(items, indent):
            footnotesView(items)
                .padding(.leading, indent)

        case let .code(lang, rawCode, indent):
            codeFenceView(lang: lang, rawCode: rawCode)
                .padding(.leading, indent)

        case let .table(headers, alignments, rows, indent):
            markdownTableView(headers: headers, alignments: alignments, rows: rows)
                .padding(.leading, indent)

        case .rule:
            Divider()
                .overlay(TspIosPalette.border)
                .padding(.vertical, 4)
        }
    }

    private func blockquoteView(_ quoteText: String) -> some View {
        markdownBox(background: TspIosPalette.quoteBg, rail: TspIosPalette.quoteBar) {
            TspIosMarkdownContentView(
                text: quoteText.trimmingCharacters(in: .whitespacesAndNewlines),
                context: context,
                session: session,
                thinking: thinking,
                widgetState: widgetState
            )
            .padding(.leading, 11)
            .padding(.trailing, 10)
            .padding(.vertical, 8)
        }
    }

    private static func calloutStyle(_ kind: String) -> (title: String, symbol: String, color: Color, uiColor: UIColor) {
        switch kind {
        case "tip":
            return ("Tip", "lightbulb", TspIosPalette.success, TspPalette.success)
        case "important":
            return ("Important", "exclamationmark.bubble", TspIosPalette.warning, TspPalette.warning)
        case "warning":
            return ("Warning", "exclamationmark.triangle", TspIosPalette.error, TspPalette.error)
        case "caution":
            let ui = TspPalette.srgb(0.82, 0.28, 0.32, 1)
            return ("Caution", "exclamationmark.octagon", Color(uiColor: ui), ui)
        case "insight":
            let ui = UIColor(red: 0.33, green: 0.78, blue: 0.74, alpha: 1)
            return ("Insight", "star", Color(uiColor: ui), ui)
        default:
            return ("Note", "info.circle", TspIosPalette.info, TspPalette.info)
        }
    }

    private func calloutView(kind: String, title: String, body: String) -> some View {
        let style = Self.calloutStyle(kind)
        let trimmedBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
        let titleAttr = TspTextFormatter.withMarkdownContext(context) {
            TspTextFormatter.inlineMarkdown(
                title.isEmpty ? style.title : title,
                sans: true,
                size: 13,
                weight: .medium,
                color: style.uiColor
            )
        }

        return markdownBox(background: style.color.opacity(0.08), rail: style.color.opacity(0.75)) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .center, spacing: 6) {
                    Image(systemName: style.symbol)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(style.color)
                    TspIosAttributedText(attributedString: titleAttr, onLinkTap: handleLink)
                }
                if !trimmedBody.isEmpty {
                    TspIosMarkdownContentView(
                        text: trimmedBody,
                        context: context,
                        session: session,
                        thinking: thinking,
                        widgetState: widgetState
                    )
                }
            }
            .padding(.leading, 12)
            .padding(.trailing, 12)
            .padding(.vertical, 9)
        }
    }

    private func markdownBox<Content: View>(
        background: Color,
        rail: Color,
        @ViewBuilder content: () -> Content
    ) -> some View {
        let railWidth: CGFloat = 2.5
        return content()
            .padding(.leading, railWidth)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(background)
            // The decorative rail follows the content height instead of accepting the parent's height.
            .overlay(alignment: .leading) {
                RoundedRectangle(cornerRadius: 1)
                    .fill(rail)
                    .frame(width: railWidth)
                    .allowsHitTesting(false)
            }
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
    }

    @ViewBuilder
    private func directiveView(_ directive: TspTextFormatter.MarkdownDirectiveBlock) -> some View {
        switch directive {
        case let .details(summary, body):
            TspIosMarkdownDetailsView(
                key: "\(context.nodeId)\u{1}details\u{1}\(summary)",
                summary: summary.isEmpty ? "Details" : summary,
                bodyMarkdown: body.trimmingCharacters(in: .whitespacesAndNewlines),
                context: context,
                session: session,
                thinking: thinking,
                widgetState: widgetState,
                onLinkTap: handleLink
            )

        case let .panes(.tab, panes):
            TspIosMarkdownTabsView(
                key: "\(context.nodeId)\u{1}tabs\u{1}\(panes.first?.title ?? "")",
                panes: panes,
                context: context,
                session: session,
                thinking: thinking,
                widgetState: widgetState,
                onLinkTap: handleLink
            )

        case let .panes(.column, panes):
            // On mobile widths, stack columns cleanly with spacing; side-by-side on wide screens.
            ViewThatFits(in: .horizontal) {
                if panes.count <= 2 {
                    HStack(alignment: .top, spacing: 12) {
                        ForEach(Array(panes.enumerated()), id: \.offset) { _, pane in
                            markdownPaneView(pane, card: false)
                                .frame(minWidth: 160, maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(Array(panes.enumerated()), id: \.offset) { _, pane in
                        markdownPaneView(pane, card: false)
                    }
                }
            }

        case let .panes(.card, panes):
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(panes.enumerated()), id: \.offset) { _, pane in
                    markdownPaneView(pane, card: true)
                }
            }

        case let .steps(parts):
            stepsView(parts)

        case let .stats(before, tiles, after):
            VStack(alignment: .leading, spacing: 8) {
                if !before.isEmpty {
                    TspIosMarkdownContentView(text: before, context: context, session: session, thinking: thinking, widgetState: widgetState)
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 8)], alignment: .leading, spacing: 8) {
                    ForEach(Array(tiles.enumerated()), id: \.offset) { _, tile in
                        statTileView(tile)
                    }
                }
                if !after.isEmpty {
                    TspIosMarkdownContentView(text: after, context: context, session: session, thinking: thinking, widgetState: widgetState)
                }
            }

        case let .tree(before, nodes, after):
            VStack(alignment: .leading, spacing: 8) {
                if !before.isEmpty {
                    TspIosMarkdownContentView(text: before, context: context, session: session, thinking: thinking, widgetState: widgetState)
                }
                treeView(nodes)
                if !after.isEmpty {
                    TspIosMarkdownContentView(text: after, context: context, session: session, thinking: thinking, widgetState: widgetState)
                }
            }
        }
    }

    private func markdownPaneView(_ pane: TspTextFormatter.MarkdownPane, card: Bool) -> some View {
        let bodyText = pane.body.trimmingCharacters(in: .whitespacesAndNewlines)
        let content = VStack(alignment: .leading, spacing: 6) {
            if !pane.title.isEmpty {
                let titleAttr = TspTextFormatter.withMarkdownContext(context) {
                    TspTextFormatter.inlineMarkdown(pane.title, sans: true, size: 13.5, weight: .semibold, color: TspPalette.fg)
                }
                TspIosAttributedText(attributedString: titleAttr, onLinkTap: handleLink)
            }
            if !bodyText.isEmpty {
                TspIosMarkdownContentView(
                    text: bodyText,
                    context: context,
                    session: session,
                    thinking: thinking,
                    widgetState: widgetState
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)

        return Group {
            if card {
                content
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(Color.white.opacity(0.03))
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(TspIosPalette.border, lineWidth: 1)
                    )
            } else {
                content
            }
        }
    }

    private func stepsView(_ parts: [TspTextFormatter.MarkdownStepsPart]) -> some View {
        var numbered: [(index: Int, part: TspTextFormatter.MarkdownStepsPart, stepBase: Int)] = []
        var counter = 0
        for (i, part) in parts.enumerated() {
            numbered.append((i, part, counter))
            if case let .steps(steps) = part {
                counter += steps.count
            }
        }
        return VStack(alignment: .leading, spacing: 7) {
            ForEach(numbered, id: \.index) { entry in
                switch entry.part {
                case let .markdown(text):
                    TspIosMarkdownContentView(text: text, context: context, session: session, thinking: thinking, widgetState: widgetState)
                case let .steps(steps):
                    ForEach(Array(steps.enumerated()), id: \.offset) { offset, step in
                        stepRowView(step, number: entry.stepBase + offset + 1)
                    }
                }
            }
        }
    }

    private func stepRowView(_ step: TspTextFormatter.MarkdownStep, number: Int) -> some View {
        let (tone, glyph): (Color, String) = switch step.status {
        case .done: (TspIosPalette.success, "✓")
        case .failed: (TspIosPalette.error, "✗")
        case .pending: (TspIosPalette.dim, "\(number)")
        }
        return HStack(alignment: .top, spacing: 10) {
            Text(glyph)
                .font(TspIosPalette.bodyFont(size: glyph.count > 1 ? 9.5 : 10.5, weight: .semibold))
                .foregroundStyle(tone)
                .frame(width: 19, height: 19)
                .background(tone.opacity(step.status == .pending ? 0.05 : 0.15))
                .clipShape(Circle())
                .overlay(Circle().stroke(tone.opacity(0.6), lineWidth: 1))
                .padding(.top, 1)
            TspIosMarkdownContentView(
                text: step.text,
                context: context,
                session: session,
                thinking: thinking,
                widgetState: widgetState
            )
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func statTileView(_ tile: TspTextFormatter.MarkdownTile) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                if let from = tile.from {
                    Text(from)
                        .font(TspIosPalette.bodyFont(size: 13))
                        .foregroundStyle(TspIosPalette.muted)
                    Text("→")
                        .font(TspIosPalette.bodyFont(size: 13))
                        .foregroundStyle(TspIosPalette.dim)
                }
                Text(tile.value ?? "–")
                    .font(TspIosPalette.digitFont(size: 18, weight: .semibold))
                    .foregroundStyle(TspIosPalette.fg)
                if let delta = tile.delta {
                    Text("\(delta > 0 ? "+" : "−")\(abs(delta))%")
                        .font(TspIosPalette.digitFont(size: 11.5, weight: .medium))
                        .foregroundStyle(delta > 0 ? TspIosPalette.success : TspIosPalette.error)
                }
            }
            if let label = tile.label {
                let lblAttr = TspTextFormatter.withMarkdownContext(context) {
                    TspTextFormatter.inlineMarkdown(label, sans: true, size: 11.5, weight: .regular, color: TspPalette.muted)
                }
                TspIosAttributedText(attributedString: lblAttr, onLinkTap: handleLink)
            }
            if !tile.body.isEmpty {
                TspIosMarkdownContentView(text: tile.body, context: context, session: session, thinking: thinking, widgetState: widgetState)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Color.white.opacity(0.03))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(TspIosPalette.borderMuted, lineWidth: 1)
        )
    }

    private struct FlatTreeRow: Identifiable {
        let id: Int
        let depth: Int
        let isDirectory: Bool
        let label: String
    }

    private static func flattenTree(_ nodes: [TspTextFormatter.MarkdownTreeNode], depth: Int = 0, nextID: inout Int) -> [FlatTreeRow] {
        var out: [FlatTreeRow] = []
        for node in nodes {
            let id = nextID
            nextID += 1
            out.append(FlatTreeRow(id: id, depth: depth, isDirectory: node.isDirectory, label: node.label))
            out.append(contentsOf: flattenTree(node.children, depth: depth + 1, nextID: &nextID))
        }
        return out
    }

    private func treeView(_ nodes: [TspTextFormatter.MarkdownTreeNode]) -> some View {
        var nextID = 0
        let rows = Self.flattenTree(nodes, nextID: &nextID)
        return VStack(alignment: .leading, spacing: 4) {
            ForEach(rows) { row in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: row.isDirectory ? "folder" : "doc")
                        .font(.system(size: 11.5))
                        .foregroundStyle(row.isDirectory ? TspIosPalette.path : TspIosPalette.dim)
                        .frame(width: 14)
                    let attr = TspTextFormatter.withMarkdownContext(context) {
                        TspTextFormatter.inlineMarkdown(
                            row.label,
                            sans: true,
                            size: 12.5,
                            weight: .regular,
                            color: row.isDirectory ? TspPalette.fg : TspPalette.footerFg
                        )
                    }
                    TspIosAttributedText(attributedString: attr, onLinkTap: handleLink)
                }
                .padding(.leading, CGFloat(row.depth) * 16)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func footnotesView(_ items: [(label: String, text: String)]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider().overlay(TspIosPalette.borderMuted)
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                HStack(alignment: .top, spacing: 8) {
                    Text(item.label)
                        .font(TspIosPalette.digitFont(size: 11, weight: .medium))
                        .foregroundStyle(TspIosPalette.muted)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.white.opacity(0.08))
                        .clipShape(Capsule())
                    let attr = TspTextFormatter.withMarkdownContext(context) {
                        TspTextFormatter.inlineMarkdown(item.text, sans: true, size: 12.5, weight: .regular, color: TspPalette.muted)
                    }
                    TspIosAttributedText(attributedString: attr, onLinkTap: handleLink)
                }
            }
        }
        .padding(.top, 4)
    }

    @ViewBuilder
    private func codeFenceView(lang: String?, rawCode: String) -> some View {
        let codeText = TspTextFormatter.restoringMarkPlaceholders(rawCode)
        let info = lang?.split(separator: " ") ?? []
        let diffFiles: [TspTextFormatter.MarkdownDiffFile] = ["diff", "patch"].contains(info.first?.lowercased() ?? "")
            ? TspTextFormatter.markdownDiffFiles(path: info.count > 1 ? String(info[1]) : nil, text: codeText)
            : []

        if !diffFiles.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(diffFiles.enumerated()), id: \.offset) { _, file in
                    TspIosDiffView(diffText: file.text, path: file.path)
                }
            }
        } else if TspIosSvgHelper.isSvg(lang: lang, text: codeText) {
            TspIosDiagramView(kind: .svg, source: codeText, fallbackLang: lang)
        } else if TspIosSvgHelper.isMermaid(lang: lang, text: codeText) {
            TspIosDiagramView(kind: .mermaid, source: codeText, fallbackLang: lang)
        } else {
            TspIosStaticCodeBlockView(code: codeText, lang: lang)
        }
    }

    private func markdownTableView(
        headers: [String],
        alignments: [NSTextAlignment],
        rows: [[String]]
    ) -> some View {
        let colCount = max(headers.count, rows.map(\.count).max() ?? 0)
        return ScrollView(.horizontal, showsIndicators: true) {
            Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                if !headers.isEmpty {
                    GridRow {
                        ForEach(0..<colCount, id: \.self) { col in
                            let raw = col < headers.count ? headers[col] : ""
                            let align = col < alignments.count ? alignments[col] : .left
                            let attr = TspTextFormatter.withMarkdownContext(context) {
                                TspTextFormatter.inlineMarkdown(raw, sans: true, size: 12.5, weight: .semibold, color: TspPalette.muted)
                            }
                            TspIosAttributedText(attributedString: attr, alignment: align, onLinkTap: handleLink)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .frame(maxWidth: .infinity, alignment: Self.swiftUIAlignment(align))
                                .gridColumnAlignment(Self.horizontalAlignment(align))
                        }
                    }
                    .background(TspIosPalette.tableHeaderBg)
                }

                ForEach(Array(rows.enumerated()), id: \.offset) { rowIdx, row in
                    Divider()
                        .overlay(TspIosPalette.borderMuted)
                        .gridCellUnsizedAxes(.horizontal)
                    GridRow {
                        ForEach(0..<colCount, id: \.self) { col in
                            let raw = col < row.count ? row[col] : ""
                            let align = col < alignments.count ? alignments[col] : .left
                            let attr = TspTextFormatter.withMarkdownContext(context) {
                                TspTextFormatter.inlineMarkdown(raw, sans: true, size: 13, weight: .regular, color: TspPalette.fg)
                            }
                            TspIosAttributedText(attributedString: attr, alignment: align, onLinkTap: handleLink)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .frame(maxWidth: .infinity, alignment: Self.swiftUIAlignment(align))
                        }
                    }
                    .background(rowIdx % 2 == 1 ? Color.white.opacity(0.015) : Color.clear)
                }
            }
        }
        .background(TspIosPalette.cardBg)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(TspIosPalette.borderMuted, lineWidth: 1)
        )
    }

    private static func swiftUIAlignment(_ align: NSTextAlignment) -> Alignment {
        switch align {
        case .right: return .trailing
        case .center: return .center
        default: return .leading
        }
    }

    private static func horizontalAlignment(_ align: NSTextAlignment) -> HorizontalAlignment {
        switch align {
        case .right: return .trailing
        case .center: return .center
        default: return .leading
        }
    }

    private static func restyledForThinking(_ source: NSAttributedString) -> NSAttributedString {
        let out = NSMutableAttributedString(attributedString: source)
        let full = NSRange(location: 0, length: out.length)
        out.enumerateAttribute(.font, in: full) { value, range, _ in
            if let font = value as? UIFont, TspPalette.isFixedPitch(font) { return }
            out.addAttribute(.obliqueness, value: 0.12, range: range)
        }
        out.enumerateAttribute(.foregroundColor, in: full) { value, range, _ in
            if let color = value as? UIColor, color == TspPalette.fg {
                out.addAttribute(.foregroundColor, value: TspPalette.muted, range: range)
            }
        }
        return out
    }

    private func handleLink(_ url: URL, tooltip: String?) -> Bool {
        if url.scheme == "cterm-md" {
            let query = (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [])
                .reduce(into: [String: String]()) { $0[$1.name] = $1.value ?? "" }
            let surfaceId = query["surface"].flatMap { $0.isEmpty ? nil : $0 } ?? context.surfaceId ?? session?.activeSurface?.id
            switch url.host {
            case "fleet":
                if let id = query["id"], let nodeId = query["node"], let surfaceId, let session {
                    session.sendAction(surfaceId: surfaceId, nodeId: nodeId, rawAction: "fleet.thread=\(id)")
                }
            case "copy":
                if let text = tooltip, !text.isEmpty {
                    UIPasteboard.general.string = TspTextFormatter.removingJoiners(text)
                    widgetState?.flashCopied("Copied \(text)")
                }
            case "expand":
                if let markIdx = query["mark"].flatMap(Int.init),
                   markIdx >= 0, markIdx < context.marks.count,
                   let expansion = context.marks[markIdx]["expansion"]?.stringValue {
                    widgetState?.expandedMarkText = expansion
                }
            case "link":
                if let href = query["href"], !href.isEmpty,
                   let nodeId = query["node"], !nodeId.isEmpty,
                   let surfaceId, let session {
                    session.sendAction(surfaceId: surfaceId, nodeId: nodeId, rawAction: "link=\(href)")
                }
            default:
                break
            }
            return true
        }
        if url.isFileURL {
            let text = tooltip ?? url.path
            if !text.isEmpty {
                UIPasteboard.general.string = TspTextFormatter.removingJoiners(text)
                widgetState?.flashCopied("Copied \(text)")
            }
            return true
        }
        UIApplication.shared.open(url)
        return true
    }
}

// MARK: - Collapsible `:::details` and Interactive `:::tabs`

private struct TspIosMarkdownDetailsView: View {
    let key: String
    let summary: String
    let bodyMarkdown: String
    let context: TspTextFormatter.MarkdownContext
    let session: TspSession?
    let thinking: Bool
    let widgetState: TspIosWidgetState?
    let onLinkTap: (URL, String?) -> Bool

    @State private var localOpen = false

    private var isOpen: Bool {
        widgetState?.openDetails.contains(key) ?? localOpen
    }

    var body: some View {
        let summaryAttr = TspTextFormatter.withMarkdownContext(context) {
            TspTextFormatter.inlineMarkdown(summary, sans: true, size: 13.5, weight: .medium, color: TspPalette.fg)
        }
        VStack(alignment: .leading, spacing: 6) {
            Button {
                if let state = widgetState {
                    if state.openDetails.contains(key) {
                        state.openDetails.remove(key)
                    } else {
                        state.openDetails.insert(key)
                    }
                } else {
                    localOpen.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(TspIosPalette.muted)
                    TspIosAttributedText(attributedString: summaryAttr, selectable: false, onLinkTap: onLinkTap)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isOpen && !bodyMarkdown.isEmpty {
                TspIosMarkdownContentView(
                    text: bodyMarkdown,
                    context: context,
                    session: session,
                    thinking: thinking,
                    widgetState: widgetState
                )
                .padding(.leading, 16)
            }
        }
    }
}

private struct TspIosMarkdownTabsView: View {
    let key: String
    let panes: [TspTextFormatter.MarkdownPane]
    let context: TspTextFormatter.MarkdownContext
    let session: TspSession?
    let thinking: Bool
    let widgetState: TspIosWidgetState?
    let onLinkTap: (URL, String?) -> Bool

    @State private var localSelected = 0

    private var selected: Int {
        let raw = widgetState?.selectedTabs[key] ?? localSelected
        return max(0, min(panes.count - 1, raw))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(Array(panes.enumerated()), id: \.offset) { idx, pane in
                        let title = pane.title.isEmpty ? "Tab \(idx + 1)" : pane.title
                        let isSelected = idx == selected
                        Button {
                            if let state = widgetState {
                                state.selectedTabs[key] = idx
                            } else {
                                localSelected = idx
                            }
                        } label: {
                            Text(title)
                                .font(TspIosPalette.bodyFont(size: 12.5, weight: isSelected ? .semibold : .regular))
                                .foregroundStyle(isSelected ? TspIosPalette.fg : TspIosPalette.muted)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(isSelected ? TspIosPalette.selectedBg : TspIosPalette.pillBg)
                                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if panes.indices.contains(selected) {
                TspIosMarkdownContentView(
                    text: panes[selected].body,
                    context: context,
                    session: session,
                    thinking: thinking,
                    widgetState: widgetState
                )
            }
        }
    }
}

/// Static fenced code block view (used by markdown code fences and diagram fallbacks).
struct TspIosStaticCodeBlockView: View {
    let code: String
    let lang: String?
    var path: String? = nil

    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(path ?? lang ?? "code")
                    .font(TspIosPalette.monoFont(size: 11.5))
                    .foregroundStyle(TspIosPalette.muted)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Button {
                    UIPasteboard.general.string = code
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(TspIosPalette.bodyFont(size: 11.5, weight: .medium))
                        .foregroundStyle(copied ? TspIosPalette.success : TspIosPalette.muted)
                }
                .buttonStyle(.plain)
            }
            ScrollView(.horizontal, showsIndicators: true) {
                Text(TspIosPalette.highlightedCode(code, lang: lang, path: path, fontSize: 12))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(10)
        .background(TspIosPalette.codeBg)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(TspIosPalette.borderMuted, lineWidth: 1)
        )
    }
}

// MARK: - Bounded Markdown Parse & AttributedString Cache

@MainActor
enum TspIosMarkdownCache {
    private final class BlocksBox: NSObject {
        let blocks: [TspTextFormatter.MarkdownBlock]
        init(_ blocks: [TspTextFormatter.MarkdownBlock]) { self.blocks = blocks }
    }

    private final class AttrBox: NSObject {
        let attr: NSAttributedString
        let hasLinks: Bool
        init(_ attr: NSAttributedString) {
            self.attr = attr
            var found = false
            attr.enumerateAttribute(.link, in: NSRange(location: 0, length: attr.length), options: []) { val, _, stop in
                if val != nil {
                    found = true
                    stop.pointee = true
                }
            }
            self.hasLinks = found
        }
    }

    private static let blocksCache: NSCache<NSString, BlocksBox> = {
        let c = NSCache<NSString, BlocksBox>()
        c.countLimit = 384
        c.totalCostLimit = 8 * 1024 * 1024
        return c
    }()

    private static let proseCache: NSCache<NSString, AttrBox> = {
        let c = NSCache<NSString, AttrBox>()
        c.countLimit = 512
        c.totalCostLimit = 12 * 1024 * 1024
        return c
    }()

    static func parsedBlocks(
        for text: String,
        context: TspTextFormatter.MarkdownContext
    ) -> [TspTextFormatter.MarkdownBlock] {
        // Skip caching when marks or custom link schemes are attached (they carry per-node references).
        let cacheable = context.marks.isEmpty && context.linkSchemes.isEmpty && text.utf8.count <= 65_536
        let key: NSString? = cacheable ? "\(context.cwd ?? "")\u{1}\(text)" as NSString : nil
        if let key, let hit = blocksCache.object(forKey: key) {
            return hit.blocks
        }
        let parsed = TspTextFormatter.withMarkdownContext(context) {
            TspTextFormatter.parseMarkdownBlocks(text)
        }
        if let key {
            blocksCache.setObject(BlocksBox(parsed), forKey: key, cost: max(1, text.utf8.count))
        }
        return parsed
    }

    static func proseAttributedString(
        prose: String,
        list: TspTextFormatter.MarkdownListContext,
        thinking: Bool,
        context: TspTextFormatter.MarkdownContext,
        restyleForThinking: (NSAttributedString) -> NSAttributedString
    ) -> NSAttributedString {
        let cacheable = context.marks.isEmpty && context.linkSchemes.isEmpty && prose.utf8.count <= 65_536
        let key: NSString? = cacheable
            ? "\(list.hashValue)\u{1}\(thinking ? 1 : 0)\u{1}\(context.cwd ?? "")\u{1}\(prose)" as NSString
            : nil
        if let key, let hit = proseCache.object(forKey: key) {
            return hit.attr
        }
        let built = TspTextFormatter.withMarkdownContext(context) {
            let raw = TspTextFormatter.attributedString(forMarkdown: prose, sans: true, baseSize: 14, list: list)
            return thinking ? restyleForThinking(raw) : raw
        }
        if let key {
            proseCache.setObject(AttrBox(built), forKey: key, cost: max(1, prose.utf8.count))
        }
        return built
    }

    static func containsLinks(_ attr: NSAttributedString) -> Bool {
        var found = false
        attr.enumerateAttribute(.link, in: NSRange(location: 0, length: attr.length), options: []) { val, _, stop in
            if val != nil {
                found = true
                stop.pointee = true
            }
        }
        return found
    }
}

// MARK: - Rich Attributed Text (`NSLayoutManager`-backed `UIView` for 120Hz scrolling + exact TextKit1 fidelity)

/// Renders `NSAttributedString` (including `NSTextAttachment` pills/SF Symbols, `NSTextTab` list
/// indents, custom fonts, links, footnotes, and paragraph spacing) via a lightweight `UIView`
/// backed by TextKit 1 `NSLayoutManager` (matching macOS `NSTextView` pixel-for-pixel without
/// `UITextView` overhead or `UILabel` tab-stop/height-clipping bugs).
struct TspIosAttributedText: UIViewRepresentable {
    let attributedString: NSAttributedString
    var selectable: Bool = true
    var alignment: NSTextAlignment? = nil
    var onLinkTap: ((URL, String?) -> Bool)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(onLinkTap: onLinkTap)
    }

    func makeUIView(context: Context) -> TspIosRichTextView {
        let view = TspIosRichTextView()
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        tap.cancelsTouchesInView = false
        view.addGestureRecognizer(tap)
        view.linkTapRecognizer = tap
        return view
    }

    func updateUIView(_ uiView: TspIosRichTextView, context: Context) {
        context.coordinator.onLinkTap = onLinkTap
        context.coordinator.textView = uiView

        // Fast-path identity check: cached NSAttributedStrings return the exact same object instance.
        if uiView.sourceAttributedString === attributedString && uiView.appliedAlignment == alignment {
            let hasLinks = onLinkTap != nil && uiView.containsLinks
            uiView.isUserInteractionEnabled = hasLinks
            uiView.linkTapRecognizer?.isEnabled = hasLinks
            return
        }

        let prepared: NSAttributedString
        if let alignment {
            let copy = NSMutableAttributedString(attributedString: attributedString)
            let full = NSRange(location: 0, length: copy.length)
            copy.enumerateAttribute(.paragraphStyle, in: full) { val, range, _ in
                let p = (val as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle ?? NSMutableParagraphStyle()
                p.alignment = alignment
                copy.addAttribute(.paragraphStyle, value: p, range: range)
            }
            if copy.length > 0 && copy.attribute(.paragraphStyle, at: 0, effectiveRange: nil) == nil {
                let p = NSMutableParagraphStyle()
                p.alignment = alignment
                copy.addAttribute(.paragraphStyle, value: p, range: full)
            }
            prepared = copy
        } else {
            prepared = attributedString
        }

        uiView.sourceAttributedString = attributedString
        uiView.appliedAlignment = alignment
        let hasLinks = uiView.applyAttributedString(prepared)
        let interactive = onLinkTap != nil && hasLinks
        uiView.isUserInteractionEnabled = interactive
        uiView.linkTapRecognizer?.isEnabled = interactive
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: TspIosRichTextView, context: Context) -> CGSize? {
        if let proposed = proposal.width, proposed.isFinite, proposed > 0 {
            return uiView.measure(maxWidth: proposed)
        }
        // Unconstrained horizontal measurement (e.g. inside horizontally scrollable table cell).
        return uiView.measure(maxWidth: nil)
    }

    final class Coordinator: NSObject {
        var onLinkTap: ((URL, String?) -> Bool)?
        weak var textView: TspIosRichTextView?

        init(onLinkTap: ((URL, String?) -> Bool)?) {
            self.onLinkTap = onLinkTap
        }

        @objc func handleTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended,
                  let textView,
                  let onLinkTap else { return }
            let location = recognizer.location(in: textView)
            if let (url, tip) = textView.link(at: location) {
                _ = onLinkTap(url, tip)
            }
        }
    }
}

final class TspIosRichTextView: UIView {
    weak var sourceAttributedString: NSAttributedString?
    var appliedAlignment: NSTextAlignment?
    var linkTapRecognizer: UITapGestureRecognizer?
    private(set) var containsLinks = false

    private let textStorage = NSTextStorage()
    private let layoutManager = NSLayoutManager()
    private let textContainer = NSTextContainer(size: .zero)
    private var cachedSizes: [Int: CGSize] = [:]

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        contentMode = .redraw
        textContainer.lineFragmentPadding = 0
        textContainer.maximumNumberOfLines = 0
        textContainer.lineBreakMode = .byWordWrapping
        layoutManager.addTextContainer(textContainer)
        textStorage.addLayoutManager(layoutManager)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Updates the underlying `NSTextStorage` if content changed and returns whether links exist.
    @discardableResult
    func applyAttributedString(_ attr: NSAttributedString) -> Bool {
        if textStorage.length == attr.length,
           textStorage.string == attr.string,
           textStorage.isEqual(to: attr) {
            return containsLinks
        }
        textStorage.setAttributedString(attr)
        cachedSizes.removeAll(keepingCapacity: true)
        containsLinks = TspIosMarkdownCache.containsLinks(attr)
        invalidateIntrinsicContentSize()
        setNeedsDisplay()
        return containsLinks
    }

    func measure(maxWidth: CGFloat?) -> CGSize {
        let bucket = maxWidth.map { Int($0.rounded()) } ?? -1
        if let hit = cachedSizes[bucket] {
            return hit
        }
        guard textStorage.length > 0 else {
            return CGSize(width: 0, height: 1)
        }
        let targetWidth = maxWidth ?? 100_000
        textContainer.size = CGSize(width: max(1, targetWidth), height: .greatestFiniteMagnitude)
        layoutManager.ensureLayout(for: textContainer)
        let used = layoutManager.usedRect(for: textContainer)
        let width = maxWidth.map { min($0, ceil(used.width)) } ?? ceil(used.width)
        let height = ceil(max(1, used.height))
        let result = CGSize(width: width, height: height)
        if cachedSizes.count > 8 { cachedSizes.removeAll(keepingCapacity: true) }
        cachedSizes[bucket] = result
        return result
    }

    override func draw(_ rect: CGRect) {
        guard textStorage.length > 0 else { return }
        let targetWidth = max(1, bounds.width)
        if abs(textContainer.size.width - targetWidth) > 0.5 || textContainer.size.height < bounds.height {
            textContainer.size = CGSize(width: targetWidth, height: max(bounds.height, 100_000))
            layoutManager.ensureLayout(for: textContainer)
        }
        let range = layoutManager.glyphRange(for: textContainer)
        guard range.length > 0 else { return }
        layoutManager.drawBackground(forGlyphRange: range, at: .zero)
        layoutManager.drawGlyphs(forGlyphRange: range, at: .zero)
    }

    func link(at point: CGPoint) -> (URL, String?)? {
        guard textStorage.length > 0 else { return nil }
        let targetWidth = max(1, bounds.width)
        if abs(textContainer.size.width - targetWidth) > 0.5 {
            textContainer.size = CGSize(width: targetWidth, height: max(bounds.height, 100_000))
            layoutManager.ensureLayout(for: textContainer)
        }
        let glyphIndex = layoutManager.glyphIndex(for: point, in: textContainer)
        guard glyphIndex < layoutManager.numberOfGlyphs else { return nil }
        let glyphRect = layoutManager.boundingRect(forGlyphRange: NSRange(location: glyphIndex, length: 1), in: textContainer)
        guard glyphRect.insetBy(dx: -8, dy: -8).contains(point) else { return nil }
        let charIndex = layoutManager.characterIndexForGlyph(at: glyphIndex)
        guard charIndex < textStorage.length else { return nil }
        let rawLink = textStorage.attribute(.link, at: charIndex, effectiveRange: nil)
        let url: URL? = (rawLink as? URL) ?? (rawLink as? String).flatMap(URL.init(string:))
        guard let url else { return nil }
        let tip = textStorage.attribute(.tspToolTip, at: charIndex, effectiveRange: nil) as? String
        return (url, tip)
    }
}

/// Selectable `UITextView` presented on demand when the user taps "Select Text" on a markdown block.
struct TspIosSelectableTextSheetView: UIViewRepresentable {
    let text: String

    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView()
        tv.isEditable = false
        tv.isSelectable = true
        tv.isScrollEnabled = true
        tv.dataDetectorTypes = [.link]
        tv.backgroundColor = TspPalette.canvasBg
        tv.textColor = TspPalette.fg
        tv.font = TspPalette.unscaledBodyFont(size: 14, weight: .regular)
        tv.textContainerInset = UIEdgeInsets(top: 14, left: 14, bottom: 24, right: 14)
        tv.text = text
        return tv
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        if uiView.text != text {
            uiView.text = text
        }
    }
}
