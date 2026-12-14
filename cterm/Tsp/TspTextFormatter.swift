import AppKit

// MARK: - Rich Text, Markdown & ANSI SGR Formatting

enum TspTextFormatter {
    static func attributedString(
        forSpans spans: [TspValue],
        sans: Bool,
        baseSize: CGFloat = 13,
        baseColor: NSColor = TspPalette.fg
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
            var bg: NSColor?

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
                default: break
                }
            }

            let weight: NSFont.Weight = (isStrong && isSkillLabel) ? .semibold : .light
            var font = isMono
                ? TspPalette.monoFont(size: max(10.5, baseSize - 0.5))
                : TspPalette.bodyFont(sans: sans, size: baseSize, weight: weight)
            if isItalic {
                font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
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
            if let href = obj["href"]?.stringValue, !href.isEmpty {
                attrs[.link] = href
                attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
            }
            // Icons get a gap from following text, but not a trailing one (rows add their own `gap`).
            var rendered = isIcon && spanIndex < spans.count - 1 ? "\(text) " : text
            if isIcon, let last = out.string.last, !last.isWhitespace {
                rendered = " " + rendered
            }
            let explicitIconColor: NSColor? = (fg != baseColor) ? fg : nil
            out.append(Self.attributedStringReplacingAttachmentGlyphs(
                rendered,
                attributes: attrs,
                font: font,
                iconColor: explicitIconColor
            ))
        }
        return out
    }

    /// Nerd Font PUA codepoints `omp` puts in text (attachments, status marks, rewind/branch heads,
    /// key caps) mapped to SF Symbols; the system fonts lack them and would draw tofu.
    static let nerdSymbolNames: [UInt32: String] = [
        0xF0EB: "lightbulb", // skill
        0xF03E: "photo", // image attachment
        0xF15C: "doc.text", // file / paste attachment
        0xF008: "film", // video attachment
        0xF023: "lock", // secret
        0xF00C: "checkmark",
        0xF00D: "xmark",
        0xF110: "circle.dotted", // spinner
        0xF0E2: "arrow.uturn.backward", // rewind
        0xF126: "arrow.triangle.branch", // rewind branch
        0xF0311: "return", // ⏎
        0xF0312: "arrow.right.to.line", // tab
        0xF0634: "command",
        0xF0635: "option",
        0xF0636: "shift",
        0xF0E7E: "delete.left", // backspace
        0xF1050: "space",
        0xF12B7: "escape",
    ]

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
        font: NSFont,
        iconColor: NSColor? = nil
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
                if let rawSym = NSImage(systemSymbolName: symName, accessibilityDescription: nil) {
                    let pt = max(11, font.pointSize - 0.5)
                    let cfg = NSImage.SymbolConfiguration(pointSize: pt, weight: isSkill ? .medium : .regular)
                        .applying(.init(paletteColors: [tint]))
                    let img = rawSym.withSymbolConfiguration(cfg) ?? rawSym
                    let att = NSTextAttachment()
                    att.image = img
                    let h = pt + 1
                    let w = img.size.height > 0 ? (img.size.width / img.size.height) * h : h
                    att.bounds = NSRect(x: 0, y: font.descender + 0.5, width: w, height: h)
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
                            skillAttrs[.font] = TspPalette.bodyFont(size: font.pointSize, weight: .semibold)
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
        /// GFM alert (`> [!NOTE]` … `> [!CAUTION]`); `kind` is the lowercased marker.
        case callout(kind: String, body: String, indent: CGFloat)
        /// Consecutive footnote definitions (`[^1]: text`).
        case footnotes([(label: String, text: String)], indent: CGFloat)
    }

    static let calloutKinds: Set<String> = ["note", "tip", "important", "warning", "caution"]

    /// `[!NOTE]` (ASCII case-insensitive) opening a blockquote: the kind and any text after the marker.
    static func parseCalloutMarker(_ line: String) -> (kind: String, rest: String)? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("[!"), let close = trimmed.firstIndex(of: "]") else { return nil }
        let kind = trimmed[trimmed.index(trimmed.startIndex, offsetBy: 2)..<close].lowercased()
        guard calloutKinds.contains(kind) else { return nil }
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
    struct MarkdownListContext {
        enum LineRole {
            case blank
            /// List item: marker at `indent`, text (and wrapped lines) at `textOffset`.
            case item(indent: CGFloat, textOffset: CGFloat, depth: Int)
            /// Item continuation drawn at this leading offset (indented or lazy paragraph line).
            case continuation(CGFloat)
            case other
        }

        private struct Level {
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

        var i = 0
        while i < lines.count {
            let trimmed = lines[i].trimmingCharacters(in: .whitespaces)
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
                let dedented = codeLines.map { line -> String in
                    var dropped = 0
                    var index = line.startIndex
                    while index < line.endIndex, dropped < fenceCols, line[index] == " " || line[index] == "\t" {
                        dropped += line[index] == "\t" ? 2 : 1
                        index = line.index(after: index)
                    }
                    return String(line[index...])
                }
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
                    var body = Array(quoteLines.dropFirst())
                    if !marker.rest.isEmpty { body.insert(marker.rest, at: 0) }
                    blocks.append(.callout(kind: marker.kind, body: body.joined(separator: "\n"), indent: indent))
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

    static func headingSpacing(level: Int) -> (before: CGFloat, after: CGFloat) {
        switch level {
        case 1: return (18, 6)
        case 2: return (16, 5)
        case 3: return (14, 4)
        default: return (12, 4)
        }
    }

    static func attributedString(
        forMarkdown markdown: String,
        sans: Bool,
        baseSize: CGFloat = 13,
        baseColor: NSColor = TspPalette.fg,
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
                pStyle.lineSpacing = 3.5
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
                pStyle.paragraphSpacingBefore = 8
                pStyle.paragraphSpacing = 8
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
                pStyle.lineSpacing = 3.5
                pStyle.paragraphSpacingBefore = index == 0 ? 0 : spacing.before
                pStyle.paragraphSpacing = spacing.after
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
                pStyle.headIndent = 14
                pStyle.firstLineHeadIndent = 14
                pStyle.lineSpacing = 4.5
                pStyle.paragraphSpacingBefore = 4
                pStyle.paragraphSpacing = 4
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
                pStyle.lineSpacing = 4.5
                pStyle.paragraphSpacing = 3
                let glyph = depth == 0 ? "•\t" : "◦\t"
                let bullet = NSMutableAttributedString(string: glyph, attributes: [
                    .font: TspPalette.bodyFont(sans: sans, size: baseSize),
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
                pStyle.lineSpacing = 4.5
                pStyle.paragraphSpacing = 3
                let num = NSMutableAttributedString(string: "\(ordered.marker)\t", attributes: [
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
                    gapStyle.minimumLineHeight = 7
                    gapStyle.maximumLineHeight = 7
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
                pStyle.lineSpacing = 4.5
                pStyle.paragraphSpacing = 3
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
        weight: NSFont.Weight,
        color: NSColor
    ) -> NSAttributedString {
        let baseFont = (weight == .semibold || weight == .bold)
            ? TspPalette.headingFont(sans: sans, size: size)
            : TspPalette.bodyFont(sans: sans, size: size)
        let italicFont = NSFontManager.shared.convert(baseFont, toHaveTrait: .italicFontMask)
        let isBold = weight == .semibold || weight == .bold
        let codeFont = TspPalette.monoFont(size: max(10.5, size - 0.5), weight: isBold ? .semibold : .light)
        let out = NSMutableAttributedString()
        var i = text.startIndex
        let end = text.endIndex

        let paraStyle = TspPalette.bodyParagraphStyle()
        func appendPlain(_ s: Substring) {
            guard !s.isEmpty else { return }
            out.append(Self.attributedStringReplacingAttachmentGlyphs(
                String(s),
                attributes: [
                    .font: baseFont,
                    .foregroundColor: color,
                    .paragraphStyle: paraStyle,
                ],
                font: baseFont
            ))
        }

        var plainStart = i
        while i < end {
            let ch = text[i]
            if ch == "`" {
                let next = text.index(after: i)
                if let close = text[next..<end].firstIndex(of: "`") {
                    appendPlain(text[plainStart..<i])
                    out.append(Self.attributedStringReplacingAttachmentGlyphs(
                        String(text[next..<close]),
                        attributes: [
                            .font: codeFont,
                            .foregroundColor: TspPalette.success,
                            .backgroundColor: TspPalette.pillBg,
                            .paragraphStyle: paraStyle,
                        ],
                        font: codeFont,
                        iconColor: TspPalette.success
                    ))
                    i = text.index(after: close)
                    plainStart = i
                    continue
                }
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
                            guard let font = value as? NSFont, font != codeFont else { return }
                            let slanted = font == baseFont
                                ? italicFont
                                : NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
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
                        let label = String(text[next..<closeBracket])
                        let url = String(text[text.index(after: afterBracket)..<closeParen])
                        out.append(NSAttributedString(string: label, attributes: [
                            .font: baseFont,
                            .foregroundColor: TspPalette.accent,
                            .link: url,
                            .underlineStyle: NSUnderlineStyle.single.rawValue,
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
    nonisolated(unsafe) private static var footnotePillCache: [String: NSImage] = [:]

    /// Small superscript pill (`.sf-fnref`: rounded, muted figure on a faint fill) for footnote `label`.
    static func footnotePill(_ label: String, size: CGFloat) -> NSAttributedString {
        let pillFont = TspPalette.bodyFont(size: max(8.5, size - 3.5), weight: .medium)
        let height = ceil(pillFont.pointSize + 3)
        let key = "\(label)|\(height)"
        let image: NSImage
        if let cached = footnotePillCache[key] {
            image = cached
        } else {
            let textAttrs: [NSAttributedString.Key: Any] = [
                .font: pillFont,
                .foregroundColor: TspPalette.muted,
            ]
            let textSize = (label as NSString).size(withAttributes: textAttrs)
            let width = max(height, ceil(textSize.width) + 8)
            image = NSImage(size: NSSize(width: width, height: height), flipped: false) { rect in
                NSColor(white: 1, alpha: 0.10).setFill()
                NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2).fill()
                (label as NSString).draw(
                    at: NSPoint(x: (rect.width - textSize.width) / 2, y: (rect.height - textSize.height) / 2),
                    withAttributes: textAttrs
                )
                return true
            }
            footnotePillCache[key] = image
        }
        let attachment = NSTextAttachment()
        attachment.image = image
        // Raised toward the cap height without growing the line box (`vertical-align: super`).
        attachment.bounds = NSRect(x: 0, y: round(size * 0.12), width: image.size.width, height: image.size.height)
        let out = NSMutableAttributedString(string: "\u{200A}")
        out.append(NSAttributedString(attachment: attachment))
        out.addAttribute(.toolTip, value: "Source \(label)", range: NSRange(location: 0, length: out.length))
        return out
    }

    /// Minimal ANSI SGR (`ESC[...m`) parser for `ansi` and `rows` fallback nodes.
    static func attributedString(forAnsi text: String, size: CGFloat = 11) -> NSAttributedString {
        let out = NSMutableAttributedString()
        var fg = TspPalette.fg
        var bg: NSColor?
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
            if italic { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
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
                                        let color = NSColor(
                                            srgbRed: CGFloat(codes[idx + 2]) / 255,
                                            green: CGFloat(codes[idx + 3]) / 255,
                                            blue: CGFloat(codes[idx + 4]) / 255,
                                            alpha: 1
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

    private static func ansiBasicColor(_ idx: Int, bright: Bool) -> NSColor {
        let normal: [NSColor] = [
            NSColor(srgbRed: 0.12, green: 0.14, blue: 0.17, alpha: 1),
            TspPalette.error,
            TspPalette.success,
            TspPalette.warning,
            TspPalette.accent,
            NSColor(srgbRed: 0.80, green: 0.50, blue: 1.0, alpha: 1),
            NSColor(srgbRed: 0.25, green: 0.88, blue: 0.90, alpha: 1),
            TspPalette.fg,
        ]
        let hi: [NSColor] = [
            TspPalette.dim,
            NSColor(srgbRed: 1.0, green: 0.45, blue: 0.50, alpha: 1),
            NSColor(srgbRed: 0.35, green: 1.0, blue: 0.68, alpha: 1),
            NSColor(srgbRed: 1.0, green: 0.85, blue: 0.45, alpha: 1),
            NSColor(srgbRed: 0.40, green: 0.82, blue: 1.0, alpha: 1),
            NSColor(srgbRed: 0.90, green: 0.68, blue: 1.0, alpha: 1),
            NSColor(srgbRed: 0.50, green: 0.96, blue: 0.98, alpha: 1),
            .white,
        ]
        let clamped = max(0, min(7, idx))
        return bright ? hi[clamped] : normal[clamped]
    }

    private static func ansi256Color(_ n: Int) -> NSColor {
        if n < 8 { return ansiBasicColor(n, bright: false) }
        if n < 16 { return ansiBasicColor(n - 8, bright: true) }
        if n >= 232 {
            let v = CGFloat(8 + (n - 232) * 10) / 255
            return NSColor(srgbRed: v, green: v, blue: v, alpha: 1)
        }
        let c = n - 16
        let r = c / 36
        let g = (c % 36) / 6
        let b = c % 6
        let step: (Int) -> CGFloat = { $0 == 0 ? 0 : CGFloat(55 + $0 * 40) / 255 }
        return NSColor(srgbRed: step(r), green: step(g), blue: step(b), alpha: 1)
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
