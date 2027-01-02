#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

// MARK: - Rich Text, Markdown & ANSI SGR Formatting

enum TspTextFormatter {
    static func attributedString(
        forSpans spans: [TspValue],
        sans: Bool,
        baseSize: CGFloat = 13,
        baseColor: TspColor = TspPalette.fg
    ) -> NSAttributedString {
        let out = NSMutableAttributedString()
        for (spanIndex, spanVal) in spans.enumerated() {
            guard let obj = spanVal.objectValue,
                  let text = obj["t"]?.stringValue, !text.isEmpty else { continue }
            let tokenStr = obj["s"]?.stringValue ?? ""
            let tokens = tokenStr.split(separator: " ").map(String.init)
            if tokens.contains("hide") { continue }

            var fg = baseColor
            var isItalic = false
            var isStrong = false
            var isSkillLabel = false
            var isMono = false
            var isCode = false
            var isIcon = false
            var isStrike = false
            var bg: TspColor?

            for tok in tokens {
                if tok.hasSuffix("Bg") { continue } // fill tokens are background hints (§8.3)
                if let c = TspPalette.tokenColor(tok) { fg = c }
                switch tok {
                case "customMessageLabel": isSkillLabel = true
                case "strong": isStrong = true
                case "title", "mdHeading", "toolTitle": break
                case "em": isItalic = true
                case "code": isCode = true; isMono = true
                case "mono", "key", "path": isMono = true
                case "icon": isIcon = true; isMono = true
                case "mark": bg = TspPalette.accent.withAlphaComponent(0.25)
                case "ins": bg = TspPalette.success.withAlphaComponent(0.14)
                case "del": bg = TspPalette.error.withAlphaComponent(0.14)
                case "strike": isStrike = true
                default: break
                }
            }

            let weight: TspFontWeight = (isStrong && isSkillLabel) ? .semibold : .light
            var font = isMono
                ? TspPalette.monoFont(size: max(10.5, baseSize - 0.5))
                : TspPalette.bodyFont(sans: sans, size: baseSize, weight: weight)
            if isItalic {
                font = TspPalette.italicFont(font)
            }

            var attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: fg,
                .paragraphStyle: TspPalette.bodyParagraphStyle(),
            ]
            if isCode {
                attrs[.backgroundColor] = TspPalette.pillBg
            }
            if let bg {
                attrs[.backgroundColor] = bg
            }
            if isStrike {
                attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
                attrs[.strikethroughColor] = fg
            }
            if let href = obj["href"]?.stringValue, !href.isEmpty {
                attrs[.link] = href
                attrs[.tspHoverUnderline] = href
            }
            // Icons get a gap from following text, but not a trailing one (rows add their own `gap`).
            var rendered = isIcon && spanIndex < spans.count - 1 ? "\(text) " : text
            if isIcon, let last = out.string.last, !last.isWhitespace {
                rendered = " " + rendered
            }
            let explicitIconColor: TspColor? = (fg != baseColor) ? fg : nil
            out.append(Self.attributedStringReplacingAttachmentGlyphs(
                rendered,
                attributes: attrs,
                font: font,
                iconColor: explicitIconColor
            ))
        }
        applyDetectedURLs(to: out, color: TspPalette.hyperlink)
        return out
    }

    /// Nerd Font PUA codepoints `omp` puts in text (attachments, status marks, rewind/branch heads,
    /// key caps) mapped to SF Symbols; the system fonts lack them and would draw tofu.
    static let nerdSymbolNames: [UInt32: String] = TspPalette.nerdSymbolNames

    /// Attachment glyphs whose following ` #12` reference token takes the icon tint.
    private static let attachmentGlyphs: Set<UInt32> = [0xF03E, 0xF15C, 0xF008, 0xF023]

    /// Maps Nerd Font PUA codepoints emitted by `omp` in composer/transcript text to SF Symbols.
    static func inlineSymbolName(forUtf16 codeUnit: unichar) -> String? {
        nerdSymbolNames[UInt32(codeUnit)]
    }

    private static func nerdScalar(_ ch: Character) -> UInt32? {
        let scalars = ch.unicodeScalars
        guard scalars.count == 1, let v = scalars.first?.value, nerdSymbolNames[v] != nil else { return nil }
        return v
    }

    /// Replaces Nerd Font PUA attachment & skill icons (`\u{F0EB}` skill lightbulb, `\u{F03E}` image,
    /// `\u{F15C}` file/paste, `\u{F008}` video, `\u{F023}` secret) with native SF Symbol inline attachments
    /// so composer tokens and transcript pills never render as `[?]` tofu boxes.
    static func attributedStringReplacingAttachmentGlyphs(
        _ text: String,
        attributes: [NSAttributedString.Key: Any],
        font: TspFont,
        iconColor: TspColor? = nil
    ) -> NSAttributedString {
        let hasCurrency = containsCurrencyGlyph(text)
        let hasNerd = text.unicodeScalars.contains(where: { nerdSymbolNames[$0.value] != nil })
        guard hasCurrency || hasNerd else {
            return NSAttributedString(string: text, attributes: attributes)
        }
        if hasCurrency {
            let out = NSMutableAttributedString()
            for run in currencyRuns(from: text) {
                var runAttrs = attributes
                if run.strikethrough {
                    runAttrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
                    if let fg = attributes[.foregroundColor] {
                        runAttrs[.strikethroughColor] = fg
                    }
                }
                if hasNerd {
                    out.append(replacingNerdGlyphs(run.text, attributes: runAttrs, font: font, iconColor: iconColor))
                } else {
                    out.append(NSAttributedString(string: run.text, attributes: runAttrs))
                }
            }
            return out
        }
        return replacingNerdGlyphs(text, attributes: attributes, font: font, iconColor: iconColor)
    }

    private static func replacingNerdGlyphs(
        _ text: String,
        attributes: [NSAttributedString.Key: Any],
        font: TspFont,
        iconColor: TspColor?
    ) -> NSAttributedString {
        guard text.unicodeScalars.contains(where: { nerdSymbolNames[$0.value] != nil }) else {
            return NSAttributedString(string: text, attributes: attributes)
        }
        let out = NSMutableAttributedString()
        var i = text.startIndex
        var plainStart = i
        let end = text.endIndex
        while i < end {
            let scalar = nerdScalar(text[i])
            if let scalar, let symName = nerdSymbolNames[scalar] {
                let isSkill = scalar == 0xF0EB
                let tint = iconColor ?? (isSkill ? TspPalette.skill : TspPalette.accent)
                if plainStart < i {
                    out.append(NSAttributedString(string: String(text[plainStart..<i]), attributes: attributes))
                }
                let pt = max(11, font.pointSize - 0.5)
                if let img = TspPalette.symbolImage(named: symName, pointSize: pt, weight: isSkill ? .medium : .regular, color: tint) {
                    let att = NSTextAttachment()
                    att.image = img
                    let h = pt + 1
                    let w = img.size.height > 0 ? (img.size.width / img.size.height) * h : h
                    att.bounds = CGRect(x: 0, y: TspPalette.centeredAttachmentY(height: h, font: font), width: w, height: h)
                    let attStr = NSMutableAttributedString(attachment: att)
                    if let bg = attributes[.backgroundColor] {
                        attStr.addAttribute(.backgroundColor, value: bg, range: NSRange(location: 0, length: attStr.length))
                    }
                    out.append(attStr)
                }
                var next = text.index(after: i)
                if isSkill && iconColor == nil {
                    // In plain markdown user prompts (`do \u{F0EB} feature for Xid`), tint & bold the skill token.
                    if next < end, text[next] == " " {
                        let nameStart = text.index(after: next)
                        var nameEnd = nameStart
                        while nameEnd < end {
                            let c = text[nameEnd]
                            if c.isLetter || c.isNumber || c == "-" || c == "_" || c == ":" || c == "." {
                                nameEnd = text.index(after: nameEnd)
                            } else {
                                break
                            }
                        }
                        if nameEnd > nameStart {
                            var skillAttrs = attributes
                            skillAttrs[.foregroundColor] = tint
                            skillAttrs[.font] = TspPalette.unscaledBodyFont(size: font.pointSize, weight: .semibold)
                            out.append(NSAttributedString(string: String(text[next..<nameEnd]), attributes: skillAttrs))
                            next = nameEnd
                        }
                    }
                } else if attachmentGlyphs.contains(scalar), next < end {
                    // Also tint an immediately following ` #12` attachment reference token.
                    var scan = next
                    while scan < end && text[scan] == " " { scan = text.index(after: scan) }
                    if scan < end, text[scan] == "#" {
                        var numEnd = text.index(after: scan)
                        while numEnd < end && text[numEnd].isNumber { numEnd = text.index(after: numEnd) }
                        if numEnd > text.index(after: scan) {
                            var refAttrs = attributes
                            refAttrs[.foregroundColor] = tint
                            out.append(NSAttributedString(string: String(text[next..<numEnd]), attributes: refAttrs))
                            next = numEnd
                        }
                    }
                }
                i = next
                plainStart = i
                continue
            }
            i = text.index(after: i)
        }
        if plainStart < end {
            out.append(NSAttributedString(string: String(text[plainStart..<end]), attributes: attributes))
        }
        return out
    }

    /// `indent` is the leading offset (points) of the list item text a nested block belongs to;
    /// `.prose` carries the list nesting active at its first line so continuations keep aligning.
    enum MarkdownBlock {
        case prose(String, list: MarkdownListContext)
        case blockquote(String, indent: CGFloat)
        case code(lang: String?, text: String, indent: CGFloat)
        case table(headers: [String], alignments: [NSTextAlignment], rows: [[String]], indent: CGFloat)
        case rule
        /// Callout: a `> [!KIND] Title` quote or a `:::KIND Title` directive. `kind` is the canonical
        /// kind (aliases resolved); `title` is empty when none is written.
        case callout(kind: String, title: String, body: String, indent: CGFloat)
        /// Consecutive footnote definitions (`[^1]: text`).
        case footnotes([(label: String, text: String)], indent: CGFloat)
        /// A rich `:::name` directive block (fold, tab/column/card group, steps, stats, tree).
        case directive(MarkdownDirectiveBlock, indent: CGFloat)
    }

    /// Callout kinds and their aliases (`info`, `hint`, `warn`, `danger`, `error`) → canonical kind.
    static let calloutAliases: [String: String] = [
        "note": "note", "info": "note",
        "tip": "tip", "hint": "tip",
        "important": "important",
        "warning": "warning", "warn": "warning",
        "caution": "caution", "danger": "caution", "error": "caution",
        "insight": "insight",
    ]

    /// The canonical callout kind `name` (ASCII case-insensitive, aliases included) names.
    static func calloutKind(named name: some StringProtocol) -> String? {
        calloutAliases[name.lowercased()]
    }

    /// `[!NOTE]` (ASCII case-insensitive) opening a blockquote: the kind and the title after the marker.
    static func parseCalloutMarker(_ line: String) -> (kind: String, title: String)? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("[!"), let close = trimmed.firstIndex(of: "]") else { return nil }
        guard let kind = calloutKind(named: trimmed[trimmed.index(trimmed.startIndex, offsetBy: 2)..<close]) else {
            return nil
        }
        return (kind, trimmed[trimmed.index(after: close)...].trimmingCharacters(in: .whitespaces))
    }

    /// `[^12]: text` footnote definition line: the label and its text.
    static func parseFootnoteDefinition(_ line: String) -> (label: String, text: String)? {
        guard MarkdownListContext.leadingColumns(line) < 4 else { return nil }
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("[^"), let close = trimmed.firstIndex(of: "]") else { return nil }
        let label = trimmed[trimmed.index(trimmed.startIndex, offsetBy: 2)..<close]
        let afterClose = trimmed.index(after: close)
        guard !label.isEmpty, label.count <= 16, !label.contains(where: \.isWhitespace),
              afterClose < trimmed.endIndex, trimmed[afterClose] == ":" else { return nil }
        let text = trimmed[trimmed.index(after: afterClose)...].trimmingCharacters(in: .whitespaces)
        return (String(label), text)
    }

    /// While a reply streams, splits prose into paragraph blocks wherever a blank line is followed
    /// by an unindented non-list line (the list context resets there), so each reveal step
    /// re-renders only the trailing paragraph instead of the whole reply.
    static func splitStreamingProse(_ blocks: [MarkdownBlock]) -> [MarkdownBlock] {
        var out: [MarkdownBlock] = []
        out.reserveCapacity(blocks.count)
        for block in blocks {
            guard case let .prose(text, list) = block, text.contains("\n\n") else {
                out.append(block)
                continue
            }
            var chunk: [Substring] = []
            var chunkList = list
            var sawBlank = false
            for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty {
                    sawBlank = true
                    chunk.append(line)
                    continue
                }
                if sawBlank,
                   MarkdownListContext.leadingColumns(String(line)) == 0,
                   MarkdownListContext.itemMarker(trimmed) == nil,
                   chunk.contains(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) {
                    while chunk.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { chunk.removeLast() }
                    out.append(.prose(chunk.joined(separator: "\n"), list: chunkList))
                    chunk.removeAll(keepingCapacity: true)
                    chunkList = MarkdownListContext()
                }
                sawBlank = false
                chunk.append(line)
            }
            while chunk.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { chunk.removeLast() }
            if !chunk.isEmpty {
                out.append(.prose(chunk.joined(separator: "\n"), list: chunkList))
            }
        }
        return out
    }

    /// Markdown list nesting tracked line by line (and across block boundaries) so indented
    /// continuation paragraphs, fenced code, quotes, and tables line up with their item's text.
    struct MarkdownListContext: Hashable {
        enum LineRole {
            case blank
            /// List item: marker at `indent`, text (and wrapped lines) at `textOffset`.
            case item(indent: CGFloat, textOffset: CGFloat, depth: Int)
            /// Item continuation drawn at this leading offset (indented or lazy paragraph line).
            case continuation(CGFloat)
            case other
        }

        private struct Level: Hashable {
            let markerCol: Int
            let contentCol: Int
            let textOffset: CGFloat
        }

        private var levels: [Level] = []
        private var previousWasListText = false

        static func leadingColumns(_ line: String) -> Int {
            line.prefix { $0 == " " || $0 == "\t" }.reduce(0) { $0 + ($1 == "\t" ? 2 : 1) }
        }

        /// Marker-to-text gap for a bullet (`-`, `*`, `+`) or ordered (`1.`, `10)`) marker.
        static func markerGap(_ marker: String) -> CGFloat {
            let isBullet = marker == "-" || marker == "*" || marker == "+"
            return isBullet ? 15 : (marker.count >= 3 ? 28 : 22)
        }

        /// List marker (`-`, `*`, `+`, `1.`, `2)`) and content of an item line, if any.
        static func itemMarker(_ trimmed: String) -> (marker: String, content: String)? {
            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("+ ") {
                return (String(trimmed.prefix(1)), String(trimmed.dropFirst(2)))
            }
            return parseOrderedListLine(trimmed)
        }

        /// Classifies a prose line and advances the nesting state.
        mutating func consume(_ line: String) -> LineRole {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                previousWasListText = false
                return .blank
            }
            let cols = Self.leadingColumns(line)
            if let item = Self.itemMarker(trimmed), !TspTextFormatter.isHorizontalRule(trimmed) {
                while let last = levels.last, last.markerCol >= cols { levels.removeLast() }
                // Nested markers start at the parent item's text column, never left of it.
                let depth = min(levels.count, 4)
                let indent = levels.last?.textOffset ?? 4
                let textOffset = indent + Self.markerGap(item.marker)
                levels.append(Level(
                    markerCol: cols,
                    contentCol: cols + item.marker.count + 1,
                    textOffset: textOffset
                ))
                previousWasListText = true
                return .item(indent: indent, textOffset: textOffset, depth: depth)
            }
            if TspTextFormatter.parseHeadingLine(trimmed) == nil, !TspTextFormatter.isHorizontalRule(trimmed) {
                if cols > 0, let offset = nestedOffset(cols: cols) {
                    previousWasListText = true
                    return .continuation(offset)
                }
                if previousWasListText, let last = levels.last {
                    return .continuation(last.textOffset)
                }
            }
            reset()
            return .other
        }

        /// Leading offset for a non-prose block (fence, quote, table) starting at `cols`.
        mutating func blockIndent(cols: Int) -> CGFloat {
            previousWasListText = false
            if cols > 0, let offset = nestedOffset(cols: cols) { return offset }
            reset()
            return 0
        }

        private mutating func nestedOffset(cols: Int) -> CGFloat? {
            while let last = levels.last, cols < last.contentCol { levels.removeLast() }
            return levels.last?.textOffset
        }

        private mutating func reset() {
            levels.removeAll()
            previousWasListText = false
        }
    }

    fileprivate static func isHorizontalRule(_ trimmed: String) -> Bool {
        guard trimmed.count >= 3 else { return false }
        let stripped = trimmed.filter { $0 != " " && $0 != "\t" }
        guard stripped.count >= 3, let first = stripped.first,
              first == "-" || first == "*" || first == "_" else {
            return false
        }
        return stripped.allSatisfy { $0 == first }
    }

    private static func splitTableRow(_ line: String) -> [String]? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("|") else { return nil }
        var inner = trimmed
        if inner.hasPrefix("|") { inner.removeFirst() }
        if inner.hasSuffix("|") { inner.removeLast() }
        let cells = inner.split(separator: "|", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        return cells.count >= 2 ? cells : nil
    }

    private static func parseTableAlignments(_ line: String, expectedCount: Int) -> [NSTextAlignment]? {
        guard let cells = splitTableRow(line), cells.count == expectedCount else { return nil }
        var alignments: [NSTextAlignment] = []
        alignments.reserveCapacity(cells.count)
        for cell in cells {
            let c = cell.trimmingCharacters(in: .whitespaces)
            guard !c.isEmpty else { return nil }
            let left = c.hasPrefix(":")
            let right = c.hasSuffix(":")
            let dashes = c.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
            guard dashes.count >= 3, dashes.allSatisfy({ $0 == "-" }) else { return nil }
            if left && right {
                alignments.append(.center)
            } else if right {
                alignments.append(.right)
            } else {
                alignments.append(.left)
            }
        }
        return alignments
    }

    static func parseMarkdownBlocks(_ markdown: String) -> [MarkdownBlock] {
        let lines = markdown.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var blocks: [MarkdownBlock] = []
        var proseBuffer: [String] = []
        var list = MarkdownListContext()
        var proseList = list

        func flushProse() {
            while proseBuffer.first?.trimmingCharacters(in: .whitespaces).isEmpty == true {
                proseBuffer.removeFirst()
            }
            while proseBuffer.last?.trimmingCharacters(in: .whitespaces).isEmpty == true {
                proseBuffer.removeLast()
            }
            guard !proseBuffer.isEmpty else { return }
            blocks.append(.prose(proseBuffer.joined(separator: "\n"), list: proseList))
            proseBuffer.removeAll()
        }

        // Index of a group of loose `:::tab` / `:::column` / `:::card` blocks the next pane joins.
        var loosePaneGroup: Int?
        func appendDirective(_ opener: MarkdownDirectiveOpener, body: [String], indent: CGFloat) {
            let text = body.joined(separator: "\n")
            switch opener.name {
            case let .callout(kind):
                blocks.append(.callout(kind: kind, title: opener.title, body: text, indent: indent))
            case .details:
                blocks.append(.directive(.details(summary: opener.title, body: text), indent: indent))
            case .tab, .column, .card:
                guard let kind = opener.name.paneKind else { return }
                let pane = MarkdownPane(title: opener.title, body: text)
                if loosePaneGroup == blocks.count - 1,
                   case let .directive(.panes(groupKind, panes), groupIndent)? = blocks.last, groupKind == kind {
                    blocks[blocks.count - 1] = .directive(.panes(kind, panes + [pane]), indent: groupIndent)
                } else {
                    blocks.append(.directive(.panes(kind, [pane]), indent: indent))
                    loosePaneGroup = blocks.count - 1
                }
            case .tabs, .columns, .cards:
                guard let kind = opener.name.paneKind else { return }
                if let panes = paneGroup(body, kind: kind) {
                    blocks.append(.directive(.panes(kind, panes), indent: indent))
                } else {
                    blocks.append(contentsOf: parseMarkdownBlocks(text))
                }
            case .steps:
                blocks.append(.directive(.steps(parseSteps(body)), indent: indent))
            case .stats:
                let parts = firstListParts(body)
                let tiles = parts.items.map(parseStatTile)
                blocks.append(.directive(.stats(before: parts.before, tiles: tiles, after: parts.after), indent: indent))
            case .tree:
                let parts = firstListParts(body)
                blocks.append(.directive(
                    .tree(before: parts.before, nodes: parseTreeNodes(parts.items), after: parts.after),
                    indent: indent
                ))
            }
        }

        var i = 0
        while i < lines.count {
            let trimmed = lines[i].trimmingCharacters(in: .whitespaces)
            // `:::name Title` directive: its body runs to the colon line that closes it.
            if let opener = directiveOpener(trimmed) {
                flushProse()
                let cols = MarkdownListContext.leadingColumns(lines[i])
                let indent = list.blockIndent(cols: cols)
                let bounds = directiveBodyEnd(lines, from: i + 1, colons: opener.colons)
                let body = lines[(i + 1)..<bounds.end].map { dedent($0, columns: cols) }
                i = bounds.next
                appendDirective(opener, body: body, indent: indent)
                continue
            }
            // Fenced code block.
            if trimmed.hasPrefix("```") {
                flushProse()
                let fenceCols = MarkdownListContext.leadingColumns(lines[i])
                let indent = list.blockIndent(cols: fenceCols)
                let langRaw = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                let lang = langRaw.isEmpty ? nil : langRaw
                i += 1
                var codeLines: [String] = []
                while i < lines.count && !lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                    codeLines.append(lines[i])
                    i += 1
                }
                if i < lines.count { i += 1 }
                // Strip the fence's own indentation (list nesting) from every code line.
                let dedented = codeLines.map { dedent($0, columns: fenceCols) }
                blocks.append(.code(lang: lang, text: dedented.joined(separator: "\n"), indent: indent))
                continue
            }

            // Horizontal rule (`---`, `***`, `___`) as a clean native 1px rule block (no dead blank-line voids).
            if isHorizontalRule(trimmed) {
                flushProse()
                _ = list.consume(lines[i])
                blocks.append(.rule)
                i += 1
                continue
            }

            // Blockquote (`> ...`) as a distinct styled block with left rail and breathing room.
            if trimmed.hasPrefix("> ") || trimmed == ">" {
                flushProse()
                let indent = list.blockIndent(cols: MarkdownListContext.leadingColumns(lines[i]))
                var quoteLines: [String] = []
                while i < lines.count {
                    let qTrimmed = lines[i].trimmingCharacters(in: .whitespaces)
                    if qTrimmed.hasPrefix("> ") {
                        quoteLines.append(String(qTrimmed.dropFirst(2)))
                        i += 1
                    } else if qTrimmed == ">" {
                        quoteLines.append("")
                        i += 1
                    } else {
                        break
                    }
                }
                if let first = quoteLines.first, let marker = parseCalloutMarker(first) {
                    blocks.append(.callout(
                        kind: marker.kind,
                        title: marker.title,
                        body: quoteLines.dropFirst().joined(separator: "\n"),
                        indent: indent
                    ))
                } else {
                    blocks.append(.blockquote(quoteLines.joined(separator: "\n"), indent: indent))
                }
                continue
            }

            // Footnote definitions (`[^1]: text`, indented continuation lines) as one compact list.
            if parseFootnoteDefinition(lines[i]) != nil {
                flushProse()
                let indent = list.blockIndent(cols: 0)
                var items: [(label: String, text: String)] = []
                while i < lines.count {
                    if let def = parseFootnoteDefinition(lines[i]) {
                        items.append(def)
                        i += 1
                    } else if !items.isEmpty,
                              MarkdownListContext.leadingColumns(lines[i]) >= 2,
                              !lines[i].trimmingCharacters(in: .whitespaces).isEmpty {
                        let more = lines[i].trimmingCharacters(in: .whitespaces)
                        items[items.count - 1].text += items[items.count - 1].text.isEmpty ? more : " " + more
                        i += 1
                    } else if lines[i].trimmingCharacters(in: .whitespaces).isEmpty,
                              i + 1 < lines.count, parseFootnoteDefinition(lines[i + 1]) != nil {
                        i += 1
                    } else {
                        break
                    }
                }
                blocks.append(.footnotes(items, indent: indent))
                continue
            }

            // GFM pipe table: header row + separator row + 0..N data rows.
            if i + 1 < lines.count,
               let headers = splitTableRow(lines[i]),
               let alignments = parseTableAlignments(lines[i + 1], expectedCount: headers.count) {
                flushProse()
                let indent = list.blockIndent(cols: MarkdownListContext.leadingColumns(lines[i]))
                i += 2
                var rows: [[String]] = []
                while i < lines.count {
                    let rowTrimmed = lines[i].trimmingCharacters(in: .whitespaces)
                    guard !rowTrimmed.isEmpty, let rowCells = splitTableRow(lines[i]) else { break }
                    var padded = Array(rowCells.prefix(headers.count))
                    while padded.count < headers.count { padded.append("") }
                    rows.append(padded)
                    i += 1
                }
                blocks.append(.table(headers: headers, alignments: alignments, rows: rows, indent: indent))
                continue
            }

            if proseBuffer.isEmpty { proseList = list }
            _ = list.consume(lines[i])
            proseBuffer.append(lines[i])
            i += 1
        }
        flushProse()
        return blocks
    }

    fileprivate static func parseOrderedListLine(_ trimmed: String) -> (marker: String, content: String)? {
        var idx = trimmed.startIndex
        var digits = 0
        while idx < trimmed.endIndex, trimmed[idx].isASCII, trimmed[idx].isNumber, digits < 4 {
            idx = trimmed.index(after: idx)
            digits += 1
        }
        guard digits > 0, idx < trimmed.endIndex, trimmed[idx] == "." || trimmed[idx] == ")" else {
            return nil
        }
        let afterPunct = trimmed.index(after: idx)
        guard afterPunct < trimmed.endIndex, trimmed[afterPunct] == " " else {
            return nil
        }
        let marker = String(trimmed[..<afterPunct])
        let content = String(trimmed[trimmed.index(after: afterPunct)...])
        return (marker, content)
    }

    static func parseHeadingLine(_ trimmed: String) -> (level: Int, text: String)? {
        if trimmed.hasPrefix("###### ") { return (6, String(trimmed.dropFirst(7))) }
        if trimmed.hasPrefix("##### ") { return (5, String(trimmed.dropFirst(6))) }
        if trimmed.hasPrefix("#### ") { return (4, String(trimmed.dropFirst(5))) }
        if trimmed.hasPrefix("### ") { return (3, String(trimmed.dropFirst(4))) }
        if trimmed.hasPrefix("## ") { return (2, String(trimmed.dropFirst(3))) }
        if trimmed.hasPrefix("# ") { return (1, String(trimmed.dropFirst(2))) }
        return nil
    }

    /// `lineSpacing` of every paragraph in one markdown label. The label's cell adds a line's
    /// spacing below it, while the TextKit 2 field editor a click installs adds it above, so a line
    /// whose paragraph spacing differs from the first line's jumps by the difference on click.
    static let markdownLineSpacing: CGFloat = 3.5

    static func headingSpacing(level: Int) -> (before: CGFloat, after: CGFloat) {
        switch level {
        case 1: return (12, 4)
        case 2: return (11, 3.5)
        case 3: return (9, 3)
        default: return (8, 3)
        }
    }

    static func attributedString(
        forMarkdown markdown: String,
        sans: Bool,
        baseSize: CGFloat = 13,
        baseColor: TspColor = TspPalette.fg,
        list initialList: MarkdownListContext = MarkdownListContext()
    ) -> NSAttributedString {
        let out = NSMutableAttributedString()
        var list = initialList
        let rawLines = markdown.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        // Collapse blank lines directly adjacent to headings (outside code fences) so heading
        // top/bottom margins are controlled deterministically by paragraphSpacingBefore/paragraphSpacing
        // instead of inserting a full-height empty paragraph below headings.
        var lines: [String] = []
        lines.reserveCapacity(rawLines.count)
        var scanInFence = false
        for idx in rawLines.indices {
            let line = rawLines[idx]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                scanInFence.toggle()
                lines.append(line)
                continue
            }
            if !scanInFence && trimmed.isEmpty {
                let prevWasHeading = lines.last.map {
                    parseHeadingLine($0.trimmingCharacters(in: .whitespaces)) != nil
                } ?? false
                if prevWasHeading {
                    continue
                }
                var nextIdx = idx + 1
                while nextIdx < rawLines.count && rawLines[nextIdx].trimmingCharacters(in: .whitespaces).isEmpty {
                    nextIdx += 1
                }
                if nextIdx < rawLines.count,
                   parseHeadingLine(rawLines[nextIdx].trimmingCharacters(in: .whitespaces)) != nil {
                    continue
                }
            }
            lines.append(line)
        }

        var inCodeFence = false
        for (index, line) in lines.enumerated() {
            let isLast = index == lines.count - 1
            let suffix = isLast ? "" : "\n"

            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                inCodeFence.toggle()
                if !inCodeFence && !isLast {
                    out.append(NSAttributedString(string: "\n", attributes: [
                        .font: TspPalette.bodyFont(sans: sans, size: 4),
                    ]))
                }
                continue
            }

            if inCodeFence {
                let pStyle = NSMutableParagraphStyle()
                pStyle.headIndent = 10
                pStyle.firstLineHeadIndent = 10
                pStyle.lineSpacing = Self.markdownLineSpacing
                out.append(NSAttributedString(string: line + suffix, attributes: [
                    .font: TspPalette.monoFont(size: baseSize - 1),
                    .foregroundColor: TspPalette.muted,
                    .backgroundColor: TspPalette.codeBg,
                    .paragraphStyle: pStyle,
                ]))
                continue
            }

            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let lineRole = list.consume(line)
            if trimmed == "---" || trimmed == "***" || trimmed == "___" {
                let pStyle = NSMutableParagraphStyle()
                pStyle.lineSpacing = Self.markdownLineSpacing
                pStyle.paragraphSpacingBefore = 5
                pStyle.paragraphSpacing = 5 - Self.markdownLineSpacing
                out.append(NSAttributedString(string: "────────────────────────────────" + suffix, attributes: [
                    .font: TspPalette.monoFont(size: baseSize - 2),
                    .foregroundColor: TspPalette.border,
                    .paragraphStyle: pStyle,
                ]))
                continue
            }

            if let headingInfo = parseHeadingLine(trimmed) {
                let delta: CGFloat
                switch headingInfo.level {
                case 1: delta = 4
                case 2: delta = 2.5
                case 3: delta = 1
                case 4: delta = 0
                default: delta = -0.5
                }
                let spacing = headingSpacing(level: headingInfo.level)
                let pStyle = NSMutableParagraphStyle()
                pStyle.lineSpacing = Self.markdownLineSpacing
                pStyle.paragraphSpacingBefore = index == 0 ? 0 : spacing.before
                // The heading's own line gap is 3.5pt; the shared line spacing supplies 1pt more.
                pStyle.paragraphSpacing = spacing.after - (Self.markdownLineSpacing - 3.5)
                let heading = NSMutableAttributedString(attributedString: inlineMarkdown(
                    headingInfo.text + suffix,
                    sans: sans,
                    size: baseSize + delta,
                    weight: .semibold,
                    color: TspPalette.fg
                ))
                heading.addAttribute(.paragraphStyle, value: pStyle, range: NSRange(location: 0, length: heading.length))
                out.append(heading)
                continue
            }

            if trimmed.hasPrefix("> ") {
                let pStyle = NSMutableParagraphStyle()
                pStyle.headIndent = 11
                pStyle.firstLineHeadIndent = 11
                pStyle.lineSpacing = Self.markdownLineSpacing
                pStyle.paragraphSpacingBefore = 2
                pStyle.paragraphSpacing = 2
                let q = NSMutableAttributedString(attributedString: inlineMarkdown(String(trimmed.dropFirst(2)) + suffix, sans: sans, size: baseSize, weight: .light, color: TspPalette.muted))
                q.addAttribute(.paragraphStyle, value: pStyle, range: NSRange(location: 0, length: q.length))
                out.append(q)
                continue
            }

            // Bulleted list (-, *, +) with tab-stop hanging indent.
            if case let .item(indent, textOffset, depth) = lineRole,
               trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("+ ") {
                let pStyle = NSMutableParagraphStyle()
                pStyle.firstLineHeadIndent = indent
                pStyle.headIndent = textOffset
                pStyle.tabStops = [NSTextTab(textAlignment: .left, location: textOffset)]
                pStyle.lineSpacing = Self.markdownLineSpacing
                pStyle.paragraphSpacing = 2
                // A tab is a line-break opportunity in TextKit. Without the joiner it
                // can leave the marker alone when the first word needs character wrapping.
                // Geist lacks U+25E6 (`◦`), and on iOS its CoreText fallback triggers a
                // tall/wrapping line break before the tab; use the system font which has `◦`.
                let glyph = (depth == 0 ? "•\t" : "◦\t") + wordJoiner
                let markerFont = depth == 0
                    ? TspPalette.bodyFont(sans: sans, size: baseSize)
                    : TspFont.systemFont(ofSize: baseSize + TspPalette.sizeBump, weight: .light)
                let bullet = NSMutableAttributedString(string: glyph, attributes: [
                    .font: markerFont,
                    .foregroundColor: TspPalette.accent,
                    .paragraphStyle: pStyle,
                ])
                let content = NSMutableAttributedString(attributedString: inlineMarkdown(String(trimmed.dropFirst(2)) + suffix, sans: sans, size: baseSize, weight: .regular, color: baseColor))
                content.addAttribute(.paragraphStyle, value: pStyle, range: NSRange(location: 0, length: content.length))
                bullet.append(content)
                out.append(bullet)
                continue
            }

            // Numbered list (1. , 2) , etc.) with tab-stop hanging indent.
            if case let .item(indent, textOffset, _) = lineRole, let ordered = parseOrderedListLine(trimmed) {
                let pStyle = NSMutableParagraphStyle()
                pStyle.firstLineHeadIndent = indent
                pStyle.headIndent = textOffset
                pStyle.tabStops = [NSTextTab(textAlignment: .left, location: textOffset)]
                pStyle.lineSpacing = Self.markdownLineSpacing
                pStyle.paragraphSpacing = 2
                let num = NSMutableAttributedString(string: "\(ordered.marker)\t\(wordJoiner)", attributes: [
                    .font: TspPalette.bodyFont(sans: sans, size: baseSize),
                    .foregroundColor: TspPalette.muted,
                    .paragraphStyle: pStyle,
                ])
                let content = NSMutableAttributedString(attributedString: inlineMarkdown(ordered.content + suffix, sans: sans, size: baseSize, weight: .regular, color: baseColor))
                content.addAttribute(.paragraphStyle, value: pStyle, range: NSRange(location: 0, length: content.length))
                num.append(content)
                out.append(num)
                continue
            }

            // Blank line = paragraph break: a short gap instead of a full empty text line.
            if case .blank = lineRole {
                if !isLast {
                    let gapStyle = NSMutableParagraphStyle()
                    gapStyle.minimumLineHeight = 5
                    gapStyle.maximumLineHeight = 5
                    out.append(NSAttributedString(string: "\n", attributes: [
                        .font: TspPalette.bodyFont(sans: sans, size: 5),
                        .paragraphStyle: gapStyle,
                    ]))
                }
                continue
            }

            // Paragraph text belonging to the enclosing list item: align with the item's text.
            if case let .continuation(offset) = lineRole {
                let pStyle = NSMutableParagraphStyle()
                pStyle.firstLineHeadIndent = offset
                pStyle.headIndent = offset
                pStyle.lineSpacing = Self.markdownLineSpacing
                pStyle.paragraphSpacing = 2
                let content = NSMutableAttributedString(attributedString: inlineMarkdown(
                    trimmed + suffix, sans: sans, size: baseSize, weight: .regular, color: baseColor
                ))
                content.addAttribute(.paragraphStyle, value: pStyle, range: NSRange(location: 0, length: content.length))
                out.append(content)
                continue
            }

            // Paragraph lines drop up to 3 leading spaces (CommonMark), so wrapped/pasted lines align.
            let plain = MarkdownListContext.leadingColumns(line) < 4
                ? String(line.drop { $0 == " " || $0 == "\t" })
                : line
            out.append(inlineMarkdown(plain + suffix, sans: sans, size: baseSize, weight: .regular, color: baseColor))
        }
        return out
    }
    static func inlineMarkdown(
        _ text: String,
        sans: Bool,
        size: CGFloat,
        weight: TspFontWeight,
        color: TspColor
    ) -> NSAttributedString {
        let baseFont = (weight == .semibold || weight == .bold)
            ? TspPalette.headingFont(sans: sans, size: size)
            : TspPalette.bodyFont(sans: sans, size: size)
        let italicFont = TspPalette.italicFont(baseFont)
        let isBold = weight == .semibold || weight == .bold
        let codeFont = TspPalette.monoFont(size: max(10.5, size - 0.5), weight: isBold ? .semibold : .light)
        let out = NSMutableAttributedString()
        var i = text.startIndex
        let end = text.endIndex

        let paraStyle = TspPalette.bodyParagraphStyle()
        let plainAttributes: [NSAttributedString.Key: Any] = [
            .font: baseFont,
            .foregroundColor: color,
            .paragraphStyle: paraStyle,
        ]
        func appendPlain(_ s: Substring) {
            guard !s.isEmpty else { return }
            appendProse(s, to: out, attributes: plainAttributes, font: baseFont, size: size, sans: sans)
        }

        var plainStart = i
        while i < end {
            let ch = text[i]
            if let link = autolink(in: text, at: i) {
                appendPlain(text[plainStart..<i])
                let target = markdownContext.linkTarget(for: link.href)
                out.append(NSAttributedString(string: link.text, attributes: [
                    .font: baseFont,
                    .foregroundColor: TspPalette.hyperlink,
                    .link: target,
                    .tspHoverUnderline: link.href,
                    .paragraphStyle: paraStyle,
                ]))
                i = link.end
                plainStart = i
                continue
            } else if ch == "`" {
                var openEnd = text.index(after: i)
                var tickCount = 1
                while openEnd < end && text[openEnd] == "`" {
                    openEnd = text.index(after: openEnd)
                    tickCount += 1
                }
                var scan = openEnd
                var closeStart: String.Index?
                var closeEnd: String.Index?
                while scan < end {
                    if text[scan] == "`" {
                        var runEnd = text.index(after: scan)
                        var runCount = 1
                        while runEnd < end && text[runEnd] == "`" {
                            runEnd = text.index(after: runEnd)
                            runCount += 1
                        }
                        if runCount == tickCount {
                            closeStart = scan
                            closeEnd = runEnd
                            break
                        }
                        scan = runEnd
                    } else {
                        scan = text.index(after: scan)
                    }
                }
                if let closeStart, let closeEnd {
                    appendPlain(text[plainStart..<i])
                    var raw = text[openEnd..<closeStart]
                    if raw.count >= 2 && raw.first == " " && raw.last == " " && raw.contains(where: { $0 != " " }) {
                        raw = raw[raw.index(after: raw.startIndex)..<raw.index(before: raw.endIndex)]
                    }
                    let code = restoringMarkPlaceholders(String(raw))
                    if let location = markdownLocation(code) {
                        out.append(locationChip(code, location: location, size: size))
                        i = closeEnd
                        plainStart = i
                        continue
                    }
                    let codeAttr = NSMutableAttributedString(attributedString: Self.attributedStringReplacingAttachmentGlyphs(
                        code,
                        attributes: [
                            .font: codeFont,
                            .foregroundColor: TspPalette.code,
                            .paragraphStyle: paraStyle,
                        ],
                        font: codeFont,
                        iconColor: TspPalette.code
                    ))
                    applyDetectedURLs(to: codeAttr, color: TspPalette.hyperlink, useMarkdownContext: true)
                    out.append(codeAttr)
                    i = closeEnd
                    plainStart = i
                    continue
                }
                i = openEnd
                continue
            } else if ch == "*", text.index(after: i) < end, text[text.index(after: i)] == "*" {
                let contentStart = text.index(i, offsetBy: 2)
                if let closeRange = text[contentStart..<end].range(of: "**") {
                    appendPlain(text[plainStart..<i])
                    // Recurse so inline `code` / links / icons inside `**...**` (including bold headings) render properly.
                    out.append(inlineMarkdown(
                        String(text[contentStart..<closeRange.lowerBound]),
                        sans: sans,
                        size: size,
                        weight: .semibold,
                        color: color
                    ))
                    i = closeRange.upperBound
                    plainStart = i
                    continue
                }
            } else if ch == "*" || ch == "_" {
                let prevIsWord: Bool = {
                    guard i > text.startIndex else { return false }
                    let p = text[text.index(before: i)]
                    return p.isLetter || p.isNumber
                }()
                let next = text.index(after: i)
                // Per GFM intraword emphasis rules, `_` inside identifiers like `margin_transparency_` does not italicize.
                if !(ch == "_" && prevIsWord),
                   next < end, text[next] != " ",
                   let close = text[next..<end].firstIndex(of: ch),
                   close > next {
                    let afterClose = text.index(after: close)
                    let nextIsWord = afterClose < end && (text[afterClose].isLetter || text[afterClose].isNumber)
                    if !(ch == "_" && nextIsWord) {
                        appendPlain(text[plainStart..<i])
                        // Recurse so `code` / links inside `*...*` render, then slant the text runs.
                        let inner = NSMutableAttributedString(attributedString: inlineMarkdown(
                            String(text[next..<close]), sans: sans, size: size, weight: weight, color: color
                        ))
                        inner.enumerateAttribute(.font, in: NSRange(location: 0, length: inner.length)) { value, range, _ in
                            guard let font = value as? TspFont, font != codeFont else { return }
                            let slanted = font == baseFont
                                ? italicFont
                                : TspPalette.italicFont(font)
                            inner.addAttribute(.font, value: slanted, range: range)
                        }
                        out.append(inner)
                        i = afterClose
                        plainStart = i
                        continue
                    }
                }
            } else if ch == "[" {
                let next = text.index(after: i)
                if let pillEnd = inferenceTagEnd(in: text, at: i) {
                    appendPlain(text[plainStart..<i])
                    out.append(inferencePill(size: size))
                    i = pillEnd
                    plainStart = i
                    continue
                }
                if let ref = footnoteRef(in: text, at: next) {
                    appendPlain(text[plainStart..<i])
                    out.append(footnotePill(ref.label, size: size))
                    i = ref.end
                    plainStart = i
                    continue
                }
                if let closeBracket = text[next..<end].firstIndex(of: "]") {
                    let afterBracket = text.index(after: closeBracket)
                    if afterBracket < end, text[afterBracket] == "(",
                       let closeParen = text[text.index(after: afterBracket)..<end].firstIndex(of: ")") {
                        appendPlain(text[plainStart..<i])
                        let label = restoringMarkPlaceholders(String(text[next..<closeBracket]))
                        let url = String(text[text.index(after: afterBracket)..<closeParen])
                        let target = markdownContext.linkTarget(for: url)
                        out.append(NSAttributedString(string: label, attributes: [
                            .font: baseFont,
                            .foregroundColor: TspPalette.hyperlink,
                            .link: target,
                            .tspHoverUnderline: url,
                            .paragraphStyle: paraStyle,
                        ]))
                        i = text.index(after: closeParen)
                        plainStart = i
                        continue
                    }
                }
            }
            i = text.index(after: i)
        }
        appendPlain(text[plainStart..<end])
        return out
    }

    struct DetectedURL {
        let range: Range<String.Index>
        let nsRange: NSRange
        let text: String
        let href: String
        let url: URL
    }

    /// A link written in prose or code at `start`: an angle autolink (`<https://…>`, `<a@b.co>`) or a
    /// bare URL (`http://`, `https://`, `file://`, `www.`) after a non-alphanumeric left boundary,
    /// stopping at whitespace/quotes/angle-brackets and trimmed of trailing punctuation, unbalanced
    /// `)`/`]`/`}`, and an entity-like `&name;`.
    static func autolink(
        in text: String,
        at start: String.Index,
        allowAngle: Bool = true
    ) -> (text: String, href: String, end: String.Index)? {
        let u = text.utf8
        switch u[start] {
        case UInt8(ascii: "<"):
            return allowAngle ? angleAutolink(in: text, at: start) : nil
        case UInt8(ascii: "h"), UInt8(ascii: "H"), UInt8(ascii: "f"), UInt8(ascii: "F"),
             UInt8(ascii: "w"), UInt8(ascii: "W"):
            break
        default:
            return nil
        }
        func hasPrefix(_ prefix: String) -> Bool {
            var idx = start
            for expected in prefix.utf8 {
                guard idx < u.endIndex else { return false }
                var c = u[idx]
                if c >= 65, c <= 90 { c += 32 }
                guard c == expected else { return false }
                idx = u.index(after: idx)
            }
            return true
        }
        let www = hasPrefix("www.")
        guard let schemeLength = www ? 4 : ["http://", "https://", "file://"].first(where: hasPrefix)?.utf8.count
        else { return nil }
        if start > text.startIndex {
            let prev = text[text.index(before: start)]
            if prev.isLetter || prev.isNumber { return nil }
            if www && (prev == "." || prev == "/" || prev == "-" || prev == "_") { return nil }
        }
        // Up to whitespace, quotes/backticks, angle brackets, control chars, or a mark placeholder (U+100000+).
        let stop = text.unicodeScalars[start...].firstIndex { s in
            s.properties.isWhitespace
                || s == "<" || s == ">" || s == "\"" || s == "'" || s == "`"
                || s.value <= 0x20 || s.value == 0x7F || s.value >= 0x100000
        } ?? text.endIndex
        let bytes = Array(u[start..<stop])
        var openParens = 0, closeParens = 0
        var openBrackets = 0, closeBrackets = 0
        var openBraces = 0, closeBraces = 0
        for c in bytes {
            switch c {
            case UInt8(ascii: "("): openParens += 1
            case UInt8(ascii: ")"): closeParens += 1
            case UInt8(ascii: "["): openBrackets += 1
            case UInt8(ascii: "]"): closeBrackets += 1
            case UInt8(ascii: "{"): openBraces += 1
            case UInt8(ascii: "}"): closeBraces += 1
            default: break
            }
        }
        var end = bytes.count
        trim: while end > schemeLength {
            switch bytes[end - 1] {
            case UInt8(ascii: ";"):
                var amp = end - 1
                while amp > 0, isAsciiLetter(bytes[amp - 1]) || (bytes[amp - 1] >= 48 && bytes[amp - 1] <= 57) {
                    amp -= 1
                }
                end = amp < end - 1 && amp > 0 && bytes[amp - 1] == UInt8(ascii: "&") ? amp - 1 : end - 1
            case UInt8(ascii: "."), UInt8(ascii: ","), UInt8(ascii: ":"), UInt8(ascii: "!"), UInt8(ascii: "?"),
                 UInt8(ascii: "*"), UInt8(ascii: "_"), UInt8(ascii: "~"), UInt8(ascii: "\\"):
                end -= 1
            case UInt8(ascii: ")") where closeParens > openParens:
                closeParens -= 1
                end -= 1
            case UInt8(ascii: "]") where closeBrackets > openBrackets:
                closeBrackets -= 1
                end -= 1
            case UInt8(ascii: "}") where closeBraces > openBraces:
                closeBraces -= 1
                end -= 1
            default:
                break trim
            }
        }
        guard end > schemeLength else { return nil }
        if www {
            // Require a domain dot after `www.` (e.g. `www.x.dev`, not bare `www.foo`).
            var hostEnd = schemeLength
            while hostEnd < end {
                let c = bytes[hostEnd]
                if c == UInt8(ascii: "/") || c == UInt8(ascii: "?") || c == UInt8(ascii: "#") { break }
                hostEnd += 1
            }
            guard let dot = bytes[schemeLength..<hostEnd].firstIndex(of: UInt8(ascii: ".")),
                  dot > schemeLength, dot + 1 < hostEnd else { return nil }
        } else if !hasPrefix("file://") {
            let firstHost = bytes[schemeLength]
            guard isAsciiLetter(firstHost) || (firstHost >= 48 && firstHost <= 57) || firstHost == UInt8(ascii: "[")
            else { return nil }
        }
        let link = String(decoding: bytes[..<end], as: UTF8.self)
        return (link, www ? "http://" + link : link, u.index(start, offsetBy: end))
    }

    /// Scans `text` for bare URLs (`http://`, `https://`, `file://`, `www.`).
    static func detectedURLs(in text: String) -> [DetectedURL] {
        let u = text.utf8
        guard u.count >= 8 else { return [] }
        // Fast bailout: skip scanning when neither `://` nor `www.` can exist.
        var mightHaveURL = false
        var scan = u.startIndex
        let uEnd = u.endIndex
        while scan < uEnd {
            let b = u[scan]
            if b == UInt8(ascii: ":") {
                let n1 = u.index(after: scan)
                if n1 < uEnd, u[n1] == UInt8(ascii: "/") {
                    let n2 = u.index(after: n1)
                    if n2 < uEnd, u[n2] == UInt8(ascii: "/") {
                        mightHaveURL = true
                        break
                    }
                }
            } else if b == UInt8(ascii: "w") || b == UInt8(ascii: "W") {
                let n1 = u.index(after: scan)
                if n1 < uEnd, (u[n1] == UInt8(ascii: "w") || u[n1] == UInt8(ascii: "W")) {
                    let n2 = u.index(after: n1)
                    if n2 < uEnd, (u[n2] == UInt8(ascii: "w") || u[n2] == UInt8(ascii: "W")) {
                        let n3 = u.index(after: n2)
                        if n3 < uEnd, u[n3] == UInt8(ascii: ".") {
                            mightHaveURL = true
                            break
                        }
                    }
                }
            }
            scan = u.index(after: scan)
        }
        guard mightHaveURL else { return [] }

        var results: [DetectedURL] = []
        var i = text.startIndex
        let end = text.endIndex
        while i < end {
            let b = u[i]
            if b == UInt8(ascii: "h") || b == UInt8(ascii: "H")
                || b == UInt8(ascii: "f") || b == UInt8(ascii: "F")
                || b == UInt8(ascii: "w") || b == UInt8(ascii: "W"),
               let match = autolink(in: text, at: i, allowAngle: false),
               let url = URL(string: match.href) {
                let range = i..<match.end
                results.append(DetectedURL(
                    range: range,
                    nsRange: NSRange(range, in: text),
                    text: match.text,
                    href: match.href,
                    url: url
                ))
                i = match.end
                continue
            }
            i = text.index(after: i)
        }
        return results
    }

    /// Annotates unlinked bare URLs in `attr` with `.link` and `.tspHoverUnderline` (and optional color/underline).
    static func applyDetectedURLs(
        to attr: NSMutableAttributedString,
        color: TspColor? = nil,
        underline: Bool = false,
        useMarkdownContext: Bool = false
    ) {
        let matches = detectedURLs(in: attr.string)
        guard !matches.isEmpty else { return }
        for match in matches {
            guard NSMaxRange(match.nsRange) <= attr.length else { continue }
            var alreadyLinked = false
            attr.enumerateAttribute(.link, in: match.nsRange, options: []) { value, _, stop in
                if value != nil {
                    alreadyLinked = true
                    stop.pointee = true
                }
            }
            guard !alreadyLinked else { continue }
            let linkValue: Any = useMarkdownContext ? markdownContext.linkTarget(for: match.href) : match.url
            attr.addAttribute(.link, value: linkValue, range: match.nsRange)
            attr.addAttribute(.tspHoverUnderline, value: match.href, range: match.nsRange)
            if let color {
                attr.addAttribute(.foregroundColor, value: color, range: match.nsRange)
            }
            if underline {
                attr.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: match.nsRange)
            }
        }
    }

    /// `<scheme:…>` (`http`, `https`, `mailto`, `file`) or `<local@domain>` at `start`.
    private static func angleAutolink(in text: String, at start: String.Index) -> (text: String, href: String, end: String.Index)? {
        let b = Array(text.utf8[text.utf8.index(after: start)...].prefix(2048))
        func isAlpha(_ c: UInt8) -> Bool { (c >= 65 && c <= 90) || (c >= 97 && c <= 122) }
        func isAlnum(_ c: UInt8) -> Bool { isAlpha(c) || (c >= 48 && c <= 57) }
        func result(_ count: Int, href: (String) -> String) -> (text: String, href: String, end: String.Index) {
            let body = String(decoding: b[..<count], as: UTF8.self)
            return (body, href(body), text.utf8.index(start, offsetBy: count + 2))
        }
        var scheme = 0
        while scheme < b.count, isAlpha(b[scheme])
            || (scheme > 0 && (isAlnum(b[scheme]) || b[scheme] == UInt8(ascii: "+") || b[scheme] == UInt8(ascii: ".")
                || b[scheme] == UInt8(ascii: "-"))) { scheme += 1 }
        if (2...32).contains(scheme), scheme < b.count, b[scheme] == UInt8(ascii: ":") {
            var close = scheme + 1
            while close < b.count, b[close] > 0x20, b[close] != UInt8(ascii: "<"), b[close] != UInt8(ascii: ">"),
                  b[close] != 0x7F { close += 1 }
            let name = String(decoding: b[..<scheme], as: UTF8.self).lowercased()
            guard close < b.count, b[close] == UInt8(ascii: ">"), ["http", "https", "mailto", "file"].contains(name)
            else { return nil }
            return result(close) { $0 }
        }
        // `local@domain`: CommonMark's email autolink.
        let localPunct = Set(".!#$%&'*+/=?^_`{|}~-".utf8)
        var at = 0
        while at < b.count, isAlnum(b[at]) || localPunct.contains(b[at]) { at += 1 }
        guard at > 0, at < b.count, b[at] == UInt8(ascii: "@") else { return nil }
        var close = at + 1
        while close < b.count, isAlnum(b[close]) || b[close] == UInt8(ascii: "-") || b[close] == UInt8(ascii: ".") {
            close += 1
        }
        guard close > at + 1, close < b.count, b[close] == UInt8(ascii: ">"),
              isAlnum(b[at + 1]), isAlnum(b[close - 1]) else { return nil }
        return result(close) { "mailto:" + $0 }
    }

    /// `^123]` right after a `[`: a footnote reference (1–3 digits).
    private static func footnoteRef(in text: String, at start: String.Index) -> (label: String, end: String.Index)? {
        guard start < text.endIndex, text[start] == "^" else { return nil }
        var idx = text.index(after: start)
        let digitsStart = idx
        var count = 0
        while idx < text.endIndex, count < 4, let ascii = text[idx].asciiValue, ascii >= 48, ascii <= 57 {
            idx = text.index(after: idx)
            count += 1
        }
        guard (1...3).contains(count), idx < text.endIndex, text[idx] == "]" else { return nil }
        // `[^1]:` opens a definition, not a reference.
        let after = text.index(after: idx)
        if after < text.endIndex, text[after] == ":" { return nil }
        return (String(text[digitsStart..<idx]), after)
    }

    /// Only touched from rendering on the main thread.
    nonisolated(unsafe) private static var footnotePillCache: [String: TspImage] = [:]

    /// Small superscript pill (`.sf-fnref`: rounded, muted figure on a faint fill) for footnote `label`.
    static func footnotePill(_ label: String, size: CGFloat) -> NSAttributedString {
        let pillFont = TspPalette.bodyFont(size: max(8.5, size - 3.5), weight: .medium)
        let height = ceil(pillFont.pointSize + 3)
        let key = "\(label)|\(height)"
        let image: TspImage
        if let cached = footnotePillCache[key] {
            image = cached
        } else {
            let textAttrs: [NSAttributedString.Key: Any] = [
                .font: pillFont,
                .foregroundColor: TspPalette.muted,
            ]
            let textSize = (label as NSString).size(withAttributes: textAttrs)
            let width = max(height, ceil(textSize.width) + 8)
            image = TspPalette.renderPillImage(
                size: CGSize(width: width, height: height),
                cornerRadius: height / 2,
                fill: TspColor(white: 1, alpha: 0.10)
            ) { rect in
                (label as NSString).draw(
                    at: CGPoint(x: (rect.width - textSize.width) / 2, y: (rect.height - textSize.height) / 2),
                    withAttributes: textAttrs
                )
            }
            footnotePillCache[key] = image
        }
        let attachment = NSTextAttachment()
        attachment.image = image
        // Raised toward the cap height without growing the line box (`vertical-align: super`).
        attachment.bounds = CGRect(x: 0, y: round(size * 0.12), width: image.size.width, height: image.size.height)
        let out = NSMutableAttributedString(string: "\u{200A}")
        out.append(NSAttributedString(attachment: attachment))
        out.addAttribute(.tspToolTip, value: "Source \(label)", range: NSRange(location: 0, length: out.length))
        return out
    }

    /// Minimal ANSI SGR (`ESC[...m`) parser for `ansi` and `rows` fallback nodes.
    static func attributedString(forAnsi text: String, size: CGFloat = 11) -> NSAttributedString {
        let out = NSMutableAttributedString()
        var fg = TspPalette.fg
        var bg: TspColor?
        var bold = false
        var dim = false
        var italic = false
        var underline = false

        let scalars = Array(text.unicodeScalars)
        var i = 0
        var run = ""

        func flush() {
            guard !run.isEmpty else { return }
            var font = TspPalette.monoFont(size: size, weight: bold ? .semibold : .regular)
            if italic { font = TspPalette.italicFont(font) }
            var attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: dim ? fg.withAlphaComponent(0.6) : fg,
            ]
            if let bg { attrs[.backgroundColor] = bg }
            if underline { attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue }
            out.append(NSAttributedString(string: run, attributes: attrs))
            run.removeAll(keepingCapacity: true)
        }

        while i < scalars.count {
            if scalars[i].value == 0x1B, i + 1 < scalars.count, scalars[i + 1].value == 0x5B /* '[' */ {
                flush()
                i += 2
                var paramsStr = ""
                while i < scalars.count {
                    let v = scalars[i].value
                    if v >= 0x40 && v <= 0x7E {
                        if v == 0x6D /* 'm' */ {
                            let codes = paramsStr.isEmpty ? [0] : paramsStr.split(separator: ";").compactMap { Int($0) }
                            var idx = 0
                            while idx < codes.count {
                                let c = codes[idx]
                                switch c {
                                case 0:
                                    fg = TspPalette.fg; bg = nil; bold = false; dim = false; italic = false; underline = false
                                case 1: bold = true
                                case 2: dim = true
                                case 3: italic = true
                                case 4: underline = true
                                case 22: bold = false; dim = false
                                case 23: italic = false
                                case 24: underline = false
                                case 30...37: fg = ansiBasicColor(c - 30, bright: false)
                                case 39: fg = TspPalette.fg
                                case 40...47: bg = ansiBasicColor(c - 40, bright: false)
                                case 49: bg = nil
                                case 90...97: fg = ansiBasicColor(c - 90, bright: true)
                                case 100...107: bg = ansiBasicColor(c - 100, bright: true)
                                case 38, 48:
                                    let isFg = c == 38
                                    if idx + 2 < codes.count, codes[idx + 1] == 5 {
                                        let color = ansi256Color(codes[idx + 2])
                                        if isFg { fg = color } else { bg = color }
                                        idx += 2
                                    } else if idx + 4 < codes.count, codes[idx + 1] == 2 {
                                        let color = TspPalette.srgb(
                                            CGFloat(codes[idx + 2]) / 255,
                                            CGFloat(codes[idx + 3]) / 255,
                                            CGFloat(codes[idx + 4]) / 255,
                                            1
                                        )
                                        if isFg { fg = color } else { bg = color }
                                        idx += 4
                                    }
                                default: break
                                }
                                idx += 1
                            }
                        }
                        i += 1
                        break
                    }
                    paramsStr.unicodeScalars.append(scalars[i])
                    i += 1
                }
                continue
            }
            run.unicodeScalars.append(scalars[i])
            i += 1
        }
        flush()
        return out
    }

    private static func ansiBasicColor(_ idx: Int, bright: Bool) -> TspColor {
        let normal: [TspColor] = [
            TspPalette.srgb(0.12, 0.14, 0.17, 1),
            TspPalette.error,
            TspPalette.success,
            TspPalette.warning,
            TspPalette.accent,
            TspPalette.srgb(0.80, 0.50, 1.0, 1),
            TspPalette.srgb(0.25, 0.88, 0.90, 1),
            TspPalette.fg,
        ]
        let hi: [TspColor] = [
            TspPalette.dim,
            TspPalette.srgb(1.0, 0.45, 0.50, 1),
            TspPalette.srgb(0.35, 1.0, 0.68, 1),
            TspPalette.srgb(1.0, 0.85, 0.45, 1),
            TspPalette.srgb(0.40, 0.82, 1.0, 1),
            TspPalette.srgb(0.90, 0.68, 1.0, 1),
            TspPalette.srgb(0.50, 0.96, 0.98, 1),
            .white,
        ]
        let clamped = max(0, min(7, idx))
        return bright ? hi[clamped] : normal[clamped]
    }

    private static func ansi256Color(_ n: Int) -> TspColor {
        if n < 8 { return ansiBasicColor(n, bright: false) }
        if n < 16 { return ansiBasicColor(n - 8, bright: true) }
        if n >= 232 {
            let v = CGFloat(8 + (n - 232) * 10) / 255
            return TspPalette.srgb(v, v, v, 1)
        }
        let c = n - 16
        let r = c / 36
        let g = (c % 36) / 6
        let b = c % 6
        let step: (Int) -> CGFloat = { $0 == 0 ? 0 : CGFloat(55 + $0 * 40) / 255 }
        return TspPalette.srgb(step(r), step(g), step(b), 1)
    }

    /// Duration text: `short` reads `12.3s` (tenths truncated), `4m 05s`, `2h 10m`;
    /// `clock` reads `4:27`, `1:02:03`.
    static func formatDuration(_ ms: Double, clock: Bool = false) -> String {
        let clamped = ms.isFinite ? max(0, ms) : 0
        let secs = Int(clamped / 1000)
        let h = secs / 3600
        let m = (secs / 60) % 60
        let s = secs % 60
        if clock {
            return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
        }
        if secs < 60 {
            let tenths = Int(clamped / 100)
            return "\(tenths / 10).\(tenths % 10)s"
        }
        if h == 0 { return String(format: "%dm %02ds", m, s) }
        return String(format: "%dh %02dm", h, m)
    }
}

// MARK: - Directives (`:::name Title` … `:::`)

extension TspTextFormatter {
    enum MarkdownPaneKind: String, Equatable {
        case tab, column, card
    }

    /// One tab, column or card: its title (empty when none) and Markdown body.
    struct MarkdownPane: Equatable {
        var title: String
        var body: String
    }

    enum MarkdownStepStatus: String, Equatable {
        case done, failed, pending
    }

    struct MarkdownStep: Equatable {
        var status: MarkdownStepStatus
        /// Markdown after the status marker.
        var text: String
    }

    /// A `steps` directive's lists (steps) and the Markdown between them.
    enum MarkdownStepsPart: Equatable {
        case markdown(String)
        case steps([MarkdownStep])
    }

    /// A `stats` tile: `value · label` or `before → after · label` (inline Markdown pieces).
    struct MarkdownTile: Equatable {
        var from: String?
        var value: String?
        var label: String?
        /// Change from `from` to `value` in percent (same unit, nonzero `from`), when not 0.
        var delta: Int?
        /// The item's blocks after its first paragraph.
        var body: String
    }

    struct MarkdownTreeNode: Equatable {
        var label: String
        var isDirectory: Bool
        var children: [MarkdownTreeNode]
    }

    enum MarkdownDirectiveBlock: Equatable {
        /// `:::details Summary` / `:::fold`: closed, its summary toggling it.
        case details(summary: String, body: String)
        /// A tab, column or card group.
        case panes(MarkdownPaneKind, [MarkdownPane])
        case steps([MarkdownStepsPart])
        case stats(before: String, tiles: [MarkdownTile], after: String)
        case tree(before: String, nodes: [MarkdownTreeNode], after: String)
    }

    enum MarkdownDirectiveName: Equatable {
        case callout(String)
        case details, tabs, tab, columns, column, steps, stats, tree, cards, card

        /// The vocabulary entry for `name`, ASCII case-insensitively (aliases included).
        init?(_ name: Substring) {
            switch name.lowercased() {
            case "details", "fold": self = .details
            case "tabs": self = .tabs
            case "tab": self = .tab
            case "columns": self = .columns
            case "column": self = .column
            case "steps", "timeline": self = .steps
            case "stats", "metrics": self = .stats
            case "tree": self = .tree
            case "cards", "grid": self = .cards
            case "card": self = .card
            default:
                guard let kind = TspTextFormatter.calloutKind(named: name) else { return nil }
                self = .callout(kind)
            }
        }

        /// The pane kind a pane directive is, or a group directive holds.
        var paneKind: MarkdownPaneKind? {
            switch self {
            case .tab, .tabs: return .tab
            case .column, .columns: return .column
            case .card, .cards: return .card
            default: return nil
            }
        }

        var isPane: Bool { self == .tab || self == .column || self == .card }
    }

    struct MarkdownDirectiveOpener: Equatable {
        var colons: Int
        var name: MarkdownDirectiveName
        /// Empty when none.
        var title: String
    }

    private static func leadingColonCount(_ line: Substring) -> Int? {
        let count = line.prefix { $0 == ":" }.count
        return count >= 3 ? count : nil
    }

    /// The opener `rest` (a line from its first non-space) is: three or more colons, a known name
    /// ending at the line end, whitespace or `[`, then the title (`:::tip[Title]` brackets stripped).
    static func directiveOpener(_ rest: String) -> MarkdownDirectiveOpener? {
        let line = Substring(rest)
        guard let colons = leadingColonCount(line) else { return nil }
        let after = line.dropFirst(colons).drop { $0 == " " || $0 == "\t" }
        guard let first = after.first, first.isASCII, first.isLetter else { return nil }
        let name = after.prefix { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        let tail = after.dropFirst(name.count)
        if let next = tail.first, next != " ", next != "\t", next != "[" { return nil }
        guard let kind = MarkdownDirectiveName(name) else { return nil }
        let blanks = CharacterSet(charactersIn: " \t")
        var title = tail.trimmingCharacters(in: blanks)
        if title.count >= 2, title.hasPrefix("["), title.hasSuffix("]") {
            title = String(title.dropFirst().dropLast()).trimmingCharacters(in: blanks)
        }
        return MarkdownDirectiveOpener(colons: colons, name: kind, title: title)
    }

    /// The colons of the closer `rest` (a line from its first non-space) is: colons alone.
    static func directiveCloser(_ rest: String) -> Int? {
        let line = Substring(rest)
        guard let colons = leadingColonCount(line) else { return nil }
        return line.dropFirst(colons).allSatisfy { $0 == " " || $0 == "\t" } ? colons : nil
    }

    /// Which of the open directives (their colons, outermost first) a closer of `colons` closes:
    /// the innermost opened with as many, else the innermost opened with fewer.
    static func directiveCloserTarget(_ open: [Int], closing colons: Int) -> Int? {
        open.lastIndex(of: colons) ?? open.lastIndex { $0 < colons }
    }

    /// The end (exclusive) of the body starting at `start` of a directive opened with `colons`, and
    /// the line after its closer; an unclosed one runs to the end. Colon lines in fences are code.
    static func directiveBodyEnd(_ lines: [String], from start: Int, colons: Int) -> (end: Int, next: Int) {
        var open = [colons]
        var inFence = false
        var j = start
        while j < lines.count {
            let trimmed = lines[j].trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                inFence.toggle()
            } else if !inFence {
                if let opener = directiveOpener(trimmed) {
                    open.append(opener.colons)
                } else if let closing = directiveCloser(trimmed),
                          let target = directiveCloserTarget(open, closing: closing) {
                    open.removeSubrange(target...)
                    if open.isEmpty { return (j, j + 1) }
                }
            }
            j += 1
        }
        return (lines.count, lines.count)
    }

    /// `line` without up to `columns` leading columns of indentation (a tab counts 2).
    static func dedent(_ line: String, columns: Int) -> String {
        guard columns > 0 else { return line }
        var dropped = 0
        var index = line.startIndex
        while index < line.endIndex, dropped < columns, line[index] == " " || line[index] == "\t" {
            dropped += line[index] == "\t" ? 2 : 1
            index = line.index(after: index)
        }
        return String(line[index...])
    }

    /// `lines` without leading and trailing blank lines.
    static func trimmedBlankLines<C: Collection>(_ lines: C) -> [String] where C.Element == String {
        var out = Array(lines)
        while out.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { out.removeLast() }
        while out.first?.trimmingCharacters(in: .whitespaces).isEmpty == true { out.removeFirst() }
        return out
    }

    /// A top-level directive (opener, its lines and body lines) or a run of other lines.
    struct MarkdownDirectiveSegment {
        var opener: MarkdownDirectiveOpener?
        var lines: Range<Int>
        var body: Range<Int>
        /// The opener's indentation.
        var columns: Int
    }

    static func directiveSegments(_ lines: [String]) -> [MarkdownDirectiveSegment] {
        var out: [MarkdownDirectiveSegment] = []
        var textStart = 0
        var inFence = false
        var i = 0
        while i < lines.count {
            let trimmed = lines[i].trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                inFence.toggle()
            } else if !inFence, let opener = directiveOpener(trimmed) {
                if textStart < i {
                    out.append(MarkdownDirectiveSegment(opener: nil, lines: textStart..<i, body: textStart..<i, columns: 0))
                }
                let bounds = directiveBodyEnd(lines, from: i + 1, colons: opener.colons)
                out.append(MarkdownDirectiveSegment(
                    opener: opener,
                    lines: i..<bounds.next,
                    body: (i + 1)..<bounds.end,
                    columns: MarkdownListContext.leadingColumns(lines[i])
                ))
                i = bounds.next
                textStart = i
                continue
            }
            i += 1
        }
        if textStart < lines.count {
            out.append(MarkdownDirectiveSegment(
                opener: nil, lines: textStart..<lines.count, body: textStart..<lines.count, columns: 0
            ))
        }
        return out
    }

    /// The panes of a `tabs` / `columns` / `cards` body: each pane directive with the blocks after
    /// it up to the next; blocks before the first lead it. `nil` when the body holds no pane.
    static func paneGroup(_ lines: [String], kind: MarkdownPaneKind) -> [MarkdownPane]? {
        let segments = directiveSegments(lines)
        func isPane(_ segment: MarkdownDirectiveSegment) -> Bool {
            guard let name = segment.opener?.name else { return false }
            return name.isPane && name.paneKind == kind
        }
        guard let first = segments.firstIndex(where: isPane) else { return nil }
        var panes: [(title: String, parts: [[String]])] = []
        for segment in segments[first...] {
            if isPane(segment), let opener = segment.opener {
                panes.append((opener.title, [lines[segment.body].map { dedent($0, columns: segment.columns) }]))
            } else {
                panes[panes.count - 1].parts.append(Array(lines[segment.lines]))
            }
        }
        panes[0].parts.insert(contentsOf: segments[..<first].map { Array(lines[$0.lines]) }, at: 0)
        return panes.map { pane in
            MarkdownPane(
                title: pane.title,
                body: pane.parts.map { trimmedBlankLines($0).joined(separator: "\n") }
                    .filter { !$0.isEmpty }
                    .joined(separator: "\n\n")
            )
        }
    }

    // MARK: Lists inside directives

    struct MarkdownListItemSource: Equatable {
        var marker: String
        /// The text after the marker, then the item's other lines dedented to its content column.
        var lines: [String]
    }

    enum MarkdownListChunk {
        case text([String])
        case list([MarkdownListItemSource], raw: [String])

        var raw: [String] {
            switch self {
            case let .text(lines): return lines
            case let .list(_, raw): return raw
            }
        }
    }

    private static func isListItemLine(_ trimmed: String) -> Bool {
        MarkdownListContext.itemMarker(trimmed) != nil && !isHorizontalRule(trimmed)
    }

    /// `lines` split into top-level lists and the runs of other lines between them.
    static func listChunks(_ lines: [String]) -> [MarkdownListChunk] {
        var chunks: [MarkdownListChunk] = []
        var text: [String] = []
        var inFence = false
        var i = 0
        while i < lines.count {
            let trimmed = lines[i].trimmingCharacters(in: .whitespaces)
            if !inFence, MarkdownListContext.leadingColumns(lines[i]) < 4, isListItemLine(trimmed) {
                if !text.isEmpty {
                    chunks.append(.text(text))
                    text.removeAll()
                }
                let start = i
                let items = readListItems(lines, at: &i)
                chunks.append(.list(items, raw: Array(lines[start..<i])))
                continue
            }
            if trimmed.hasPrefix("```") { inFence.toggle() }
            text.append(lines[i])
            i += 1
        }
        if !text.isEmpty { chunks.append(.text(text)) }
        return chunks
    }

    /// Reads the list whose first item line is `i`, leaving `i` after the list.
    private static func readListItems(_ lines: [String], at i: inout Int) -> [MarkdownListItemSource] {
        var items: [MarkdownListItemSource] = []
        var contentCol = 0
        var inFence = false
        var afterBlank = false
        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let cols = MarkdownListContext.leadingColumns(line)
            if inFence {
                items[items.count - 1].lines.append(dedent(line, columns: contentCol))
                if trimmed.hasPrefix("```") { inFence = false }
                i += 1
                continue
            }
            if trimmed.isEmpty {
                // A blank line stays in the list only when an indented line or another item follows.
                var k = i + 1
                while k < lines.count, lines[k].trimmingCharacters(in: .whitespaces).isEmpty { k += 1 }
                guard k < lines.count else { break }
                let nextCols = MarkdownListContext.leadingColumns(lines[k])
                let nextTrimmed = lines[k].trimmingCharacters(in: .whitespaces)
                guard nextCols >= contentCol || (nextCols < 4 && isListItemLine(nextTrimmed)) else { break }
                items[items.count - 1].lines.append("")
                afterBlank = true
                i += 1
                continue
            }
            if items.isEmpty || (cols < contentCol && isListItemLine(trimmed)),
               let item = MarkdownListContext.itemMarker(trimmed) {
                items.append(MarkdownListItemSource(marker: item.marker, lines: [item.content]))
                contentCol = cols + item.marker.count + 1
                afterBlank = false
                i += 1
                continue
            }
            guard !items.isEmpty else { break }
            if cols >= contentCol {
                items[items.count - 1].lines.append(dedent(line, columns: contentCol))
                if trimmed.hasPrefix("```") { inFence = true }
                afterBlank = false
                i += 1
                continue
            }
            // A lazy continuation line of the item's paragraph.
            if !afterBlank, parseHeadingLine(trimmed) == nil, !trimmed.hasPrefix("```"), !trimmed.hasPrefix(">"),
               directiveOpener(trimmed) == nil, directiveCloser(trimmed) == nil {
                items[items.count - 1].lines.append(trimmed)
                i += 1
                continue
            }
            break
        }
        return items
    }

    /// The blocks before the first list of `lines`, its items and the blocks after it.
    static func firstListParts(_ lines: [String]) -> (before: String, items: [MarkdownListItemSource], after: String) {
        let chunks = listChunks(lines)
        for (index, chunk) in chunks.enumerated() {
            guard case let .list(items, _) = chunk else { continue }
            return (
                trimmedBlankLines(chunks[..<index].flatMap(\.raw)).joined(separator: "\n"),
                items,
                trimmedBlankLines(chunks[(index + 1)...].flatMap(\.raw)).joined(separator: "\n")
            )
        }
        return (trimmedBlankLines(lines).joined(separator: "\n"), [], "")
    }

    /// A step's status marker (`✓`/`✔`/`[x]` done, `✗`/`✘`/`[!]` failed, `○`/`[ ]` pending) and its
    /// length in characters.
    static func stepMarker(_ text: String) -> (status: MarkdownStepStatus, length: Int)? {
        if text.hasPrefix("[x]") || text.hasPrefix("[X]") { return (.done, 3) }
        if text.hasPrefix("[ ]") { return (.pending, 3) }
        if text.hasPrefix("[!]") { return (.failed, 3) }
        switch text.unicodeScalars.first {
        case "✓", "✔": return (.done, 1)
        case "✗", "✘": return (.failed, 1)
        case "○": return (.pending, 1)
        default: return nil
        }
    }

    static func parseSteps(_ lines: [String]) -> [MarkdownStepsPart] {
        listChunks(lines).compactMap { chunk in
            switch chunk {
            case let .text(text):
                let body = trimmedBlankLines(text).joined(separator: "\n")
                return body.isEmpty ? nil : .markdown(body)
            case let .list(items, _):
                return .steps(items.map(parseStep))
            }
        }
    }

    static func parseStep(_ item: MarkdownListItemSource) -> MarkdownStep {
        var first = item.lines.first ?? ""
        var status = MarkdownStepStatus.pending
        if let marker = stepMarker(first) {
            let after = first.dropFirst(marker.length)
            if after.isEmpty || after.first == " " || after.first == "\t" {
                status = marker.status
                first = String(after.drop { $0 == " " || $0 == "\t" })
            }
        }
        return MarkdownStep(status: status, text: trimmedBlankLines([first] + item.lines.dropFirst()).joined(separator: "\n"))
    }

    static func parseStatTile(_ item: MarkdownListItemSource) -> MarkdownTile {
        let paragraph = item.lines.prefix { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let body = trimmedBlankLines(item.lines.dropFirst(paragraph.count)).joined(separator: "\n")
        var value = paragraph.map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: "\n")
        var label: String?
        if let sep = value.range(of: " · ", options: .backwards) {
            label = String(value[sep.upperBound...])
            value = String(value[..<sep.lowerBound])
        }
        var from: String?
        if let arrow = [" → ", " -> "].compactMap({ value.range(of: $0) }).min(by: { $0.lowerBound < $1.lowerBound }) {
            from = String(value[..<arrow.lowerBound])
            value = String(value[arrow.upperBound...])
        }
        func piece(_ text: String?) -> String? {
            guard let trimmed = text?.trimmingCharacters(in: .whitespaces), !trimmed.isEmpty else { return nil }
            return trimmed
        }
        let before = piece(from)
        let after = piece(value)
        var delta: Int?
        if let before, let after { delta = percentDelta(from: before, to: after) }
        return MarkdownTile(from: before, value: after, label: piece(label), delta: delta, body: body)
    }

    /// `before` → `after` in percent (rounded half up) when both start with a number and the same
    /// unit and `before` is not 0; `nil` when it rounds to 0.
    static func percentDelta(from before: String, to after: String) -> Int? {
        guard let a = leadingNumber(markdownPlainText(before)), let b = leadingNumber(markdownPlainText(after)),
              a.unit.trimmingCharacters(in: .whitespaces) == b.unit.trimmingCharacters(in: .whitespaces),
              a.value != 0 else { return nil }
        let pct = ((b.value - a.value) / a.value * 100 + 0.5).rounded(.down)
        guard pct.isFinite, pct != 0 else { return nil }
        return Int(pct)
    }

    /// `[-+]?\d+(\.\d+)?` at the start of `text` and the text after it.
    private static func leadingNumber(_ text: String) -> (value: Double, unit: String)? {
        let b = Array(text.trimmingCharacters(in: .whitespaces).utf8)
        func isDigit(_ k: Int) -> Bool { k < b.count && b[k] >= 48 && b[k] <= 57 }
        var i = (b.first == UInt8(ascii: "-") || b.first == UInt8(ascii: "+")) ? 1 : 0
        let digitsStart = i
        while isDigit(i) { i += 1 }
        guard i > digitsStart else { return nil }
        // Grouping commas (`1,000`) make no number.
        if i < b.count, b[i] == UInt8(ascii: ","), isDigit(i + 1) { return nil }
        if i < b.count, b[i] == UInt8(ascii: ".") {
            var k = i + 1
            while isDigit(k) { k += 1 }
            if k > i + 1 { i = k }
        }
        guard let value = Double(String(decoding: b[..<i], as: UTF8.self)) else { return nil }
        return (value, String(decoding: b[i...], as: UTF8.self))
    }

    /// `text` without inline emphasis and code markers.
    static func markdownPlainText(_ text: String) -> String {
        text.filter { $0 != "*" && $0 != "`" && $0 != "_" }
    }

    static func parseTreeNodes(_ items: [MarkdownListItemSource]) -> [MarkdownTreeNode] {
        items.map { item in
            let label = (item.lines.first ?? "").trimmingCharacters(in: .whitespaces)
            var children: [MarkdownTreeNode] = []
            for chunk in listChunks(Array(item.lines.dropFirst())) {
                if case let .list(kids, _) = chunk {
                    children = parseTreeNodes(kids)
                    break
                }
            }
            let isDirectory = !children.isEmpty
                || markdownPlainText(label).trimmingCharacters(in: .whitespaces).hasSuffix("/")
            return MarkdownTreeNode(label: label, isDirectory: isDirectory, children: children)
        }
    }

    // MARK: Diff fences

    /// One file's part of a ```` ```diff ```` fence: its path and its hunk lines (headers dropped).
    struct MarkdownDiffFile: Equatable {
        var path: String?
        var text: String
    }

    private static func isDiffHeader(_ line: String) -> Bool {
        ["diff ", "index ", "--- ", "+++ ", "new file", "deleted file", "similarity", "rename"]
            .contains { line.hasPrefix($0) }
    }

    private static func diffHeaderPath(_ line: String, marker: String, prefix: String) -> String? {
        guard line.hasPrefix(marker) else { return nil }
        var path = String(line.dropFirst(marker.count).split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
        path = path.trimmingCharacters(in: .whitespaces)
        if path.hasPrefix(prefix) { path.removeFirst(prefix.count) }
        return path.isEmpty ? nil : path
    }

    private static func diffSectionPath(_ header: [String]) -> String? {
        let plus = header.lazy.compactMap { diffHeaderPath($0, marker: "+++ ", prefix: "b/") }.first
        if plus == "/dev/null" {
            return header.lazy.compactMap { diffHeaderPath($0, marker: "--- ", prefix: "a/") }.first
        }
        if let plus { return plus }
        return header.lazy.compactMap { line -> String? in
            guard line.hasPrefix("diff --git "), let at = line.range(of: " b/", options: .backwards) else { return nil }
            let path = String(line[at.upperBound...])
            return path.isEmpty ? nil : path
        }.first
    }

    /// The file sections of diff fence `text` (a section starts at each `diff ` line, and at a
    /// `--- ` line right before a `+++ ` one after a hunk); `path` (the info string's second word)
    /// names the first. Empty when the text adds and deletes nothing (it draws as code then).
    static func markdownDiffFiles(path: String?, text: String) -> [MarkdownDiffFile] {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var files: [(header: [String], body: [String])] = []
        var header: [String] = []
        var body: [String] = []
        var inHunk = false
        var changed = false
        for (k, line) in lines.enumerated() {
            let nextPlus = k + 1 < lines.count && lines[k + 1].hasPrefix("+++ ")
            let startsFile = line.hasPrefix("diff ") || (inHunk && line.hasPrefix("--- ") && nextPlus)
            if startsFile, inHunk || !header.isEmpty {
                files.append((header, body))
                header = []
                body = []
                inHunk = false
            }
            if startsFile || (!inHunk && isDiffHeader(line)) {
                header.append(line)
                continue
            }
            inHunk = true
            if line.hasPrefix("@@") || line.hasPrefix("+") || line.hasPrefix("-") { changed = true }
            body.append(line)
        }
        files.append((header, body))
        guard changed else { return [] }
        return files
            .filter { !$0.body.isEmpty || !$0.header.isEmpty }
            .enumerated()
            .map { index, file in
                MarkdownDiffFile(
                    path: (index == 0 ? path : nil) ?? diffSectionPath(file.header),
                    text: trimmedBlankLines(file.body).joined(separator: "\n")
                )
            }
    }
}

// MARK: - File locations (`src/a.rs:42`, `a.ts#L4`)

extension TspTextFormatter {
    /// A file location: the path as written and its position.
    struct MarkdownLocation: Equatable {
        var path: String
        var line: Int?
        var column: Int?
        var endLine: Int?
    }

    private static func isPathByte(_ c: UInt8) -> Bool {
        (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122)
            || c == UInt8(ascii: "_") || c == UInt8(ascii: ".") || c == UInt8(ascii: "@")
            || c == UInt8(ascii: "+") || c == UInt8(ascii: "-")
    }

    private static func isAsciiLetter(_ c: UInt8) -> Bool { (c >= 65 && c <= 90) || (c >= 97 && c <= 122) }

    /// 1–7 digits at `at` of `b` and the offset after them.
    private static func locationNumber(_ b: [UInt8], _ at: Int) -> (value: Int, end: Int)? {
        var i = at
        while i < b.count, i - at < 8, b[i] >= 48, b[i] <= 57 { i += 1 }
        guard (1...7).contains(i - at) else { return nil }
        return (b[at..<i].reduce(0) { $0 * 10 + Int($1 - 48) }, i)
    }

    /// The location at byte `at` of `b` whose end `ends` accepts. PATH is an optional `/`, `~/` or
    /// repeated `./` / `../` prefix, then segments of `[A-Za-z0-9_.@+-]` joined by `/`; then `:LINE`
    /// (`:COL`, `-END`, `–END`) or `#LLINE` (`CCOL`, `-LEND`). With a position the path holds a `/` or
    /// an extension; without one it needs both.
    private static func readLocation(_ b: [UInt8], at: Int, ends: (Int) -> Bool) -> (MarkdownLocation, Int)? {
        let n = b.count
        let slashByte = UInt8(ascii: "/"), dotByte = UInt8(ascii: ".")
        var i = at
        var slash = false
        if i < n, b[i] == slashByte {
            i += 1
            slash = true
        } else if i + 1 < n, b[i] == UInt8(ascii: "~"), b[i + 1] == slashByte {
            i += 2
            slash = true
        } else {
            while true {
                if i + 1 < n, b[i] == dotByte, b[i + 1] == slashByte {
                    i += 2
                } else if i + 2 < n, b[i] == dotByte, b[i + 1] == dotByte, b[i + 2] == slashByte {
                    i += 3
                } else {
                    break
                }
                slash = true
            }
        }
        let firstSegment = i
        var segment = i
        while true {
            segment = i
            while i < n, isPathByte(b[i]) { i += 1 }
            if i == segment { return nil }
            if i + 1 < n, b[i] == slashByte, isPathByte(b[i + 1]) {
                i += 1
                slash = true
            } else {
                break
            }
        }
        var pathEnd = i
        func hasExtension(_ end: Int) -> Bool {
            var dot = end - 1
            while dot > segment, b[dot] != dotByte { dot -= 1 }
            guard dot > segment, b[dot] == dotByte, end - dot - 1 >= 1, end - dot - 1 <= 12 else { return false }
            return isAsciiLetter(b[dot + 1]) && b[(dot + 1)..<end].allSatisfy { isAsciiLetter($0) || ($0 >= 48 && $0 <= 57) }
        }
        func found(_ end: Int, line: Int?, column: Int? = nil, endLine: Int? = nil) -> (MarkdownLocation, Int) {
            let path = String(decoding: b[at..<pathEnd], as: UTF8.self)
            return (MarkdownLocation(path: path, line: line, column: column, endLine: endLine), end)
        }
        if slash || hasExtension(pathEnd), pathEnd < n {
            if b[pathEnd] == UInt8(ascii: ":"), let number = locationNumber(b, pathEnd + 1), number.value >= 1 {
                let line = number.value, afterLine = number.end
                if afterLine < n, b[afterLine] == UInt8(ascii: ":"),
                   let column = locationNumber(b, afterLine + 1), ends(column.end) {
                    return found(column.end, line: line, column: column.value)
                }
                var dash = 0
                if afterLine < n, b[afterLine] == UInt8(ascii: "-") {
                    dash = 1
                } else if afterLine + 2 < n, b[afterLine] == 0xE2, b[afterLine + 1] == 0x80, b[afterLine + 2] == 0x93 {
                    dash = 3
                }
                if dash > 0, let last = locationNumber(b, afterLine + dash), ends(last.end) {
                    return found(last.end, line: line, endLine: last.value)
                }
                if ends(afterLine) { return found(afterLine, line: line) }
            } else if b[pathEnd] == UInt8(ascii: "#"), pathEnd + 1 < n, b[pathEnd + 1] == UInt8(ascii: "L"),
                      let number = locationNumber(b, pathEnd + 2), number.value >= 1 {
                let line = number.value, afterLine = number.end
                if afterLine < n, b[afterLine] == UInt8(ascii: "C"),
                   let column = locationNumber(b, afterLine + 1), ends(column.end) {
                    return found(column.end, line: line, column: column.value)
                }
                if afterLine < n, b[afterLine] == UInt8(ascii: "-") {
                    var start = afterLine + 1
                    if start < n, b[start] == UInt8(ascii: "L") { start += 1 }
                    if let last = locationNumber(b, start), ends(last.end) {
                        return found(last.end, line: line, endLine: last.value)
                    }
                }
                if ends(afterLine) { return found(afterLine, line: line) }
            }
        }
        // A bare path: a separator and an extension (trailing dots are punctuation).
        guard slash else { return nil }
        while pathEnd > segment + 1, b[pathEnd - 1] == dotByte { pathEnd -= 1 }
        guard hasExtension(pathEnd), ends(pathEnd) else { return nil }
        // `www.example.com/a.html` is a web address.
        if b[firstSegment...].starts(with: Array("www.".utf8)) { return nil }
        return found(pathEnd, line: nil)
    }

    /// `text` as a whole, when it is a file location (a code span's text).
    static func markdownLocation(_ text: String) -> MarkdownLocation? {
        let b = Array(text.utf8)
        guard !b.isEmpty else { return nil }
        return readLocation(b, at: 0) { $0 == b.count }?.0
    }

    private static func isLocationRightBoundary(_ c: UInt8) -> Bool {
        switch c {
        case UInt8(ascii: " "), UInt8(ascii: "\t"), UInt8(ascii: "\n"), UInt8(ascii: "\r"),
             UInt8(ascii: ")"), UInt8(ascii: "]"), UInt8(ascii: "\""), UInt8(ascii: "'"),
             UInt8(ascii: ","), UInt8(ascii: "."), UInt8(ascii: ";"), UInt8(ascii: ":"),
             UInt8(ascii: "!"), UInt8(ascii: "?"):
            return true
        default:
            return false
        }
    }

    /// The location starting at byte `at` of prose `b`, between a left boundary (start, whitespace,
    /// `(`, `[`, `"`, `'`) and a right one (end, whitespace, closing punctuation), with its end.
    private static func bareLocation(_ b: [UInt8], at: Int) -> (MarkdownLocation, Int)? {
        if at > 0 {
            switch b[at - 1] {
            case UInt8(ascii: " "), UInt8(ascii: "\t"), UInt8(ascii: "\n"), UInt8(ascii: "("),
                 UInt8(ascii: "["), UInt8(ascii: "\""), UInt8(ascii: "'"):
                break
            default:
                return nil
            }
        }
        return readLocation(b, at: at) { $0 == b.count || isLocationRightBoundary(b[$0]) }
    }

    /// A run of prose (UTF-8 offsets): plain text, a mark placeholder or a file location.
    enum MarkdownProseToken: Equatable {
        case text(Range<Int>)
        case mark(Int)
        case location(Range<Int>, MarkdownLocation)
    }

    static func proseTokens(_ b: [UInt8]) -> [MarkdownProseToken] {
        var out: [MarkdownProseToken] = []
        var runStart = 0
        var p = 0
        while p < b.count {
            let c = b[p]
            if c == 0xF4, let index = markPlaceholderIndex(b, at: p) {
                if runStart < p { out.append(.text(runStart..<p)) }
                out.append(.mark(index))
                p += 4
                runStart = p
                continue
            }
            if c < 0x80, isPathByte(c) || c == UInt8(ascii: "/") || c == UInt8(ascii: "~"),
               let match = bareLocation(b, at: p) {
                if runStart < p { out.append(.text(runStart..<p)) }
                out.append(.location(p..<match.1, match.0))
                p = match.1
                runStart = p
                continue
            }
            p += 1
        }
        if runStart < b.count { out.append(.text(runStart..<b.count)) }
        return out
    }

    /// The file locations in prose `text`, as written.
    static func proseLocations(in text: String) -> [String] {
        let b = Array(text.utf8)
        return proseTokens(b).compactMap { token in
            guard case let .location(range, _) = token else { return nil }
            return String(decoding: b[range], as: UTF8.self)
        }
    }

    /// Appends prose run `s`: text with attachment glyphs, mark chips and location chips.
    static func appendProse(
        _ s: Substring,
        to out: NSMutableAttributedString,
        attributes: [NSAttributedString.Key: Any],
        font: TspFont,
        size: CGFloat,
        sans: Bool
    ) {
        let mayHold = s.utf8.contains {
            $0 == UInt8(ascii: "/") || $0 == UInt8(ascii: ":") || $0 == UInt8(ascii: "#") || $0 == 0xF4
        }
        guard mayHold else {
            out.append(attributedStringReplacingAttachmentGlyphs(String(s), attributes: attributes, font: font))
            return
        }
        let b = Array(s.utf8)
        for token in proseTokens(b) {
            switch token {
            case let .text(range):
                out.append(attributedStringReplacingAttachmentGlyphs(
                    String(decoding: b[range], as: UTF8.self), attributes: attributes, font: font
                ))
            case let .mark(index):
                out.append(markChip(index, size: size, sans: sans))
            case let .location(range, location):
                out.append(locationChip(String(decoding: b[range], as: UTF8.self), location: location, size: size))
            }
        }
    }

    /// Where `location` opens: an absolute file URL of its path (relative paths under `cwd`), without
    /// the position; `nil` for a relative path without `cwd`.
    static func locationURL(_ location: MarkdownLocation, cwd: String?) -> URL? {
        var path = location.path
        if path.hasPrefix("~/") {
            path = NSHomeDirectory() + path.dropFirst()
        } else if !path.hasPrefix("/") {
            guard let cwd, !cwd.isEmpty else { return nil }
            path = (cwd as NSString).appendingPathComponent(path)
        }
        var components = URLComponents()
        components.scheme = "file"
        components.host = ""
        components.path = (path as NSString).standardizingPath
        return components.url
    }

    /// U+2060 WORD JOINER: forbids a line break where it stands and draws nothing.
    static let wordJoiner = "\u{2060}"

    static func removingJoiners(_ text: String) -> String {
        text.replacingOccurrences(of: wordJoiner, with: "")
    }

    /// A file location: inline code font in light link blue, one run, its path (without the
    /// position) as tooltip; a link to the file, or to `cterm-md://copy` when no folder resolves a
    /// relative path.
    /// A joiner after each `/` and `-` (where lines may break) keeps the path on one line; a path
    /// wider than the line still breaks, at the edge.
    static func locationChip(_ text: String, location: MarkdownLocation, size: CGFloat) -> NSAttributedString {
        var joined = ""
        joined.reserveCapacity(text.utf8.count + 8)
        for (i, ch) in zip(text.indices, text) {
            joined.append(ch)
            if (ch == "/" || ch == "-"), text.index(after: i) != text.endIndex { joined += wordJoiner }
        }
        let out = NSMutableAttributedString(string: joined, attributes: [
            .font: TspPalette.monoFont(size: max(10.5, size - 0.5), weight: .light),
            .foregroundColor: TspPalette.link,
            .paragraphStyle: TspPalette.bodyParagraphStyle(),
        ])
        let range = NSRange(location: 0, length: out.length)
        out.addAttribute(.tspToolTip, value: location.path, range: range)
        out.addAttribute(.link, value: locationURL(location, cwd: markdownContext.cwd) ?? copyLinkURL, range: range)
        return out
    }

    /// The link of a location chip that can only be copied.
    static let copyLinkURL = URL(string: "cterm-md://copy")!
}

// MARK: - `md` marks, inline tags and node context

extension TspTextFormatter {
    /// What the `md` node being drawn lends its prose: its `marks`, its folder, its id.
    struct MarkdownContext: Sendable {
        var marks: [TspValue] = []
        /// Absolute folder relative file locations resolve under.
        var cwd: String?
        var nodeId = ""
        var surfaceId: String?
        /// Lowercased URL schemes routed back to the program via `action` `link` (`md.p.links`).
        var linkSchemes: Set<String> = []

        func linkTarget(for href: String) -> Any {
            guard !linkSchemes.isEmpty,
                  let colon = href.firstIndex(of: ":"),
                  colon > href.startIndex else { return href }
            let scheme = String(href[..<colon]).lowercased()
            guard linkSchemes.contains(scheme),
                  let routed = TspTextFormatter.markdownActionURL("link", [
                      ("href", href),
                      ("node", nodeId),
                      ("surface", surfaceId),
                  ]) else { return href }
            return routed
        }
    }

    /// The context of the `md` node being drawn (main thread only; see `withMarkdownContext`).
    nonisolated(unsafe) static var markdownContext = MarkdownContext()

    static func withMarkdownContext<R>(_ context: MarkdownContext, _ body: () throws -> R) rethrows -> R {
        let saved = markdownContext
        markdownContext = context
        defer { markdownContext = saved }
        return try body()
    }

    /// First scalar of the Plane-16 private use range standing for mark `n` (`0x100000 + n`).
    private static let markPlaceholderBase: UInt32 = 0x100000

    /// The mark index of the placeholder scalar at byte `at` of `b` (UTF-8 `F4 8x xx xx`).
    private static func markPlaceholderIndex(_ b: [UInt8], at p: Int) -> Int? {
        guard p + 3 < b.count, b[p] == 0xF4, b[p + 1] & 0xF0 == 0x80 else { return nil }
        let scalar = (UInt32(b[p] & 0x07) << 18) | (UInt32(b[p + 1] & 0x3F) << 12)
            | (UInt32(b[p + 2] & 0x3F) << 6) | UInt32(b[p + 3] & 0x3F)
        let index = Int(scalar - markPlaceholderBase)
        return index < markdownContext.marks.count ? index : nil
    }

    /// `text` with each mark's text replaced by a placeholder scalar the prose renderer draws as
    /// the mark. A mark's `from`/`to` (UTF-16 offsets) place it; one without them stands wherever
    /// its text occurs (the earliest match at each point, the longest on a tie).
    static func placingMarks(_ marks: [TspValue], in text: String) -> String {
        guard !marks.isEmpty else { return text }
        let units = Array(text.utf16)
        var placed: [(from: Int, to: Int, index: Int)] = []
        var loose: [(index: Int, units: [UInt16])] = []
        for (index, mark) in marks.enumerated() {
            guard let label = mark["t"]?.stringValue, !label.isEmpty else { continue }
            if let from = mark["from"]?.intValue, let to = mark["to"]?.intValue, from >= 0, to > from, to <= units.count {
                placed.append((from, to, index))
            } else {
                loose.append((index, Array(label.utf16)))
            }
        }
        placed.sort { $0.from < $1.from }
        var fixed: [(from: Int, to: Int, index: Int)] = []
        for mark in placed where fixed.last.map({ mark.from >= $0.to }) ?? true {
            fixed.append(mark)
        }
        var all = fixed
        if !loose.isEmpty {
            var next = 0
            var i = 0
            while i < units.count {
                while next < fixed.count, fixed[next].to <= i { next += 1 }
                if next < fixed.count, fixed[next].from <= i {
                    i = fixed[next].to
                    continue
                }
                let limit = next < fixed.count ? fixed[next].from : units.count
                var best: (index: Int, length: Int)?
                for mark in loose where mark.units.count > (best?.length ?? 0) && i + mark.units.count <= limit {
                    if units[i..<(i + mark.units.count)].elementsEqual(mark.units) {
                        best = (mark.index, mark.units.count)
                    }
                }
                if let best {
                    all.append((i, i + best.length, best.index))
                    i += best.length
                } else {
                    i += 1
                }
            }
            all.sort { $0.from < $1.from }
        }
        guard !all.isEmpty else { return text }
        var out: [UInt16] = []
        out.reserveCapacity(units.count)
        var cursor = 0
        for mark in all {
            out.append(contentsOf: units[cursor..<mark.from])
            if let scalar = Unicode.Scalar(markPlaceholderBase + UInt32(mark.index)) {
                out.append(contentsOf: Character(scalar).utf16)
            }
            cursor = mark.to
        }
        out.append(contentsOf: units[cursor...])
        return String(decoding: out, as: UTF16.self)
    }

    /// `text` with mark placeholders back to the marks' text (code, link text).
    static func restoringMarkPlaceholders(_ text: String) -> String {
        let marks = markdownContext.marks
        guard !marks.isEmpty, text.unicodeScalars.contains(where: { $0.value >= markPlaceholderBase }) else { return text }
        var out = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            let index = Int(scalar.value) - Int(markPlaceholderBase)
            if index >= 0, index < marks.count, let label = marks[index]["t"]?.stringValue {
                out.append(contentsOf: label.unicodeScalars)
            } else {
                out.append(scalar)
            }
        }
        return String(out)
    }

    /// The id of a fleet chip's `agent://<id>` / `job://<id>` href.
    static func fleetThreadId(_ href: String) -> String? {
        for scheme in ["agent://", "job://"] where href.hasPrefix(scheme) {
            let id = String(href.dropFirst(scheme.count))
            return id.isEmpty ? nil : id
        }
        return nil
    }

    /// A fleet chip's status glyph and color.
    static func fleetStatusStyle(_ status: String?) -> (glyph: String, color: TspColor) {
        switch status {
        case "failed": return ("✗", TspPalette.error)
        case "queued": return ("○", TspPalette.dim)
        case "running": return ("◐", TspPalette.pending)
        case "done": return ("✓", TspPalette.success)
        case "stopped": return ("■", TspPalette.muted)
        default: return ("●", TspPalette.info)
        }
    }

    /// `cterm-md://<action>?…`: a link the surface view handles itself.
    static func markdownActionURL(_ action: String, _ query: [(String, String?)]) -> URL? {
        var components = URLComponents()
        components.scheme = "cterm-md"
        components.host = action
        components.queryItems = query.compactMap { name, value in value.map { URLQueryItem(name: name, value: $0) } }
        return components.url
    }

    private static func hexColor(_ text: String) -> TspColor? {
        var hex = text.hasPrefix("#") ? String(text.dropFirst()) : text
        if hex.count == 3 { hex = hex.map { "\($0)\($0)" }.joined() }
        guard hex.count == 6, let value = UInt32(hex, radix: 16) else { return nil }
        return TspPalette.srgb(
            CGFloat((value >> 16) & 0xFF) / 255,
            CGFloat((value >> 8) & 0xFF) / 255,
            CGFloat(value & 0xFF) / 255,
            1
        )
    }

    /// Mark `index` of the current `md` node drawn as a chip in its span style: a fleet chip
    /// (`agent://` / `job://` href) shows its status and sends `fleet.thread`; a mark with an
    /// `expansion` opens the full text; another `href` is a link.
    static func markChip(_ index: Int, size: CGFloat, sans: Bool) -> NSAttributedString {
        let context = markdownContext
        guard index < context.marks.count, var mark = context.marks[index].objectValue,
              let label = mark["t"]?.stringValue else { return NSAttributedString() }
        let fleetId = mark["href"]?.stringValue.flatMap(fleetThreadId)
        let expands = mark["expansion"]?.stringValue?.isEmpty == false
        let href = mark["href"]?.stringValue
        mark["href"] = nil
        let status = fleetId.map { _ in fleetStatusStyle(mark["status"]?.stringValue) }
        if let status { mark["t"] = .string("\(status.glyph) \(label)") }
        let text = NSMutableAttributedString(attributedString: attributedString(
            forSpans: [.object(mark)], sans: sans, baseSize: size - 0.5
        ))
        let textRange = NSRange(location: 0, length: text.length)
        guard textRange.length > 0 else { return text }
        let tint = status?.color ?? mark["fg"]?.stringValue.flatMap(hexColor)
        if let tint {
            text.addAttribute(.foregroundColor, value: tint, range: textRange)
        }
        text.removeAttribute(.paragraphStyle, range: textRange)
        // A pill image: link styling would repaint text chips in the system link color.
        let textSize = text.size()
        let height = ceil(textSize.height + 3)
        let width = ceil(textSize.width + 12)
        let fill = (tint ?? TspPalette.fg).withAlphaComponent(0.13)
        let image = TspPalette.renderPillImage(
            size: CGSize(width: width, height: height),
            cornerRadius: 5,
            fill: fill
        ) { rect in
            text.draw(at: CGPoint(x: 6, y: (rect.height - textSize.height) / 2))
        }
        let attachment = NSTextAttachment()
        attachment.image = image
        let font = TspPalette.bodyFont(sans: sans, size: size)
        attachment.bounds = CGRect(x: 0, y: TspPalette.centeredAttachmentY(height: height, font: font), width: width, height: height)
        let chip = NSMutableAttributedString(attachment: attachment)
        let range = NSRange(location: 0, length: chip.length)
        chip.addAttribute(.tspToolTip, value: label, range: range)
        let action: URL?
        if let fleetId {
            action = markdownActionURL("fleet", [("id", fleetId), ("node", context.nodeId), ("surface", context.surfaceId)])
        } else if expands {
            action = markdownActionURL("expand", [("node", context.nodeId), ("mark", String(index)), ("surface", context.surfaceId)])
        } else {
            action = href.flatMap { URL(string: $0) }
        }
        if let action {
            chip.addAttribute(.link, value: action, range: range)
        }
        if let tip = mark["hovercard"]?.stringValue ?? mark["hovercard"]?["text"]?.stringValue {
            chip.addAttribute(.tspToolTip, value: tip, range: range)
        }
        return chip
    }

    /// The end of an `[INFERENCE]` tag (ASCII case-insensitive) whose `[` is at `start`, unless a
    /// link takes it (`(` or `[` follows) or it opens a reference definition (`:` follows).
    static func inferenceTagEnd(in text: String, at start: String.Index) -> String.Index? {
        var index = text.index(after: start)
        for expected in "inference]" {
            guard index < text.endIndex, text[index].lowercased() == String(expected) else { return nil }
            index = text.index(after: index)
        }
        if index < text.endIndex, text[index] == "(" || text[index] == "[" || text[index] == ":" { return nil }
        return index
    }

    /// Only touched from rendering on the main thread.
    nonisolated(unsafe) private static var inferencePillCache: [CGFloat: TspImage] = [:]

    /// A small warning-tone pill (an icon, then "inference") for an `[INFERENCE]` tag.
    static func inferencePill(size: CGFloat) -> NSAttributedString {
        let pillFont = TspPalette.bodyFont(size: max(9, size - 2.5), weight: .medium)
        let height = ceil(pillFont.pointSize + 6)
        let image: TspImage
        if let cached = inferencePillCache[height] {
            image = cached
        } else {
            let tone = TspPalette.warning
            let textAttrs: [NSAttributedString.Key: Any] = [.font: pillFont, .foregroundColor: tone]
            let label = "inference" as NSString
            let textSize = label.size(withAttributes: textAttrs)
            let iconSide = ceil(pillFont.pointSize)
            let icon = TspPalette.symbolImage(
                named: "exclamationmark.triangle",
                pointSize: pillFont.pointSize - 1,
                weight: .medium,
                color: tone
            )
            let width = ceil(6 + iconSide + 3 + textSize.width + 7)
            image = TspPalette.renderPillImage(
                size: CGSize(width: width, height: height),
                cornerRadius: height / 2,
                fill: tone.withAlphaComponent(0.14),
                stroke: tone.withAlphaComponent(0.35)
            ) { rect in
                if let icon {
                    let iconHeight = min(iconSide, icon.size.height)
                    let iconWidth = icon.size.height > 0 ? icon.size.width / icon.size.height * iconHeight : iconHeight
                    icon.draw(in: CGRect(x: 6, y: (rect.height - iconHeight) / 2, width: iconWidth, height: iconHeight))
                }
                label.draw(at: CGPoint(x: 6 + iconSide + 3, y: (rect.height - textSize.height) / 2), withAttributes: textAttrs)
            }
            inferencePillCache[height] = image
        }
        let attachment = NSTextAttachment()
        attachment.image = image
        let font = TspPalette.bodyFont(size: size)
        attachment.bounds = CGRect(x: 0, y: TspPalette.centeredAttachmentY(height: height, font: font), width: image.size.width, height: height)
        let out = NSMutableAttributedString(attachment: attachment)
        out.addAttribute(.tspToolTip, value: "[INFERENCE]", range: NSRange(location: 0, length: out.length))
        return out
    }

    // MARK: - Full-Response Markdown Extraction

    /// Extracts the full markdown text for `copy-answer`, `copy-message`, `btw-copy`, or `copy`
    /// directly from a `TspDocument` so clicking a response/message copy button populates the
    /// clipboard synchronously with complete markdown (including fenced code blocks, diffs,
    /// tables, and sections) while excluding thinking, tool chrome, and usage metadata.
    static func copyMarkdown(forAction actionName: String, node: TspNode, in doc: TspDocument) -> String? {
        let liveNode = doc.node(node.id) ?? node
        if let direct = liveNode.props["text"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
           !direct.isEmpty {
            return direct
        }

        func findAncestor(matching predicate: (TspNode) -> Bool) -> TspNode? {
            var cur: TspNode? = liveNode
            while let candidate = cur {
                if predicate(candidate) { return candidate }
                cur = candidate.parentId.flatMap { doc.node($0) }
            }
            return nil
        }

        let effectiveAction: String
        if actionName == "copy" || actionName == "click" || actionName.contains("copy") {
            if actionName == "copy-answer" || actionName == "copy-message" || actionName == "btw-copy" {
                effectiveAction = actionName
            } else if liveNode.role == "omp.turn.copy" || findAncestor(matching: { $0.role == "omp.turn.usage" }) != nil {
                effectiveAction = "copy-answer"
            } else if liveNode.role == "omp.user.tool" || findAncestor(matching: { $0.role == "omp.user.tools" }) != nil {
                effectiveAction = "copy-message"
            } else {
                effectiveAction = "copy-auto"
            }
        } else {
            effectiveAction = actionName
        }

        let container: TspNode?
        switch effectiveAction {
        case "copy-answer":
            container = findAncestor {
                $0.role == "omp.assistant" || $0.role == "omp.assistant.rewound"
            } ?? findAncestor { $0.role?.hasPrefix("omp.btw") == true || $0.kind == "card" }
        case "copy-message":
            container = findAncestor {
                $0.role == "omp.user" || $0.role == "omp.user.synthetic" || $0.props["tone"]?.stringValue == "user"
            }
        case "btw-copy":
            container = findAncestor { $0.kind == "card" || ($0.role?.hasPrefix("omp.btw") == true) }
        case "copy-auto":
            container = findAncestor {
                $0.role == "omp.assistant"
                    || $0.role == "omp.assistant.rewound"
                    || $0.role == "omp.user"
                    || $0.role == "omp.user.synthetic"
                    || $0.props["tone"]?.stringValue == "user"
                    || $0.role?.hasPrefix("omp.btw") == true
                    || $0.kind == "card"
            }
        default:
            container = nil
        }
        guard let container else { return nil }

        var parts: [String] = []
        collectMarkdown(from: container, in: doc, into: &parts)
        let joined = parts.joined(separator: "\n\n")
        return joined.isEmpty ? nil : joined
    }

    private static func fencedCodeBlock(_ body: String, language: String = "") -> String {
        let trimmed = body.trimmingCharacters(in: .newlines)
        guard !trimmed.isEmpty else { return "" }
        var fence = "```"
        while trimmed.contains(fence) {
            fence += "`"
        }
        let lang = language.trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(fence)\(lang)\n\(trimmed)\n\(fence)"
    }

    private static func markdownTable(from node: TspNode) -> String? {
        let headerValues = node.props["cols"]?.arrayValue
            ?? node.props["columns"]?.arrayValue
            ?? node.props["headers"]?.arrayValue
            ?? []
        let headers: [String] = headerValues.map { col in
            if let s = col.stringValue { return s }
            if let obj = col.objectValue {
                return obj["label"]?.textValue ?? obj["title"]?.textValue ?? obj["text"]?.textValue ?? ""
            }
            return col.textValue ?? ""
        }
        let rowValues = node.props["rows"]?.arrayValue ?? []
        let rows: [[String]] = rowValues.compactMap { rowVal in
            guard let cells = rowVal.arrayValue else { return nil }
            return cells.map { $0.textValue ?? "" }
        }
        let colCount = max(headers.count, rows.map(\.count).max() ?? 0)
        guard colCount > 0 else { return nil }

        func escapeCell(_ raw: String) -> String {
            raw.replacingOccurrences(of: "|", with: "\\|")
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespaces)
        }
        func formatRow(_ cells: [String]) -> String {
            let padded = (0..<colCount).map { idx in
                escapeCell(idx < cells.count ? cells[idx] : "")
            }
            return "| " + padded.joined(separator: " | ") + " |"
        }

        var lines: [String] = []
        let effectiveHeaders = headers.isEmpty ? Array(repeating: "", count: colCount) : headers
        lines.append(formatRow(effectiveHeaders))
        lines.append("| " + Array(repeating: "---", count: colCount).joined(separator: " | ") + " |")
        for row in rows {
            lines.append(formatRow(row))
        }
        return lines.joined(separator: "\n")
    }

    private static func plainText(of node: TspNode) -> String {
        if let spans = node.props["spans"]?.arrayValue, !spans.isEmpty {
            return spans.compactMap { $0["t"]?.stringValue }.joined()
        }
        return node.props["text"]?.stringValue ?? ""
    }

    private static func collectMarkdown(from current: TspNode, in doc: TspDocument, into parts: inout [String]) {
        for cid in current.children {
            guard let child = doc.node(cid), !child.isHidden else { continue }
            if let role = child.role,
               role == "omp.turn.usage"
                || role == "omp.turn.copy"
                || role == "omp.user.tools"
                || role == "omp.user.tool"
                || role == "omp.user.time"
                || role == "omp.user.images"
                || role == "omp.error.actions"
                || role == "omp.assistant.rewound-tag"
                || role == "omp.btw.copied"
                || role.hasPrefix("omp.assistant.request")
                || role.hasPrefix("omp.thinking")
                || role.hasPrefix("omp.tool") {
                continue
            }
            switch child.kind {
            case "md":
                let text = (child.props["text"]?.stringValue ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { parts.append(text) }
            case "text":
                let text = plainText(of: child)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { parts.append(text) }
            case "code":
                let body = child.props["text"]?.stringValue ?? ""
                let lang = child.props["lang"]?.stringValue ?? ""
                let fenced = fencedCodeBlock(body, language: lang)
                if !fenced.isEmpty { parts.append(fenced) }
            case "shell":
                let cmd = child.props["cmd"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let out = child.props["text"]?.stringValue?.trimmingCharacters(in: .newlines) ?? ""
                let combined = [cmd.isEmpty ? nil : "$ \(cmd)", out.isEmpty ? nil : out]
                    .compactMap { $0 }
                    .joined(separator: "\n")
                let fenced = fencedCodeBlock(combined, language: "sh")
                if !fenced.isEmpty { parts.append(fenced) }
            case "diff":
                let body: String
                if let text = child.props["text"]?.stringValue, !text.isEmpty {
                    body = text
                } else if let lines = child.props["lines"]?.arrayValue {
                    body = lines.compactMap(\.textValue).joined(separator: "\n")
                } else {
                    body = ""
                }
                let fenced = fencedCodeBlock(body, language: "diff")
                if !fenced.isEmpty { parts.append(fenced) }
            case "table":
                if let table = markdownTable(from: child) {
                    parts.append(table)
                }
            case "kv":
                if let items = child.props["items"]?.arrayValue {
                    let lines = items.compactMap { item -> String? in
                        let k = item["k"]?.textValue ?? item["key"]?.textValue ?? item["label"]?.textValue ?? ""
                        let v = item["v"]?.textValue ?? item["value"]?.textValue ?? item["text"]?.textValue ?? ""
                        guard !k.isEmpty || !v.isEmpty else { return nil }
                        return k.isEmpty ? v : "\(k): \(v)"
                    }
                    if !lines.isEmpty { parts.append(lines.joined(separator: "\n")) }
                }
            case "stats":
                if let items = child.props["items"]?.arrayValue {
                    let lines = items.compactMap { item -> String? in
                        let label = item["label"]?.textValue ?? ""
                        let val = item["value"]?.textValue ?? ""
                        guard !label.isEmpty || !val.isEmpty else { return nil }
                        return label.isEmpty ? val : "\(val) · \(label)"
                    }
                    if !lines.isEmpty { parts.append(lines.joined(separator: "\n")) }
                }
            case "rows":
                if let rows = child.props["rows"]?.arrayValue {
                    let lines = rows.compactMap { row -> String? in
                        if let cells = row.arrayValue {
                            let s = cells.compactMap(\.textValue).joined(separator: "  ")
                            return s.isEmpty ? nil : s
                        }
                        return row.textValue
                    }
                    if !lines.isEmpty { parts.append(lines.joined(separator: "\n")) }
                }
            case "ansi":
                let raw = child.props["text"]?.stringValue ?? ""
                let stripped = raw
                    .replacingOccurrences(of: #"\u{1B}\[[0-9;?]*[ -/]*[@-~]"#, with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !stripped.isEmpty { parts.append(stripped) }
            case "json":
                if let val = child.props["value"] ?? child.props["data"] ?? child.props["text"],
                   let text = val.textValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !text.isEmpty {
                    parts.append(fencedCodeBlock(text, language: "json"))
                }
            case "section":
                if let title = child.props["title"]?.textValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !title.isEmpty {
                    parts.append("**\(title)**")
                }
                collectMarkdown(from: child, in: doc, into: &parts)
            case "col", "row", "card", "scroll":
                collectMarkdown(from: child, in: doc, into: &parts)
            default:
                continue
            }
        }
    }

    static let subscriptionDollarScalar: UInt32 = 0xF067A
    static let nerdDollarScalar: UInt32 = 0xF155
    static let advisorNerdScalar: UInt32 = 0xEA70
    static let advisorUnicodeScalar: UInt32 = 0x1F441

    static func containsCurrencyGlyph(_ raw: String) -> Bool {
        raw.unicodeScalars.contains { $0.value == subscriptionDollarScalar || $0.value == nerdDollarScalar }
    }

    private static func containsAdvisorMarker(_ raw: String) -> Bool {
        raw.unicodeScalars.contains { $0.value == advisorNerdScalar || $0.value == advisorUnicodeScalar }
            || raw.contains(" (adv)")
    }

    /// Rewrites `omp` advisor spend readouts from eye/parenthesized markers
    /// (`$13.74 + \u{EA70} 0.70`, `$13.74 + 👁 0.70`, `$13.74 + 0.70 (adv)`)
    /// into explicit `$13.74 + adv $0.70` (preserving subscription strikethrough via `U+F067A`
    /// when the advisor spend is subscription-covered).
    private static func formatAdvisorCost(_ raw: String) -> String {
        guard containsAdvisorMarker(raw) else { return raw }

        let subPrefix = "\(UnicodeScalar(subscriptionDollarScalar)!) "
        let mainHasSubscription: (Substring) -> Bool = { prefix in
            prefix.unicodeScalars.contains { $0.value == subscriptionDollarScalar }
        }

        if let iconIdx = raw.indices.first(where: { idx in
            guard let first = raw[idx].unicodeScalars.first?.value else { return false }
            return first == advisorNerdScalar || first == advisorUnicodeScalar
        }) {
            let prefix = raw[..<iconIdx]
            var after = raw.index(after: iconIdx)
            while after < raw.endIndex, raw[after] == " " {
                after = raw.index(after: after)
            }
            guard after < raw.endIndex else { return raw }
            let rest = raw[after...]
            let firstScalar = rest.unicodeScalars.first?.value

            let replacement: String
            if firstScalar == subscriptionDollarScalar || firstScalar == nerdDollarScalar || rest.first == "$" {
                replacement = "adv "
            } else if rest.first == "S",
                      rest.index(after: rest.startIndex) < rest.endIndex,
                      rest[rest.index(after: rest.startIndex)].isASCII,
                      rest[rest.index(after: rest.startIndex)].isNumber {
                after = rest.index(after: rest.startIndex)
                replacement = "adv \(subPrefix)"
            } else if rest.first == "<" {
                let afterLt = rest.index(after: rest.startIndex)
                guard afterLt < rest.endIndex, rest[afterLt].isASCII, rest[afterLt].isNumber else { return raw }
                if mainHasSubscription(prefix) {
                    replacement = "adv \(subPrefix)"
                } else {
                    after = afterLt
                    replacement = "adv <$"
                }
            } else if rest.first?.isASCII == true && rest.first!.isNumber {
                let inherited = mainHasSubscription(prefix) ? subPrefix : "$"
                replacement = "adv \(inherited)"
            } else {
                return raw
            }
            return String(prefix) + replacement + String(raw[after...])
        }

        if let advRange = raw.range(of: " (adv)") {
            let before = raw[..<advRange.lowerBound]
            let tail = raw[advRange.upperBound...]
            var tokenStart = before.endIndex
            while tokenStart > before.startIndex {
                let prev = before.index(before: tokenStart)
                if before[prev] == " " {
                    if prev > before.startIndex {
                        let beforeSpace = before.index(before: prev)
                        if let v = before[beforeSpace].unicodeScalars.first?.value,
                           v == subscriptionDollarScalar || v == nerdDollarScalar {
                            tokenStart = beforeSpace
                        }
                    }
                    break
                }
                tokenStart = prev
            }
            let amount = before[tokenStart...]
            let prefix = before[..<tokenStart]
            guard !amount.isEmpty else { return raw }
            let firstScalar = amount.unicodeScalars.first?.value
            let formattedAmount: String
            if firstScalar == subscriptionDollarScalar || firstScalar == nerdDollarScalar || amount.first == "$" {
                formattedAmount = String(amount)
            } else if amount.first == "S",
                      amount.index(after: amount.startIndex) < amount.endIndex,
                      amount[amount.index(after: amount.startIndex)].isASCII,
                      amount[amount.index(after: amount.startIndex)].isNumber {
                formattedAmount = subPrefix + String(amount.dropFirst())
            } else if amount.first == "<" {
                let afterLt = amount.index(after: amount.startIndex)
                guard afterLt < amount.endIndex, amount[afterLt].isASCII, amount[afterLt].isNumber else { return raw }
                formattedAmount = mainHasSubscription(prefix) ? "\(subPrefix)\(amount)" : "<$\(amount[afterLt...])"
            } else if amount.first?.isASCII == true && amount.first!.isNumber {
                let inherited = mainHasSubscription(prefix) ? subPrefix : "$"
                formattedAmount = inherited + String(amount)
            } else {
                return raw
            }
            return String(prefix) + "adv " + formattedAmount + String(tail)
        }

        return raw
    }

    /// Translates Nerd Font PUA currency glyphs emitted by `omp`:
    /// - `U+F155` (`nf-fa-dollar`) → plain `$`
    /// - `U+F067A` (`nf-md-currency_usd_off`, subscription/plan-covered usage) → plain `$` with
    ///   `strikethrough: true` covering the full `$amount` (including leading `<` and optional
    ///   parenthesized subagent delta such as `(+$100.15)`).
    static func currencyRuns(from raw: String) -> [(text: String, strikethrough: Bool)] {
        guard containsCurrencyGlyph(raw) else { return [(raw, false)] }
        var runs: [(text: String, strikethrough: Bool)] = []
        var plain = ""
        let end = raw.endIndex
        var i = raw.startIndex

        func flushPlain() {
            if !plain.isEmpty {
                runs.append((plain, false))
                plain.removeAll(keepingCapacity: true)
            }
        }

        while i < end {
            let ch = raw[i]
            let scalars = ch.unicodeScalars
            if scalars.count == 1, let v = scalars.first?.value {
                if v == nerdDollarScalar {
                    var next = raw.index(after: i)
                    if next < end, raw[next] == " " {
                        let afterSpace = raw.index(after: next)
                        if afterSpace < end, raw[afterSpace].isASCII && (raw[afterSpace].isNumber || raw[afterSpace] == "<") {
                            next = afterSpace
                        }
                    }
                    if next < end, raw[next] == "<" {
                        let afterLt = raw.index(after: next)
                        if afterLt < end, raw[afterLt].isASCII && raw[afterLt].isNumber {
                            plain.append("<$")
                            i = afterLt
                            continue
                        }
                    }
                    plain.append("$")
                    i = next
                    continue
                }
                if v == subscriptionDollarScalar {
                    var prefix = ""
                    if plain.last == "<" {
                        plain.removeLast()
                        prefix = "<"
                    }
                    flushPlain()
                    var next = raw.index(after: i)
                    if next < end, raw[next] == " " {
                        let afterSpace = raw.index(after: next)
                        if afterSpace < end, raw[afterSpace].isASCII && (raw[afterSpace].isNumber || raw[afterSpace] == "<") {
                            next = afterSpace
                        }
                    }
                    if prefix.isEmpty, next < end, raw[next] == "<" {
                        let afterLt = raw.index(after: next)
                        if afterLt < end, raw[afterLt].isASCII && raw[afterLt].isNumber {
                            prefix = "<"
                            next = afterLt
                        }
                    }
                    var struck = prefix + "$"
                    let numStart = next
                    while next < end {
                        let c = raw[next]
                        if c.isASCII && (c.isNumber || c == "." || c == ",") {
                            next = raw.index(after: next)
                        } else {
                            break
                        }
                    }
                    if next > numStart {
                        struck.append(contentsOf: raw[numStart..<next])
                        var deltaScan = next
                        if deltaScan < end, raw[deltaScan] == " " {
                            deltaScan = raw.index(after: deltaScan)
                        }
                        if deltaScan < end, raw[deltaScan] == "(" {
                            var p = raw.index(after: deltaScan)
                            if p < end, raw[p] == "+" || raw[p] == "-" {
                                p = raw.index(after: p)
                                if p < end, raw[p] == "$" { p = raw.index(after: p) }
                                let dStart = p
                                while p < end, raw[p].isASCII && (raw[p].isNumber || raw[p] == "." || raw[p] == ",") {
                                    p = raw.index(after: p)
                                }
                                if p > dStart, p < end, raw[p] == ")" {
                                    let afterClose = raw.index(after: p)
                                    struck.append(contentsOf: raw[next..<afterClose])
                                    next = afterClose
                                }
                            }
                        }
                    }
                    runs.append((struck, true))
                    i = next
                    continue
                }
            }
            plain.append(ch)
            i = raw.index(after: i)
        }
        flushPlain()
        return runs
    }

    /// Formats cost/usage text: normalizes delta costs (`$24.77(+100.15)` → `$24.77(+$100.15)`)
    /// and translates Nerd Font PUA currency glyphs (`U+F067A` → struck-through `$amount`,
    /// `U+F155` → plain `$`).
    static func costUsageAttributedString(
        _ raw: String,
        attributes: [NSAttributedString.Key: Any]
    ) -> NSAttributedString {
        let formatted = formatCostUsageText(raw)
        let runs = currencyRuns(from: formatted)
        if runs.count == 1, !runs[0].strikethrough {
            return NSAttributedString(string: runs[0].text, attributes: attributes)
        }
        let out = NSMutableAttributedString()
        for run in runs {
            var runAttrs = attributes
            if run.strikethrough {
                runAttrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
                if let fg = attributes[.foregroundColor] {
                    runAttrs[.strikethroughColor] = fg
                }
            }
            out.append(NSAttributedString(string: run.text, attributes: runAttrs))
        }
        return out
    }

    /// Formats currency delta costs such as `$24.77(+100.15)` as `$24.77(+$100.15)`,
    /// rewrites advisor spend markers (`$13.74 + \u{EA70} 0.70` → `$13.74 + adv $0.70`),
    /// and trims the redundant `" this turn"` suffix on turn cost readouts (`$0.05 this turn` → `$0.05`).
    static func formatCostUsageText(_ raw: String) -> String {
        guard raw.contains("$") || containsCurrencyGlyph(raw) || containsAdvisorMarker(raw) else {
            return raw
        }
        var text = formatAdvisorCost(raw)
        if text.contains(" this turn") {
            text = text.replacingOccurrences(of: " this turn", with: "")
        }
        guard text.contains("(+") else {
            return text
        }
        var out = ""
        out.reserveCapacity(text.utf8.count + 2)
        var i = text.startIndex
        while i < text.endIndex {
            if text[i] == "(" {
                let plusIdx = text.index(after: i)
                if plusIdx < text.endIndex, text[plusIdx] == "+" {
                    let digitIdx = text.index(after: plusIdx)
                    if digitIdx < text.endIndex, text[digitIdx].isASCII, text[digitIdx].isNumber {
                        out.append("(+$")
                        i = digitIdx
                        continue
                    }
                }
            }
            out.append(text[i])
            i = text.index(after: i)
        }
        return out
    }
}
