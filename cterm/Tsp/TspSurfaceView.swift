import AppKit

// MARK: - Theme & Semantic Token Palette

private enum TspPalette {
    static let canvasBg = NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 1)
    static let cardBg = NSColor(srgbRed: 0.07, green: 0.07, blue: 0.07, alpha: 1)
    static let userCardBg = NSColor(srgbRed: 0.125, green: 0.125, blue: 0.13, alpha: 1)
    static let codeBg = NSColor(srgbRed: 0.055, green: 0.055, blue: 0.055, alpha: 1)
    static let editorBg = NSColor(srgbRed: 0.125, green: 0.125, blue: 0.13, alpha: 1)
    static let overlayBg = NSColor(srgbRed: 0.09, green: 0.09, blue: 0.09, alpha: 1)
    static let selectedBg = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.12)
    static let editorSelectionBg = NSColor(srgbRed: 0.28, green: 0.30, blue: 0.34, alpha: 1)
    static let errorBg = NSColor(srgbRed: 0.14, green: 0.06, blue: 0.065, alpha: 1)
    static let pillBg = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.06)

    static let border = NSColor(srgbRed: 0.17, green: 0.17, blue: 0.17, alpha: 1)
    static let borderMuted = NSColor(srgbRed: 0.125, green: 0.125, blue: 0.125, alpha: 1)
    static let borderAccent = NSColor(srgbRed: 0.27, green: 0.27, blue: 0.27, alpha: 1)

    static let fg = NSColor(srgbRed: 0.88, green: 0.88, blue: 0.88, alpha: 1)
    static let muted = NSColor(srgbRed: 0.56, green: 0.57, blue: 0.59, alpha: 1)
    static let footerFg = NSColor(srgbRed: 0.68, green: 0.70, blue: 0.74, alpha: 1)
    static let dim = NSColor(srgbRed: 0.40, green: 0.41, blue: 0.43, alpha: 1)
    static let accent = NSColor(srgbRed: 0.72, green: 0.75, blue: 0.79, alpha: 1)
    static let link = NSColor(srgbRed: 0.54, green: 0.70, blue: 0.88, alpha: 1)
    static let success = NSColor(srgbRed: 0.36, green: 0.80, blue: 0.56, alpha: 1)
    static let warning = NSColor(srgbRed: 0.84, green: 0.65, blue: 0.36, alpha: 1)
    static let error = NSColor(srgbRed: 0.88, green: 0.38, blue: 0.40, alpha: 1)
    static let info = NSColor(srgbRed: 0.62, green: 0.65, blue: 0.70, alpha: 1)
    static let pending = NSColor(srgbRed: 0.78, green: 0.64, blue: 0.34, alpha: 1)
    static let path = NSColor(srgbRed: 0.68, green: 0.74, blue: 0.80, alpha: 1)
    static let number = NSColor(srgbRed: 0.74, green: 0.68, blue: 0.84, alpha: 1)
    /// Distinct vibrant lavender-violet for skill tokens (`customMessageLabel`) and lightbulb icons.
    static let skill = NSColor(srgbRed: 0.80, green: 0.56, blue: 0.96, alpha: 1)

    static func color(forTone tone: String?) -> NSColor {
        switch tone {
        case "accent": return accent
        case "info": return info
        case "success": return success
        case "warning": return warning
        case "error": return error
        case "pending": return pending
        case "muted": return muted
        case "user": return fg
        default: return fg
        }
    }

    static func cardBackground(forTone tone: String?) -> NSColor {
        switch tone {
        case "user": return userCardBg
        case "error": return errorBg
        default: return cardBg
        }
    }

    static func cardBorder(forTone tone: String?) -> NSColor {
        switch tone {
        case "accent", "user": return borderAccent
        case "error": return error.withAlphaComponent(0.45)
        case "warning": return warning.withAlphaComponent(0.45)
        case "success": return success.withAlphaComponent(0.40)
        default: return border
        }
    }
    /// Map semantic & `omp` theme tokens (§8.3) to foreground color + font traits.
    static func tokenColor(_ token: String) -> NSColor? {
        switch token {
        case "customMessageLabel":
            return skill
        case "accent", "statusLineModel", "mdListBullet", "syntaxFunction",
             "thinkingMedium", "btwMode", "borderAccent":
            return accent
        case "success", "ins", "statusLineGitClean", "statusLineStaged",
             "statusLineCost", "mdCode", "syntaxString", "toolDiffAdded":
            return success
        case "warning", "statusLineGitDirty", "statusLineDirty",
             "bashMode", "thinkingHigh":
            return warning
        case "error", "del", "typo", "toolDiffRemoved", "thinkingXhigh", "thinkingMax":
            return error
        case "info", "statusLineContext", "statusLineSubagents", "pythonMode",
             "syntaxKeyword", "syntaxType", "thinkingLow":
            return info
        case "pending":
            return pending
        case "path", "statusLinePath":
            return path
        case "link", "mdLink":
            return link
        case "num", "syntaxNumber":
            return number
        case "dim", "statusLineSep", "borderMuted", "thinkingOff":
            return dim
        case "muted", "thinkingText", "mdQuote", "mdHr", "mdLinkUrl",
             "statusLineOutput", "statusLineSpend", "statusLineUntracked",
             "syntaxComment", "syntaxOperator", "syntaxPunctuation",
             "toolDiffContext", "thinkingMinimal", "border":
            return muted
        default:
            return nil
        }
    }

    /// Proportional UI font matching Tern's sans stack (`Geist-Light` / SF Pro `.light`),
    /// bumped +1pt with airy light weight by default while honoring explicit medium/semibold/bold weights.
    static func bodyFont(sans: Bool = true, size: CGFloat = 14, weight: NSFont.Weight = .light) -> NSFont {
        let preferredNames: [String]
        if weight >= .bold {
            preferredNames = ["Geist-Bold", "Geist-SemiBold"]
        } else if weight >= .semibold {
            preferredNames = ["Geist-SemiBold", "Geist-Bold"]
        } else if weight >= .medium {
            preferredNames = ["Geist-Medium", "Geist-SemiBold", "Geist-Regular"]
        } else if weight >= .regular {
            preferredNames = ["Geist-Regular", "Geist-Light"]
        } else {
            preferredNames = ["Geist-Light", "Geist-Regular"]
        }
        for name in preferredNames {
            if let font = NSFont(name: name, size: size) {
                return font
            }
        }
        return NSFont.systemFont(ofSize: size, weight: weight)
    }

    /// Maps TSP / `omp` semantic icon names to native macOS SF Symbols.
    static func symbolName(forIcon name: String) -> String? {
        switch name {
        case "chev", "chevron-down": return "chevron.down"
        case "chev-up", "chevron-up": return "chevron.up"
        case "chevron-right": return "chevron.right"
        case "back": return "chevron.left"
        case "branch", "git", "git-branch": return "arrow.triangle.branch"
        case "pr": return "arrow.triangle.pull"
        case "copy", "clipboard": return "doc.on.doc"
        case "edit", "pencil": return "pencil"
        case "refresh", "loop", "restart": return "arrow.clockwise"
        case "rewind", "history": return "clock.arrow.circlepath"
        case "check": return "checkmark"
        case "x", "close": return "xmark"
        case "search": return "magnifyingglass"
        case "terminal": return "terminal"
        case "file": return "doc"
        case "folder", "files", "folderMove", "folder-go", "folderPlus", "folderMinus": return "folder"
        case "download": return "arrow.down.circle"
        case "lightbulb", "skill": return "lightbulb"
        case "warning", "warn": return "exclamationmark.triangle"
        case "info": return "info.circle"
        case "gear", "settings": return "gearshape"
        case "time", "clock": return "clock"
        case "model", "cpu": return "cpu"
        case "star", "sparkle": return "sparkle"
        case "bolt", "fast": return "bolt"
        case "lock", "secrets": return "lock"
        case "eye": return "eye"
        case "trash": return "trash"
        case "plus": return "plus"
        case "minus": return "minus"
        case "shield": return "shield"
        case "plan", "todo", "checklist": return "checklist"
        case "prompt": return "text.quote"
        case "globe", "web": return "globe"
        case "agents": return "person.2"
        case "message", "chat": return "bubble.left"
        case "mcp", "extension": return "puzzlepiece.extension"
        case "host", "server": return "server.rack"
        case "compass": return "safari"
        case "inbox": return "tray"
        case "swap": return "arrow.left.arrow.right"
        case "gauge": return "gauge.with.dots.needle.33percent"
        case "stats": return "chart.bar"
        case "share", "export": return "square.and.arrow.up"
        case "pin": return "pin"
        case "question": return "questionmark.circle"
        case "rocket": return "paperplane"
        case "bug": return "ant"
        case "power": return "power"
        case "keyboard": return "keyboard"
        case "tools", "hammer": return "wrench.and.screwdriver"
        case "package", "cart": return "shippingbox"
        case "voice": return "waveform"
        case "pause": return "pause"
        case "play": return "play"
        case "signIn", "signOut": return "rectangle.portrait.and.arrow.right"
        case "brain", "memory": return "brain"
        case "wave", "goal", "advisor", "prewalk", "context", "session", "jobs",
             "news", "tree", "eraser", "compress", "vibrate", "handoff", "rule",
             "stethoscope", "redo", "expand", "computer", "broadcast", "action":
            return "command"
        default: return nil
        }
    }

    static func iconTint(forIcon name: String, tone: String? = nil, isSelected: Bool = false) -> NSColor {
        if let tone, !tone.isEmpty {
            return color(forTone: tone)
        }
        switch name {
        case "skill", "lightbulb": return skill
        case "folder", "files", "folderMove", "folder-go", "folderPlus", "folderMinus": return link
        default: return isSelected ? fg : muted
        }
    }

    static func headingFont(sans: Bool = true, size: CGFloat = 15) -> NSFont {
        if let geist = NSFont(name: "Geist-SemiBold", size: size) ?? NSFont(name: "Geist-Bold", size: size) {
            return geist
        }
        return NSFont.systemFont(ofSize: size, weight: .semibold)
    }

    static func monoFont(size: CGFloat = 13, weight: NSFont.Weight = .light) -> NSFont {
        NSFont.monospacedSystemFont(ofSize: size, weight: .light)
    }

    static func bodyParagraphStyle(lineSpacing: CGFloat = 4.5) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = lineSpacing
        return style
    }
}

// MARK: - Rich Text, Markdown & ANSI SGR Formatting

enum TspTextFormatter {
    static func attributedString(
        forSpans spans: [TspValue],
        sans: Bool,
        baseSize: CGFloat = 14,
        baseColor: NSColor = TspPalette.fg
    ) -> NSAttributedString {
        let out = NSMutableAttributedString()
        for spanVal in spans {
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
                ? TspPalette.monoFont(size: max(11, baseSize - 0.5))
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
            let rendered = isIcon ? "\(text) " : text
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

    /// Maps Nerd Font PUA codepoints emitted by `omp` in composer/transcript text to SF Symbols.
    static func inlineSymbolName(forUtf16 codeUnit: unichar) -> String? {
        switch codeUnit {
        case 0xF0EB: return "lightbulb"
        case 0xF03E: return "photo"
        case 0xF15C: return "doc.text"
        case 0xF008: return "film"
        case 0xF023: return "lock"
        default: return nil
        }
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
        let skillGlyph: Character = "\u{F0EB}"
        let imageGlyph: Character = "\u{F03E}"
        let fileGlyph: Character = "\u{F15C}"
        let videoGlyph: Character = "\u{F008}"
        let secretGlyph: Character = "\u{F023}"
        guard text.contains(skillGlyph)
            || text.contains(imageGlyph)
            || text.contains(fileGlyph)
            || text.contains(videoGlyph)
            || text.contains(secretGlyph) else {
            return NSAttributedString(string: text, attributes: attributes)
        }
        let out = NSMutableAttributedString()
        var i = text.startIndex
        var plainStart = i
        let end = text.endIndex
        while i < end {
            let ch = text[i]
            let symName: String?
            let isSkill: Bool
            switch ch {
            case skillGlyph: symName = "lightbulb"; isSkill = true
            case imageGlyph: symName = "photo"; isSkill = false
            case fileGlyph: symName = "doc.text"; isSkill = false
            case videoGlyph: symName = "film"; isSkill = false
            case secretGlyph: symName = "lock"; isSkill = false
            default: symName = nil; isSkill = false
            }
            if let symName {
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
                } else if !isSkill, next < end {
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

    enum MarkdownBlock {
        case prose(String)
        case code(lang: String?, text: String)
        case table(headers: [String], alignments: [NSTextAlignment], rows: [[String]])
        case rule
    }

    private static func isHorizontalRule(_ trimmed: String) -> Bool {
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

        func flushProse() {
            while proseBuffer.first?.trimmingCharacters(in: .whitespaces).isEmpty == true {
                proseBuffer.removeFirst()
            }
            while proseBuffer.last?.trimmingCharacters(in: .whitespaces).isEmpty == true {
                proseBuffer.removeLast()
            }
            guard !proseBuffer.isEmpty else { return }
            blocks.append(.prose(proseBuffer.joined(separator: "\n")))
            proseBuffer.removeAll()
        }

        var i = 0
        while i < lines.count {
            let trimmed = lines[i].trimmingCharacters(in: .whitespaces)
            // Fenced code block.
            if trimmed.hasPrefix("```") {
                flushProse()
                let langRaw = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                let lang = langRaw.isEmpty ? nil : langRaw
                i += 1
                var codeLines: [String] = []
                while i < lines.count && !lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                    codeLines.append(lines[i])
                    i += 1
                }
                if i < lines.count { i += 1 }
                blocks.append(.code(lang: lang, text: codeLines.joined(separator: "\n")))
                continue
            }

            // Horizontal rule (`---`, `***`, `___`) as a clean native 1px rule block (no dead blank-line voids).
            if isHorizontalRule(trimmed) {
                flushProse()
                blocks.append(.rule)
                i += 1
                continue
            }

            // GFM pipe table: header row + separator row + 0..N data rows.
            if i + 1 < lines.count,
               let headers = splitTableRow(lines[i]),
               let alignments = parseTableAlignments(lines[i + 1], expectedCount: headers.count) {
                flushProse()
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
                blocks.append(.table(headers: headers, alignments: alignments, rows: rows))
                continue
            }

            proseBuffer.append(lines[i])
            i += 1
        }
        flushProse()
        return blocks
    }

    private static func parseOrderedListLine(_ trimmed: String) -> (marker: String, content: String)? {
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

    static func attributedString(forMarkdown markdown: String, sans: Bool, baseSize: CGFloat = 14) -> NSAttributedString {
        let out = NSMutableAttributedString()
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
                pStyle.paragraphSpacing = 3
                let q = NSMutableAttributedString(attributedString: inlineMarkdown(String(trimmed.dropFirst(2)) + suffix, sans: sans, size: baseSize, weight: .light, color: TspPalette.muted))
                q.addAttribute(.paragraphStyle, value: pStyle, range: NSRange(location: 0, length: q.length))
                out.append(q)
                continue
            }

            // Bulleted list (-, *, +) with tab-stop hanging indent.
            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("+ ") {
                let leadingCols = line.prefix { $0 == " " || $0 == "\t" }.reduce(0) { $0 + ($1 == "\t" ? 2 : 1) }
                let depth = min(leadingCols / 2, 4)
                let indent = CGFloat(depth * 16 + 4)
                let textOffset = indent + 15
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
                let content = NSMutableAttributedString(attributedString: inlineMarkdown(String(trimmed.dropFirst(2)) + suffix, sans: sans, size: baseSize, weight: .regular, color: TspPalette.fg))
                content.addAttribute(.paragraphStyle, value: pStyle, range: NSRange(location: 0, length: content.length))
                bullet.append(content)
                out.append(bullet)
                continue
            }

            // Numbered list (1. , 2) , etc.) with tab-stop hanging indent.
            if let ordered = parseOrderedListLine(trimmed) {
                let leadingCols = line.prefix { $0 == " " || $0 == "\t" }.reduce(0) { $0 + ($1 == "\t" ? 2 : 1) }
                let depth = min(leadingCols / 2, 4)
                let indent = CGFloat(depth * 16 + 4)
                let tabGap: CGFloat = ordered.marker.count >= 3 ? 28 : 22
                let textOffset = indent + tabGap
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
                let content = NSMutableAttributedString(attributedString: inlineMarkdown(ordered.content + suffix, sans: sans, size: baseSize, weight: .regular, color: TspPalette.fg))
                content.addAttribute(.paragraphStyle, value: pStyle, range: NSRange(location: 0, length: content.length))
                num.append(content)
                out.append(num)
                continue
            }

            out.append(inlineMarkdown(line + suffix, sans: sans, size: baseSize, weight: .regular, color: TspPalette.fg))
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
        let codeFont = TspPalette.monoFont(size: max(11, size - 0.5))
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
                        weight: weight,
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
                        out.append(NSAttributedString(string: String(text[next..<close]), attributes: [
                            .font: italicFont,
                            .foregroundColor: color,
                        ]))
                        i = afterClose
                        plainStart = i
                        continue
                    }
                }
            } else if ch == "[" {
                let next = text.index(after: i)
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

    /// Minimal ANSI SGR (`ESC[...m`) parser for `ansi` and `rows` fallback nodes.
    static func attributedString(forAnsi text: String, size: CGFloat = 12) -> NSAttributedString {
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

    static func formatDuration(_ ms: Double) -> String {
        let clamped = max(0, ms)
        if clamped < 1000 { return "\(Int(clamped.rounded()))ms" }
        let secs = floor(clamped / 100.0) / 10.0
        if secs < 60 { return String(format: "%.1fs", secs) }
        let mins = Int(secs) / 60
        let rem = Int(secs) % 60
        return "\(mins)m \(rem)s"
    }
}

// MARK: - Helper Views

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
private final class TspHoverRevealContainer: NSView {
    private static weak var activeHovered: TspHoverRevealContainer?
    private static weak var pendingHover: TspHoverRevealContainer?
    private static var pendingTimer: Timer?
    private static var watchdogTimer: Timer?
    private static var resignObservers: [NSObjectProtocol] = []
    private static var scrollSuppressUntil: TimeInterval = 0
    private static let hoverDelaySeconds: TimeInterval = 0.5

    weak var revealedView: NSView?
    private var isHovered = false

    override var isFlipped: Bool { true }

    static func suppressForScroll() {
        scrollSuppressUntil = ProcessInfo.processInfo.systemUptime + 0.22
        cancelPendingHover()
        activeHovered?.setHovered(false)
    }

    private static func cancelPendingHover(for target: TspHoverRevealContainer? = nil) {
        guard target == nil || pendingHover === target else { return }
        pendingTimer?.invalidate()
        pendingTimer = nil
        pendingHover = nil
    }

    private func scheduleHoverReveal() {
        guard !isHovered, Self.pendingHover !== self else { return }
        Self.cancelPendingHover()
        Self.pendingHover = self
        Self.pendingTimer = Timer.scheduledTimer(withTimeInterval: Self.hoverDelaySeconds, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                Self.pendingTimer = nil
                guard let self, Self.pendingHover === self else { return }
                Self.pendingHover = nil
                guard ProcessInfo.processInfo.systemUptime >= Self.scrollSuppressUntil,
                      self.isPointerInsideVisibleRect() else {
                    return
                }
                self.setHovered(true)
            }
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            Self.cancelPendingHover(for: self)
            if isHovered {
                setHovered(false)
            }
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
        // Never activate hover during layout/scroll/initial creation; only clear stale hover if pointer left.
        if !isPointerInsideVisibleRect() {
            Self.cancelPendingHover(for: self)
            if isHovered {
                setHovered(false)
            }
        }
    }

    override func mouseEntered(with event: NSEvent) {
        guard ProcessInfo.processInfo.systemUptime >= Self.scrollSuppressUntil else { return }
        guard isPointerInsideVisibleRect() else { return }
        scheduleHoverReveal()
    }

    override func mouseMoved(with event: NSEvent) {
        guard ProcessInfo.processInfo.systemUptime >= Self.scrollSuppressUntil else { return }
        if !isHovered && isPointerInsideVisibleRect() {
            scheduleHoverReveal()
        }
    }

    override func mouseExited(with event: NSEvent) {
        Self.cancelPendingHover(for: self)
        if isHovered {
            setHovered(false)
        }
    }

    private func isPointerInsideVisibleRect() -> Bool {
        guard let window, window.isKeyWindow, NSApp.isActive else { return false }
        guard !visibleRect.isEmpty else { return false }
        let windowPt = window.convertPoint(fromScreen: NSEvent.mouseLocation)
        let localPt = convert(windowPt, from: nil)
        return visibleRect.contains(localPt)
    }

    private func setHovered(_ hovered: Bool) {
        if hovered {
            if let prev = Self.activeHovered, prev !== self {
                prev.setHovered(false)
            }
            Self.activeHovered = self
            Self.installWatchdogIfNeeded()
        } else if Self.activeHovered === self {
            Self.activeHovered = nil
            Self.removeWatchdog()
        }

        guard isHovered != hovered else { return }
        isHovered = hovered
        revealedView?.alphaValue = hovered ? 1 : 0
    }

    private static func installWatchdogIfNeeded() {
        guard watchdogTimer == nil else { return }
        // Lightweight global screen-space check active ONLY while one hover bar is visible.
        watchdogTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard let active = activeHovered else {
                    removeWatchdog()
                    return
                }
                if ProcessInfo.processInfo.systemUptime < scrollSuppressUntil
                    || !active.isPointerInsideVisibleRect() {
                    active.setHovered(false)
                }
            }
        }
        let nc = NotificationCenter.default
        let appObs = nc.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                cancelPendingHover()
                activeHovered?.setHovered(false)
            }
        }
        let winObs = nc.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                cancelPendingHover()
                activeHovered?.setHovered(false)
            }
        }
        resignObservers = [appObs, winObs]
    }

    private static func removeWatchdog() {
        watchdogTimer?.invalidate()
        watchdogTimer = nil
        for obs in resignObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        resignObservers.removeAll()
    }
}

private final class TspInteractiveBox: NSView {
    var onClick: ((NSEvent) -> Void)?
    var onDoubleClick: ((NSEvent) -> Void)?
    var contextMenuItems: [(id: String, label: String, isSeparator: Bool)] = []
    var onMenuAction: ((String) -> Void)?
    var onFocusTerminal: (() -> Void)?

    override var isFlipped: Bool { true }

    override func resetCursorRects() {
        discardCursorRects()
        if onClick != nil {
            addCursorRect(bounds, cursor: .pointingHand)
        }
    }

    override func mouseDown(with event: NSEvent) {
        onFocusTerminal?()
        if event.clickCount >= 2, let onDoubleClick {
            onDoubleClick(event)
            return
        }
        if let onClick {
            onClick(event)
            return
        }
        super.mouseDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard !contextMenuItems.isEmpty else { return super.menu(for: event) }
        let menu = NSMenu()
        for entry in contextMenuItems {
            if entry.isSeparator {
                menu.addItem(.separator())
            } else {
                let item = NSMenuItem(title: entry.label, action: #selector(handleMenuItem(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = entry.id
                menu.addItem(item)
            }
        }
        return menu
    }

    @objc private func handleMenuItem(_ sender: NSMenuItem) {
        guard let actId = sender.representedObject as? String else { return }
        onMenuAction?(actId)
    }
}

private final class TspLayerHostView: NSView {
    var hasInteractiveLayerContent = false
    var isModal = false
    var onOutsideClick: (() -> Void)?

    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard hasInteractiveLayerContent else { return nil }
        let hit = super.hitTest(point)
        if !isModal && hit === self {
            return nil
        }
        return hit
    }

    override func mouseDown(with event: NSEvent) {
        if hasInteractiveLayerContent && isModal {
            onOutsideClick?()
        }
    }
}
/// Selectable read-only text field tagged so `TspSurfaceView` can auto-copy its selection
/// to the clipboard and hand keyboard focus back to the terminal when the user resumes typing.
final class TspTableContainerView: NSView {
    let tableMarkdown: String
    let rowCount: Int
    let columnCount: Int

    init(tableMarkdown: String, rowCount: Int, columnCount: Int) {
        self.tableMarkdown = tableMarkdown
        self.rowCount = rowCount
        self.columnCount = columnCount
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var isFlipped: Bool { true }

    override func menu(for event: NSEvent) -> NSMenu? {
        makeCopyTableMenu()
    }

    func makeCopyTableMenu() -> NSMenu {
        let menu = NSMenu()
        let item = NSMenuItem(title: "Copy table", action: #selector(copyTable(_:)), keyEquivalent: "")
        item.target = self
        menu.addItem(item)
        return menu
    }

    @objc func copyTable(_ sender: Any?) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(tableMarkdown, forType: .string)
        let origBorder = layer?.borderColor
        layer?.borderColor = TspPalette.success.cgColor
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            self?.layer?.borderColor = origBorder
        }
    }
}

final class TspSvgContainerView: NSView {
    let svgSource: String
    let intrinsicSvgSize: NSSize
    let imageView: NSImageView

    init(svgSource: String, image: NSImage, intrinsicSize: NSSize) {
        self.svgSource = svgSource
        self.intrinsicSvgSize = intrinsicSize
        self.imageView = NSImageView(image: image)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.cornerRadius = 8
        layer?.borderWidth = 0

        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.imageAlignment = .alignTopLeft
        imageView.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        imageView.setContentHuggingPriority(.init(1), for: .horizontal)
        addSubview(imageView)

        let maxWidth = imageView.widthAnchor.constraint(lessThanOrEqualToConstant: max(1, intrinsicSize.width))
        let preferredWidth = imageView.widthAnchor.constraint(equalTo: widthAnchor)
        preferredWidth.priority = .defaultHigh
        let ratio = intrinsicSize.width > 0 ? (intrinsicSize.height / intrinsicSize.width) : 0.5
        let aspect = imageView.heightAnchor.constraint(equalTo: imageView.widthAnchor, multiplier: ratio)

        NSLayoutConstraint.activate([
            imageView.leadingAnchor.constraint(equalTo: leadingAnchor),
            imageView.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            imageView.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            imageView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
            maxWidth,
            preferredWidth,
            aspect,
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue > 0 else { return nil }
        let local = superview.map { convert(point, from: $0) } ?? point
        return bounds.contains(local) ? self : nil
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        makeCopySvgMenu()
    }

    func makeCopySvgMenu() -> NSMenu {
        let menu = NSMenu()
        let copyImg = NSMenuItem(title: "Copy", action: #selector(copyImage(_:)), keyEquivalent: "")
        copyImg.target = self
        menu.addItem(copyImg)
        let copySrc = NSMenuItem(title: "Copy SVG", action: #selector(copySvg(_:)), keyEquivalent: "")
        copySrc.target = self
        menu.addItem(copySrc)
        return menu
    }

    @objc func copyImage(_ sender: Any?) {
        if copyImage(to: .general) {
            flashCopyFeedback()
        }
    }

    @discardableResult
    func copyImage(to pasteboard: NSPasteboard) -> Bool {
        guard let image = imageView.image else { return false }
        let scale = max(window?.backingScaleFactor ?? 2.0, 2.0)
        guard let (pngData, tiffData) = TspSvgRenderer.rasterizeImage(
            image: image,
            size: intrinsicSvgSize,
            scale: scale,
            backgroundColor: TspPalette.cardBg
        ) else {
            return false
        }
        pasteboard.clearContents()
        var types: [NSPasteboard.PasteboardType] = [.png]
        if tiffData != nil { types.append(.tiff) }
        pasteboard.declareTypes(types, owner: nil)
        pasteboard.setData(pngData, forType: .png)
        if let tiffData {
            pasteboard.setData(tiffData, forType: .tiff)
        }
        return true
    }

    @objc func copySvg(_ sender: Any?) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(svgSource, forType: .string)
        flashCopyFeedback()
    }

    private func flashCopyFeedback() {
        layer?.borderWidth = 1
        layer?.borderColor = TspPalette.success.cgColor
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            self?.layer?.borderWidth = 0
            self?.layer?.borderColor = nil
        }
    }
}

enum TspSvgRenderer {
    private static let themeColors: [String: String] = [
        "fg": "#e0e0e0",
        "muted": "#8f96a3",
        "border": "#383d47",
        "surface": "#1c1e24",
        "accent": "#7aa2f7",
        "success": "#4ecb71",
        "warning": "#e5a93c",
        "error": "#e05a5a",
        "c1": "#6b9df2",
        "c2": "#5ec98f",
        "c3": "#e5a93c",
        "c4": "#c084fc",
        "c5": "#f07178",
        "c6": "#56d4dd",
    ]

    static func isSvg(lang: String?, text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.contains("<svg") && trimmed.contains("</svg>") else { return false }
        if let lang = lang?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           lang == "svg" || lang == "image/svg+xml" {
            return true
        }
        return trimmed.hasPrefix("<svg")
    }

    static func resolveThemeVariables(in svg: String) -> String {
        var result = svg.trimmingCharacters(in: .whitespacesAndNewlines)
        if !result.contains("xmlns=") {
            result = result.replacingOccurrences(
                of: "<svg",
                with: #"<svg xmlns="http://www.w3.org/2000/svg""#,
                options: [],
                range: result.range(of: "<svg")
            )
        }
        if let regex = try? NSRegularExpression(pattern: #"var\(\s*--([A-Za-z0-9_-]+)\s*(?:,\s*([^)]+))?\)"#) {
            let ns = result as NSString
            let matches = regex.matches(in: result, range: NSRange(location: 0, length: ns.length))
            for match in matches.reversed() {
                let name = ns.substring(with: match.range(at: 1))
                let fallback = match.range(at: 2).location != NSNotFound
                    ? ns.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines)
                    : nil
                let replacement = themeColors[name] ?? fallback ?? "#e0e0e0"
                if let swiftRange = Range(match.range, in: result) {
                    result.replaceSubrange(swiftRange, with: replacement)
                }
            }
        }
        result = result.replacingOccurrences(of: "currentColor", with: "#e0e0e0")
        return result
    }

    static func parseIntrinsicSize(from svg: String) -> NSSize? {
        if let vbRegex = try? NSRegularExpression(pattern: #"viewBox\s*=\s*["']([^"']+)["']"#),
           let m = vbRegex.firstMatch(in: svg, range: NSRange(location: 0, length: (svg as NSString).length)),
           m.range(at: 1).location != NSNotFound {
            let raw = (svg as NSString).substring(with: m.range(at: 1))
            let nums = raw.split(whereSeparator: { $0 == "," || $0.isWhitespace }).compactMap { Double($0) }
            if nums.count == 4, nums[2] > 0, nums[3] > 0 {
                return NSSize(width: nums[2], height: nums[3])
            }
        }
        func attrNumber(_ attr: String) -> Double? {
            guard let rx = try? NSRegularExpression(pattern: #"\b"# + attr + #"\s*=\s*["']([0-9]+(?:\.[0-9]+)?)"#),
                  let m = rx.firstMatch(in: svg, range: NSRange(location: 0, length: (svg as NSString).length)),
                  m.range(at: 1).location != NSNotFound else { return nil }
            return Double((svg as NSString).substring(with: m.range(at: 1)))
        }
        if let w = attrNumber("width"), let h = attrNumber("height"), w > 0, h > 0 {
            return NSSize(width: w, height: h)
        }
        return nil
    }

    static func renderImage(svgSource: String) -> (image: NSImage, size: NSSize)? {
        let resolved = resolveThemeVariables(in: svgSource)
        guard let data = resolved.data(using: .utf8),
              let image = NSImage(data: data),
              image.isValid else {
            return nil
        }
        let parsed = parseIntrinsicSize(from: resolved)
        let imgSize = parsed ?? (image.size.width > 0 && image.size.height > 0 ? image.size : NSSize(width: 600, height: 240))
        image.size = imgSize
        return (image, imgSize)
    }

    static func rasterizeImage(
        image: NSImage,
        size: NSSize,
        scale: CGFloat = 2.0,
        padding: CGFloat = 12,
        backgroundColor: NSColor
    ) -> (png: Data, tiff: Data?)? {
        let baseW = max(1, size.width)
        let baseH = max(1, size.height)
        let totalW = baseW + padding * 2
        let totalH = baseH + padding * 2
        let maxDim: CGFloat = 4096
        let effScale = min(max(1.0, scale), maxDim / max(totalW, totalH))
        let pxW = max(1, Int(round(totalW * effScale)))
        let pxH = max(1, Int(round(totalH * effScale)))

        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pxW,
            pixelsHigh: pxH,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            return nil
        }
        rep.size = NSSize(width: totalW, height: totalH)

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.current = ctx
        ctx.imageInterpolation = .high

        backgroundColor.setFill()
        NSRect(x: 0, y: 0, width: totalW, height: totalH).fill()
        image.draw(
            in: NSRect(x: padding, y: padding, width: baseW, height: baseH),
            from: .zero,
            operation: .sourceOver,
            fraction: 1.0
        )

        guard let png = rep.representation(using: .png, properties: [:]) else { return nil }
        return (png, rep.tiffRepresentation)
    }
}

final class TspSelectableLabel: NSTextField, NSTextViewDelegate {
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard isSelectable else { return nil }
        return super.hitTest(point)
    }

    override func mouseDown(with event: NSEvent) {
        let scrollView = enclosingScrollView
        let savedOrigin = scrollView?.contentView.bounds.origin
        if cachedLockedHeight == nil, bounds.height > 0 {
            cachedLockedHeight = bounds.height
        }
        var cursor: NSView? = superview
        while let v = cursor {
            if let tsp = v as? TspSurfaceView {
                tsp.onEditorDidFocus?()
                break
            }
            cursor = v.superview
        }
        super.mouseDown(with: event)
        if let editor = currentEditor() as? NSTextView {
            editor.textContainer?.lineFragmentPadding = 2
        }
        if let scrollView, let savedOrigin,
           abs(scrollView.contentView.bounds.origin.y - savedOrigin.y) > 0.5 {
            scrollView.contentView.scroll(to: savedOrigin)
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
    }
    private var cachedLockedHeight: CGFloat?

    override func layout() {
        super.layout()
        guard currentEditor() == nil else { return }
        if maximumNumberOfLines == 0, bounds.width > 0, abs(preferredMaxLayoutWidth - bounds.width) > 0.5 {
            preferredMaxLayoutWidth = bounds.width
            cachedLockedHeight = nil
            invalidateIntrinsicContentSize()
        }
    }
    override var intrinsicContentSize: NSSize {
        guard maximumNumberOfLines == 0 else { return super.intrinsicContentSize }
        if currentEditor() != nil, let locked = cachedLockedHeight {
            return NSSize(width: NSView.noIntrinsicMetric, height: locked)
        }
        let width = preferredMaxLayoutWidth > 0 ? preferredMaxLayoutWidth : bounds.width
        guard width > 0, let cell else { return super.intrinsicContentSize }
        let measured = cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: .greatestFiniteMagnitude))
        let height = ceil(measured.height) + 2
        cachedLockedHeight = height
        return NSSize(width: NSView.noIntrinsicMetric, height: height)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        var cursor: NSView? = superview
        while let v = cursor {
            if let table = v as? TspTableContainerView {
                return table.makeCopyTableMenu()
            }
            cursor = v.superview
        }
        return super.menu(for: event)
    }
}

enum TspTerminalMenuAction {
    case clearTerminal
    case increaseFontSize
    case decreaseFontSize
}

/// Parsed `decor` range on a TSP `editor`/`input` node (UTF-16 offsets).
struct TspEditorDecor: Equatable {
    var from: Int
    var to: Int
    var styleTokens: [String]
    var isAtom: Bool
    var richAtomType: String?

    static func parse(_ value: TspValue?) -> [TspEditorDecor] {
        guard let arr = value?.arrayValue, !arr.isEmpty else { return [] }
        var out: [TspEditorDecor] = []
        out.reserveCapacity(arr.count)
        for item in arr {
            guard let from = item["from"]?.intValue,
                  let to = item["to"]?.intValue,
                  from >= 0, to > from else { continue }
            let rawStyle = item["s"]?.stringValue ?? ""
            let tokens = rawStyle.split(separator: " ").map(String.init)
            let isAtom = item["atom"]?.boolValue == true
            let richType = item["richAtom"]?["type"]?.stringValue
            out.append(TspEditorDecor(
                from: from,
                to: to,
                styleTokens: tokens,
                isAtom: isAtom,
                richAtomType: richType
            ))
        }
        return out
    }

    /// Shifts/prunes decorations optimistically across a local UTF-16 edit so styled tokens
    /// (e.g. skill chips) never flicker while waiting for `omp`'s echoed frame.
    static func adjusted(_ decors: [TspEditorDecor], replacingFrom from: Int, to: Int, insertedLen: Int) -> [TspEditorDecor] {
        guard !decors.isEmpty else { return [] }
        let delta = insertedLen - (to - from)
        var out: [TspEditorDecor] = []
        out.reserveCapacity(decors.count)
        for d in decors {
            if d.to <= from {
                out.append(d)
            } else if d.from >= to {
                out.append(TspEditorDecor(
                    from: d.from + delta,
                    to: d.to + delta,
                    styleTokens: d.styleTokens,
                    isAtom: d.isAtom,
                    richAtomType: d.richAtomType
                ))
            }
            // Overlapping ranges are dropped locally until the program sends authoritative decor.
        }
        return out
    }

    var resolvedForegroundColor: NSColor? {
        if richAtomType == "skill" || styleTokens.contains("customMessageLabel") {
            return TspPalette.skill
        }
        if styleTokens.contains("hide") {
            return NSColor.clear
        }
        for tok in styleTokens {
            if tok == "accent" { return TspPalette.link }
            if let c = TspPalette.tokenColor(tok) { return c }
        }
        return nil
    }

    var isStrong: Bool {
        styleTokens.contains("strong") || richAtomType == "skill"
    }

    var isItalic: Bool {
        styleTokens.contains("em")
    }

    var isTypo: Bool {
        styleTokens.contains("typo")
    }
}

/// Native AppKit `NSTextView` backing the TSP composer editor when `omp` advertises `"edit"` (§7.2).
final class TspEditorTextView: NSTextView {
    var activeSurfaceId: String?
    var activeNodeId: String?
    var canNativeUndo: Bool = false
    var allowBareExitCommand: Bool = false
    var hasCaretAnchoredOverlay: (() -> Bool)?
    var onAcceptSelectedSkill: (() -> Bool)?
    var onSendOverlayArrow: ((_ isUp: Bool) -> Void)?
    var onEdit: ((_ sf: String, _ id: String, _ from: Int, _ to: Int, _ text: String, _ cursor: Int, _ len: Int) -> Void)?
    var onUndo: ((_ sf: String, _ id: String) -> Void)?
    var onForwardKey: ((NSEvent) -> Void)?
    var onForwardTerminalAction: ((TspTerminalMenuAction) -> Void)?
    var onPasteTextToTerminal: ((String) -> Void)?
    var onLocalTypingActivity: (() -> Void)?
    var onPageScroll: ((Bool) -> Void)?
    var onContentHeightChanged: (() -> Void)?
    var onDidBecomeFirstResponder: (() -> Void)?

    private var isSyncingFromProgram = false
    private var isApplyingLocalEdit = false
    private var lastSyncedProgramText: String = ""
    private var lastSyncedProgramCursor: Int = 0
    private var lastSyncedProgramDecor: [TspEditorDecor] = []
    private var lastSyncedProgramGhost: String = ""
    private var lastSyncedNodeId: String?
    private var lastEmittedCursor: Int = 0
    private var pendingLocalExpectedTexts: [String] = []
    private var selectionAnchor: Int?
    private(set) var activeDecor: [TspEditorDecor] = []
    private(set) var ghostText: String = ""

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            onDidBecomeFirstResponder?()
        }
        return accepted
    }

    func resetForNewSurface() {
        isSyncingFromProgram = true
        defer { isSyncingFromProgram = false }
        activeSurfaceId = nil
        activeNodeId = nil
        lastSyncedNodeId = nil
        lastSyncedProgramText = ""
        lastSyncedProgramCursor = 0
        lastSyncedProgramDecor = []
        lastSyncedProgramGhost = ""
        pendingLocalExpectedTexts.removeAll()
        activeDecor = []
        ghostText = ""
        lastEmittedCursor = 0
        selectionAnchor = nil
        if !string.isEmpty {
            string = ""
        }
        applyDefaultTypingAttributes()
        setSelectedRange(NSRange(location: 0, length: 0))
    }

    func syncFromProgram(
        surfaceId: String,
        nodeId: String,
        text: String,
        cursorUtf16: Int,
        decor: [TspEditorDecor] = [],
        ghost: String = ""
    ) {
        activeSurfaceId = surfaceId
        activeNodeId = nodeId
        let clampedCursor = max(0, min((text as NSString).length, cursorUtf16))

        let nodeChanged = (nodeId != lastSyncedNodeId)
        if nodeChanged {
            pendingLocalExpectedTexts.removeAll()
        }
        let previousProgramText = lastSyncedProgramText
        let decorChanged = (decor != lastSyncedProgramDecor)
        let ghostChanged = (ghost != lastSyncedProgramGhost)
        let programChanged = nodeChanged
            || (text != previousProgramText)
            || (clampedCursor != lastSyncedProgramCursor)
            || decorChanged
            || ghostChanged
        lastSyncedNodeId = nodeId
        lastSyncedProgramText = text
        lastSyncedProgramCursor = clampedCursor
        lastSyncedProgramDecor = decor
        lastSyncedProgramGhost = ghost
        guard programChanged else { return }
        guard !hasMarkedText() else { return }

        // Never clobber newer local keystrokes with an intermediate in-flight echo (or a
        // follow-up ghost/decor frame for an already-acked older text) from omp.
        if !pendingLocalExpectedTexts.isEmpty {
            if let matchIdx = pendingLocalExpectedTexts.firstIndex(of: text) {
                pendingLocalExpectedTexts.removeFirst(matchIdx + 1)
                if !pendingLocalExpectedTexts.isEmpty {
                    return
                }
            } else if !nodeChanged && text == previousProgramText {
                return
            }
        }

        let currentText = string
        let currentSel = selectedRange()
        let textChanged = (currentText != text)
        let cursorChanged = !(currentSel.length == 0 && currentSel.location == clampedCursor)
        let localDecorChanged = (activeDecor != decor)
        let localGhostChanged = (ghostText != ghost)

        if !textChanged && !cursorChanged && !localDecorChanged && !localGhostChanged {
            return
        }

        isSyncingFromProgram = true
        defer { isSyncingFromProgram = false }
        activeDecor = decor
        ghostText = ghost
        if textChanged {
            pendingLocalExpectedTexts.removeAll()
            string = text
            applyDefaultTypingAttributes()
            onContentHeightChanged?()
        } else if localDecorChanged {
            applyDefaultTypingAttributes()
        } else if localGhostChanged {
            needsDisplay = true
            onContentHeightChanged?()
        }
        if textChanged || cursorChanged {
            setSelectedRange(NSRange(location: clampedCursor, length: 0))
            lastEmittedCursor = clampedCursor
        }
    }

    func applyDefaultTypingAttributes() {
        let baseFont = TspPalette.bodyFont(size: 14)
        let para = TspPalette.bodyParagraphStyle(lineSpacing: 4)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: baseFont,
            .foregroundColor: TspPalette.fg,
            .paragraphStyle: para,
        ]
        typingAttributes = attrs
        let savedClipOrigin = enclosingScrollView?.contentView.bounds.origin
        if let storage = textStorage, storage.length > 0 {
            let fullRange = NSRange(location: 0, length: storage.length)
            storage.beginEditing()
            storage.removeAttribute(.underlineStyle, range: fullRange)
            storage.removeAttribute(.underlineColor, range: fullRange)
            storage.addAttributes(attrs, range: fullRange)
            for d in activeDecor {
                let start = max(0, min(storage.length, d.from))
                let end = max(start, min(storage.length, d.to))
                guard end > start else { continue }
                let range = NSRange(location: start, length: end - start)
                var dAttrs: [NSAttributedString.Key: Any] = [:]
                if let fg = d.resolvedForegroundColor {
                    dAttrs[.foregroundColor] = fg
                }
                if d.isStrong || d.isItalic {
                    var font = TspPalette.bodyFont(size: 14, weight: d.isStrong ? .semibold : .light)
                    if d.isItalic {
                        font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
                    }
                    dAttrs[.font] = font
                }
                if d.isTypo {
                    dAttrs[.underlineStyle] = NSUnderlineStyle.single.rawValue | NSUnderlineStyle.patternDot.rawValue
                    dAttrs[.underlineColor] = TspPalette.error
                }
                if !dAttrs.isEmpty {
                    storage.addAttributes(dAttrs, range: range)
                }
            }
            storage.endEditing()
        }
        refreshAttachmentGlyphStyling()
        if let scrollView = enclosingScrollView, let savedClipOrigin,
           abs(scrollView.contentView.bounds.origin.y - savedClipOrigin.y) > 0.5 {
            let docH = bounds.height
            let clipH = scrollView.contentView.bounds.height
            let maxY = max(0, docH - clipH)
            let clampedY = min(max(0, savedClipOrigin.y), maxY)
            scrollView.contentView.scroll(to: NSPoint(x: savedClipOrigin.x, y: clampedY))
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
    }

    private func decorColor(at utf16Index: Int) -> NSColor? {
        for d in activeDecor where utf16Index >= d.from && utf16Index < d.to {
            if let c = d.resolvedForegroundColor {
                return c
            }
        }
        return nil
    }

    /// Hides Nerd Font PUA icons (`\u{F0EB}` skill lightbulb, `\u{F03E}`, `\u{F15C}`, `\u{F008}`, `\u{F023}`)
    /// via `NSLayoutManager` temporary attributes and lets `draw(_:)` paint crisp SF Symbols in place.
    func refreshAttachmentGlyphStyling() {
        guard let lm = layoutManager else { return }
        let ns = string as NSString
        let fullRange = NSRange(location: 0, length: ns.length)
        guard fullRange.length > 0 else {
            needsDisplay = true
            return
        }
        lm.removeTemporaryAttribute(.foregroundColor, forCharacterRange: fullRange)
        for idx in 0..<ns.length {
            let u = ns.character(at: idx)
            guard TspTextFormatter.inlineSymbolName(forUtf16: u) != nil else { continue }
            lm.addTemporaryAttributes([.foregroundColor: NSColor.clear], forCharacterRange: NSRange(location: idx, length: 1))
            if u != 0xF0EB {
                // Tint immediately following ` #12` attachment token when not already styled by decor.
                var scan = idx + 1
                while scan < ns.length && ns.character(at: scan) == 0x20 { scan += 1 }
                if scan < ns.length && ns.character(at: scan) == 0x23 /* '#' */ {
                    var numEnd = scan + 1
                    while numEnd < ns.length {
                        let d = ns.character(at: numEnd)
                        if d >= 0x30 && d <= 0x39 { numEnd += 1 } else { break }
                    }
                    if numEnd > scan + 1 {
                        let refTint = decorColor(at: scan) ?? TspPalette.accent
                        lm.addTemporaryAttributes(
                            [.foregroundColor: refTint],
                            forCharacterRange: NSRange(location: scan, length: numEnd - scan)
                        )
                    }
                }
            }
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let lm = layoutManager, let tc = textContainer else { return }
        let ns = string as NSString
        let origin = textContainerOrigin

        if ns.length > 0 {
            for idx in 0..<ns.length {
                let u = ns.character(at: idx)
                guard let symName = TspTextFormatter.inlineSymbolName(forUtf16: u) else { continue }
                let glyphRange = lm.glyphRange(forCharacterRange: NSRange(location: idx, length: 1), actualCharacterRange: nil)
                guard glyphRange.length > 0 else { continue }
                var rect = lm.boundingRect(forGlyphRange: glyphRange, in: tc)
                rect.origin.x += origin.x
                rect.origin.y += origin.y
                guard rect.intersects(dirtyRect) else { continue }
                guard let rawSym = NSImage(systemSymbolName: symName, accessibilityDescription: nil) else { continue }
                let isSkill = (u == 0xF0EB)
                let tint = decorColor(at: idx) ?? (isSkill ? TspPalette.skill : TspPalette.accent)
                let pt: CGFloat = isSkill ? 14 : 13
                let cfg = NSImage.SymbolConfiguration(pointSize: pt, weight: isSkill ? .medium : .regular)
                    .applying(.init(paletteColors: [tint]))
                let img = rawSym.withSymbolConfiguration(cfg) ?? rawSym
                let h: CGFloat = isSkill ? 14 : 13
                let w = img.size.height > 0 ? (img.size.width / img.size.height) * h : h
                let drawRect = NSRect(
                    x: rect.midX - w / 2,
                    y: rect.midY - h / 2,
                    width: w,
                    height: h
                )
                img.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1.0, respectFlipped: true, hints: nil)
            }
        }

        // Draw inline ghost predictive text at the caret when at end of line/buffer.
        if !ghostText.isEmpty, !hasMarkedText(), isCaretAtEndOfLine {
            let caret = selectedRange().location
            let para = TspPalette.bodyParagraphStyle(lineSpacing: 4)
            let ghostAttrs: [NSAttributedString.Key: Any] = [
                .font: TspPalette.bodyFont(size: 14),
                .foregroundColor: TspPalette.dim,
                .paragraphStyle: para,
            ]
            var drawX = origin.x
            var drawY = origin.y
            var lineH: CGFloat = 22
            if ns.length > 0 && caret > 0 {
                if ns.character(at: caret - 1) == 0x0A {
                    let extra = lm.extraLineFragmentRect
                    if extra.height > 0 {
                        drawX = origin.x + extra.minX
                        drawY = origin.y + extra.minY
                        lineH = extra.height
                    } else {
                        let prevGlyph = lm.glyphIndexForCharacter(at: caret - 1)
                        let lineRect = lm.lineFragmentRect(forGlyphAt: prevGlyph, effectiveRange: nil)
                        drawX = origin.x + lineRect.minX
                        drawY = origin.y + lineRect.maxY
                        lineH = max(20, lineRect.height)
                    }
                } else {
                    let prevGlyph = lm.glyphIndexForCharacter(at: caret - 1)
                    let lineRect = lm.lineFragmentRect(forGlyphAt: prevGlyph, effectiveRange: nil)
                    let usedRect = lm.lineFragmentUsedRect(forGlyphAt: prevGlyph, effectiveRange: nil)
                    let prevRect = lm.boundingRect(forGlyphRange: NSRange(location: prevGlyph, length: 1), in: tc)
                    drawX = origin.x + max(usedRect.maxX, prevRect.maxX)
                    drawY = origin.y + lineRect.minY
                    lineH = max(20, lineRect.height)
                }
            }
            let maxRight = origin.x + max(0, tc.containerSize.width - 2)
            let availW = max(0, maxRight - drawX)
            if availW > 4 {
                let singleLineGhost = ghostText.replacingOccurrences(of: "\n", with: " ↵ ")
                let drawRect = NSRect(x: drawX, y: drawY, width: availW, height: lineH)
                (singleLineGhost as NSString).draw(
                    with: drawRect,
                    options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                    attributes: ghostAttrs
                )
            }
        }
    }

    var isCaretAtEndOfLine: Bool {
        let sel = selectedRange()
        guard sel.length == 0 else { return false }
        let ns = string as NSString
        return sel.location >= ns.length || ns.character(at: sel.location) == 0x0A
    }

    override func shouldChangeText(in affectedCharRange: NSRange, replacementString: String?) -> Bool {
        guard super.shouldChangeText(in: affectedCharRange, replacementString: replacementString) else {
            return false
        }
        guard !isSyncingFromProgram,
              let replacement = replacementString,
              let sf = activeSurfaceId,
              let id = activeNodeId else {
            return true
        }
        let beforeLen = (string as NSString).length
        let from = affectedCharRange.location
        let to = affectedCharRange.location + affectedCharRange.length
        let insertedLen = (replacement as NSString).length
        let newCursor = from + insertedLen
        let updatedText = (string as NSString).replacingCharacters(in: affectedCharRange, with: replacement)
        activeDecor = TspEditorDecor.adjusted(activeDecor, replacingFrom: from, to: to, insertedLen: insertedLen)
        if from == beforeLen && to == beforeLen && !replacement.isEmpty && ghostText.hasPrefix(replacement) {
            ghostText.removeFirst(replacement.count)
        } else {
            ghostText = ""
        }
        pendingLocalExpectedTexts.append(updatedText)
        if pendingLocalExpectedTexts.count > 32 {
            pendingLocalExpectedTexts.removeFirst(pendingLocalExpectedTexts.count - 32)
        }
        isApplyingLocalEdit = true
        lastEmittedCursor = newCursor
        onLocalTypingActivity?()
        onEdit?(sf, id, from, to, replacement, newCursor, beforeLen)
        return true
    }

    override func deleteBackward(_ sender: Any?) {
        let sel = selectedRange()
        if sel.length == 0, sel.location > 0, !hasMarkedText() {
            let loc = sel.location
            let len = (string as NSString).length
            if let atom = activeDecor.first(where: { $0.isAtom && $0.from < loc && loc <= $0.to }) {
                let start = max(0, min(len, atom.from))
                let end = max(start, min(len, atom.to))
                if end > start {
                    let atomRange = NSRange(location: start, length: end - start)
                    if shouldChangeText(in: atomRange, replacementString: "") {
                        textStorage?.replaceCharacters(in: atomRange, with: "")
                        setSelectedRange(NSRange(location: start, length: 0))
                        didChangeText()
                    }
                    return
                }
            }
        }
        super.deleteBackward(sender)
    }

    override func deleteForward(_ sender: Any?) {
        let sel = selectedRange()
        let len = (string as NSString).length
        if sel.length == 0, sel.location < len, !hasMarkedText() {
            let loc = sel.location
            if let atom = activeDecor.first(where: { $0.isAtom && $0.from <= loc && loc < $0.to }) {
                let start = max(0, min(len, atom.from))
                let end = max(start, min(len, atom.to))
                if end > start {
                    let atomRange = NSRange(location: start, length: end - start)
                    if shouldChangeText(in: atomRange, replacementString: "") {
                        textStorage?.replaceCharacters(in: atomRange, with: "")
                        setSelectedRange(NSRange(location: start, length: 0))
                        didChangeText()
                    }
                    return
                }
            }
        }
        super.deleteForward(sender)
    }

    override func moveUp(_ sender: Any?) {
        if hasCaretAnchoredOverlay?() == true {
            onSendOverlayArrow?(true)
            return
        }
        super.moveUp(sender)
    }

    override func moveDown(_ sender: Any?) {
        if hasCaretAnchoredOverlay?() == true {
            onSendOverlayArrow?(false)
            return
        }
        super.moveDown(sender)
    }

    private func containsAttachmentGlyphs() -> Bool {
        let ns = string as NSString
        for idx in 0..<ns.length {
            if TspTextFormatter.inlineSymbolName(forUtf16: ns.character(at: idx)) != nil {
                return true
            }
        }
        return false
    }

    override func didChangeText() {
        super.didChangeText()
        isApplyingLocalEdit = false
        if !activeDecor.isEmpty || containsAttachmentGlyphs() {
            applyDefaultTypingAttributes()
        } else {
            let baseFont = TspPalette.bodyFont(size: 14)
            let para = TspPalette.bodyParagraphStyle(lineSpacing: 4)
            typingAttributes = [
                .font: baseFont,
                .foregroundColor: TspPalette.fg,
                .paragraphStyle: para,
            ]
        }
        onContentHeightChanged?()
    }

    private static func hasFileURLs(in pasteboard: NSPasteboard) -> Bool {
        guard let types = pasteboard.types, types.contains(.fileURL) else { return false }
        return TspSurfaceView.pasteText(from: pasteboard, fileURLsOnly: true) != nil
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if Self.hasFileURLs(in: sender.draggingPasteboard) {
            return .copy
        }
        return super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if Self.hasFileURLs(in: sender.draggingPasteboard) {
            return .copy
        }
        return super.draggingUpdated(sender)
    }

    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        if Self.hasFileURLs(in: sender.draggingPasteboard) {
            return true
        }
        return super.prepareForDragOperation(sender)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        if let joined = TspSurfaceView.pasteText(from: sender.draggingPasteboard, fileURLsOnly: true) {
            DispatchQueue.main.async { [weak self] in
                self?.onPasteTextToTerminal?(joined)
            }
            return true
        }
        return super.performDragOperation(sender)
    }

    override func paste(_ sender: Any?) {
        if let joined = TspSurfaceView.pasteText(from: .general, fileURLsOnly: true) {
            onPasteTextToTerminal?(joined)
            return
        }
        super.paste(sender)
    }

    override func setSelectedRange(
        _ charRange: NSRange,
        affinity: NSSelectionAffinity,
        stillSelecting stillSelectingFlag: Bool
    ) {
        if charRange.length == 0 {
            selectionAnchor = nil
        } else if let existing = selectionAnchor,
                  existing != charRange.location && existing != NSMaxRange(charRange) {
            selectionAnchor = nil
        }
        super.setSelectedRange(charRange, affinity: affinity, stillSelecting: stillSelectingFlag)
        if !ghostText.isEmpty {
            needsDisplay = true
        }
        guard !isSyncingFromProgram,
              !isApplyingLocalEdit,
              !stillSelectingFlag,
              !hasMarkedText(),
              charRange.length == 0,
              charRange.location != lastEmittedCursor,
              let sf = activeSurfaceId,
              let id = activeNodeId else {
            return
        }
        let len = (string as NSString).length
        let clamped = max(0, min(len, charRange.location))
        lastEmittedCursor = clamped
        onEdit?(sf, id, clamped, clamped, "", clamped, len)
    }

    private func activeAnchorAndHead() -> (anchor: Int, head: Int) {
        let cur = selectedRange()
        if cur.length == 0 {
            return (cur.location, cur.location)
        }
        let anchor: Int
        if let existing = selectionAnchor,
           existing == cur.location || existing == NSMaxRange(cur) {
            anchor = existing
        } else {
            anchor = (selectionAffinity == .upstream) ? NSMaxRange(cur) : cur.location
        }
        let head = (anchor == cur.location) ? NSMaxRange(cur) : cur.location
        return (anchor, head)
    }

    private func modifySelection(to target: Int) {
        let len = (string as NSString).length
        let clampedTarget = max(0, min(len, target))
        let (anchor, _) = activeAnchorAndHead()
        selectionAnchor = (clampedTarget == anchor) ? nil : anchor
        let start = min(anchor, clampedTarget)
        let end = max(anchor, clampedTarget)
        let affinity: NSSelectionAffinity = clampedTarget < anchor ? .upstream : .downstream
        setSelectedRange(NSRange(location: start, length: end - start), affinity: affinity, stillSelecting: false)
        scrollRangeToVisible(NSRange(location: clampedTarget, length: 0))
    }

    private func visualLineRange(for charIndex: Int) -> NSRange {
        let ns = string as NSString
        let len = ns.length
        guard len > 0 else { return NSRange(location: 0, length: 0) }
        let clamped = max(0, min(len, charIndex))
        // Caret at EOF right after a trailing newline sits on an empty final line.
        if clamped == len, ns.character(at: len - 1) == 0x0A {
            return NSRange(location: len, length: 0)
        }
        if let lm = layoutManager, let tc = textContainer, lm.numberOfGlyphs > 0 {
            lm.ensureLayout(for: tc)
            let probe = min(clamped, len - 1)
            let glyphIdx = lm.glyphIndexForCharacter(at: probe)
            var glyphLine = NSRange()
            lm.lineFragmentRect(forGlyphAt: glyphIdx, effectiveRange: &glyphLine)
            let charLine = lm.characterRange(forGlyphRange: glyphLine, actualGlyphRange: nil)
            var lineEnd = NSMaxRange(charLine)
            if lineEnd > charLine.location, ns.character(at: lineEnd - 1) == 0x0A {
                lineEnd -= 1
            }
            return NSRange(location: charLine.location, length: max(0, lineEnd - charLine.location))
        }
        var start = 0
        var contentsEnd = 0
        ns.getLineStart(&start, end: nil, contentsEnd: &contentsEnd, for: NSRange(location: min(clamped, len), length: 0))
        return NSRange(location: start, length: max(0, contentsEnd - start))
    }

    override func moveToBeginningOfLineAndModifySelection(_ sender: Any?) {
        let (_, head) = activeAnchorAndHead()
        modifySelection(to: visualLineRange(for: head).location)
    }

    override func moveToLeftEndOfLineAndModifySelection(_ sender: Any?) {
        moveToBeginningOfLineAndModifySelection(sender)
    }

    override func moveToEndOfLineAndModifySelection(_ sender: Any?) {
        let (_, head) = activeAnchorAndHead()
        modifySelection(to: NSMaxRange(visualLineRange(for: head)))
    }

    override func moveToRightEndOfLineAndModifySelection(_ sender: Any?) {
        moveToEndOfLineAndModifySelection(sender)
    }

    override func moveToBeginningOfParagraphAndModifySelection(_ sender: Any?) {
        let ns = string as NSString
        let (_, head) = activeAnchorAndHead()
        var start = 0
        ns.getParagraphStart(&start, end: nil, contentsEnd: nil, for: NSRange(location: min(head, ns.length), length: 0))
        modifySelection(to: start)
    }

    override func moveToEndOfParagraphAndModifySelection(_ sender: Any?) {
        let ns = string as NSString
        let (_, head) = activeAnchorAndHead()
        var contentsEnd = 0
        ns.getParagraphStart(nil, end: nil, contentsEnd: &contentsEnd, for: NSRange(location: min(head, ns.length), length: 0))
        modifySelection(to: contentsEnd)
    }

    override func moveToBeginningOfDocumentAndModifySelection(_ sender: Any?) {
        modifySelection(to: 0)
    }

    override func moveToEndOfDocumentAndModifySelection(_ sender: Any?) {
        modifySelection(to: (string as NSString).length)
    }
    @objc func undo(_ sender: Any?) {
        guard canNativeUndo, let sf = activeSurfaceId, let id = activeNodeId else { return }
        onUndo?(sf, id)
    }

    @IBAction func clearTerminal(_ sender: Any?) {
        onForwardTerminalAction?(.clearTerminal)
    }

    @IBAction func increaseFontSize(_ sender: Any?) {
        onForwardTerminalAction?(.increaseFontSize)
    }

    @IBAction func decreaseFontSize(_ sender: Any?) {
        onForwardTerminalAction?(.decreaseFontSize)
    }

    private func isOnFirstVisualLine() -> Bool {
        guard let lm = layoutManager, textContainer != nil else { return true }
        let len = (string as NSString).length
        if len == 0 { return true }
        let loc = min(selectedRange().location, len)
        let glyphIdx = lm.glyphIndexForCharacter(at: min(loc, len - 1))
        var lineRange = NSRange()
        lm.lineFragmentRect(forGlyphAt: glyphIdx, effectiveRange: &lineRange)
        return lineRange.location == 0
    }

    private func isOnLastVisualLine() -> Bool {
        guard let lm = layoutManager, textContainer != nil else { return true }
        let len = (string as NSString).length
        if len == 0 { return true }
        let loc = selectedRange().location
        if loc >= len { return true }
        let glyphIdx = lm.glyphIndexForCharacter(at: loc)
        var lineRange = NSRange()
        lm.lineFragmentRect(forGlyphAt: glyphIdx, effectiveRange: &lineRange)
        return NSMaxRange(lineRange) >= lm.numberOfGlyphs
    }

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection([.shift, .control, .option, .command])
        // Home (0x73) / End (0x77) with Shift or Cmd+Shift: anchored line/document selection.
        if event.keyCode == 0x73 || event.keyCode == 0x77 {
            let toStart = (event.keyCode == 0x73)
            if mods == [.command, .shift] {
                if toStart {
                    moveToBeginningOfDocumentAndModifySelection(nil)
                } else {
                    moveToEndOfDocumentAndModifySelection(nil)
                }
                return
            }
            if mods == .shift {
                if toStart {
                    moveToBeginningOfLineAndModifySelection(nil)
                } else {
                    moveToEndOfLineAndModifySelection(nil)
                }
                return
            }
            if mods == .command {
                if toStart {
                    moveToBeginningOfDocument(nil)
                } else {
                    moveToEndOfDocument(nil)
                }
                return
            }
        }
        if mods.contains(.command) {
            super.keyDown(with: event)
            return
        }
        if mods.isEmpty && (event.keyCode == 0x74 || event.keyCode == 0x79) {
            onPageScroll?(event.keyCode == 0x74)
            return
        }
        if mods.isEmpty && (event.keyCode == 0x24 || event.keyCode == 0x4C) {
            if onAcceptSelectedSkill?() == true {
                return
            }
            if allowBareExitCommand,
               hasCaretAnchoredOverlay?() != true,
               string.trimmingCharacters(in: .whitespacesAndNewlines) == "exit",
               let sf = activeSurfaceId,
               let id = activeNodeId {
                let beforeLen = (string as NSString).length
                onEdit?(sf, id, 0, beforeLen, "/exit", 5, beforeLen)
            }
            onForwardKey?(event)
            return
        }
        if mods == .shift && (event.keyCode == 0x24 || event.keyCode == 0x4C) {
            insertNewlineIgnoringFieldEditor(nil)
            return
        }
        if event.keyCode == 0x30 || event.keyCode == 0x35 {
            onForwardKey?(event)
            return
        }
        if mods.isEmpty && event.keyCode == 0x7C && !ghostText.isEmpty && isCaretAtEndOfLine {
            onForwardKey?(event)
            return
        }
        if mods == .option, event.charactersIgnoringModifiers?.lowercased() == "p" {
            onForwardKey?(event)
            return
        }
        if mods == .control, let ch = event.charactersIgnoringModifiers?.lowercased() {
            let overlayOpen = hasCaretAnchoredOverlay?() == true
            if overlayOpen && (ch == "n" || ch == "p") {
                onSendOverlayArrow?(ch == "p")
                return
            }
            if ch == "c" || ch == "o" || ch == "l" || ch == "r"
                || (ch == "d" && string.isEmpty)
                || (ch == "f" && !ghostText.isEmpty && isCaretAtEndOfLine) {
                onForwardKey?(event)
                return
            }
        }
        if mods.isEmpty && (event.keyCode == 0x7E || event.keyCode == 0x7D) {
            let isUp = (event.keyCode == 0x7E)
            if hasCaretAnchoredOverlay?() == true {
                onSendOverlayArrow?(isUp)
                return
            }
            let atEdge = isUp ? isOnFirstVisualLine() : isOnLastVisualLine()
            if atEdge {
                onForwardKey?(event)
                return
            }
        }
        super.keyDown(with: event)
    }
}

/// Parses `omp`'s OSC 0 title (`"<sessionName> · #1245"`) and resolves GitHub/GitLab/Bitbucket PR URLs
/// from the local `.git/config` without spawning subprocesses.
enum TspGitPrHelper {
    /// Splits a raw session title into clean session name + optional PR number when it ends with `· #<digits>`.
    static func parseSessionAndPr(from raw: String) -> (sessionName: String, prNumber: Int?) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ("", nil) }
        if let range = trimmed.range(of: #"(?:^|\s)·\s*#([1-9][0-9]*)$"#, options: .regularExpression) {
            let suffix = trimmed[range]
            if let hashIdx = suffix.lastIndex(of: "#"),
               let num = Int(suffix[suffix.index(after: hashIdx)...]) {
                var name = String(trimmed[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                if name == "π" || name == "omp" { name = "" }
                return (name, num)
            }
        }
        if let range = trimmed.range(of: #"^#([1-9][0-9]*)$"#, options: .regularExpression),
           let num = Int(trimmed[trimmed.index(after: range.lowerBound)...]) {
            return ("", num)
        }
        return (trimmed, nil)
    }

    /// Reads the git remote URL (`origin` preferred, else first remote) for `workingDirectory`
    /// (supporting normal repos and linked worktrees where `.git` is a `gitdir:` file).
    static func gitRemoteURL(for workingDirectory: String) -> String? {
        guard !workingDirectory.isEmpty else { return nil }
        let fm = FileManager.default
        var dir = URL(fileURLWithPath: workingDirectory, isDirectory: true).standardizedFileURL
        while true {
            let dotGit = dir.appendingPathComponent(".git")
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: dotGit.path, isDirectory: &isDir) {
                let configURL: URL?
                if isDir.boolValue {
                    configURL = dotGit.appendingPathComponent("config")
                } else if let text = try? String(contentsOf: dotGit, encoding: .utf8),
                          let line = text.split(whereSeparator: \.isNewline)
                              .first(where: { $0.lowercased().hasPrefix("gitdir:") }) {
                    let rawPath = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespacesAndNewlines)
                    let gitDir = rawPath.hasPrefix("/")
                        ? URL(fileURLWithPath: rawPath, isDirectory: true)
                        : dir.appendingPathComponent(rawPath, isDirectory: true).standardizedFileURL
                    let commonDirFile = gitDir.appendingPathComponent("commondir")
                    if let commonRaw = try? String(contentsOf: commonDirFile, encoding: .utf8)
                        .trimmingCharacters(in: .whitespacesAndNewlines),
                       !commonRaw.isEmpty {
                        let commonDir = commonRaw.hasPrefix("/")
                            ? URL(fileURLWithPath: commonRaw, isDirectory: true)
                            : gitDir.appendingPathComponent(commonRaw, isDirectory: true).standardizedFileURL
                        configURL = commonDir.appendingPathComponent("config")
                    } else {
                        configURL = gitDir.appendingPathComponent("config")
                    }
                } else {
                    configURL = nil
                }
                if let configURL, let configText = try? String(contentsOf: configURL, encoding: .utf8) {
                    return parseRemoteURL(fromGitConfig: configText)
                }
                return nil
            }
            let parent = dir.deletingLastPathComponent()
            if parent.path == dir.path { return nil }
            dir = parent
        }
    }

    /// Extracts `remote.origin.url` (or the first `[remote "..."]` url) from a `.git/config` file.
    static func parseRemoteURL(fromGitConfig content: String) -> String? {
        var currentRemote: String?
        var firstRemoteURL: String?
        for rawLine in content.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix(";") { continue }
            if line.hasPrefix("[") && line.hasSuffix("]") {
                let header = line.dropFirst().dropLast().trimmingCharacters(in: .whitespaces)
                if header.lowercased().hasPrefix("remote "),
                   let q1 = header.firstIndex(of: "\""),
                   let q2 = header.lastIndex(of: "\""), q2 > q1 {
                    currentRemote = String(header[header.index(after: q1)..<q2])
                } else {
                    currentRemote = nil
                }
                continue
            }
            guard let remote = currentRemote else { continue }
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            guard key == "url" else { continue }
            let val = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            guard !val.isEmpty else { continue }
            if remote == "origin" { return val }
            if firstRemoteURL == nil { firstRemoteURL = val }
        }
        return firstRemoteURL
    }

    /// Builds a clickable HTTPS PR/MR URL from a git remote URL and PR number.
    static func pullRequestURL(prNumber: Int, remoteURL: String) -> URL? {
        let trimmed = remoteURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard prNumber > 0, !trimmed.isEmpty else { return nil }
        let host: String
        var repoPath: String

        if trimmed.contains("://") {
            guard let comps = URLComponents(string: trimmed),
                  let h = comps.host, !h.isEmpty else { return nil }
            host = h
            repoPath = comps.path
        } else if let colon = trimmed.firstIndex(of: ":") {
            let hostPart = String(trimmed[..<colon])
            host = hostPart.split(separator: "@").last.map(String.init) ?? hostPart
            repoPath = String(trimmed[trimmed.index(after: colon)...])
        } else {
            return nil
        }

        while repoPath.hasPrefix("/") { repoPath.removeFirst() }
        while repoPath.hasSuffix("/") { repoPath.removeLast() }
        if repoPath.hasSuffix(".git") { repoPath.removeLast(4) }
        guard !host.isEmpty, !repoPath.isEmpty else { return nil }

        let lowerHost = host.lowercased()
        let prPath: String
        if lowerHost.contains("gitlab") {
            prPath = "/\(repoPath)/-/merge_requests/\(prNumber)"
        } else if lowerHost.contains("bitbucket") {
            prPath = "/\(repoPath)/pull-requests/\(prNumber)"
        } else {
            prPath = "/\(repoPath)/pull/\(prNumber)"
        }
        return URL(string: "https://\(host)\(prPath)")
    }

    static func resolvePullRequestURL(prNumber: Int, workingDirectory: String) -> URL? {
        guard let remote = gitRemoteURL(for: workingDirectory) else { return nil }
        return pullRequestURL(prNumber: prNumber, remoteURL: remote)
    }
}

/// Responsive composer footer bar: keeps model + effort tightly paired (`6pt`), halves inter-item
/// spacing (`16pt` → `8pt`) when horizontal space gets tight, and completely hides context summary
/// before dir/branch get crushed.
final class TspComposerBarRow: NSStackView {
    var normalSpacing: CGFloat = 16
    var tightSpacing: CGFloat = 8
    var modelEffortSpacing: CGFloat = 6
    weak var modelView: NSView?
    weak var effortView: NSView?
    weak var contextView: NSView?
    weak var flexSpacer: NSView?
    var shrinkableViews: [NSView] = []
    private var cachedNaturalWidths: [ObjectIdentifier: CGFloat] = [:]

    private func naturalWidth(of view: NSView) -> CGFloat {
        let id = ObjectIdentifier(view)
        if let cached = cachedNaturalWidths[id], cached > 0 {
            return cached
        }
        let intrinsic = view.intrinsicContentSize.width
        let w = intrinsic > 0 ? intrinsic : view.fittingSize.width
        if w > 0 { cachedNaturalWidths[id] = w }
        return max(0, w)
    }

    private func totalWidth(spacing sp: CGFloat, includeContext: Bool, useShrinkFloor: Bool) -> CGFloat {
        let shrinkSet = Set(shrinkableViews.map(ObjectIdentifier.init))
        var items: [NSView] = []
        for v in arrangedSubviews {
            if v === flexSpacer { continue }
            if v === contextView && !includeContext { continue }
            items.append(v)
        }
        guard !items.isEmpty else { return 0 }
        var sum: CGFloat = edgeInsets.left + edgeInsets.right
        for (idx, v) in items.enumerated() {
            if useShrinkFloor && shrinkSet.contains(ObjectIdentifier(v)) {
                sum += min(naturalWidth(of: v), 72)
            } else {
                sum += naturalWidth(of: v)
            }
            if idx + 1 < items.count {
                if v === modelView && items[idx + 1] === effortView {
                    sum += modelEffortSpacing
                } else {
                    sum += sp
                }
            }
        }
        // Account for flexSpacer's extra gap when present between left and right groups.
        if flexSpacer != nil, items.count >= 2 {
            sum += sp
        }
        return sum
    }

    override func layout() {
        let avail = bounds.width
        if avail > 1 {
            let naturalAtNormal = totalWidth(spacing: normalSpacing, includeContext: true, useShrinkFloor: false)
            let isTight = naturalAtNormal > avail
            let desiredSpacing = isTight ? tightSpacing : normalSpacing
            if abs(spacing - desiredSpacing) > 0.5 {
                spacing = desiredSpacing
            }
            if let modelView, effortView != nil {
                setCustomSpacing(modelEffortSpacing, after: modelView)
            }
            if let contextView {
                let minNeededWithContext = totalWidth(spacing: desiredSpacing, includeContext: true, useShrinkFloor: true)
                let shouldHideContext = minNeededWithContext > avail
                if contextView.isHidden != shouldHideContext {
                    contextView.isHidden = shouldHideContext
                }
            }
        }
        super.layout()
    }
}

// MARK: - Main Pure-AppKit TSP Surface View

final class TspSurfaceView: NSView {
    private static let contentMaxWidth: CGFloat = 1000
    private static let narrowComposerThreshold: CGFloat = 700
    private var lastComposerNarrow = false
    private var mainIsFullScreenPicker = false
    private var mainStackWidthConstraint: NSLayoutConstraint?
    private var dockStackWidthConstraint: NSLayoutConstraint?
    private var caretOverlayLeadingConstraint: NSLayoutConstraint?
    private let session: TspSession
    private let mainScrollView = NSScrollView()
    private let mainContentView = FlippedView()
    private let mainStack = NSStackView()
    private let dockSeparator = NSView()
    private let dockContainer = FlippedView()
    private let layerHost = TspLayerHostView()

    /// Incremental cache of top-level `main` child views keyed by node ID (§5.1).
    private var mainItemCache: [String: (view: NSView, subtreeVersion: UInt64, foldVersion: UInt64, blobVersion: UInt64)] = [:]
    private var blobImageCache: [String: NSImage] = [:]
    private var lastRenderedSurfaceId: String?
    private var lastDockSubtreeVersion: UInt64 = 0
    private var lastDockBlobVersion: UInt64 = 0
    private var lastRenderedFoldVersion: UInt64 = 0
    private var lastLayerSubtreeVersion: UInt64 = 0
    private var lastFocusedId: String?
    private var lastPreeditText: String = ""
    private var renderScheduled = false
    private var pendingRenderWorkItem: DispatchWorkItem?
    private var lastMainRenderUptime: TimeInterval = 0
    private var lastUserTypingUptime: TimeInterval = 0
    private var clockTimer: Timer?
    private var hasLiveClockNodes = false
    private var mainHasLiveClockNodes = false
    private var dockHasLiveClockNodes = false
    private var isBuildingDock = false
    private var currentMainRootChildId: String?
    private var dockLiveClockUpdaters: [(Int, Double) -> Void] = []
    private var mainLiveClockUpdaters: [String: [(Int, Double) -> Void]] = [:]
    private var lastMountedDockEditorId: String?
    private var lastDockStructuralSignature: String = ""
    private var clockPhase: Int = 0
    private var caretVisible: Bool = true
    private weak var focusedEditorView: NSView?
    private var focusedCaretUpdater: ((Bool) -> Void)?
    private var selectionObserver: NSObjectProtocol?
    private var selectionKeyMonitor: Any?
    private var lastCopiedSelection: String = ""
    private var copiedIconNodeIds: Set<String> = []
    private var selectionFlashWorkItem: DispatchWorkItem?
    private var activeOptionMenu: TspOptionMenuPopover?
    private var optionMenuBackdrop: TspInteractiveBox?
    private var optionMenuKeyMonitor: Any?
    private var dockEmptyHeightConstraint: NSLayoutConstraint?
    private var pickerViewCache: [String: TspPickerView] = [:]
    private var cachedGitRemoteByCwd: [String: String] = [:]
    private var listViewCache: [String: TspListView] = [:]
    private let nativeEditorBox = FlippedView()
    private let nativeEditorScroll = NSScrollView()
    private let nativeEditorView = TspEditorTextView()
    private let nativeEditorPlaceholder = NSTextField(labelWithString: "")
    private var nativeEditorHeightConstraint: NSLayoutConstraint?
    private var isUsingNativeEditor = false
    var preeditText: String = "" {
        didSet {
            if preeditText != oldValue {
                scheduleRender()
            }
        }
    }

    /// Returns whether this pane is the currently active pane in its tab.
    var isActivePaneProvider: (() -> Bool)?
    /// Callback to keep `GhosttySurfaceView` as first responder when the user clicks inside TSP UI.
    var onRequestTerminalFirstResponder: (() -> Void)?
    /// Notifies `GhosttySurfaceView` when the native editor gains focus so terminal focus stays active.
    var onEditorDidFocus: (() -> Void)?
    /// Current cell geometry provider for `resize` + `ack`.
    var geometryProvider: (() -> (cols: Int, cellW: Double, cellH: Double))?
    /// Forward keys (Enter, Tab, Esc, Ctrl+C, Opt+P, history arrows) from the native editor to Ghostty PTY.
    var onForwardKeyToTerminal: ((NSEvent) -> Void)?
    /// Forward terminal-scoped menu actions (Cmd+K, Cmd+Shift+=/-) when the native editor is first responder.
    var onForwardTerminalAction: ((TspTerminalMenuAction) -> Void)?
    /// Forward dropped file paths or pasted terminal payloads to Ghostty bracketed paste so `omp` attaches images/files.
    var onPasteTextToTerminal: ((String) -> Void)?
    /// Current formatted working directory (e.g. `~/src/cterm`) displayed before git branch in composer bar.
    var workingDirectoryProvider: (() -> String)?
    /// Current session title derived from terminal OSC 0/2 title or surface title.
    var sessionNameProvider: (() -> String)?
    /// Raw unformatted working directory path (e.g. `/Users/chris/src/cterm`) used to resolve git remote for PR links.
    var rawWorkingDirectoryProvider: (() -> String)?
    /// Optional override for resolving a PR number to a clickable URL (defaults to reading local `.git/config`).
    var pullRequestURLProvider: ((Int) -> URL?)?
    /// Optional URL open hook (defaults to `NSWorkspace.shared.open`).
    var onOpenURL: ((URL) -> Void)?
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }

    init(session: TspSession) {
        self.session = session
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = TspPalette.canvasBg.cgColor
        // Sit above the Ghostty Metal view (zPosition 0) but below PaneTree.DimmingView
        // (zPosition 1) and chrome overlays (zPosition 2) so inactive panes dim the omp UI too.
        layer?.zPosition = 0.5
        isHidden = true

        setupHierarchy()
        installSelectionCopySupport()
        registerForDraggedTypes([.fileURL, .string])
    }

    static func pasteText(from pasteboard: NSPasteboard, fileURLsOnly: Bool = false) -> String? {
        let parts: [String] = (pasteboard.pasteboardItems ?? []).compactMap { item in
            if let plist = item.propertyList(forType: .fileURL),
               let url = NSURL(pasteboardPropertyList: plist, ofType: .fileURL) as URL?,
               url.isFileURL {
                return ShellEscape.escape(url.path)
            }
            if fileURLsOnly { return nil }
            return item.string(forType: .string)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard let types = sender.draggingPasteboard.types else { return [] }
        if types.contains(.fileURL) || types.contains(.string) {
            return .copy
        }
        return []
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        draggingEntered(sender)
    }

    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        draggingEntered(sender) != []
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard let joined = Self.pasteText(from: sender.draggingPasteboard), !joined.isEmpty else {
            return false
        }
        restoreAppropriateFirstResponder()
        DispatchQueue.main.async { [weak self] in
            self?.onPasteTextToTerminal?(joined)
        }
        return true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    isolated deinit {
        clockTimer?.invalidate()
        pendingRenderWorkItem?.cancel()
        if let selectionObserver {
            NotificationCenter.default.removeObserver(selectionObserver)
        }
        if let selectionKeyMonitor {
            NSEvent.removeMonitor(selectionKeyMonitor)
        }
        if let optionMenuKeyMonitor {
            NSEvent.removeMonitor(optionMenuKeyMonitor)
        }
    }

    private func installSelectionCopySupport() {
        selectionObserver = NotificationCenter.default.addObserver(
            forName: NSTextView.didChangeSelectionNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let textView = notification.object as? NSTextView else { return }
            MainActor.assumeIsolated {
                self?.handleFieldEditorSelectionChanged(textView)
            }
        }
        selectionKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let consumed = MainActor.assumeIsolated {
                self?.handleSelectionKeyDown(event) == nil
            }
            return consumed ? nil : event
        }
    }

    private func isOurSelectionFieldEditor(_ responder: NSResponder?) -> NSTextView? {
        guard let textView = responder as? NSTextView,
              let label = textView.delegate as? TspSelectableLabel,
              label.isDescendant(of: self) else {
            return nil
        }
        return textView
    }

    func handleFieldEditorSelectionChanged(_ textView: NSTextView) {
        guard !isHidden, isOurSelectionFieldEditor(textView) != nil else { return }
        let range = textView.selectedRange()
        guard range.length > 0 else {
            selectionFlashWorkItem?.cancel()
            selectionFlashWorkItem = nil
            return
        }
        let nsString = textView.string as NSString
        guard range.location + range.length <= nsString.length else { return }
        let selected = nsString.substring(with: range)
        guard !selected.isEmpty, selected != lastCopiedSelection else { return }
        lastCopiedSelection = selected
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(selected, forType: .string)

        // Debounce green blink until drag settles so selection gives a clean copy signal without flickering.
        selectionFlashWorkItem?.cancel()
        let work = DispatchWorkItem { [weak textView] in
            guard let textView, textView.selectedRange().length > 0 else { return }
            let originalAttrs = textView.selectedTextAttributes
            textView.selectedTextAttributes = [
                .backgroundColor: TspPalette.success.withAlphaComponent(0.28),
                .foregroundColor: TspPalette.success,
            ]
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak textView] in
                textView?.selectedTextAttributes = originalAttrs
            }
        }
        selectionFlashWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14, execute: work)
    }

    private func handleSelectionKeyDown(_ event: NSEvent) -> NSEvent? {
        guard !isHidden,
              let window,
              event.window === window,
              let fieldEditor = isOurSelectionFieldEditor(window.firstResponder) else {
            return event
        }
        // NEVER swallow Command shortcuts (Cmd+T, Cmd+W, Cmd+C, Cmd+A, etc.) so they fire on the first press.
        if event.modifierFlags.contains(.command) {
            return event
        }
        // Hand non-Command typing right back to the native editor or Ghostty/omp so typing never beeps.
        fieldEditor.setSelectedRange(NSRange(location: 0, length: 0))
        if !focusNativeEditorIfEligible() {
            onRequestTerminalFirstResponder?()
        }
        if let target = window.firstResponder, target !== fieldEditor {
            target.keyDown(with: event)
            return nil
        }
        return event
    }

    func containsFirstResponder(in window: NSWindow?) -> Bool {
        guard let responder = window?.firstResponder as? NSView else { return false }
        return responder === self || responder.isDescendant(of: self)
    }

    @discardableResult
    func focusNativeEditorIfEligible() -> Bool {
        guard !isHidden,
              isUsingNativeEditor,
              session.activeSurface?.mode == .inline,
              !session.hasModalLayerOverlay,
              let window,
              nativeEditorBox.window === window else {
            return false
        }
        if window.firstResponder !== nativeEditorView {
            window.makeFirstResponder(nativeEditorView)
        }
        return true
    }

    private func restoreAppropriateFirstResponder() {
        if !focusNativeEditorIfEligible() {
            onRequestTerminalFirstResponder?()
        }
    }
    func invalidateDockForChromeUpdate() {
        guard !isHidden else { return }
        lastDockSubtreeVersion = 0
        lastDockStructuralSignature = ""
        scheduleRender()
    }

    private func setupNativeEditor() {
        nativeEditorBox.translatesAutoresizingMaskIntoConstraints = false
        nativeEditorBox.wantsLayer = true
        nativeEditorBox.layer?.backgroundColor = TspPalette.editorBg.cgColor
        nativeEditorBox.layer?.cornerRadius = 10
        nativeEditorBox.layer?.borderWidth = 0
        nativeEditorBox.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        nativeEditorScroll.translatesAutoresizingMaskIntoConstraints = false
        nativeEditorScroll.drawsBackground = false
        nativeEditorScroll.hasVerticalScroller = true
        nativeEditorScroll.hasHorizontalScroller = false
        nativeEditorScroll.autohidesScrollers = true
        nativeEditorScroll.scrollerStyle = .overlay
        nativeEditorScroll.borderType = .noBorder

        nativeEditorView.isEditable = true
        nativeEditorView.isSelectable = true
        nativeEditorView.isRichText = false
        nativeEditorView.importsGraphics = false
        nativeEditorView.allowsUndo = false
        nativeEditorView.isAutomaticQuoteSubstitutionEnabled = false
        nativeEditorView.isAutomaticDashSubstitutionEnabled = false
        nativeEditorView.isAutomaticTextReplacementEnabled = false
        nativeEditorView.isAutomaticSpellingCorrectionEnabled = false
        nativeEditorView.isContinuousSpellCheckingEnabled = false
        nativeEditorView.isGrammarCheckingEnabled = false
        nativeEditorView.drawsBackground = false
        nativeEditorView.insertionPointColor = TspPalette.fg
        nativeEditorView.selectedTextAttributes = [
            .backgroundColor: TspPalette.editorSelectionBg,
            .foregroundColor: NSColor(srgbRed: 0.96, green: 0.96, blue: 0.96, alpha: 1),
        ]
        nativeEditorView.textContainerInset = NSSize(width: 10, height: 10)
        nativeEditorView.isVerticallyResizable = true
        nativeEditorView.isHorizontallyResizable = false
        nativeEditorView.minSize = NSSize(width: 0, height: 78)
        nativeEditorView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        nativeEditorView.autoresizingMask = [.width]
        nativeEditorView.textContainer?.lineFragmentPadding = 0
        nativeEditorView.textContainer?.widthTracksTextView = true
        nativeEditorView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        nativeEditorView.applyDefaultTypingAttributes()

        nativeEditorView.hasCaretAnchoredOverlay = { [weak self] in
            self?.session.hasCaretAnchoredOverlay ?? false
        }
        nativeEditorView.onAcceptSelectedSkill = { [weak self] in
            self?.session.activateSelectedSkillAutocomplete() ?? false
        }
        nativeEditorView.onSendOverlayArrow = { [weak self] isUp in
            self?.session.sendRawPty(Data([0x1B, 0x5B, isUp ? 0x41 : 0x42]))
        }
        nativeEditorView.onEdit = { [weak self] sf, id, from, to, text, cursor, len in
            self?.session.sendEdit(surfaceId: sf, nodeId: id, from: from, to: to, text: text, cursor: cursor, len: len)
        }
        nativeEditorView.onUndo = { [weak self] sf, id in
            self?.session.sendUndo(surfaceId: sf, nodeId: id)
        }
        nativeEditorView.onForwardKey = { [weak self] event in
            self?.onForwardKeyToTerminal?(event)
        }
        nativeEditorView.onForwardTerminalAction = { [weak self] action in
            self?.onForwardTerminalAction?(action)
        }
        nativeEditorView.onPasteTextToTerminal = { [weak self] text in
            self?.onPasteTextToTerminal?(text)
        }
        nativeEditorView.onLocalTypingActivity = { [weak self] in
            self?.lastUserTypingUptime = ProcessInfo.processInfo.systemUptime
        }
        nativeEditorView.onPageScroll = { [weak self] up in
            self?.scrollMainPage(up: up)
        }
        nativeEditorView.onContentHeightChanged = { [weak self] in
            guard let self else { return }
            let wasNearBottom = (self.session.activeSurface?.mode == .inline) && self.isMainScrolledNearBottom()
            let savedOrigin = self.mainScrollView.contentView.bounds.origin
            if self.updateNativeEditorHeightAndPlaceholder() {
                self.layoutSubtreeIfNeeded()
                if wasNearBottom {
                    self.scrollMainToBottom()
                } else {
                    let clip = self.mainScrollView.contentView
                    let maxY = max(0, self.mainContentView.frame.height - clip.bounds.height)
                    let clampedY = min(max(0, savedOrigin.y), maxY)
                    if abs(clip.bounds.origin.y - clampedY) > 0.5 {
                        clip.scroll(to: NSPoint(x: savedOrigin.x, y: clampedY))
                        self.mainScrollView.reflectScrolledClipView(clip)
                    }
                }
            }
        }
        nativeEditorView.onDidBecomeFirstResponder = { [weak self] in
            guard let self else { return }
            if let sf = self.nativeEditorView.activeSurfaceId,
               let nodeId = self.nativeEditorView.activeNodeId,
               self.session.activeSurface?.document.focusedId != nodeId {
                self.session.sendFocus(surfaceId: sf, nodeId: nodeId)
            }
            self.onEditorDidFocus?()
        }

        nativeEditorScroll.documentView = nativeEditorView

        nativeEditorPlaceholder.translatesAutoresizingMaskIntoConstraints = false
        nativeEditorPlaceholder.drawsBackground = false
        nativeEditorPlaceholder.isBordered = false
        nativeEditorPlaceholder.isEditable = false
        nativeEditorPlaceholder.isSelectable = false
        nativeEditorPlaceholder.lineBreakMode = .byTruncatingTail
        nativeEditorPlaceholder.maximumNumberOfLines = 1
        nativeEditorPlaceholder.font = TspPalette.bodyFont(size: 14)
        nativeEditorPlaceholder.textColor = TspPalette.dim
        nativeEditorPlaceholder.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        nativeEditorBox.addSubview(nativeEditorScroll)
        nativeEditorBox.addSubview(nativeEditorPlaceholder)

        let heightConstraint = nativeEditorBox.heightAnchor.constraint(equalToConstant: 78)
        nativeEditorHeightConstraint = heightConstraint

        NSLayoutConstraint.activate([
            heightConstraint,
            nativeEditorScroll.leadingAnchor.constraint(equalTo: nativeEditorBox.leadingAnchor),
            nativeEditorScroll.trailingAnchor.constraint(equalTo: nativeEditorBox.trailingAnchor),
            nativeEditorScroll.topAnchor.constraint(equalTo: nativeEditorBox.topAnchor),
            nativeEditorScroll.bottomAnchor.constraint(equalTo: nativeEditorBox.bottomAnchor),
            nativeEditorPlaceholder.leadingAnchor.constraint(equalTo: nativeEditorBox.leadingAnchor, constant: 10),
            nativeEditorPlaceholder.trailingAnchor.constraint(lessThanOrEqualTo: nativeEditorBox.trailingAnchor, constant: -10),
            nativeEditorPlaceholder.topAnchor.constraint(equalTo: nativeEditorBox.topAnchor, constant: 10),
        ])
    }

    @discardableResult
    private func updateNativeEditorHeightAndPlaceholder() -> Bool {
        let isEmpty = nativeEditorView.string.isEmpty
        nativeEditorPlaceholder.isHidden = !isEmpty || nativeEditorView.hasMarkedText() || !nativeEditorView.ghostText.isEmpty
        if isEmpty {
            if nativeEditorHeightConstraint?.constant != 78 {
                nativeEditorHeightConstraint?.constant = 78
                return true
            }
            return false
        }
        guard let lm = nativeEditorView.layoutManager,
              let tc = nativeEditorView.textContainer,
              nativeEditorView.bounds.width >= 40,
              tc.containerSize.width >= 40 else {
            return false
        }
        lm.ensureLayout(for: tc)
        let usedHeight = lm.usedRect(for: tc).height + nativeEditorView.textContainerInset.height * 2
        let clamped = max(78, min(176, ceil(usedHeight)))
        if nativeEditorHeightConstraint?.constant != clamped {
            nativeEditorHeightConstraint?.constant = clamped
            return true
        }
        return false
    }

    private func setupHierarchy() {
        mainScrollView.translatesAutoresizingMaskIntoConstraints = false
        mainScrollView.drawsBackground = true
        mainScrollView.backgroundColor = TspPalette.canvasBg
        mainScrollView.hasVerticalScroller = true
        mainScrollView.hasHorizontalScroller = false
        mainScrollView.autohidesScrollers = true
        mainScrollView.scrollerStyle = .overlay
        mainScrollView.borderType = .noBorder

        mainContentView.translatesAutoresizingMaskIntoConstraints = false
        mainStack.translatesAutoresizingMaskIntoConstraints = false
        mainStack.orientation = .vertical
        mainStack.alignment = .leading
        mainStack.spacing = 6
        mainStack.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 12, right: 12)

        mainContentView.addSubview(mainStack)
        mainScrollView.documentView = mainContentView

        dockSeparator.translatesAutoresizingMaskIntoConstraints = false
        dockSeparator.isHidden = true

        dockContainer.translatesAutoresizingMaskIntoConstraints = false
        dockContainer.wantsLayer = true
        dockContainer.layer?.backgroundColor = TspPalette.canvasBg.cgColor
        setContentCompressionResistancePriority(.init(1), for: .horizontal)
        mainScrollView.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        mainScrollView.setContentHuggingPriority(.init(1), for: .vertical)
        dockContainer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        dockContainer.setContentHuggingPriority(.required, for: .vertical)
        mainStack.setClippingResistancePriority(.init(1), for: .horizontal)
        setupNativeEditor()

        layerHost.translatesAutoresizingMaskIntoConstraints = false
        layerHost.wantsLayer = true

        addSubview(mainScrollView)
        addSubview(dockSeparator)
        addSubview(dockContainer)
        addSubview(layerHost)

        let clipView = mainScrollView.contentView
        let dockMaxHeight = dockContainer.heightAnchor.constraint(lessThanOrEqualTo: heightAnchor, multiplier: 0.48)
        dockMaxHeight.priority = .defaultHigh
        let dockEmptyHeight = dockContainer.heightAnchor.constraint(equalToConstant: 0)
        dockEmptyHeight.isActive = true
        dockEmptyHeightConstraint = dockEmptyHeight

        NSLayoutConstraint.activate([
            mainScrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            mainScrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            mainScrollView.topAnchor.constraint(equalTo: topAnchor),
            mainScrollView.bottomAnchor.constraint(equalTo: dockSeparator.topAnchor),

            mainContentView.leadingAnchor.constraint(equalTo: clipView.leadingAnchor),
            mainContentView.trailingAnchor.constraint(equalTo: clipView.trailingAnchor),
            mainContentView.topAnchor.constraint(equalTo: clipView.topAnchor),
            mainContentView.widthAnchor.constraint(equalTo: clipView.widthAnchor),

            mainStack.centerXAnchor.constraint(equalTo: mainContentView.centerXAnchor),
            mainStack.topAnchor.constraint(equalTo: mainContentView.topAnchor),
            mainStack.bottomAnchor.constraint(equalTo: mainContentView.bottomAnchor),
            dockSeparator.leadingAnchor.constraint(equalTo: leadingAnchor),
            dockSeparator.trailingAnchor.constraint(equalTo: trailingAnchor),
            dockSeparator.heightAnchor.constraint(equalToConstant: 0),
            dockSeparator.bottomAnchor.constraint(equalTo: dockContainer.topAnchor),

            dockContainer.leadingAnchor.constraint(equalTo: leadingAnchor),
            dockContainer.trailingAnchor.constraint(equalTo: trailingAnchor),
            dockContainer.bottomAnchor.constraint(equalTo: bottomAnchor),
            dockMaxHeight,

            layerHost.leadingAnchor.constraint(equalTo: leadingAnchor),
            layerHost.trailingAnchor.constraint(equalTo: trailingAnchor),
            layerHost.topAnchor.constraint(equalTo: topAnchor),
            layerHost.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        dockContainer.layer?.masksToBounds = true
        mainStack.setContentHuggingPriority(.init(1), for: .horizontal)
        // Explicit constant width updated from `bounds.width` so `mainStack` and `dock` always
        // match identically (capped at `contentMaxWidth`) without ever feeding width constraints
        // back into `NSSplitView`'s divider solver.
        let mainWidth = mainStack.widthAnchor.constraint(equalToConstant: 0)
        mainWidth.priority = .init(999)
        mainStackWidthConstraint = mainWidth
        mainWidth.isActive = true
        for name in [NSScrollView.willStartLiveScrollNotification, NSScrollView.didLiveScrollNotification] {
            NotificationCenter.default.addObserver(forName: name, object: mainScrollView, queue: .main) { _ in
                MainActor.assumeIsolated {
                    TspHoverRevealContainer.suppressForScroll()
                }
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        restoreAppropriateFirstResponder()
        super.mouseDown(with: event)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateContentWidths(forWidth: newSize.width)
    }

    private func composerContentLeadingInset(forWidth width: CGFloat? = nil) -> CGFloat {
        let available = max(0, width ?? bounds.width)
        let dockTarget = min(available, Self.contentMaxWidth)
        return max(0, floor((available - dockTarget) / 2)) + 12
    }

    private func updateContentWidths(forWidth width: CGFloat? = nil) {
        let available = max(0, width ?? bounds.width)
        let mainTarget = mainIsFullScreenPicker ? available : min(available, Self.contentMaxWidth)
        let dockTarget = min(available, Self.contentMaxWidth)
        if let c = mainStackWidthConstraint, abs(c.constant - mainTarget) > 0.5 {
            c.constant = mainTarget
        }
        if let c = dockStackWidthConstraint, abs(c.constant - dockTarget) > 0.5 {
            c.constant = dockTarget
        }
        let caretLead = composerContentLeadingInset(forWidth: available)
        if let c = caretOverlayLeadingConstraint, abs(c.constant - caretLead) > 0.5 {
            c.constant = caretLead
        }
    }

    override func layout() {
        updateContentWidths()
        super.layout()
        if nativeEditorBox.superview != nil {
            updateNativeEditorHeightAndPlaceholder()
        }
        let narrow = isComposerNarrow
        if narrow != lastComposerNarrow {
            lastComposerNarrow = narrow
            invalidateDockForChromeUpdate()
        }
    }

    private var isComposerNarrow: Bool {
        bounds.width > 0 && bounds.width < Self.narrowComposerThreshold
    }

    override func scrollWheel(with event: NSEvent) {
        TspHoverRevealContainer.suppressForScroll()
        super.scrollWheel(with: event)
        if isActivePaneProvider?() == true,
           let window,
           (window.firstResponder == nil || window.firstResponder === window) {
            restoreAppropriateFirstResponder()
        }
    }

    /// Screen-space caret rect for anchoring macOS IME popups on focused `editor`/`input` (§7.1).
    func focusedCaretScreenRect() -> NSRect? {
        guard !isHidden, let editor = focusedEditorView, let window else { return nil }
        let local = NSRect(x: 10, y: max(4, editor.bounds.height - 22), width: 2, height: 18)
        let windowRect = editor.convert(local, to: nil)
        return window.convertToScreen(windowRect)
    }

    /// Local `PgUp`/`PgDn` scrolling when focused inside dock `editor` (§7.1).
    func scrollMainPage(up: Bool) {
        let clip = mainScrollView.contentView
        let page = max(40, clip.bounds.height - 32)
        let currentY = clip.bounds.origin.y
        let maxY = max(0, mainContentView.frame.height - clip.bounds.height)
        let targetY = up ? max(0, currentY - page) : min(maxY, currentY + page)
        clip.scroll(to: NSPoint(x: 0, y: targetY))
        mainScrollView.reflectScrolledClipView(clip)
    }

    /// Coalesce document mutations to at most one render + one `ack` per runloop tick (§6.1),
    /// pacing rapid `main`-only streaming frames so typing in `nativeEditorView` stays responsive.
    func scheduleRender() {
        let now = ProcessInfo.processInfo.systemUptime
        let delay: TimeInterval = {
            guard let surface = session.activeSurface,
                  !isHidden,
                  lastRenderedSurfaceId == surface.id else {
                return 0
            }
            let doc = surface.document
            let interactiveChange = (lastFocusedId != doc.focusedId)
                || (lastPreeditText != preeditText)
                || (session.localFoldVersion != lastRenderedFoldVersion)
                || (doc.layerNode?.subtreeVersion ?? 0) != lastLayerSubtreeVersion
                || doc.pendingScroll != nil
                || doc.pendingReveal != nil
                || dockContainer.subviews.isEmpty
            if interactiveChange { return 0 }
            let dockDirty = (doc.dockNode?.subtreeVersion ?? 0) != lastDockSubtreeVersion
                || session.blobVersion != lastDockBlobVersion
            if dockDirty {
                // Allow structural dock changes immediately; editor-only echoes don't need to starve typing.
                if let dock = doc.dockNode,
                   let editorId = lastMountedDockEditorId,
                   dockStructuralSignature(dock: dock, in: doc, editorNodeId: editorId) != lastDockStructuralSignature {
                    return 0
                }
            }
            let isActivelyTyping = (now - lastUserTypingUptime) < 0.16
            let minInterval: TimeInterval = isActivelyTyping ? 0.10 : 0.045
            let elapsed = now - lastMainRenderUptime
            return elapsed < minInterval ? (minInterval - elapsed) : 0
        }()

        if renderScheduled {
            if delay == 0, let pending = pendingRenderWorkItem {
                pending.cancel()
                pendingRenderWorkItem = nil
                let work = DispatchWorkItem { [weak self] in
                    self?.pendingRenderWorkItem = nil
                    self?.renderNow()
                }
                pendingRenderWorkItem = work
                DispatchQueue.main.async(execute: work)
            }
            return
        }

        renderScheduled = true
        let work = DispatchWorkItem { [weak self] in
            self?.pendingRenderWorkItem = nil
            self?.renderNow()
        }
        pendingRenderWorkItem = work
        if delay > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }

    /// Re-renders composer metadata (session name / PR link) when terminal OSC 0 title updates asynchronously.
    func refreshComposerMetadata() {
        guard session.activeSurface != nil else { return }
        lastDockSubtreeVersion = 0
        lastDockStructuralSignature = ""
        scheduleRender()
    }

    private func handleAsyncDiagramRendered() {
        let wasNearBottom = (session.activeSurface?.mode == .inline) && isMainScrolledNearBottom()
        let savedOrigin = mainScrollView.contentView.bounds.origin
        layoutSubtreeIfNeeded()
        if wasNearBottom {
            scrollMainToBottom()
        } else {
            let clip = mainScrollView.contentView
            let maxY = max(0, mainContentView.frame.height - clip.bounds.height)
            let clampedY = min(max(0, savedOrigin.y), maxY)
            if abs(clip.bounds.origin.y - clampedY) > 0.5 {
                clip.scroll(to: NSPoint(x: savedOrigin.x, y: clampedY))
                mainScrollView.reflectScrolledClipView(clip)
            }
        }
    }

    /// Computes a structural+version signature for `dock` that excludes editable text/cursor/decor/ghost
    /// changes on the mounted native editor node so keystrokes update the editor in-place without
    /// tearing down `dockContainer` or re-laying out long conversations.
    private func dockStructuralSignature(
        dock: TspNode,
        in doc: TspDocument,
        editorNodeId: String?
    ) -> String {
        var parts: [String] = []
        func visit(_ node: TspNode) {
            if let editorNodeId, node.id == editorNodeId {
                let ro = node.props["readonly"]?.boolValue == true ? "1" : "0"
                let vim = node.props["mode"]?.stringValue != nil ? "1" : "0"
                parts.append("E:\(node.id):\(node.kind):\(node.isHidden ? 1 : 0):\(ro):\(vim):\(node.children.joined(separator: ","))")
            } else {
                parts.append("N:\(node.id):\(node.version):\(node.children.joined(separator: ","))")
            }
            for cid in node.children {
                if let child = doc.node(cid) {
                    visit(child)
                }
            }
        }
        visit(dock)
        return parts.joined(separator: "|")
    }

    /// Fast path: updates the mounted native dock editor in place when only its text/cursor/decor/ghost changed.
    /// Returns `(handled, heightChanged)`.
    private func tryUpdateMountedDockEditorInPlace(
        surface: TspSurface,
        doc: TspDocument
    ) -> (handled: Bool, heightChanged: Bool) {
        guard isUsingNativeEditor,
              !dockContainer.subviews.isEmpty,
              nativeEditorBox.superview != nil,
              let editorId = lastMountedDockEditorId,
              let editorNode = doc.node(editorId),
              !editorNode.isHidden,
              editorNode.props["readonly"]?.boolValue != true,
              editorNode.props["mode"]?.stringValue == nil,
              session.supportsNativeEdit,
              let dock = doc.dockNode else {
            return (false, false)
        }
        let sig = dockStructuralSignature(dock: dock, in: doc, editorNodeId: editorId)
        guard sig == lastDockStructuralSignature else {
            return (false, false)
        }
        let text = editorNode.props["text"]?.stringValue ?? ""
        let placeholder = editorNode.props["placeholder"]?.stringValue ?? ""
        let cursorUtf16 = max(0, min(text.utf16.count, editorNode.props["cursor"]?.intValue ?? text.utf16.count))
        let decor = TspEditorDecor.parse(editorNode.props["decor"])
        let ghost = editorNode.props["ghost"]?.stringValue ?? ""
        if nativeEditorPlaceholder.stringValue != placeholder {
            nativeEditorPlaceholder.stringValue = placeholder
        }
        nativeEditorView.canNativeUndo = session.supportsNativeUndo
        nativeEditorView.syncFromProgram(
            surfaceId: surface.id,
            nodeId: editorNode.id,
            text: text,
            cursorUtf16: cursorUtf16,
            decor: decor,
            ghost: ghost
        )
        let heightChanged = updateNativeEditorHeightAndPlaceholder()
        return (true, heightChanged)
    }

    func renderNow() {
        renderScheduled = false
        pendingRenderWorkItem?.cancel()
        pendingRenderWorkItem = nil
        let preFirstResponder = window?.firstResponder
        let paneOwnedFocus = (preFirstResponder === nativeEditorView)
            || (preFirstResponder === superview?.subviews.first)
            || containsFirstResponder(in: window)
            || ((preFirstResponder == nil || preFirstResponder === window) && isActivePaneProvider?() == true)

        guard let surface = session.activeSurface else {
            let shouldRestoreTerminal = paneOwnedFocus
            isHidden = true
            isUsingNativeEditor = false
            lastRenderedSurfaceId = nil
            pickerViewCache.removeAll()
            listViewCache.removeAll()
            caretOverlayLeadingConstraint = nil
            nativeEditorView.resetForNewSurface()
            stopClockTimer()
            focusedEditorView = nil
            if shouldRestoreTerminal {
                onRequestTerminalFirstResponder?()
            }
            return
        }

        isHidden = false
        let doc = surface.document
        let sans = surface.font == "sans"
        let surfaceChanged = (lastRenderedSurfaceId != surface.id)

        if surfaceChanged {
            lastRenderedSurfaceId = surface.id
            mainItemCache.removeAll()
            pickerViewCache.removeAll()
            listViewCache.removeAll()
            caretOverlayLeadingConstraint = nil
            nativeEditorView.resetForNewSurface()
            mainStack.arrangedSubviews.forEach {
                mainStack.removeArrangedSubview($0)
                $0.removeFromSuperview()
            }
            lastDockSubtreeVersion = 0
            lastDockStructuralSignature = ""
            lastMountedDockEditorId = nil
            dockLiveClockUpdaters.removeAll()
            mainLiveClockUpdaters.removeAll()
            lastLayerSubtreeVersion = 0
            if surface.mode == .screen {
                isUsingNativeEditor = false
            }
        }

        let isFullScreenPicker = singleScreenPickerNode(in: doc, surface: surface) != nil
        mainStack.edgeInsets = isFullScreenPicker
            ? NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
            : NSEdgeInsets(top: 10, left: 12, bottom: 24, right: 12)
        let savedScrollOrigin = mainScrollView.contentView.bounds.origin
        let foldChanged = (session.localFoldVersion != lastRenderedFoldVersion)
        lastRenderedFoldVersion = session.localFoldVersion
        let wasNearBottom = (surface.mode == .inline) && isMainScrolledNearBottom()
        hasLiveClockNodes = false
        mainHasLiveClockNodes = false
        let dockVer = doc.dockNode?.subtreeVersion ?? 0
        let focusChanged = lastFocusedId != doc.focusedId || lastPreeditText != preeditText
        let dockDirty = surfaceChanged
            || dockVer != lastDockSubtreeVersion
            || session.blobVersion != lastDockBlobVersion
            || focusChanged
            || dockContainer.subviews.isEmpty
        var willRebuildDock = dockDirty
        var dockChanged = false

        if dockDirty && !surfaceChanged && !focusChanged && session.blobVersion == lastDockBlobVersion {
            let inPlace = tryUpdateMountedDockEditorInPlace(surface: surface, doc: doc)
            if inPlace.handled {
                willRebuildDock = false
                dockChanged = inPlace.heightChanged
                lastDockSubtreeVersion = dockVer
                if dockHasLiveClockNodes {
                    hasLiveClockNodes = true
                }
            }
        } else if !dockDirty && dockHasLiveClockNodes {
            hasLiveClockNodes = true
        }

        if willRebuildDock {
            dockHasLiveClockNodes = false
            lastDockBlobVersion = session.blobVersion
            focusedEditorView = nil
            focusedCaretUpdater = nil
        }

        let layerVer = doc.layerNode?.subtreeVersion ?? 0
        let willRebuildLayer = surfaceChanged || layerVer != lastLayerSubtreeVersion || focusChanged

        // 1. Reconcile `main` region incrementally by top-level child `subtreeVersion`.
        let mainChanged = reconcileMain(surface: surface, doc: doc, sans: sans, isFullScreenPicker: isFullScreenPicker)
        if mainChanged {
            lastMainRenderUptime = ProcessInfo.processInfo.systemUptime
        }

        // 2. Rebuild `dock` only when structural/non-editor nodes changed, focus/preedit changed, or blobs updated.
        if willRebuildDock {
            rebuildDock(surface: surface, doc: doc, sans: sans)
            lastDockSubtreeVersion = dockVer
            dockChanged = true
        }

        // 3. Rebuild `layer` overlays when dirty.
        var layerChanged = false
        if willRebuildLayer {
            layerChanged = rebuildLayer(surface: surface, doc: doc, sans: sans)
            lastLayerSubtreeVersion = layerVer
        }

        lastFocusedId = doc.focusedId
        lastPreeditText = preeditText
        let consumedTransients = doc.pendingScroll != nil || doc.pendingReveal != nil
        let needsLayoutPass = mainChanged || dockChanged || layerChanged || surfaceChanged || consumedTransients

        if needsLayoutPass {
            layoutSubtreeIfNeeded()
            var editorHeightChanged = false
            if nativeEditorBox.superview != nil {
                editorHeightChanged = updateNativeEditorHeightAndPlaceholder()
            }
            // Second pass only when layout still needs settling (e.g. newly wrapped NSTextField or editor height change).
            if editorHeightChanged || surfaceChanged || dockChanged || layerChanged || mainContentView.needsLayout || mainStack.needsLayout {
                layoutSubtreeIfNeeded()
            }
        }

        // 4. Honor `reveal`, `scroll`, or sticky-bottom scrolling (inline chat only; screen surfaces start at top).
        if let pendingScroll = doc.pendingScroll {
            doc.pendingScroll = nil
            applyScrollAmount(pendingScroll.amount)
        } else if let pendingReveal = doc.pendingReveal {
            doc.pendingReveal = nil
            if let targetView = mainItemCache[pendingReveal.id]?.view {
                targetView.scrollToVisible(targetView.bounds)
            }
        } else if surface.mode == .screen {
            if surfaceChanged {
                scrollMainToTop()
            }
        } else if needsLayoutPass {
            if wasNearBottom && !foldChanged {
                scrollMainToBottom()
            } else if !surfaceChanged {
                let clip = mainScrollView.contentView
                let maxY = max(0, mainContentView.frame.height - clip.bounds.height)
                let clampedY = min(max(0, savedScrollOrigin.y), maxY)
                if abs(clip.bounds.origin.y - clampedY) > 0.5 {
                    clip.scroll(to: NSPoint(x: savedScrollOrigin.x, y: clampedY))
                    mainScrollView.reflectScrolledClipView(clip)
                }
            }
        }

        // 5. Preserve / route keyboard focus reliably across startup, dock rebuilds, pickers, and modals.
        if session.hasModalLayerOverlay || surface.mode == .screen || !isUsingNativeEditor {
            if paneOwnedFocus || window?.firstResponder === nativeEditorView {
                onRequestTerminalFirstResponder?()
            }
        } else if isUsingNativeEditor, paneOwnedFocus, (willRebuildDock || surfaceChanged || focusChanged || window?.firstResponder !== nativeEditorView) {
            _ = focusNativeEditorIfEligible()
        }

        // 6. Manage live clock timer (spinners, elapsed ages, fallback caret blink).
        updateClockTimer(needed: hasLiveClockNodes || dockHasLiveClockNodes || (!isUsingNativeEditor && doc.focusedId != nil))
        // 7. Emit resize + single coalesced frame `ack` (§6.1).
        if let geom = geometryProvider?() {
            session.didDrawFrame(
                cols: geom.cols, cellW: geom.cellW, cellH: geom.cellH,
                consumedTransients: consumedTransients
            )
        } else {
            session.didDrawFrame(consumedTransients: consumedTransients)
        }
    }

    private func scrollMainToTop() {
        let clip = mainScrollView.contentView
        clip.scroll(to: NSPoint(x: 0, y: 0))
        mainScrollView.reflectScrolledClipView(clip)
    }
    private func isMainScrolledNearBottom() -> Bool {
        let clip = mainScrollView.contentView
        let docHeight = mainContentView.frame.height
        let visibleMaxY = clip.bounds.origin.y + clip.bounds.height
        return docHeight <= clip.bounds.height + 1 || (docHeight - visibleMaxY) <= 44
    }

    private func scrollMainToBottom() {
        let clip = mainScrollView.contentView
        let maxY = max(0, mainContentView.frame.height - clip.bounds.height)
        clip.scroll(to: NSPoint(x: 0, y: maxY))
        mainScrollView.reflectScrolledClipView(clip)
    }

    private func applyScrollAmount(_ amount: String) {
        let clip = mainScrollView.contentView
        let currentY = clip.bounds.origin.y
        let maxY = max(0, mainContentView.frame.height - clip.bounds.height)
        let targetY: CGFloat
        switch amount {
        case "line-up": targetY = max(0, currentY - 24)
        case "line-down": targetY = min(maxY, currentY + 24)
        case "page-up": targetY = max(0, currentY - max(40, clip.bounds.height - 32))
        case "page-down": targetY = min(maxY, currentY + max(40, clip.bounds.height - 32))
        case "start": targetY = 0
        case "end": targetY = maxY
        default: return
        }
        clip.scroll(to: NSPoint(x: 0, y: targetY))
        mainScrollView.reflectScrolledClipView(clip)
    }

    private func updateClockTimer(needed: Bool) {
        if needed && clockTimer == nil {
            // 80ms tick (~12.5fps) gives smooth 0.1s decimal progression without skipping tenths.
            clockTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.isHidden else { return }
                    self.clockPhase &+= 1
                    if self.clockPhase % 6 == 0 {
                        self.caretVisible.toggle()
                        self.focusedCaretUpdater?(self.caretVisible)
                    }
                    let nowMs = ProcessInfo.processInfo.systemUptime * 1000
                    if self.dockHasLiveClockNodes && !self.dockLiveClockUpdaters.isEmpty {
                        for updater in self.dockLiveClockUpdaters {
                            updater(self.clockPhase, nowMs)
                        }
                    } else if self.dockHasLiveClockNodes {
                        self.lastDockSubtreeVersion = 0
                        self.lastDockStructuralSignature = ""
                        self.scheduleRender()
                    }
                    if self.mainHasLiveClockNodes {
                        let hasMainUpdaters = self.mainLiveClockUpdaters.values.contains { !$0.isEmpty }
                        if hasMainUpdaters {
                            for updaters in self.mainLiveClockUpdaters.values {
                                for updater in updaters {
                                    updater(self.clockPhase, nowMs)
                                }
                            }
                        } else {
                            self.scheduleRender()
                        }
                    }
                }
            }
        } else if !needed {
            stopClockTimer()
        }
    }

    private func stopClockTimer() {
        clockTimer?.invalidate()
        clockTimer = nil
    }

    // MARK: - Region Builders


    /// Returns the sole visible screen-sized `picker` in `main` (unwrapping single-child layout containers).
    private func singleScreenPickerNode(in doc: TspDocument, surface: TspSurface) -> TspNode? {
        guard let main = doc.mainNode else { return nil }
        var current = main
        while true {
            let visible = current.children.compactMap { doc.node($0) }.filter { hasVisibleContent($0, in: doc) }
            guard visible.count == 1 else { return nil }
            let only = visible[0]
            if only.kind == "picker" {
                return (surface.mode == .screen || only.props["size"]?.stringValue == "screen") ? only : nil
            }
            if only.kind == "col" || only.kind == "row" || only.kind == "card" || only.kind == "box" {
                current = only
                continue
            }
            return nil
        }
    }
    @discardableResult
    private func reconcileMain(
        surface: TspSurface,
        doc: TspDocument,
        sans: Bool,
        isFullScreenPicker: Bool
    ) -> Bool {
        let desiredIds = (doc.mainNode?.children ?? []).filter { cid in
            guard let node = doc.node(cid) else { return false }
            // Skip bare `spacer` nodes and empty containers in `main` so hidden/collapsed items never leave black voids.
            guard node.kind != "spacer" else { return false }
            return hasVisibleContent(node, in: doc)
        }
        let desiredSet = Set(desiredIds)

        var didMutate = false
        // Evict removed items from cache.
        for existingId in Array(mainItemCache.keys) where !desiredSet.contains(existingId) {
            mainLiveClockUpdaters.removeValue(forKey: existingId)
            if let removed = mainItemCache.removeValue(forKey: existingId) {
                mainStack.removeArrangedSubview(removed.view)
                removed.view.removeFromSuperview()
                didMutate = true
            }
        }

        mainIsFullScreenPicker = isFullScreenPicker
        updateContentWidths()
        let nowMs = ProcessInfo.processInfo.systemUptime * 1000
        var resolvedEntries: [(node: TspNode, view: NSView)] = []
        resolvedEntries.reserveCapacity(desiredIds.count)
        for childId in desiredIds {
            guard let node = doc.node(childId) else { continue }
            let view: NSView
            let containsClock = subtreeHasLiveClock(node, in: doc)
            if containsClock {
                hasLiveClockNodes = true
                mainHasLiveClockNodes = true
            }

            if let cached = mainItemCache[childId],
               cached.subtreeVersion == node.subtreeVersion,
               cached.foldVersion == session.localFoldVersion,
               cached.blobVersion == session.blobVersion {
                view = cached.view
            } else {
                mainLiveClockUpdaters[childId] = []
                currentMainRootChildId = childId
                view = buildView(for: node, in: doc, surface: surface, sans: sans, nowMs: nowMs)
                currentMainRootChildId = nil
                if mainLiveClockUpdaters[childId]?.isEmpty == true {
                    mainLiveClockUpdaters.removeValue(forKey: childId)
                }
                mainItemCache[childId] = (
                    view: view,
                    subtreeVersion: node.subtreeVersion,
                    foldVersion: session.localFoldVersion,
                    blobVersion: session.blobVersion
                )
                didMutate = true
            }
            resolvedEntries.append((node: node, view: view))
        }

        let widthDelta: CGFloat = isFullScreenPicker ? 0 : -24
        func configureSpacing() {
            guard !isFullScreenPicker else { return }
            var lastIntroView: NSView?
            var lastIntroWasWelcome = false
            var sawConversation = false
            for entry in resolvedEntries {
                let role = entry.node.role ?? ""
                let view = entry.view
                let isWelcome = role == "omp.welcome" || role == "omp.welcome.block"
                let isNotice = role.hasPrefix("omp.notice.")
                let isTurn = role == "omp.user" || role == "omp.assistant"
                if isNotice && lastIntroWasWelcome, let prev = lastIntroView {
                    mainStack.setCustomSpacing(12, after: prev)
                }
                if (isWelcome || isNotice) && !sawConversation {
                    lastIntroView = view
                    lastIntroWasWelcome = isWelcome
                } else if isTurn && !sawConversation {
                    sawConversation = true
                    if let intro = lastIntroView {
                        mainStack.setCustomSpacing(28, after: intro)
                    }
                }
                if isTurn {
                    mainStack.setCustomSpacing(4, after: view)
                }
            }
        }

        // Skip tearing down and re-adding `mainStack` when `main` views are identical (e.g. while typing in dock).
        let existingArranged = mainStack.arrangedSubviews
        if resolvedEntries.count == existingArranged.count,
           zip(resolvedEntries, existingArranged).allSatisfy({ $0.view === $1 }) {
            return didMutate
        }

        // Fast path A: same count — swap only the mutated slot(s) in-place (typical during streaming turns).
        if !isFullScreenPicker && resolvedEntries.count == existingArranged.count {
            for idx in 0..<resolvedEntries.count where existingArranged[idx] !== resolvedEntries[idx].view {
                let oldView = existingArranged[idx]
                let newView = resolvedEntries[idx].view
                mainStack.removeArrangedSubview(oldView)
                oldView.removeFromSuperview()
                mainStack.insertArrangedSubview(newView, at: idx)
                newView.widthAnchor.constraint(equalTo: mainStack.widthAnchor, constant: widthDelta).isActive = true
            }
            configureSpacing()
            return true
        }

        // Fast path B: pure append at the end — keep all existing turns untouched.
        if !isFullScreenPicker && resolvedEntries.count > existingArranged.count,
           zip(existingArranged, resolvedEntries).allSatisfy({ $0 === $1.view }) {
            for idx in existingArranged.count..<resolvedEntries.count {
                let newView = resolvedEntries[idx].view
                mainStack.addArrangedSubview(newView)
                newView.widthAnchor.constraint(equalTo: mainStack.widthAnchor, constant: widthDelta).isActive = true
            }
            configureSpacing()
            return true
        }

        for v in existingArranged {
            mainStack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }

        for entry in resolvedEntries {
            let view = entry.view
            mainStack.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: mainStack.widthAnchor, constant: widthDelta).isActive = true
            if isFullScreenPicker {
                view.heightAnchor.constraint(equalTo: mainScrollView.contentView.heightAnchor).isActive = true
            }
        }
        configureSpacing()
        return true
    }

    private func rebuildDock(surface: TspSurface, doc: TspDocument, sans: Bool) {
        isUsingNativeEditor = false
        lastMountedDockEditorId = nil
        dockLiveClockUpdaters.removeAll()
        dockContainer.subviews.forEach { $0.removeFromSuperview() }
        guard let dock = doc.dockNode else {
            dockSeparator.isHidden = true
            dockEmptyHeightConstraint?.isActive = true
            lastDockStructuralSignature = ""
            return
        }
        let visibleChildren = dock.children
            .compactMap { doc.node($0) }
            .filter { hasVisibleContent($0, in: doc) }
        dockSeparator.isHidden = visibleChildren.isEmpty
        dockEmptyHeightConstraint?.isActive = visibleChildren.isEmpty
        guard !visibleChildren.isEmpty else {
            lastDockStructuralSignature = ""
            return
        }

        let nowMs = ProcessInfo.processInfo.systemUptime * 1000
        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.edgeInsets = NSEdgeInsets(top: 6, left: 12, bottom: 12, right: 12)
        stack.setHuggingPriority(.required, for: .vertical)

        isBuildingDock = true
        defer { isBuildingDock = false }
        for child in visibleChildren {
            if subtreeHasLiveClock(child, in: doc) {
                hasLiveClockNodes = true
                dockHasLiveClockNodes = true
            }
            let v = buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs)
            stack.addArrangedSubview(v)
            v.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24).isActive = true
        }
        dockContainer.addSubview(stack)
        stack.setContentHuggingPriority(.init(1), for: .horizontal)
        let dockWidth = stack.widthAnchor.constraint(equalToConstant: min(max(0, bounds.width), Self.contentMaxWidth))
        dockWidth.priority = .init(999)
        dockStackWidthConstraint = dockWidth
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: dockContainer.centerXAnchor),
            dockWidth,
            stack.topAnchor.constraint(equalTo: dockContainer.topAnchor),
            stack.bottomAnchor.constraint(equalTo: dockContainer.bottomAnchor),
        ])
        lastDockStructuralSignature = dockStructuralSignature(
            dock: dock,
            in: doc,
            editorNodeId: lastMountedDockEditorId
        )
    }

    @discardableResult
    private func rebuildLayer(surface: TspSurface, doc: TspDocument, sans: Bool) -> Bool {
        guard let layer = doc.layerNode else {
            let had = !layerHost.subviews.isEmpty
            layerHost.subviews.forEach { $0.removeFromSuperview() }
            layerHost.hasInteractiveLayerContent = false
            layerHost.isModal = false
            layerHost.layer?.backgroundColor = NSColor.clear.cgColor
            layerHost.onOutsideClick = nil
            caretOverlayLeadingConstraint = nil
            return had
        }
        let visibleChildren = layer.children.compactMap { doc.node($0) }.filter { !$0.isHidden }
        if visibleChildren.isEmpty {
            let had = !layerHost.subviews.isEmpty
            layerHost.subviews.forEach { $0.removeFromSuperview() }
            layerHost.hasInteractiveLayerContent = false
            layerHost.isModal = false
            layerHost.layer?.backgroundColor = NSColor.clear.cgColor
            layerHost.onOutsideClick = nil
            caretOverlayLeadingConstraint = nil
            return had
        }

        // Fast path 1: single picker overlay already mounted — update in-place without tearing down layerHost.
        if visibleChildren.count == 1,
           visibleChildren[0].kind == "picker",
           let existingPicker = pickerViewCache[visibleChildren[0].id],
           layerHost.subviews.count == 1,
           layerHost.subviews[0] === existingPicker {
            let nowMs = ProcessInfo.processInfo.systemUptime * 1000
            _ = buildPicker(visibleChildren[0], doc: doc, surface: surface, sans: sans, nowMs: nowMs)
            return false
        }

        // Fast path 2: single caret-anchored autocomplete overlay with a mounted `TspListView` —
        // update the list in-place so arrow navigation and typing never reset scroll position.
        if visibleChildren.count == 1,
           visibleChildren[0].kind == "overlay",
           visibleChildren[0].props["anchor"]?["caret"] != nil,
           let listNode = findDescendant(in: doc, root: visibleChildren[0], matching: { $0.kind == "list" }),
           let existingList = listViewCache[listNode.id],
           layerHost.subviews.count == 1,
           existingList.isDescendant(of: layerHost.subviews[0]) {
            existingList.update(node: listNode, doc: doc, sans: sans)
            return false
        }

        layerHost.subviews.forEach { $0.removeFromSuperview() }
        layerHost.hasInteractiveLayerContent = true
        layerHost.layer?.backgroundColor = NSColor.clear.cgColor
        layerHost.onOutsideClick = nil
        caretOverlayLeadingConstraint = nil

        let nowMs = ProcessInfo.processInfo.systemUptime * 1000
        let hasModal = visibleChildren.contains {
            $0.props["modal"]?.boolValue == true
                || ($0.kind == "picker" && $0.props["anchor"]?["caret"] == nil && $0.props["modal"]?.boolValue != false)
                || ($0.role?.hasPrefix("omp.overlay.") ?? false)
        }
        layerHost.isModal = hasModal
        if hasModal {
            layerHost.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.52).cgColor
        }

        // Wire outside-click action from topmost overlay if present.
        if let top = visibleChildren.last {
            if let outsideAct = top.props["actions"]?["outside"]?.stringValue {
                layerHost.onOutsideClick = { [weak self] in
                    self?.session.sendAction(surfaceId: surface.id, nodeId: top.id, rawAction: outsideAct)
                }
            } else if top.kind == "picker" {
                let closeAct = Self.pickerCloseAction(for: top)
                layerHost.onOutsideClick = { [weak self] in
                    self?.session.sendAction(surfaceId: surface.id, nodeId: top.id, rawAction: closeAct)
                }
            }
        }

        for child in visibleChildren {
            let v = buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs)
            v.translatesAutoresizingMaskIntoConstraints = false
            layerHost.addSubview(v)

            if child.props["anchor"]?["caret"] != nil {
                // Anchor autocomplete / mention-picker popups to `layerHost` (never to `nativeEditorBox`,
                // which is re-parented on dock rebuilds and would deactivate the leading constraint).
                let leadAnchor = v.leadingAnchor.constraint(
                    equalTo: layerHost.leadingAnchor,
                    constant: composerContentLeadingInset()
                )
                caretOverlayLeadingConstraint = leadAnchor
                let prefWidth = v.widthAnchor.constraint(equalToConstant: 560)
                prefWidth.priority = .defaultHigh
                let minWidth = v.widthAnchor.constraint(greaterThanOrEqualToConstant: 280)
                minWidth.priority = .defaultLow
                NSLayoutConstraint.activate([
                    leadAnchor,
                    prefWidth,
                    minWidth,
                    v.trailingAnchor.constraint(lessThanOrEqualTo: layerHost.trailingAnchor, constant: -14),
                    v.widthAnchor.constraint(lessThanOrEqualToConstant: 620),
                    v.bottomAnchor.constraint(equalTo: dockSeparator.topAnchor, constant: -6),
                    v.heightAnchor.constraint(lessThanOrEqualTo: layerHost.heightAnchor, multiplier: 0.48),
                ])
            } else if child.kind == "picker" {
                if child.props["size"]?.stringValue == "screen" {
                    NSLayoutConstraint.activate([
                        v.leadingAnchor.constraint(equalTo: layerHost.leadingAnchor),
                        v.trailingAnchor.constraint(equalTo: layerHost.trailingAnchor),
                        v.topAnchor.constraint(equalTo: layerHost.topAnchor),
                        v.bottomAnchor.constraint(equalTo: layerHost.bottomAnchor),
                    ])
                } else {
                    let prefW = v.widthAnchor.constraint(equalTo: layerHost.widthAnchor, multiplier: 0.86)
                    prefW.priority = .defaultHigh
                    let prefH = v.heightAnchor.constraint(equalTo: layerHost.heightAnchor, multiplier: 0.80)
                    prefH.priority = .defaultHigh
                    NSLayoutConstraint.activate([
                        v.centerXAnchor.constraint(equalTo: layerHost.centerXAnchor),
                        v.centerYAnchor.constraint(equalTo: layerHost.centerYAnchor),
                        prefW,
                        prefH,
                        v.widthAnchor.constraint(lessThanOrEqualTo: layerHost.widthAnchor, constant: -24),
                        v.heightAnchor.constraint(lessThanOrEqualTo: layerHost.heightAnchor, constant: -24),
                    ])
                }
            } else {
                // Centered modal overlay.
                NSLayoutConstraint.activate([
                    v.centerXAnchor.constraint(equalTo: layerHost.centerXAnchor),
                    v.centerYAnchor.constraint(equalTo: layerHost.centerYAnchor),
                    v.widthAnchor.constraint(lessThanOrEqualTo: layerHost.widthAnchor, multiplier: 0.85),
                    v.widthAnchor.constraint(greaterThanOrEqualToConstant: 320),
                    v.heightAnchor.constraint(lessThanOrEqualTo: layerHost.heightAnchor, multiplier: 0.78),
                ])
            }
        }
        return true
    }

    private func subtreeHasLiveClock(_ node: TspNode, in doc: TspDocument) -> Bool {
        if node.kind == "spinner" || node.kind == "elapsed" {
            return true
        }
        if node.kind == "tool", node.props["status"]?.stringValue == "running" {
            return true
        }
        if !node.ageStarts.isEmpty { return true }
        for cid in node.children {
            if let child = doc.node(cid), subtreeHasLiveClock(child, in: doc) {
                return true
            }
        }
        return false
    }

    private func subtreeHasFoldable(_ node: TspNode, in doc: TspDocument) -> Bool {
        if node.kind == "section" || node.kind == "tool" { return true }
        for cid in node.children {
            if let child = doc.node(cid), subtreeHasFoldable(child, in: doc) {
                return true
            }
        }
        return false
    }

    /// Returns false for empty layout containers (such as pre-mounted `dock` placeholder `col`s)
    /// so they don't add dead vertical spacing in `NSStackView`s.
    private func shouldSuppressToast(_ node: TspNode) -> Bool {
        guard node.kind == "toast" else { return false }
        let text = (node.props["text"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return text.hasPrefix("copied")
    }

    /// Returns false for empty layout containers (such as pre-mounted `dock` placeholder `col`s)
    /// and suppressed copy toasts so they don't add dead spacing or bottom bubbles.
    private func hasVisibleContent(_ node: TspNode, in doc: TspDocument) -> Bool {
        guard !node.isHidden,
              !shouldSuppressToast(node),
              node.role != "omp.composer.context" else { return false }
        switch node.kind {
        case "col", "row", "buttons", "status":
            if (node.props["grow"]?.numberValue ?? 0) > 0 { return true }
            return node.children.contains { cid in
                guard let child = doc.node(cid) else { return false }
                return hasVisibleContent(child, in: doc)
            }
        case "md":
            let t = (node.props["text"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return !t.isEmpty
        case "text":
            let t = (node.props["text"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let hasSpans = !(node.props["spans"]?.arrayValue ?? []).isEmpty
            return !t.isEmpty || hasSpans
        case "section":
            if sectionHasVisibleHeader(node, in: doc) {
                return true
            }
            let headNodeId = node.props["head"]?.stringValue
            return node.children.contains { cid in
                guard cid != headNodeId, let child = doc.node(cid) else { return false }
                return hasVisibleContent(child, in: doc)
            }
        default:
            return true
        }
    }

    private func sectionHasVisibleHeader(_ node: TspNode, in doc: TspDocument) -> Bool {
        if let headSpans = node.props["head"]?.arrayValue,
           headSpans.contains(where: { !($0["t"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
            return true
        }
        if let headId = node.props["head"]?.stringValue, !headId.isEmpty {
            if let headNode = doc.node(headId) {
                return hasVisibleContent(headNode, in: doc)
            }
            return !headId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if let title = node.props["title"]?.stringValue,
           !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        return false
    }

    // MARK: - Kind Renderers

    private func buildView(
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
        } else if node.role == "omp.compaction" {
            content = buildCompaction(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
        } else if node.role == "omp.marker.request" {
            content = buildRequestMarker(node, doc: doc, sans: sans)
        } else if node.role == "omp.composer.line" {
            content = buildComposerLine(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
        } else if node.role == "omp.composer.bar" {
            content = buildComposerBar(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
        } else if node.role == "omp.composer.chip" {
            content = buildComposerChip(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
        } else if node.role == "omp.composer.model" {
            return buildComposerModel(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
        } else if node.role == "omp.composer.effort" {
            content = buildComposerEffort(node, doc: doc, sans: sans)
        } else if node.role == "omp.turn.usage" || node.role == "omp.user.tools" {
            content = buildTurnMetaRow(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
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
        case "code":
            content = buildCode(node)
        case "diff":
            content = buildDiff(node)
        case "ansi":
            content = buildAnsi(node)
        case "rows":
            content = buildRows(node)
        case "kv":
            content = buildKV(node, sans: sans)
        case "stats":
            content = buildStats(node, sans: sans)
        case "table":
            content = buildTable(node, sans: sans)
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
        case "progress", "meter":
            content = buildMeter(node, sans: sans)
        case "effort":
            content = buildEffort(node)
        case "editor", "input":
            content = buildEditor(node, doc: doc, surface: surface, sans: sans)
        case "button":
            content = buildButton(node, surface: surface, sans: sans)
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
            content = buildChecklist(node, sans: sans)
            default:
                content = buildText(node, in: doc, sans: sans)
            }
        }
        if let tooltip = node.props["title"]?.stringValue, !tooltip.isEmpty {
            content.toolTip = tooltip
        }

        if node.role == "omp.composer.context" {
            return content
        }
        return attachActionsIfNeeded(content, node: node, surface: surface)
    }

    private func gapPoints(_ raw: String?) -> CGFloat {
        switch raw {
        case "none": return 0
        case "xs": return 4
        case "sm": return 6
        case "md": return 10
        case "lg": return 14
        default: return 6
        }
    }

    private func buildStack(
        _ node: TspNode,
        orientation: NSUserInterfaceLayoutOrientation,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double
    ) -> NSView {
        let isWorkingRow = (orientation == .horizontal && node.role == "omp.working")
        var visibleChildren = node.children.compactMap { doc.node($0) }.filter { child in
            if orientation == .vertical {
                if node.role == "omp.welcome.block" && child.kind == "spacer" {
                    return false
                }
                return hasVisibleContent(child, in: doc)
            }
            return !child.isHidden
        }
        // Empty flex spacer containers (e.g. `row { grow: 1 }` in `omp.working`) must not become
        // vertically unconstrained NSStackViews that bloat dock height.
        if visibleChildren.isEmpty && (node.props["grow"]?.numberValue ?? 0) > 0 {
            let flex = NSView()
            flex.translatesAutoresizingMaskIntoConstraints = false
            flex.setContentHuggingPriority(.init(1), for: .horizontal)
            flex.setContentCompressionResistancePriority(.init(1), for: .horizontal)
            let zeroH = flex.heightAnchor.constraint(equalToConstant: 0)
            zeroH.priority = .defaultLow
            zeroH.isActive = true
            return flex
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

        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = orientation
        stack.spacing = gapPoints(node.props["gap"]?.stringValue)
        stack.setClippingResistancePriority(.init(1), for: .horizontal)
        stack.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        stack.setHuggingPriority(orientation == .vertical ? .required : .defaultHigh, for: .vertical)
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
        let assistantHPad: CGFloat = isAssistantTurn ? 10 : 0
        if isAssistantTurn {
            stack.edgeInsets = NSEdgeInsets(top: 2, left: assistantHPad, bottom: 0, right: assistantHPad)
        } else if node.role == "omp.welcome.block" {
            stack.spacing = 12
        } else if isWorkingRow {
            stack.edgeInsets = NSEdgeInsets(top: 2, left: 2, bottom: 2, right: 2)
        }

        var hoverUsageView: NSView?
        var lastBodyView: NSView?
        for child in visibleChildren {
            let cv = buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs)
            let arranged: NSView
            if isAssistantTurn && child.role == "omp.turn.usage" {
                let usageRow = FlippedView()
                usageRow.translatesAutoresizingMaskIntoConstraints = false
                usageRow.alphaValue = 0
                usageRow.addSubview(cv)
                NSLayoutConstraint.activate([
                    cv.leadingAnchor.constraint(equalTo: usageRow.leadingAnchor),
                    cv.trailingAnchor.constraint(lessThanOrEqualTo: usageRow.trailingAnchor),
                    cv.topAnchor.constraint(equalTo: usageRow.topAnchor),
                    cv.bottomAnchor.constraint(equalTo: usageRow.bottomAnchor),
                ])
                hoverUsageView = usageRow
                arranged = usageRow
                if let prev = lastBodyView {
                    stack.setCustomSpacing(1, after: prev)
                }
            } else {
                lastBodyView = cv
                arranged = cv
            }
            stack.addArrangedSubview(arranged)
            if orientation == .vertical {
                arranged.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -(assistantHPad * 2)).isActive = true
            } else {
                let isEditor = child.kind == "editor" || child.kind == "input"
                let grows = (child.props["grow"]?.numberValue ?? 0) > 0 || isEditor
                if isEditor && visibleChildren.count == 1 {
                    cv.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
                } else if grows {
                    cv.setContentHuggingPriority(.init(1), for: .horizontal)
                    cv.setContentCompressionResistancePriority(.init(1), for: .horizontal)
                } else {
                    cv.setContentHuggingPriority(.defaultHigh, for: .horizontal)
                    cv.setContentCompressionResistancePriority(.init(200), for: .horizontal)
                }
            }
        }
        if orientation == .horizontal && node.role == "omp.composer.chips" {
            // Keep fixed-size attachment chips cleanly left-aligned instead of stretching the first chip.
            let trailingSpacer = NSView()
            trailingSpacer.translatesAutoresizingMaskIntoConstraints = false
            trailingSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
            trailingSpacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
            trailingSpacer.heightAnchor.constraint(equalToConstant: 0).isActive = true
            stack.addArrangedSubview(trailingSpacer)
        }
        if let hoverUsageView {
            let wrapper = TspHoverRevealContainer()
            wrapper.translatesAutoresizingMaskIntoConstraints = false
            wrapper.revealedView = hoverUsageView
            wrapper.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor),
                stack.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor),
                stack.topAnchor.constraint(equalTo: wrapper.topAnchor),
                stack.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor),
            ])
            return wrapper
        }
        return stack
    }

    private func plainText(of node: TspNode) -> String {
        if let spans = node.props["spans"]?.arrayValue, !spans.isEmpty {
            return spans.compactMap { $0["t"]?.stringValue }.joined()
        }
        return node.props["text"]?.stringValue ?? ""
    }

    private func findDescendant(in doc: TspDocument, root: TspNode, matching: (TspNode) -> Bool) -> TspNode? {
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
    private func buildWelcome(_ node: TspNode, doc: TspDocument, sans: Bool) -> NSView {
        let wordmark = findDescendant(in: doc, root: node) { $0.role == "omp.welcome.wordmark" }.map(plainText) ?? "omp"
        let version = findDescendant(in: doc, root: node) { $0.role == "omp.welcome.version" }.map(plainText) ?? ""
        let tipNode = findDescendant(in: doc, root: node) { $0.role == "omp.welcome.tip-text" }
        let tip = tipNode.map(plainText) ?? ""

        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 3
        stack.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 2, right: 10)

        let headerText = version.isEmpty ? wordmark : "\(wordmark) \(version)"
        stack.addArrangedSubview(makeLabel(NSAttributedString(string: headerText, attributes: [
            .font: TspPalette.bodyFont(sans: sans, size: 14, weight: .regular),
            .foregroundColor: TspPalette.muted,
        ])))

        if !tip.isEmpty {
            let tipLabel = makeLabel(NSAttributedString(string: tip, attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 13.5, weight: .regular),
                .foregroundColor: TspPalette.dim,
            ]))
            stack.addArrangedSubview(tipLabel)
            tipLabel.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -20).isActive = true
        }
        return stack
    }

    /// Understated two-line notice block (e.g. `omp.notice.info` update banner): title on line 1, detail below.
    private func buildNotice(_ node: TspNode, doc: TspDocument, sans: Bool) -> NSView {
        let iconNode = node.children.compactMap { doc.node($0) }.first { $0.kind == "icon" }
        let textNode = node.children.compactMap { doc.node($0) }.first { $0.kind == "text" || $0.kind == "md" }

        var titleStr = ""
        let bodyAttr = NSMutableAttributedString()

        if let spans = textNode?.props["spans"]?.arrayValue, !spans.isEmpty {
            let firstText = spans[0]["t"]?.stringValue ?? ""
            if spans.count > 1 {
                titleStr = firstText
                for (idx, spanVal) in spans.dropFirst().enumerated() {
                    guard var t = spanVal["t"]?.stringValue, !t.isEmpty else { continue }
                    if idx == 0 {
                        if t.hasPrefix(" · ") { t = String(t.dropFirst(3)) }
                        else if t.hasPrefix("· ") { t = String(t.dropFirst(2)) }
                    }
                    let tokens = (spanVal["s"]?.stringValue ?? "").split(separator: " ").map(String.init)
                    let isCode = tokens.contains("code") || tokens.contains("mono")
                    var attrs: [NSAttributedString.Key: Any] = [
                        .font: isCode ? TspPalette.monoFont(size: 12.5) : TspPalette.bodyFont(sans: sans, size: 13, weight: .regular),
                        .foregroundColor: isCode ? TspPalette.muted : TspPalette.dim,
                    ]
                    if isCode { attrs[.backgroundColor] = TspPalette.pillBg }
                    bodyAttr.append(NSAttributedString(string: t, attributes: attrs))
                }
            } else {
                let parts = firstText.components(separatedBy: " · ")
                if parts.count >= 2 {
                    titleStr = parts[0]
                    bodyAttr.append(NSAttributedString(string: parts.dropFirst().joined(separator: " · "), attributes: [
                        .font: TspPalette.bodyFont(sans: sans, size: 13, weight: .regular),
                        .foregroundColor: TspPalette.dim,
                    ]))
                } else {
                    titleStr = firstText
                }
            }
        } else if let raw = textNode?.props["text"]?.stringValue {
            titleStr = raw
        }

        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 2
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 4, right: 10)

        let titleRow = NSStackView()
        titleRow.translatesAutoresizingMaskIntoConstraints = false
        titleRow.orientation = .horizontal
        titleRow.alignment = .centerY
        titleRow.spacing = 5
        if let iconNode {
            titleRow.addArrangedSubview(buildIcon(iconNode, overrideColor: TspPalette.dim, pointSize: 12))
        }
        if !titleStr.isEmpty {
            titleRow.addArrangedSubview(makeLabel(NSAttributedString(string: titleStr, attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 13, weight: .regular),
                .foregroundColor: TspPalette.muted,
            ])))
        }
        stack.addArrangedSubview(titleRow)

        if bodyAttr.length > 0 {
            let bodyLabel = makeLabel(bodyAttr)
            stack.addArrangedSubview(bodyLabel)
            bodyLabel.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -20).isActive = true
        }
        return stack
    }

    /// Understated recap line (`omp.recap`), prefixed with `Recap: ` at normal text width and muted gray.
    private func buildRecap(_ node: TspNode, doc: TspDocument, sans: Bool) -> NSView {
        let children = node.children.compactMap { doc.node($0) }.filter { !$0.isHidden }
        let textNode = children.first { $0.kind == "text" || $0.kind == "md" }
        let recapText = (textNode.map(plainText) ?? node.props["text"]?.stringValue ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let insideAssistant = node.parentId.flatMap { doc.node($0)?.role } == "omp.assistant"
        let hPad: CGFloat = insideAssistant ? 0 : 10

        let displayText: String
        if recapText.isEmpty {
            displayText = ""
        } else if recapText.lowercased().hasPrefix("recap:") {
            displayText = recapText
        } else {
            displayText = "Recap: \(recapText)"
        }

        let attr = NSAttributedString(string: displayText, attributes: [
            .font: TspPalette.bodyFont(sans: sans, size: 13, weight: .regular),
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
            lbl.topAnchor.constraint(equalTo: wrap.topAnchor, constant: 4),
            lbl.bottomAnchor.constraint(equalTo: wrap.bottomAnchor, constant: -4),
        ])
        return wrap
    }

    private func strippedDecorativeSymbols(_ raw: String) -> String {
        let filteredScalars = raw.unicodeScalars.filter { scalar in
            let v = scalar.value
            // Strip Nerd Font PUA glyphs and dingbat/snowflake/asterisk markers that wrap compaction labels.
            if v >= 0xE000 && v <= 0xF8FF { return false }
            if v >= 0x2720 && v <= 0x274F { return false }
            if v == 0x2299 || v == 0x25C6 || v == 0x25C7 || v == 0x273B || v == 0x273D { return false }
            return true
        }
        let str = String(String.UnicodeScalarView(filteredScalars))
        return str.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    private func collectTextFragments(of node: TspNode, in doc: TspDocument) -> [String] {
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
    private func buildCompaction(
        _ node: TspNode,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double
    ) -> NSView {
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
        let cleanLabel = strippedDecorativeSymbols(rawLabel)
        let bodyChildren = node.children.filter { $0 != headNodeId }
            .compactMap { doc.node($0) }
            .filter { hasVisibleContent($0, in: doc) }

        let insideAssistant = node.parentId.flatMap { doc.node($0)?.role } == "omp.assistant"
        let hPad: CGFloat = insideAssistant ? 0 : 10
        let attr = NSAttributedString(string: cleanLabel, attributes: [
            .font: TspPalette.bodyFont(sans: sans, size: 13, weight: .regular),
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
                lbl.topAnchor.constraint(equalTo: wrap.topAnchor, constant: 4),
                lbl.bottomAnchor.constraint(equalTo: wrap.bottomAnchor, constant: -4),
            ])
            return wrap
        }

        let collapsed = session.effectiveCollapsed(node: node, defaultValue: node.props["collapsed"]?.boolValue ?? true)
        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.edgeInsets = NSEdgeInsets(top: 4, left: hPad, bottom: 4, right: hPad)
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
        let lbl = makeLabel(attr, selectable: false, wraps: true)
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
                cv.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -(hPad * 2)).isActive = true
            }
        }
        return stack
    }

    /// Left-aligned request diagnostic marker (`omp.marker.request`, e.g. `! stream silent 1m1s`).
    private func buildRequestMarker(_ node: TspNode, doc: TspDocument, sans: Bool) -> NSView {
        let raw = collectTextFragments(of: node, in: doc).joined(separator: " · ")
        var clean = strippedDecorativeSymbols(raw)
        if clean.hasPrefix("! ") {
            clean = String(clean.dropFirst(2))
        } else if clean.hasPrefix("!") {
            clean = String(clean.dropFirst()).trimmingCharacters(in: .whitespaces)
        }

        let insideAssistant = node.parentId.flatMap { doc.node($0)?.role } == "omp.assistant"
        let hPad: CGFloat = insideAssistant ? 0 : 10
        let attr = NSMutableAttributedString()
        attr.append(NSAttributedString(string: "! ", attributes: [
            .font: TspPalette.bodyFont(sans: sans, size: 13, weight: .medium),
            .foregroundColor: TspPalette.warning,
            .paragraphStyle: TspPalette.bodyParagraphStyle(lineSpacing: 3.5),
        ]))
        attr.append(NSAttributedString(string: clean, attributes: [
            .font: TspPalette.bodyFont(sans: sans, size: 13, weight: .regular),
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
            lbl.topAnchor.constraint(equalTo: wrap.topAnchor, constant: 3),
            lbl.bottomAnchor.constraint(equalTo: wrap.bottomAnchor, constant: -3),
        ])
        return wrap
    }

    /// Composer input row (`omp.composer.line`): puts the session name above the box (left-aligned),
    /// hoists any mode/compaction badge (e.g. `Shake <64k`) to the far right on that same top line,
    /// and gives the text box 100% full width underneath.
    private func buildComposerLine(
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
            return !(r == "omp.composer.mode" || r.hasPrefix("omp.composer.mode-"))
        }

        let parsedTitle = resolvedSessionAndPr(surface: surface)
        let sessionName = parsedTitle.sessionName

        let outer = NSStackView()
        outer.translatesAutoresizingMaskIntoConstraints = false
        outer.orientation = .vertical
        outer.alignment = .leading
        outer.spacing = 5
        outer.setClippingResistancePriority(.init(1), for: .horizontal)
        outer.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        if !sessionName.isEmpty || !modeNodes.isEmpty {
            let topRow = NSStackView()
            topRow.translatesAutoresizingMaskIntoConstraints = false
            topRow.orientation = .horizontal
            topRow.alignment = .centerY
            topRow.spacing = 10
            topRow.edgeInsets = NSEdgeInsets(top: 0, left: 2, bottom: 0, right: 2)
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

        for child in inputNodes {
            let v = buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs)
            outer.addArrangedSubview(v)
            v.widthAnchor.constraint(equalTo: outer.widthAnchor).isActive = true
        }
        return outer
    }

    /// Composer metadata bar: model name, effort, cwd before git branch, session name, context % / total, usage.
    /// Suppresses the Enter icon and deduplicates Stop when `omp.working.stop` is shown above the box.
    private func buildComposerBar(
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
        let otherNodes = visible.filter {
            $0.role != "omp.composer.model"
                && $0.role != "omp.composer.effort"
                && $0.role != "omp.composer.extras"
                && $0.role != "omp.composer.usage"
        }

        let contextNode: TspNode? = {
            guard let parentId = node.parentId, let parent = doc.node(parentId) else { return nil }
            return parent.children.compactMap { doc.node($0) }.first { $0.role == "omp.composer.context" && !$0.isHidden }
        }()

        let cwdText = workingDirectoryProvider?() ?? ""
        let narrow = isComposerNarrow
        lastComposerNarrow = narrow

        let row = TspComposerBarRow()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .horizontal
        row.alignment = .centerY
        row.normalSpacing = 16
        row.tightSpacing = 8
        row.spacing = 16
        // Keep vertical edgeInsets symmetric on a `.centerY`-aligned NSStackView so AppKit's
        // equal-priority Min.Top / Min.Bottom constraints never become ambiguous (±6pt jitter);
        // top spacing is applied via the outer wrapper below.
        row.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
        row.setClippingResistancePriority(.init(240), for: .horizontal)
        row.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        func addFixed(_ v: NSView, compression: Float = 230) {
            v.setContentHuggingPriority(.defaultHigh, for: .horizontal)
            v.setContentCompressionResistancePriority(.init(compression), for: .horizontal)
            row.addArrangedSubview(v)
        }

        // 1. Model (+ inline effort if nested inside `omp.composer.model`)
        var modelView: NSView?
        if let modelNode {
            let mv = buildView(for: modelNode, in: doc, surface: surface, sans: sans, nowMs: nowMs)
            addFixed(mv)
            modelView = mv
            row.modelView = mv
        }
        // 2. Effort (when sibling node — sits right after model name with 6pt gap)
        if let effortNode {
            let ev = buildView(for: effortNode, in: doc, surface: surface, sans: sans, nowMs: nowMs)
            addFixed(ev)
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
                    .font: TspPalette.bodyFont(sans: sans, size: 13.5),
                    .foregroundColor: TspPalette.footerFg,
                ]),
                copyText: cwdText,
                toolTip: "\(cwdText) (click to copy)",
                lineBreakMode: .byTruncatingMiddle,
                compressionPriority: 130
            )
            addFixed(cwdChip, compression: 130)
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
                    let isBranchExtra = extra.id.hasSuffix("/git")
                        || extra.props["icon"]?.stringValue == "branch"
                        || (extra.props["spans"]?.arrayValue?.contains(where: { ($0["s"]?.stringValue ?? "").contains("Git") }) == true)
                    if isPrExtra { hasPrExtra = true }
                    let ev = buildView(for: extra, in: doc, surface: surface, sans: sans, nowMs: nowMs)
                    addFixed(ev, compression: isPrExtra ? 220 : 130)
                    if isBranchExtra && branchChipView == nil {
                        branchChipView = ev
                    }
                }
            } else {
                let extrasView = buildView(for: extrasNode, in: doc, surface: surface, sans: sans, nowMs: nowMs)
                addFixed(extrasView, compression: 130)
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
            addFixed(prChip, compression: 220)
        }
        // Any other status controls (e.g. rate / stop)
        for other in otherNodes {
            addFixed(buildView(for: other, in: doc, surface: surface, sans: sans, nowMs: nowMs), compression: 220)
        }

        // Flexible spacer pushing context & cost cleanly to the right (collapses to 0 first when space is tight).
        let flexSpacer = NSView()
        flexSpacer.translatesAutoresizingMaskIntoConstraints = false
        flexSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        flexSpacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        flexSpacer.heightAnchor.constraint(equalToConstant: 0).isActive = true
        row.addArrangedSubview(flexSpacer)
        row.flexSpacer = flexSpacer

        // 5. Context (% / total) — display-only (non-clickable), hidden completely when horizontal space is tight
        if let ctx = contextNode, let ctxView = buildContextSummary(ctx, sans: sans) {
            addFixed(ctxView)
            row.contextView = ctxView
        }
        // 6. Cost / usage
        if let usageNode {
            let usageText = plainText(of: usageNode)
            if !usageText.isEmpty {
                let usageLbl = makeLabel(NSAttributedString(string: usageText, attributes: [
                    .font: TspPalette.bodyFont(sans: sans, size: 13.5),
                    .foregroundColor: TspPalette.footerFg,
                ]), selectable: false, wraps: false)
                if let tooltip = usageNode.props["title"]?.stringValue, !tooltip.isEmpty {
                    usageLbl.toolTip = tooltip
                }
                addFixed(attachActionsIfNeeded(usageLbl, node: usageNode, surface: surface))
            }
        }

        let wrapper = FlippedView()
        wrapper.translatesAutoresizingMaskIntoConstraints = false
        wrapper.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor),
            row.topAnchor.constraint(equalTo: wrapper.topAnchor, constant: 3),
            row.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor),
        ])
        return wrapper
    }

    private func buildCopyableFooterChip(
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
            label.font = display.attribute(.font, at: 0, effectiveRange: nil) as? NSFont ?? TspPalette.bodyFont(size: 13.5)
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

    private func resolvedSessionAndPr(surface: TspSurface) -> (sessionName: String, prNumber: Int?) {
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

    private func resolvePullRequestURL(prNumber: Int) -> URL? {
        if let custom = pullRequestURLProvider {
            return custom(prNumber)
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

    private func buildLinkFooterChip(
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
        label.font = TspPalette.bodyFont(sans: sans, size: 13.5)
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

    private func buildContextSummary(_ node: TspNode, sans: Bool) -> NSView? {
        let label = node.props["label"]?.stringValue ?? ""
        let total = node.props["total"]?.stringValue
        guard !label.isEmpty else { return nil }
        let text = total.map { "\(label) / \($0)" } ?? label
        let value = node.props["value"]?.numberValue ?? 0
        let color: NSColor = value > 0.85 ? TspPalette.error : (value > 0.65 ? TspPalette.warning : TspPalette.footerFg)
        let lbl = makeLabel(NSAttributedString(string: text, attributes: [
            .font: TspPalette.bodyFont(sans: sans, size: 13.5),
            .foregroundColor: color,
        ]), selectable: false, wraps: false)
        if let tooltip = node.props["title"]?.stringValue, !tooltip.isEmpty {
            lbl.toolTip = tooltip
        }
        return lbl
    }

    /// Model selector chip: model name first, inline effort after (clicking effort opens dropdown; no stray chevron).
    private func buildComposerModel(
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

        let children = node.children.compactMap { doc.node($0) }.filter { !$0.isHidden }
        let textNodes = children.filter { $0.kind == "text" }
        let effortNodes = children.filter { $0.kind == "effort" }

        for textNode in textNodes {
            let name = plainText(of: textNode)
            guard !name.isEmpty else { continue }
            let lbl = makeLabel(NSAttributedString(string: name, attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 13),
                .foregroundColor: TspPalette.fg,
            ]), selectable: false, wraps: false)
            let chip = attachActionsIfNeeded(lbl, node: node, surface: surface)
            if let tooltip = node.props["title"]?.stringValue, !tooltip.isEmpty {
                chip.toolTip = tooltip
            }
            row.addArrangedSubview(chip)
        }
        for effortNode in effortNodes {
            let v = buildEffort(effortNode)
            let chip = attachActionsIfNeeded(v, node: effortNode, surface: surface)
            if let tooltip = effortNode.props["title"]?.stringValue, !tooltip.isEmpty {
                chip.toolTip = tooltip
            }
            row.addArrangedSubview(chip)
        }
        return row
    }

    /// Effort chip in composer bar: understated non-bold level text (no loud colored dot).
    private func buildComposerEffort(_ node: TspNode, doc: TspDocument, sans: Bool) -> NSView {
        let children = node.children.compactMap { doc.node($0) }.filter { !$0.isHidden }
        let textLabel = children.first(where: { $0.kind == "text" }).map(plainText)
            ?? children.first(where: { $0.kind == "effort" })?.props["level"]?.stringValue
            ?? ""
        return makeLabel(NSAttributedString(string: textLabel, attributes: [
            .font: TspPalette.bodyFont(sans: sans, size: 13, weight: .regular),
            .foregroundColor: TspPalette.accent,
        ]), selectable: false, wraps: false)
    }

    /// Shared hover-revealed metadata/action footer for both user prompts (`omp.user.tools`)
    /// and assistant turns (`omp.turn.usage`).
    private func buildTurnMetaRow(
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
        let metaColor = TspPalette.dim

        for cid in node.children {
            guard let child = doc.node(cid), !child.isHidden else { continue }
            if child.kind == "text" {
                let text = plainText(of: child)
                guard !text.isEmpty else { continue }
                let lbl = makeLabel(NSAttributedString(string: text, attributes: [
                    .font: TspPalette.bodyFont(sans: sans, size: 12),
                    .foregroundColor: metaColor,
                ]), selectable: true, wraps: false)
                row.addArrangedSubview(attachActionsIfNeeded(lbl, node: child, surface: surface))
            } else if child.kind == "icon" {
                let iconView = buildIcon(child, overrideColor: metaColor, pointSize: 11.5)
                row.addArrangedSubview(attachActionsIfNeeded(iconView, node: child, surface: surface))
            } else {
                row.addArrangedSubview(buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs))
            }
        }
        return row
    }

    private func buildCard(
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
        let lastBodyKind = bodyChildren.last?.kind
        let lastBodyIsText = lastBodyKind == "md" || lastBodyKind == "text"
        let hasInlineImage = bodyChildren.contains { $0.role == "omp.user.images" || $0.kind == "image" }

        let isAutocompleteOverlay = isOverlay && (node.role == "omp.autocomplete" || node.props["anchor"]?["caret"] != nil)
        if isAutocompleteOverlay {
            TspOptionMenuStyle.applyContainerChrome(to: container)
            container.layer?.masksToBounds = true
        }
        let hPad: CGFloat = isAutocompleteOverlay ? TspOptionMenuStyle.containerPad : (isUserPrompt ? 10 : 11)
        let topPad: CGFloat = isAutocompleteOverlay ? TspOptionMenuStyle.containerPad : (isUserPrompt ? 9 : 8)
        // Text labels include bottom glyph/line-spacing buffer (and attachment height when paired with an image);
        // non-text tails (e.g. reaction chips) keep full 10pt.
        let bottomPad: CGFloat = isAutocompleteOverlay ? TspOptionMenuStyle.containerPad : (isUserPrompt ? (lastBodyIsText ? (hasInlineImage ? 5 : 7) : 10) : 8)
        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: topPad, left: hPad, bottom: bottomPad, right: hPad)

        if let headSpans = node.props["head"]?.arrayValue, !headSpans.isEmpty {
            let headLabel = makeLabel(TspTextFormatter.attributedString(forSpans: headSpans, sans: sans, baseSize: 13))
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
            cv.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -(hPad * 2)).isActive = true
        }

        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])

        if let toolsChild {
            // Place hover-revealed tools strip OUTSIDE and below the prompt background so it acts as margin when unhovered.
            let toolsView = buildView(for: toolsChild, in: doc, surface: surface, sans: sans, nowMs: nowMs)
            let toolsRow = FlippedView()
            toolsRow.translatesAutoresizingMaskIntoConstraints = false
            toolsRow.alphaValue = 0
            toolsRow.addSubview(toolsView)
            NSLayoutConstraint.activate([
                toolsView.leadingAnchor.constraint(equalTo: toolsRow.leadingAnchor, constant: hPad),
                toolsView.trailingAnchor.constraint(lessThanOrEqualTo: toolsRow.trailingAnchor, constant: -hPad),
                toolsView.topAnchor.constraint(equalTo: toolsRow.topAnchor, constant: 2),
                toolsView.bottomAnchor.constraint(equalTo: toolsRow.bottomAnchor, constant: 0),
            ])

            let outerStack = NSStackView()
            outerStack.translatesAutoresizingMaskIntoConstraints = false
            outerStack.orientation = .vertical
            outerStack.alignment = .leading
            outerStack.spacing = 0
            outerStack.addArrangedSubview(container)
            outerStack.addArrangedSubview(toolsRow)
            container.widthAnchor.constraint(equalTo: outerStack.widthAnchor).isActive = true
            toolsRow.widthAnchor.constraint(equalTo: outerStack.widthAnchor).isActive = true

            let wrapper = TspHoverRevealContainer()
            wrapper.translatesAutoresizingMaskIntoConstraints = false
            wrapper.revealedView = toolsRow
            wrapper.addSubview(outerStack)
            NSLayoutConstraint.activate([
                outerStack.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor),
                outerStack.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor),
                outerStack.topAnchor.constraint(equalTo: wrapper.topAnchor),
                outerStack.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor),
            ])
            return wrapper
        }
        return container
    }

    private func buildSection(
        _ node: TspNode,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double
    ) -> NSView {
        let headNodeId = node.props["head"]?.stringValue
        let headSpans = node.props["head"]?.arrayValue
        let bodyChildren = node.children.filter { $0 != headNodeId }
            .compactMap { doc.node($0) }
            .filter { hasVisibleContent($0, in: doc) }
        let hasHeader = sectionHasVisibleHeader(node, in: doc)
        let canToggle = (node.props["collapsible"]?.boolValue ?? true) && !bodyChildren.isEmpty && hasHeader
        let collapsed = canToggle
            ? session.effectiveCollapsed(node: node, defaultValue: node.props["collapsed"]?.boolValue ?? false)
            : false

        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.setHuggingPriority(.required, for: .vertical)

        if hasHeader {
            let headerBox = TspInteractiveBox()
            headerBox.translatesAutoresizingMaskIntoConstraints = false
            headerBox.onFocusTerminal = { [weak self] in self?.onRequestTerminalFirstResponder?() }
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
            headerRow.spacing = 5

            if canToggle {
                let chevron = makeLabel(NSAttributedString(string: collapsed ? "▸" : "▾", attributes: [
                    .font: TspPalette.monoFont(size: 11),
                    .foregroundColor: TspPalette.dim,
                ]), selectable: false, wraps: false)
                headerRow.addArrangedSubview(chevron)
            }

            if let headSpans, !headSpans.isEmpty {
                let attr = TspTextFormatter.attributedString(forSpans: headSpans, sans: sans, baseSize: 12.5, baseColor: TspPalette.muted)
                headerRow.addArrangedSubview(makeLabel(attr, selectable: !canToggle))
            } else if let headNodeId, let headNode = doc.node(headNodeId) {
                headerRow.addArrangedSubview(buildView(for: headNode, in: doc, surface: surface, sans: sans, nowMs: nowMs))
            } else if let title = node.props["title"]?.stringValue ?? headNodeId, !title.isEmpty {
                headerRow.addArrangedSubview(makeLabel(NSAttributedString(string: title, attributes: [
                    .font: TspPalette.bodyFont(sans: sans, size: 12.5, weight: .medium),
                    .foregroundColor: TspPalette.muted,
                ]), selectable: !canToggle))
            }

            headerBox.addSubview(headerRow)
            NSLayoutConstraint.activate([
                headerRow.leadingAnchor.constraint(equalTo: headerBox.leadingAnchor),
                headerRow.trailingAnchor.constraint(lessThanOrEqualTo: headerBox.trailingAnchor),
                headerRow.topAnchor.constraint(equalTo: headerBox.topAnchor, constant: 2),
                headerRow.bottomAnchor.constraint(equalTo: headerBox.bottomAnchor, constant: -2),
            ])
            stack.addArrangedSubview(headerBox)
            headerBox.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }

        if !collapsed && !bodyChildren.isEmpty {
            let leftIndent: CGFloat = hasHeader ? 14 : 0
            let bodyStack = NSStackView()
            bodyStack.translatesAutoresizingMaskIntoConstraints = false
            bodyStack.orientation = .vertical
            bodyStack.alignment = .leading
            bodyStack.spacing = 4
            bodyStack.edgeInsets = NSEdgeInsets(top: hasHeader ? 2 : 0, left: leftIndent, bottom: 2, right: 0)
            bodyStack.setHuggingPriority(.required, for: .vertical)
            for child in bodyChildren {
                let cv = buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs)
                bodyStack.addArrangedSubview(cv)
                cv.widthAnchor.constraint(equalTo: bodyStack.widthAnchor, constant: -leftIndent).isActive = true
            }
            stack.addArrangedSubview(bodyStack)
            bodyStack.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        return stack
    }

    private func buildRule() -> NSView {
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
            line.topAnchor.constraint(equalTo: wrap.topAnchor, constant: 6),
            line.bottomAnchor.constraint(equalTo: wrap.bottomAnchor, constant: -6),
            line.heightAnchor.constraint(equalToConstant: 1),
        ])
        return wrap
    }

    private func buildSpacer(_ node: TspNode) -> NSView {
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

    private func buildScrollBox(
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

    private func buildEmpty(_ node: TspNode, sans: Bool) -> NSView {
        let text = node.props["text"]?.stringValue ?? node.props["title"]?.stringValue ?? ""
        return makeLabel(NSAttributedString(string: text, attributes: [
            .font: TspPalette.bodyFont(sans: sans, size: 12.5),
            .foregroundColor: TspPalette.dim,
        ]))
    }

    private func buildText(_ node: TspNode, in doc: TspDocument, sans: Bool) -> NSView {
        let toneColor = TspPalette.color(forTone: node.props["tone"]?.stringValue)
        let attr: NSAttributedString
        if let spans = node.props["spans"]?.arrayValue, !spans.isEmpty {
            attr = TspTextFormatter.attributedString(forSpans: spans, sans: sans, baseColor: toneColor)
        } else {
            let text = node.props["text"]?.stringValue ?? ""
            attr = NSAttributedString(string: text, attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 13),
                .foregroundColor: toneColor,
            ])
        }
        let parentRole = node.parentId.flatMap { doc.node($0)?.role }
        let isSingleLineRole = node.role == "omp.working.sep"
            || node.role == "omp.working.label"
            || parentRole == "omp.working.stop"
        let wrapNone = node.props["wrap"]?.stringValue == "none" || isSingleLineRole
        return makeLabel(attr, selectable: !isSingleLineRole, wraps: !wrapNone)
    }

    private func buildMarkdown(_ node: TspNode, sans: Bool) -> NSView {
        let text = node.props["text"]?.stringValue ?? ""
        let blocks = TspTextFormatter.parseMarkdownBlocks(text)
        if blocks.count == 1, case let .prose(prose) = blocks[0] {
            return makeLabel(TspTextFormatter.attributedString(forMarkdown: prose, sans: sans))
        }
        guard !blocks.isEmpty else {
            return makeLabel(NSAttributedString())
        }

        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.setClippingResistancePriority(.init(1), for: .horizontal)
        stack.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        stack.setHuggingPriority(.required, for: .vertical)

        var previousView: NSView?
        for block in blocks {
            let v: NSView
            var startsWithHeadingLevel: Int?
            switch block {
            case let .prose(prose):
                if let firstLine = prose.split(separator: "\n", omittingEmptySubsequences: true).first,
                   let h = TspTextFormatter.parseHeadingLine(String(firstLine).trimmingCharacters(in: .whitespaces)) {
                    startsWithHeadingLevel = h.level
                }
                v = makeLabel(TspTextFormatter.attributedString(forMarkdown: prose, sans: sans))
            case let .code(lang, codeText):
                if TspSvgRenderer.isSvg(lang: lang, text: codeText),
                   let rendered = TspSvgRenderer.renderImage(svgSource: codeText) {
                    v = TspSvgContainerView(svgSource: codeText, image: rendered.image, intrinsicSize: rendered.size)
                } else if TspMermaidRenderer.isMermaid(lang: lang, text: codeText) {
                    var props: [String: TspValue] = ["text": .string(codeText)]
                    if let lang { props["lang"] = .string(lang) }
                    let codeNode = TspNode(id: "", kind: "code", props: props, parentId: nil, version: 0, nowMs: 0)
                    let fallback = buildCode(codeNode, allowRichDiagram: false)
                    v = TspMermaidContainerView(mermaidSource: codeText, fallbackView: fallback) { [weak self] in
                        self?.handleAsyncDiagramRendered()
                    }
                } else {
                    var props: [String: TspValue] = ["text": .string(codeText)]
                    if let lang { props["lang"] = .string(lang) }
                    let codeNode = TspNode(id: "", kind: "code", props: props, parentId: nil, version: 0, nowMs: 0)
                    v = buildCode(codeNode, allowRichDiagram: false)
                }
            case let .table(headers, alignments, rows):
                v = buildNativeTableView(headers: headers, alignments: alignments, rows: rows, sans: sans)
            case .rule:
                v = buildRule()
            }
            if let prev = previousView, let headingLevel = startsWithHeadingLevel {
                let topSpacing = TspTextFormatter.headingSpacing(level: headingLevel).before
                stack.setCustomSpacing(topSpacing, after: prev)
            }
            stack.addArrangedSubview(v)
            v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            previousView = v
        }
        return stack
    }

    private static func formatMarkdownTable(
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

    private func buildNativeTableView(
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
        container.wantsLayer = true
        container.layer?.backgroundColor = TspPalette.codeBg.cgColor
        container.layer?.cornerRadius = 8
        container.layer?.borderWidth = 1
        container.layer?.borderColor = TspPalette.borderMuted.cgColor
        container.layer?.masksToBounds = true
        container.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        guard colCount > 0 else { return container }

        // Measure natural text widths per column to compute deterministic fractional column widths summing to 1.0.
        let measureFont = TspPalette.bodyFont(sans: sans, size: 13)
        var maxCharWeights = Array(repeating: CGFloat(48), count: colCount)
        for c in 0..<colCount {
            if c < headers.count {
                let w = ceil((headers[c] as NSString).size(withAttributes: [.font: measureFont]).width) + 24
                maxCharWeights[c] = max(maxCharWeights[c], min(w, 360))
            }
            for row in rows where c < row.count {
                let w = ceil((row[c] as NSString).size(withAttributes: [.font: measureFont]).width) + 24
                maxCharWeights[c] = max(maxCharWeights[c], min(w, 420))
            }
        }
        let rawSum = max(1, maxCharWeights.reduce(0, +))
        let minShare = min(CGFloat(0.14), 1.0 / CGFloat(colCount))
        var fractions = maxCharWeights.map { max(minShare, $0 / rawSum) }
        let normSum = fractions.reduce(0, +)
        fractions = fractions.map { $0 / normSum }

        let rowsStack = NSStackView()
        rowsStack.translatesAutoresizingMaskIntoConstraints = false
        rowsStack.orientation = .vertical
        rowsStack.alignment = .leading
        rowsStack.spacing = 0
        rowsStack.setClippingResistancePriority(.init(1), for: .horizontal)
        rowsStack.setContentCompressionResistancePriority(.init(1), for: .horizontal)

        func buildRow(_ cells: [String], isHeader: Bool, showBottomRule: Bool) -> NSView {
            let rowView = FlippedView()
            rowView.translatesAutoresizingMaskIntoConstraints = false
            rowView.wantsLayer = true
            if isHeader {
                rowView.layer?.backgroundColor = TspPalette.cardBg.cgColor
            }
            rowView.setContentCompressionResistancePriority(.init(1), for: .horizontal)

            var prevCell: NSView?
            for c in 0..<colCount {
                let text = c < cells.count ? cells[c] : ""
                let align = c < alignments.count ? alignments[c] : .left
                let cell = FlippedView()
                cell.translatesAutoresizingMaskIntoConstraints = false
                cell.setContentCompressionResistancePriority(.init(1), for: .horizontal)

                let attr: NSMutableAttributedString
                if isHeader {
                    attr = NSMutableAttributedString(attributedString: TspTextFormatter.inlineMarkdown(
                        text,
                        sans: sans,
                        size: 12.5,
                        weight: .semibold,
                        color: TspPalette.fg
                    ))
                } else {
                    attr = NSMutableAttributedString(attributedString: TspTextFormatter.attributedString(forMarkdown: text, sans: sans, baseSize: 13))
                }
                let pStyle = NSMutableParagraphStyle()
                pStyle.alignment = align
                pStyle.lineSpacing = 3
                attr.addAttribute(.paragraphStyle, value: pStyle, range: NSRange(location: 0, length: attr.length))

                let lbl = makeLabel(attr, selectable: true, wraps: true)
                cell.addSubview(lbl)
                NSLayoutConstraint.activate([
                    lbl.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 10),
                    lbl.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -10),
                    lbl.topAnchor.constraint(equalTo: cell.topAnchor, constant: 6),
                    lbl.bottomAnchor.constraint(lessThanOrEqualTo: cell.bottomAnchor, constant: -6),
                ])
                let tightBottom = lbl.bottomAnchor.constraint(equalTo: cell.bottomAnchor, constant: -6)
                tightBottom.priority = .defaultLow
                tightBottom.isActive = true

                if c > 0 {
                    let vRule = NSView()
                    vRule.translatesAutoresizingMaskIntoConstraints = false
                    vRule.wantsLayer = true
                    vRule.layer?.backgroundColor = TspPalette.borderMuted.cgColor
                    cell.addSubview(vRule)
                    NSLayoutConstraint.activate([
                        vRule.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
                        vRule.topAnchor.constraint(equalTo: cell.topAnchor),
                        vRule.bottomAnchor.constraint(equalTo: cell.bottomAnchor),
                        vRule.widthAnchor.constraint(equalToConstant: 1),
                    ])
                }

                rowView.addSubview(cell)
                cell.topAnchor.constraint(equalTo: rowView.topAnchor).isActive = true
                cell.bottomAnchor.constraint(equalTo: rowView.bottomAnchor).isActive = true
                if let prev = prevCell {
                    cell.leadingAnchor.constraint(equalTo: prev.trailingAnchor).isActive = true
                } else {
                    cell.leadingAnchor.constraint(equalTo: rowView.leadingAnchor).isActive = true
                }
                if c == colCount - 1 {
                    cell.trailingAnchor.constraint(equalTo: rowView.trailingAnchor).isActive = true
                } else {
                    cell.widthAnchor.constraint(equalTo: rowView.widthAnchor, multiplier: fractions[c]).isActive = true
                }
                prevCell = cell
            }

            if showBottomRule {
                let hRule = NSView()
                hRule.translatesAutoresizingMaskIntoConstraints = false
                hRule.wantsLayer = true
                hRule.layer?.backgroundColor = (isHeader ? TspPalette.border : TspPalette.borderMuted).cgColor
                rowView.addSubview(hRule)
                NSLayoutConstraint.activate([
                    hRule.leadingAnchor.constraint(equalTo: rowView.leadingAnchor),
                    hRule.trailingAnchor.constraint(equalTo: rowView.trailingAnchor),
                    hRule.bottomAnchor.constraint(equalTo: rowView.bottomAnchor),
                    hRule.heightAnchor.constraint(equalToConstant: 1),
                ])
            }
            return rowView
        }

        if !headers.isEmpty {
            let hr = buildRow(headers, isHeader: true, showBottomRule: !rows.isEmpty)
            rowsStack.addArrangedSubview(hr)
            hr.widthAnchor.constraint(equalTo: rowsStack.widthAnchor).isActive = true
        }
        for (idx, row) in rows.enumerated() {
            let r = buildRow(row, isHeader: false, showBottomRule: idx < rows.count - 1)
            rowsStack.addArrangedSubview(r)
            r.widthAnchor.constraint(equalTo: rowsStack.widthAnchor).isActive = true
        }

        container.addSubview(rowsStack)
        NSLayoutConstraint.activate([
            rowsStack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            rowsStack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            rowsStack.topAnchor.constraint(equalTo: container.topAnchor),
            rowsStack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        return container
    }

    private func buildCode(_ node: TspNode, allowRichDiagram: Bool = true) -> NSView {
        let rawCode = node.props["text"]?.stringValue ?? ""
        let langProp = node.props["lang"]?.stringValue
        if allowRichDiagram {
            if TspSvgRenderer.isSvg(lang: langProp, text: rawCode),
               let rendered = TspSvgRenderer.renderImage(svgSource: rawCode) {
                return TspSvgContainerView(svgSource: rawCode, image: rendered.image, intrinsicSize: rendered.size)
            }
            if TspMermaidRenderer.isMermaid(lang: langProp, text: rawCode) {
                let fallback = buildCode(node, allowRichDiagram: false)
                return TspMermaidContainerView(mermaidSource: rawCode, fallbackView: fallback) { [weak self] in
                    self?.handleAsyncDiagramRendered()
                }
            }
        }
        let box = FlippedView()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.wantsLayer = true
        box.layer?.backgroundColor = TspPalette.codeBg.cgColor
        box.layer?.cornerRadius = 6
        box.layer?.borderWidth = 1
        box.layer?.borderColor = TspPalette.borderMuted.cgColor

        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.edgeInsets = NSEdgeInsets(top: 6, left: 9, bottom: 6, right: 9)

        if let lang = node.props["lang"]?.stringValue ?? node.props["path"]?.stringValue, !lang.isEmpty {
            stack.addArrangedSubview(makeLabel(NSAttributedString(string: lang, attributes: [
                .font: TspPalette.monoFont(size: 10.5, weight: .medium),
                .foregroundColor: TspPalette.dim,
            ]), selectable: false))
        }
        let code = node.props["text"]?.stringValue ?? ""
        let label = makeLabel(NSAttributedString(string: code, attributes: [
            .font: TspPalette.monoFont(size: 12),
            .foregroundColor: TspPalette.fg,
        ]))
        stack.addArrangedSubview(label)
        label.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -18).isActive = true

        box.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            stack.topAnchor.constraint(equalTo: box.topAnchor),
            stack.bottomAnchor.constraint(equalTo: box.bottomAnchor),
        ])
        return box
    }

    private func buildDiff(_ node: TspNode) -> NSView {
        let text = node.props["text"]?.stringValue ?? node.props["patch"]?.stringValue ?? ""
        let out = NSMutableAttributedString()
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        for (idx, raw) in lines.enumerated() {
            let line = String(raw)
            let suffix = idx == lines.count - 1 ? "" : "\n"
            var fg = TspPalette.muted
            var bg: NSColor?
            if line.hasPrefix("+") && !line.hasPrefix("+++") {
                fg = TspPalette.success
                bg = TspPalette.success.withAlphaComponent(0.10)
            } else if line.hasPrefix("-") && !line.hasPrefix("---") {
                fg = TspPalette.error
                bg = TspPalette.error.withAlphaComponent(0.12)
            } else if line.hasPrefix("@@") {
                fg = TspPalette.accent
            }
            var attrs: [NSAttributedString.Key: Any] = [
                .font: TspPalette.monoFont(size: 11.5),
                .foregroundColor: fg,
            ]
            if let bg { attrs[.backgroundColor] = bg }
            out.append(NSAttributedString(string: line + suffix, attributes: attrs))
        }
        let box = FlippedView()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.wantsLayer = true
        box.layer?.backgroundColor = TspPalette.codeBg.cgColor
        box.layer?.cornerRadius = 6
        box.layer?.borderWidth = 1
        box.layer?.borderColor = TspPalette.borderMuted.cgColor
        let label = makeLabel(out)
        box.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 8),
            label.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -8),
            label.topAnchor.constraint(equalTo: box.topAnchor, constant: 6),
            label.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -6),
        ])
        return box
    }

    private func buildAnsi(_ node: TspNode) -> NSView {
        let text = node.props["text"]?.stringValue ?? ""
        return makeLabel(TspTextFormatter.attributedString(forAnsi: text))
    }

    private func buildRows(_ node: TspNode) -> NSView {
        let lines = node.props["lines"]?.arrayValue?.compactMap(\.stringValue)
            ?? node.props["rows"]?.arrayValue?.compactMap(\.stringValue)
            ?? []
        return makeLabel(TspTextFormatter.attributedString(forAnsi: lines.joined(separator: "\n")))
    }

    private func buildKV(_ node: TspNode, sans: Bool) -> NSView {
        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        let pairs = node.props["items"]?.arrayValue ?? node.props["entries"]?.arrayValue ?? []
        for entry in pairs {
            let row = NSMutableAttributedString()
            if let kSpans = entry["k"]?.arrayValue ?? entry["key"]?.arrayValue {
                row.append(TspTextFormatter.attributedString(forSpans: kSpans, sans: sans, baseSize: 12.5, baseColor: TspPalette.muted))
            } else {
                let k = entry["k"]?.stringValue ?? entry["key"]?.stringValue ?? ""
                row.append(NSAttributedString(string: k, attributes: [
                    .font: TspPalette.bodyFont(sans: sans, size: 12.5),
                    .foregroundColor: TspPalette.muted,
                ]))
            }
            row.append(NSAttributedString(string: ": ", attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 12.5),
                .foregroundColor: TspPalette.dim,
            ]))
            if let vSpans = entry["v"]?.arrayValue ?? entry["value"]?.arrayValue {
                row.append(TspTextFormatter.attributedString(forSpans: vSpans, sans: sans, baseSize: 12.5, baseColor: TspPalette.fg))
            } else {
                let v = entry["v"]?.stringValue ?? entry["value"]?.stringValue ?? ""
                row.append(NSAttributedString(string: v, attributes: [
                    .font: TspPalette.bodyFont(sans: sans, size: 12.5),
                    .foregroundColor: TspPalette.fg,
                ]))
            }
            stack.addArrangedSubview(makeLabel(row))
        }
        return stack
    }

    private func buildStats(_ node: TspNode, sans: Bool) -> NSView {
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

    private func buildTable(_ node: TspNode, sans: Bool) -> NSView {
        let headers = (node.props["headers"]?.arrayValue ?? node.props["columns"]?.arrayValue ?? [])
            .compactMap { $0.stringValue ?? $0["label"]?.stringValue }
        let rows: [[String]] = (node.props["rows"]?.arrayValue ?? []).map { rowVal in
            let cells = rowVal.arrayValue ?? rowVal["cells"]?.arrayValue ?? []
            return cells.map { $0.stringValue ?? "" }
        }
        let alignments = Array(repeating: NSTextAlignment.left, count: max(headers.count, rows.map(\.count).max() ?? 0))
        return buildNativeTableView(headers: headers, alignments: alignments, rows: rows, sans: sans)
    }

    private func buildBadge(_ node: TspNode, sans: Bool) -> NSView {
        let tone = node.props["tone"]?.stringValue
        let text = node.props["text"]?.stringValue ?? node.props["label"]?.stringValue ?? ""
        let pill = FlippedView()
        pill.translatesAutoresizingMaskIntoConstraints = false
        pill.wantsLayer = true
        let accentColor = TspPalette.color(forTone: tone)
        pill.layer?.backgroundColor = accentColor.withAlphaComponent(0.16).cgColor
        pill.layer?.cornerRadius = 4
        let label = makeLabel(NSAttributedString(string: text, attributes: [
            .font: TspPalette.bodyFont(sans: sans, size: 11, weight: .medium),
            .foregroundColor: accentColor,
        ]), selectable: false, wraps: false)
        pill.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 6),
            label.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -6),
            label.topAnchor.constraint(equalTo: pill.topAnchor, constant: 2),
            label.bottomAnchor.constraint(equalTo: pill.bottomAnchor, constant: -2),
        ])
        return pill
    }

    private func buildKbd(_ node: TspNode) -> NSView {
        let keys = node.props["keys"]?.arrayValue?.compactMap(\.stringValue)
            ?? (node.props["text"]?.stringValue.map { [$0] } ?? [])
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

        let pill = FlippedView()
        pill.translatesAutoresizingMaskIntoConstraints = false
        pill.wantsLayer = true
        pill.layer?.backgroundColor = TspPalette.pillBg.cgColor
        pill.layer?.cornerRadius = 4
        pill.layer?.borderWidth = 1
        pill.layer?.borderColor = TspPalette.border.cgColor
        let label = makeLabel(NSAttributedString(string: labelText, attributes: [
            .font: TspPalette.monoFont(size: 11, weight: .medium),
            .foregroundColor: TspPalette.muted,
        ]), selectable: false, wraps: false)
        pill.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 6),
            label.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -6),
            label.topAnchor.constraint(equalTo: pill.topAnchor, constant: 2),
            label.bottomAnchor.constraint(equalTo: pill.bottomAnchor, constant: -2),
        ])
        return pill
    }

    private func buildIcon(
        _ node: TspNode,
        overrideColor: NSColor? = nil,
        pointSize: CGFloat = 11
    ) -> NSView {
        let isFlashedCopy = copiedIconNodeIds.contains(node.id)
        let name = node.props["name"]?.stringValue ?? ""
        let color = isFlashedCopy
            ? TspPalette.success
            : (overrideColor ?? TspPalette.iconTint(forIcon: name, tone: node.props["tone"]?.stringValue))
        let symbolName = TspPalette.symbolName(forIcon: name)
        if let symbolName, let baseImg = NSImage(systemSymbolName: symbolName, accessibilityDescription: name) {
            let cfg = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .regular)
            let img = baseImg.withSymbolConfiguration(cfg) ?? baseImg
            let iv = NSImageView(image: img)
            iv.translatesAutoresizingMaskIntoConstraints = false
            iv.contentTintColor = color
            iv.symbolConfiguration = cfg
            iv.imageScaling = .scaleProportionallyDown
            iv.imageAlignment = .alignCenter
            iv.setContentHuggingPriority(.required, for: .horizontal)
            iv.setContentHuggingPriority(.required, for: .vertical)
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

    private func resolvedImage(for node: TspNode) -> NSImage? {
        if let blobId = node.props["blob"]?.stringValue, !blobId.isEmpty {
            if let cached = blobImageCache[blobId] {
                return cached
            }
            if let data = session.blobData(for: blobId),
               let image = NSImage(data: data),
               image.isValid {
                blobImageCache[blobId] = image
                return image
            }
        }
        if let path = node.props["href"]?.stringValue ?? node.props["path"]?.stringValue,
           !path.isEmpty,
           path.hasPrefix("/"),
           let image = NSImage(contentsOfFile: path),
           image.isValid {
            return image
        }
        return nil
    }

    /// Tern-style compact horizontal attachment chip (`40x40` rounded thumbnail left, `#1` + dims right).
    private func buildComposerChip(
        _ node: TspNode,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double
    ) -> NSView {
        let visibleChildren = node.children.compactMap { doc.node($0) }.filter { !$0.isHidden }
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

        let thumb = NSView()
        thumb.translatesAutoresizingMaskIntoConstraints = false
        thumb.wantsLayer = true
        thumb.layer?.cornerRadius = 6
        thumb.layer?.masksToBounds = true
        thumb.layer?.backgroundColor = TspPalette.pillBg.cgColor
        if let img = resolvedImage(for: imageNode) {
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

        let metaStack = NSStackView()
        metaStack.translatesAutoresizingMaskIntoConstraints = false
        metaStack.orientation = .vertical
        metaStack.alignment = .leading
        metaStack.spacing = 1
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
            let headLbl = makeLabel(headAttr, selectable: false, wraps: false)
            headLbl.lineBreakMode = .byTruncatingTail
            metaStack.addArrangedSubview(headLbl)
        }
        for tc in textChildren {
            let dims = plainText(of: tc)
            guard !dims.isEmpty else { continue }
            let dimLbl = makeLabel(NSAttributedString(string: dims, attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 12),
                .foregroundColor: TspPalette.muted,
            ]), selectable: false, wraps: false)
            dimLbl.lineBreakMode = .byTruncatingTail
            metaStack.addArrangedSubview(dimLbl)
        }

        let row = NSStackView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: 6, left: 6, bottom: 6, right: 10)
        row.addArrangedSubview(thumb)
        row.addArrangedSubview(metaStack)
        chip.addSubview(row)
        chip.setContentHuggingPriority(.required, for: .horizontal)
        chip.setContentCompressionResistancePriority(.init(240), for: .horizontal)

        NSLayoutConstraint.activate([
            chip.widthAnchor.constraint(equalToConstant: 140),
            thumb.widthAnchor.constraint(equalToConstant: 40),
            thumb.heightAnchor.constraint(equalToConstant: 40),
            row.leadingAnchor.constraint(equalTo: chip.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: chip.trailingAnchor),
            row.topAnchor.constraint(equalTo: chip.topAnchor),
            row.bottomAnchor.constraint(equalTo: chip.bottomAnchor),
        ])
        return chip
    }

    private func buildImage(_ node: TspNode) -> NSView {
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

            let frame = FlippedView()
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
            frame.addSubview(iv)
            NSLayoutConstraint.activate([
                frame.widthAnchor.constraint(equalToConstant: displayW),
                frame.heightAnchor.constraint(equalToConstant: displayH),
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

    private func buildList(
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
                if let idStr = itemVal.stringValue, idStr.hasSuffix("/skill:") {
                    self?.session.sendRawPty(Data([0x09]))
                } else {
                    self?.session.sendActivate(surfaceId: surface.id, nodeId: node.id, item: itemVal)
                }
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
                v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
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

    private static func pickerCloseAction(for node: TspNode) -> String {
        for act in node.props["actions"]?.arrayValue ?? [] {
            let keys = act["keys"]?.arrayValue?.compactMap(\.stringValue) ?? []
            if keys.contains(where: { $0.lowercased() == "esc" || $0.lowercased() == "escape" }),
               let id = act["id"]?.stringValue, !id.isEmpty {
                return id
            }
        }
        return "close"
    }

    private func buildPicker(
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

    private func buildItem(
        _ node: TspNode,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double
    ) -> NSView {
        let parentNode = node.parentId.flatMap { doc.node($0) }
        let parentSelected = parentNode?.props["selected"]
        let itemVal = node.props["value"] ?? .string(node.id)
        let selected = node.props["selected"]?.boolValue == true
            || node.props["active"]?.boolValue == true
            || parentSelected == .string(node.id)
            || parentSelected == itemVal
        let box = TspInteractiveBox()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.wantsLayer = true
        box.layer?.cornerRadius = 5
        box.layer?.backgroundColor = (selected ? TspPalette.selectedBg : .clear).cgColor
        box.onFocusTerminal = { [weak self] in self?.onRequestTerminalFirstResponder?() }

        let parentId = node.parentId ?? node.id
        box.onClick = { [weak self] _ in
            self?.session.sendSelect(surfaceId: surface.id, nodeId: parentId, item: itemVal)
        }
        box.onDoubleClick = { [weak self] _ in
            self?.session.sendActivate(surfaceId: surface.id, nodeId: parentId, item: itemVal)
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

    private func buildTabs(_ node: TspNode, surface: TspSurface, sans: Bool) -> NSView {
        let row = NSStackView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .horizontal
        row.spacing = 6
        let active = node.props["active"] ?? node.props["selected"]
        for (idx, item) in (node.props["items"]?.arrayValue ?? []).enumerated() {
            let id = item["id"] ?? item["value"] ?? .number(Double(idx))
            let label = item["label"]?.stringValue ?? item.stringValue ?? ""
            let isSelected = id == active
            let pill = TspInteractiveBox()
            pill.translatesAutoresizingMaskIntoConstraints = false
            pill.wantsLayer = true
            pill.layer?.cornerRadius = 5
            pill.layer?.backgroundColor = (isSelected ? TspPalette.selectedBg : TspPalette.pillBg).cgColor
            pill.onFocusTerminal = { [weak self] in self?.onRequestTerminalFirstResponder?() }
            pill.onClick = { [weak self] _ in
                self?.session.sendSelect(surfaceId: surface.id, nodeId: node.id, item: id)
            }
            let lbl = makeLabel(NSAttributedString(string: label, attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 12, weight: isSelected ? .semibold : .regular),
                .foregroundColor: isSelected ? TspPalette.fg : TspPalette.muted,
            ]), selectable: false, wraps: false)
            pill.addSubview(lbl)
            NSLayoutConstraint.activate([
                lbl.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 8),
                lbl.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -8),
                lbl.topAnchor.constraint(equalTo: pill.topAnchor, constant: 3),
                lbl.bottomAnchor.constraint(equalTo: pill.bottomAnchor, constant: -3),
            ])
            row.addArrangedSubview(pill)
        }
        return row
    }

    private func buildSpinner(_ node: TspNode) -> NSView {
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

    private func buildShimmer(_ node: TspNode, sans: Bool) -> NSView {
        let text = plainText(of: node)
        let label = makeLabel(NSAttributedString(string: text, attributes: [
            .font: TspPalette.bodyFont(sans: sans, size: 13.5),
            .foregroundColor: TspPalette.accent.withAlphaComponent(0.92),
        ]), selectable: false, wraps: false)
        label.setContentCompressionResistancePriority(.init(120), for: .horizontal)
        return label
    }

    private func buildElapsed(_ node: TspNode, nowMs: Double) -> NSView {
        hasLiveClockNodes = true
        let font = TspPalette.monoFont(size: 11.5)
        let color = TspPalette.muted
        let ms = node.displayedAgeMs(nowMs: nowMs) ?? node.props["age"]?.numberValue ?? 0
        let label = makeLabel(NSAttributedString(string: TspTextFormatter.formatDuration(ms), attributes: [
            .font: font,
            .foregroundColor: color,
        ]), selectable: false, wraps: false)
        let updater: (Int, Double) -> Void = { [weak label, weak node] _, tickNowMs in
            guard let label, let node else { return }
            let updatedMs = node.displayedAgeMs(nowMs: tickNowMs) ?? node.props["age"]?.numberValue ?? 0
            label.attributedStringValue = NSAttributedString(string: TspTextFormatter.formatDuration(updatedMs), attributes: [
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

    private func buildMeter(_ node: TspNode, sans: Bool) -> NSView {
        let value = max(0, min(1, node.props["value"]?.numberValue ?? 0))
        let label = node.props["label"]?.stringValue
        let total = node.props["total"]?.stringValue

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
        let barColor: NSColor = value > 0.85 ? TspPalette.error : (value > 0.65 ? TspPalette.warning : TspPalette.muted)
        fill.layer?.backgroundColor = barColor.cgColor
        fill.layer?.cornerRadius = 2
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

    private func buildEffort(_ node: TspNode) -> NSView {
        let level = node.props["level"]?.stringValue ?? ""
        return makeLabel(NSAttributedString(string: level, attributes: [
            .font: TspPalette.bodyFont(size: 13),
            .foregroundColor: TspPalette.accent,
        ]), selectable: false, wraps: false)
    }

    private func buildEditor(
        _ node: TspNode,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool
    ) -> NSView {
        let isFocused = doc.focusedId == node.id
        let text = node.props["text"]?.stringValue ?? ""
        let placeholder = node.props["placeholder"]?.stringValue ?? ""
        let cursorUtf16 = max(0, min(text.utf16.count, node.props["cursor"]?.intValue ?? text.utf16.count))
        let isReadonly = node.props["readonly"]?.boolValue == true
        let hasVimMode = node.props["mode"]?.stringValue != nil
        let decor = TspEditorDecor.parse(node.props["decor"])
        let ghost = node.props["ghost"]?.stringValue ?? ""

        let isDockComposer = doc.isDescendant(node.id, of: "dock")
        let keepNativeWhileModal = session.hasModalLayerOverlay && nativeEditorView.activeNodeId == node.id
        if (isFocused || isDockComposer || keepNativeWhileModal) && !isReadonly && !hasVimMode && session.supportsNativeEdit {
            isUsingNativeEditor = isFocused
            if isDockComposer {
                lastMountedDockEditorId = node.id
            }
            nativeEditorBox.removeFromSuperview()
            nativeEditorPlaceholder.stringValue = placeholder
            nativeEditorView.canNativeUndo = session.supportsNativeUndo
            nativeEditorView.allowBareExitCommand = isDockComposer && (surface.role == "omp.session")
            nativeEditorView.syncFromProgram(
                surfaceId: surface.id,
                nodeId: node.id,
                text: text,
                cursorUtf16: cursorUtf16,
                decor: decor,
                ghost: ghost
            )
            updateNativeEditorHeightAndPlaceholder()
            if isFocused {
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
            let para = TspPalette.bodyParagraphStyle(lineSpacing: 4)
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
                caretBar.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 10),
                caretBar.topAnchor.constraint(equalTo: box.topAnchor, constant: 10),
                caretBar.widthAnchor.constraint(equalToConstant: 1.5),
                caretBar.heightAnchor.constraint(equalToConstant: 16),
                label.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 10),
                label.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -10),
                label.topAnchor.constraint(equalTo: box.topAnchor, constant: 10),
                label.bottomAnchor.constraint(lessThanOrEqualTo: box.bottomAnchor, constant: -10),
                box.heightAnchor.constraint(equalToConstant: 78),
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
                label.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 10),
                label.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -10),
                label.topAnchor.constraint(equalTo: box.topAnchor, constant: 10),
                label.bottomAnchor.constraint(lessThanOrEqualTo: box.bottomAnchor, constant: -10),
                box.heightAnchor.constraint(equalToConstant: 78),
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

    private func buildButton(_ node: TspNode, surface: TspSurface, sans: Bool) -> NSView {
        let tone = node.props["tone"]?.stringValue
        let label = node.props["label"]?.stringValue ?? node.props["text"]?.stringValue ?? "Action"
        let pill = TspInteractiveBox()
        pill.translatesAutoresizingMaskIntoConstraints = false
        pill.wantsLayer = true
        let accent = TspPalette.color(forTone: tone)
        pill.layer?.backgroundColor = (tone == "accent" ? TspPalette.selectedBg : TspPalette.pillBg).cgColor
        pill.layer?.cornerRadius = 6
        pill.layer?.borderWidth = 1
        pill.layer?.borderColor = (tone == "accent" ? TspPalette.borderAccent : TspPalette.border).cgColor
        pill.onFocusTerminal = { [weak self] in self?.onRequestTerminalFirstResponder?() }
        if node.props["actions"] == nil {
            let act = node.props["act"]?.stringValue ?? node.props["action"]?.stringValue ?? "click"
            pill.onClick = { [weak self] event in
                self?.session.sendAction(surfaceId: surface.id, nodeId: node.id, rawAction: act, mods: Self.modifierNames(event))
            }
        }
        let lbl = makeLabel(NSAttributedString(string: label, attributes: [
            .font: TspPalette.bodyFont(sans: sans, size: 12, weight: .medium),
            .foregroundColor: tone == nil ? TspPalette.fg : accent,
        ]), selectable: false, wraps: false)
        pill.addSubview(lbl)
        NSLayoutConstraint.activate([
            lbl.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 10),
            lbl.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -10),
            lbl.topAnchor.constraint(equalTo: pill.topAnchor, constant: 4),
            lbl.bottomAnchor.constraint(equalTo: pill.bottomAnchor, constant: -4),
        ])
        return pill
    }

    private func buildSeg(_ node: TspNode, sans: Bool) -> NSView {
        let isFooterFact = node.role == "omp.composer.fact"
        let fontSize: CGFloat = isFooterFact ? 13 : 12
        let spans = node.props["spans"]?.arrayValue ?? []
        let isGitBranch = node.id.hasSuffix("/git")
            || node.props["icon"]?.stringValue == "branch"
            || spans.contains(where: { ($0["s"]?.stringValue ?? "").contains("Git") })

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
                let branchAttr = NSAttributedString(string: branchName, attributes: [
                    .font: TspPalette.bodyFont(sans: sans, size: 13.5),
                    .foregroundColor: TspPalette.footerFg,
                ])
                return buildCopyableFooterChip(
                    display: branchAttr,
                    copyText: branchName,
                    toolTip: "\(branchName) (click to copy)",
                    lineBreakMode: .byTruncatingTail,
                    compressionPriority: 130
                )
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
        if let iconName = node.props["icon"]?.stringValue, !iconName.isEmpty {
            let iconNode = TspNode(id: "", kind: "icon", props: ["name": .string(iconName)], parentId: nil, version: 0, nowMs: 0)
            row.addArrangedSubview(buildIcon(iconNode))
        }
        if displayAttr.length > 0 {
            row.addArrangedSubview(makeLabel(displayAttr, selectable: false, wraps: false))
        }
        return row
    }

    private func buildToast(_ node: TspNode, sans: Bool) -> NSView {
        let tone = node.props["tone"]?.stringValue ?? "info"
        let text = node.props["text"]?.stringValue ?? ""
        let box = FlippedView()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.wantsLayer = true
        box.layer?.backgroundColor = TspPalette.cardBg.cgColor
        box.layer?.cornerRadius = 6
        box.layer?.borderWidth = 1
        box.layer?.borderColor = TspPalette.cardBorder(forTone: tone).cgColor
        let lbl = makeLabel(NSAttributedString(string: text, attributes: [
            .font: TspPalette.bodyFont(sans: sans, size: 12),
            .foregroundColor: TspPalette.color(forTone: tone),
        ]))
        box.addSubview(lbl)
        NSLayoutConstraint.activate([
            lbl.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 10),
            lbl.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -10),
            lbl.topAnchor.constraint(equalTo: box.topAnchor, constant: 5),
            lbl.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -5),
        ])
        return box
    }

    private func buildTool(
        _ node: TspNode,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double
    ) -> NSView {
        let status = node.props["status"]?.stringValue ?? "done"
        let title = node.props["title"]?.stringValue ?? node.props["name"]?.stringValue ?? "Tool"
        let target = node.props["target"]?.stringValue ?? ""
        let collapsed = session.effectiveCollapsed(node: node, defaultValue: true)

        let box = FlippedView()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.wantsLayer = true
        box.layer?.backgroundColor = (status == "error" ? TspPalette.errorBg : TspPalette.cardBg).cgColor
        box.layer?.cornerRadius = 6
        box.layer?.borderWidth = 1
        box.layer?.borderColor = (status == "error" ? TspPalette.error.withAlphaComponent(0.45) : TspPalette.borderMuted).cgColor

        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.edgeInsets = NSEdgeInsets(top: 5, left: 9, bottom: 5, right: 9)

        let headerTap = TspInteractiveBox()
        headerTap.translatesAutoresizingMaskIntoConstraints = false
        headerTap.onFocusTerminal = { [weak self] in self?.onRequestTerminalFirstResponder?() }
        headerTap.onClick = { [weak self] _ in
            self?.session.toggleFold(
                surfaceId: surface.id,
                nodeId: node.id,
                key: node.siblingKey,
                currentlyCollapsed: collapsed
            )
        }

        let frames = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]
        let isLiveTool = (status == "running" || status == "pending")
        if isLiveTool {
            hasLiveClockNodes = true
        }
        let metaList = node.props["meta"]?.arrayValue?.compactMap(\.stringValue) ?? []
        let tookVal = node.props["took"]?.numberValue

        func makeToolHeader(phase: Int, tickNowMs: Double) -> NSAttributedString {
            let out = NSMutableAttributedString()
            let statusGlyph: String
            let statusColor: NSColor
            switch status {
            case "running", "pending":
                statusGlyph = frames[phase % frames.count]
                statusColor = TspPalette.accent
            case "error", "failed":
                statusGlyph = "✗"
                statusColor = TspPalette.error
            default:
                statusGlyph = "✓"
                statusColor = TspPalette.success
            }
            out.append(NSAttributedString(string: "\(statusGlyph) ", attributes: [
                .font: TspPalette.bodyFont(size: 12),
                .foregroundColor: statusColor,
            ]))
            out.append(NSAttributedString(string: title, attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 12),
                .foregroundColor: TspPalette.fg,
            ]))
            if !target.isEmpty {
                out.append(NSAttributedString(string: "  \(target)", attributes: [
                    .font: TspPalette.monoFont(size: 11.5),
                    .foregroundColor: TspPalette.path,
                ]))
            }
            if let tookVal {
                out.append(NSAttributedString(string: "  \(TspTextFormatter.formatDuration(tookVal))", attributes: [
                    .font: TspPalette.monoFont(size: 11),
                    .foregroundColor: TspPalette.dim,
                ]))
            } else if let liveAge = node.displayedAgeMs(nowMs: tickNowMs), status == "running" {
                out.append(NSAttributedString(string: "  \(TspTextFormatter.formatDuration(liveAge))", attributes: [
                    .font: TspPalette.monoFont(size: 11),
                    .foregroundColor: TspPalette.dim,
                ]))
            }
            if !metaList.isEmpty {
                out.append(NSAttributedString(string: "  ·  " + metaList.joined(separator: " · "), attributes: [
                    .font: TspPalette.bodyFont(sans: sans, size: 11),
                    .foregroundColor: TspPalette.muted,
                ]))
            }
            return out
        }

        let headerLabel = makeLabel(makeToolHeader(phase: clockPhase, tickNowMs: nowMs), selectable: true)
        if isLiveTool {
            let updater: (Int, Double) -> Void = { [weak headerLabel] phase, tickNowMs in
                headerLabel?.attributedStringValue = makeToolHeader(phase: phase, tickNowMs: tickNowMs)
            }
            if isBuildingDock {
                dockLiveClockUpdaters.append(updater)
            } else if let rootId = currentMainRootChildId {
                mainLiveClockUpdaters[rootId, default: []].append(updater)
            }
        }
        headerTap.addSubview(headerLabel)
        NSLayoutConstraint.activate([
            headerLabel.leadingAnchor.constraint(equalTo: headerTap.leadingAnchor),
            headerLabel.trailingAnchor.constraint(equalTo: headerTap.trailingAnchor),
            headerLabel.topAnchor.constraint(equalTo: headerTap.topAnchor),
            headerLabel.bottomAnchor.constraint(equalTo: headerTap.bottomAnchor),
        ])
        stack.addArrangedSubview(headerTap)
        headerTap.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -18).isActive = true

        // Confirmation prompt buttons if `confirm` prop is present (§10 Phase 2).
        if node.props["confirm"] != nil {
            let confirmRow = NSStackView()
            confirmRow.orientation = .horizontal
            confirmRow.spacing = 6
            for (label, act, tone) in [("Allow", "allow", "accent"), ("Always", "always", "info"), ("Deny", "deny", "error")] {
                let bNode = TspNode(id: node.id, kind: "button", props: [
                    "label": .string(label),
                    "act": .string(act),
                    "tone": .string(tone),
                ], parentId: nil, version: 0, nowMs: nowMs)
                confirmRow.addArrangedSubview(buildButton(bNode, surface: surface, sans: sans))
            }
            stack.addArrangedSubview(confirmRow)
        }

        if !collapsed && !node.children.isEmpty {
            for cid in node.children {
                guard let child = doc.node(cid), !child.isHidden else { continue }
                let cv = buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs)
                stack.addArrangedSubview(cv)
                cv.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -18).isActive = true
            }
        }

        box.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            stack.topAnchor.constraint(equalTo: box.topAnchor),
            stack.bottomAnchor.constraint(equalTo: box.bottomAnchor),
        ])
        return box
    }

    private func buildChecklist(_ node: TspNode, sans: Bool) -> NSView {
        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 3
        var allItems: [TspValue] = node.props["items"]?.arrayValue ?? []
        if allItems.isEmpty, let phases = node.props["phases"]?.arrayValue {
            for phase in phases {
                allItems.append(contentsOf: phase["items"]?.arrayValue ?? [])
            }
        }
        for item in allItems {
            let status = item["status"]?.stringValue ?? "pending"
            let text = item["label"]?.stringValue ?? item["text"]?.stringValue ?? ""
            let (glyph, color): (String, NSColor) = switch status {
            case "done", "completed": ("✓", TspPalette.success)
            case "active", "in_progress", "running": ("▸", TspPalette.accent)
            case "error", "failed": ("✗", TspPalette.error)
            default: ("○", TspPalette.dim)
            }
            let s = NSMutableAttributedString(string: "\(glyph) ", attributes: [
                .font: TspPalette.bodyFont(size: 13),
                .foregroundColor: color,
            ])
            s.append(NSAttributedString(string: text, attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 13),
                .foregroundColor: status == "done" ? TspPalette.muted : TspPalette.fg,
            ]))
            stack.addArrangedSubview(makeLabel(s))
        }
        return stack
    }

    // MARK: - Actions & Labels

    private func attachActionsIfNeeded(_ view: NSView, node: TspNode, surface: TspSurface) -> NSView {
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
                    if s == "-" { return ("", "", true) }
                    return (s, s, false)
                }
                if let obj = entry.objectValue,
                   let id = obj["id"]?.stringValue,
                   let label = obj["label"]?.stringValue {
                    return (id, label, false)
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
        optionMenuBackdrop?.removeFromSuperview()
        optionMenuBackdrop = nil
    }

    func showEffortDropdown(for node: TspNode, surface: TspSurface, anchor: NSView) {
        if activeOptionMenu != nil {
            dismissActiveOptionMenu()
            return
        }
        let doc = surface.document
        let currentLevel: String = {
            if let direct = node.props["level"]?.stringValue { return direct }
            for cid in node.children {
                guard let child = doc.node(cid) else { continue }
                if let lvl = child.props["level"]?.stringValue { return lvl }
                if child.kind == "text" {
                    let t = plainText(of: child)
                    if !t.isEmpty { return t }
                }
            }
            return ""
        }()

        let levels = ["off", "minimal", "low", "medium", "high", "xhigh", "max"]
        let items = levels.map { level in
            TspOptionMenuPopover.Option(
                id: level,
                label: level,
                detail: nil,
                isCurrent: level == currentLevel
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
        let menuW: CGFloat = 152
        let clampedX = max(8, min(anchorRect.minX, max(8, bounds.width - menuW - 8)))
        let bottomOffset = max(8, bounds.height - anchorRect.minY + 6)

        NSLayoutConstraint.activate([
            backdrop.leadingAnchor.constraint(equalTo: leadingAnchor),
            backdrop.trailingAnchor.constraint(equalTo: trailingAnchor),
            backdrop.topAnchor.constraint(equalTo: topAnchor),
            backdrop.bottomAnchor.constraint(equalTo: bottomAnchor),
            popover.leadingAnchor.constraint(equalTo: leadingAnchor, constant: clampedX),
            popover.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -bottomOffset),
            popover.widthAnchor.constraint(equalToConstant: menuW),
        ])

        optionMenuBackdrop = backdrop
        activeOptionMenu = popover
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
                return event
            }
        }
    }

    private func markCopyIconChecked(nodeId: String, inside sourceView: NSView?) {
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
            imageView.contentTintColor = TspPalette.success
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self, weak imageView] in
                self?.copiedIconNodeIds.remove(nodeId)
                imageView?.contentTintColor = origTint
            }
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
                self?.copiedIconNodeIds.remove(nodeId)
            }
        }
    }

    private func performAction(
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
            let copyText = node.props["text"]?.stringValue ?? node.props["href"]?.stringValue ?? ""
            if !copyText.isEmpty {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(copyText, forType: .string)
            }
            markCopyIconChecked(nodeId: node.id, inside: sourceView)
        case "copy-message", "copy-answer", "btw-copy":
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
            let mods = event.map(Self.modifierNames) ?? []
            session.sendAction(surfaceId: surface.id, nodeId: node.id, rawAction: actionName, mods: mods)
        }
    }
    private static func modifierNames(_ event: NSEvent) -> [String] {
        var mods: [String] = []
        let flags = event.modifierFlags
        if flags.contains(.shift) { mods.append("shift") }
        if flags.contains(.control) { mods.append("ctrl") }
        if flags.contains(.option) { mods.append("alt") }
        if flags.contains(.command) { mods.append("meta") }
        return mods
    }

    private func makeLabel(
        _ attributed: NSAttributedString,
        selectable: Bool = true,
        wraps: Bool = true
    ) -> NSTextField {
        let field = TspSelectableLabel(labelWithAttributedString: attributed)
        field.translatesAutoresizingMaskIntoConstraints = false
        field.isSelectable = selectable
        field.allowsEditingTextAttributes = true
        field.drawsBackground = false
        field.isBordered = false
        field.lineBreakMode = wraps ? .byWordWrapping : .byTruncatingTail
        field.maximumNumberOfLines = wraps ? 0 : 1
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.setContentHuggingPriority(.required, for: .vertical)
        return field
    }
}

// MARK: - Virtualized High-Performance Picker (`omp -r`, `/model`, `/resume`, autocomplete)

@MainActor
final class TspPickerView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    enum Entry {
        case group(label: String, count: Int?)
        case item(id: TspValue, item: TspValue, hasDetail: Bool)
    }

    var onFocusTerminal: (() -> Void)?
    var onAction: ((String) -> Void)?
    var onSelect: ((TspValue) -> Void)?
    var onActivate: ((TspValue) -> Void)?

    private(set) var entries: [Entry] = []
    private var rowByItemId: [TspValue: Int] = [:]
    private var selectedVal: TspValue?
    private var columns: [String] = []
    private var sans: Bool = true
    private var isScreen: Bool = false
    private var isCaretAnchored: Bool = false
    private var isSnug: Bool = false
    private var closeAction: String = "close"

    // Diff signatures so arrow-key navigation skips all view/table rebuilds (O(1) per keystroke).
    private var lastItemsProp: TspValue?
    private var lastOrderProp: TspValue?
    private var lastColumnsProp: [String] = []
    private var lastChipsSignature: String = ""
    private var lastConfirmSignature: String = ""
    private var lastActionsSignature: String = ""
    private var lastPreviewSignature: String = ""
    private var lastSans: Bool?

    // Persistent view hierarchy (built once, updated in-place).
    private let headerStack = NSStackView()
    private let titleRow = NSStackView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private let countLabel = NSTextField(labelWithString: "")
    private let closeBtn = TspInteractiveBox()
    private let searchBox = FlippedView()
    private let searchLabel = NSTextField(labelWithString: "")
    private let chipsScroll = NSScrollView()
    private let chipsRow = NSStackView()
    private let confirmBox = FlippedView()
    private let confirmLabel = NSTextField(labelWithString: "")
    private let confirmBtn = TspInteractiveBox()
    private let confirmBtnLabel = NSTextField(labelWithString: "")
    private var confirmAction: String = "confirm"
    private let topDivider = NSView()

    private let bodyView = FlippedView()
    let tableScroll = NSScrollView()
    let tableView = NSTableView()
    private let emptyLabel = NSTextField(labelWithString: "")
    private let vertRule = NSView()
    private let previewScroll = NSScrollView()
    private let previewDoc = FlippedView()
    private let previewStack = NSStackView()
    private var bodyConstraints: [NSLayoutConstraint] = []
    private var rootConstraints: [NSLayoutConstraint] = []
    private var showingSidePreview = false
    private var showingFooter = false

    private let bottomDivider = NSView()
    private let footerBar = NSStackView()

    private static let rowCellId = NSUserInterfaceItemIdentifier("TspPickerRowCell")
    private static let groupCellId = NSUserInterfaceItemIdentifier("TspPickerGroupCell")

    override var isFlipped: Bool { true }

    override var intrinsicContentSize: NSSize {
        if isScreen {
            return NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
        }
        if isCaretAnchored {
            let listH = entries.isEmpty ? 42 : min(280, max(38, totalRowsHeight() + 10))
            let headerVisible = !titleRow.isHidden || !searchBox.isHidden || !chipsScroll.isHidden || !confirmBox.isHidden
            let headerH: CGFloat = headerVisible ? max(36, headerStack.fittingSize.height) : 0
            let footerH: CGFloat = showingFooter ? 36 : 0
            return NSSize(width: NSView.noIntrinsicMetric, height: min(380, listH + headerH + footerH + (headerVisible ? 2 : 0)))
        }
        return NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        setupViews()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    private func configureLabel(_ lbl: NSTextField, wraps: Bool = false) {
        lbl.translatesAutoresizingMaskIntoConstraints = false
        lbl.isEditable = false
        lbl.isSelectable = false
        lbl.drawsBackground = false
        lbl.isBordered = false
        lbl.lineBreakMode = wraps ? .byWordWrapping : .byTruncatingTail
        lbl.maximumNumberOfLines = wraps ? 0 : 1
        lbl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        lbl.setContentHuggingPriority(.required, for: .vertical)
    }

    private func setupViews() {
        // Header
        headerStack.translatesAutoresizingMaskIntoConstraints = false
        headerStack.orientation = .vertical
        headerStack.alignment = .leading
        headerStack.spacing = 8
        headerStack.edgeInsets = NSEdgeInsets(top: 12, left: 16, bottom: 10, right: 16)
        headerStack.setClippingResistancePriority(.init(1), for: .horizontal)
        headerStack.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        headerStack.setContentHuggingPriority(.required, for: .vertical)

        titleRow.translatesAutoresizingMaskIntoConstraints = false
        titleRow.orientation = .horizontal
        titleRow.alignment = .centerY
        titleRow.spacing = 8
        titleRow.setClippingResistancePriority(.init(1), for: .horizontal)

        configureLabel(titleLabel)
        configureLabel(subtitleLabel)
        configureLabel(countLabel)
        countLabel.setContentHuggingPriority(.required, for: .horizontal)

        let titleSpacer = NSView()
        titleSpacer.translatesAutoresizingMaskIntoConstraints = false
        titleSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        titleSpacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        titleSpacer.heightAnchor.constraint(equalToConstant: 0).isActive = true

        closeBtn.translatesAutoresizingMaskIntoConstraints = false
        closeBtn.wantsLayer = true
        closeBtn.layer?.cornerRadius = 4
        closeBtn.layer?.backgroundColor = TspPalette.pillBg.cgColor
        closeBtn.layer?.borderWidth = 1
        closeBtn.layer?.borderColor = TspPalette.borderMuted.cgColor
        closeBtn.onFocusTerminal = { [weak self] in self?.onFocusTerminal?() }
        closeBtn.onClick = { [weak self] _ in
            guard let self else { return }
            self.onAction?(self.closeAction)
        }
        let closeLbl = NSTextField(labelWithString: "esc")
        configureLabel(closeLbl)
        closeLbl.font = TspPalette.monoFont(size: 11)
        closeLbl.textColor = TspPalette.muted
        closeBtn.addSubview(closeLbl)
        NSLayoutConstraint.activate([
            closeLbl.leadingAnchor.constraint(equalTo: closeBtn.leadingAnchor, constant: 6),
            closeLbl.trailingAnchor.constraint(equalTo: closeBtn.trailingAnchor, constant: -6),
            closeLbl.topAnchor.constraint(equalTo: closeBtn.topAnchor, constant: 2),
            closeLbl.bottomAnchor.constraint(equalTo: closeBtn.bottomAnchor, constant: -2),
        ])

        titleRow.addArrangedSubview(titleLabel)
        titleRow.addArrangedSubview(subtitleLabel)
        titleRow.addArrangedSubview(titleSpacer)
        titleRow.addArrangedSubview(countLabel)
        titleRow.addArrangedSubview(closeBtn)
        headerStack.addArrangedSubview(titleRow)
        titleRow.widthAnchor.constraint(equalTo: headerStack.widthAnchor, constant: -32).isActive = true

        // Search display box
        searchBox.translatesAutoresizingMaskIntoConstraints = false
        searchBox.wantsLayer = true
        searchBox.layer?.backgroundColor = TspPalette.editorBg.cgColor
        searchBox.layer?.cornerRadius = 6
        searchBox.layer?.borderWidth = 1
        searchBox.layer?.borderColor = TspPalette.border.cgColor
        configureLabel(searchLabel)
        searchBox.addSubview(searchLabel)
        NSLayoutConstraint.activate([
            searchLabel.leadingAnchor.constraint(equalTo: searchBox.leadingAnchor, constant: 10),
            searchLabel.trailingAnchor.constraint(equalTo: searchBox.trailingAnchor, constant: -10),
            searchLabel.topAnchor.constraint(equalTo: searchBox.topAnchor, constant: 6),
            searchLabel.bottomAnchor.constraint(equalTo: searchBox.bottomAnchor, constant: -6),
        ])
        headerStack.addArrangedSubview(searchBox)
        searchBox.widthAnchor.constraint(equalTo: headerStack.widthAnchor, constant: -32).isActive = true

        // Tabs / scopes row wrapped in a borderless horizontal scroller so narrow popups never overflow.
        chipsRow.translatesAutoresizingMaskIntoConstraints = false
        chipsRow.orientation = .horizontal
        chipsRow.alignment = .centerY
        chipsRow.spacing = 6
        chipsRow.setContentHuggingPriority(.required, for: .vertical)

        chipsScroll.translatesAutoresizingMaskIntoConstraints = false
        chipsScroll.drawsBackground = false
        chipsScroll.borderType = .noBorder
        chipsScroll.hasHorizontalScroller = false
        chipsScroll.hasVerticalScroller = false
        chipsScroll.documentView = chipsRow
        chipsScroll.isHidden = true
        chipsScroll.heightAnchor.constraint(equalToConstant: 26).isActive = true
        headerStack.addArrangedSubview(chipsScroll)
        chipsScroll.widthAnchor.constraint(equalTo: headerStack.widthAnchor, constant: -32).isActive = true

        // Inline delete / destructive confirm bar (hidden unless `confirm` prop set)
        confirmBox.translatesAutoresizingMaskIntoConstraints = false
        confirmBox.wantsLayer = true
        confirmBox.layer?.backgroundColor = TspPalette.errorBg.cgColor
        confirmBox.layer?.cornerRadius = 6
        confirmBox.layer?.borderWidth = 1
        confirmBox.layer?.borderColor = TspPalette.error.withAlphaComponent(0.55).cgColor
        confirmBox.isHidden = true
        configureLabel(confirmLabel, wraps: true)
        confirmBtn.translatesAutoresizingMaskIntoConstraints = false
        confirmBtn.wantsLayer = true
        confirmBtn.layer?.cornerRadius = 4
        confirmBtn.layer?.backgroundColor = TspPalette.error.withAlphaComponent(0.25).cgColor
        confirmBtn.layer?.borderWidth = 1
        confirmBtn.layer?.borderColor = TspPalette.error.withAlphaComponent(0.6).cgColor
        confirmBtn.onFocusTerminal = { [weak self] in self?.onFocusTerminal?() }
        confirmBtn.onClick = { [weak self] _ in
            guard let self else { return }
            self.onAction?(self.confirmAction)
        }
        configureLabel(confirmBtnLabel)
        confirmBtn.addSubview(confirmBtnLabel)
        confirmBox.addSubview(confirmLabel)
        confirmBox.addSubview(confirmBtn)
        NSLayoutConstraint.activate([
            confirmBtnLabel.leadingAnchor.constraint(equalTo: confirmBtn.leadingAnchor, constant: 8),
            confirmBtnLabel.trailingAnchor.constraint(equalTo: confirmBtn.trailingAnchor, constant: -8),
            confirmBtnLabel.topAnchor.constraint(equalTo: confirmBtn.topAnchor, constant: 3),
            confirmBtnLabel.bottomAnchor.constraint(equalTo: confirmBtn.bottomAnchor, constant: -3),
            confirmLabel.leadingAnchor.constraint(equalTo: confirmBox.leadingAnchor, constant: 10),
            confirmLabel.topAnchor.constraint(equalTo: confirmBox.topAnchor, constant: 6),
            confirmLabel.bottomAnchor.constraint(equalTo: confirmBox.bottomAnchor, constant: -6),
            confirmLabel.trailingAnchor.constraint(lessThanOrEqualTo: confirmBtn.leadingAnchor, constant: -10),
            confirmBtn.trailingAnchor.constraint(equalTo: confirmBox.trailingAnchor, constant: -8),
            confirmBtn.centerYAnchor.constraint(equalTo: confirmBox.centerYAnchor),
        ])
        headerStack.addArrangedSubview(confirmBox)
        confirmBox.widthAnchor.constraint(equalTo: headerStack.widthAnchor, constant: -32).isActive = true

        // Dividers
        for div in [topDivider, bottomDivider, vertRule] {
            div.translatesAutoresizingMaskIntoConstraints = false
            div.wantsLayer = true
            div.layer?.backgroundColor = TspPalette.borderMuted.cgColor
        }
        topDivider.heightAnchor.constraint(equalToConstant: 1).isActive = true
        bottomDivider.heightAnchor.constraint(equalToConstant: 1).isActive = true

        // Body: virtualized NSTableView + optional side preview
        bodyView.translatesAutoresizingMaskIntoConstraints = false
        bodyView.setContentHuggingPriority(.init(1), for: .vertical)
        bodyView.setContentCompressionResistancePriority(.init(1), for: .vertical)

        TspOptionMenuStyle.configureTableView(tableView, dataSource: self, delegate: self, target: self)
        tableView.action = #selector(handleTableSingleClick)
        tableView.doubleAction = #selector(handleTableDoubleClick)

        tableScroll.translatesAutoresizingMaskIntoConstraints = false
        tableScroll.drawsBackground = false
        tableScroll.hasVerticalScroller = true
        tableScroll.hasHorizontalScroller = false
        tableScroll.autohidesScrollers = true
        tableScroll.scrollerStyle = .overlay
        tableScroll.borderType = .noBorder
        tableScroll.contentInsets = NSEdgeInsets(top: 4, left: 0, bottom: 4, right: 0)
        tableScroll.automaticallyAdjustsContentInsets = false
        tableScroll.documentView = tableView
        tableScroll.setContentHuggingPriority(.init(1), for: .vertical)
        tableScroll.setContentCompressionResistancePriority(.init(1), for: .vertical)

        configureLabel(emptyLabel, wraps: true)
        emptyLabel.isHidden = true

        previewScroll.translatesAutoresizingMaskIntoConstraints = false
        previewScroll.drawsBackground = false
        previewScroll.hasVerticalScroller = true
        previewScroll.hasHorizontalScroller = false
        previewScroll.autohidesScrollers = true
        previewScroll.scrollerStyle = .overlay
        previewScroll.borderType = .noBorder
        previewDoc.translatesAutoresizingMaskIntoConstraints = false
        previewStack.translatesAutoresizingMaskIntoConstraints = false
        previewStack.orientation = .vertical
        previewStack.alignment = .leading
        previewStack.spacing = 10
        previewStack.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
        previewDoc.addSubview(previewStack)
        previewScroll.documentView = previewDoc
        let pvClip = previewScroll.contentView
        NSLayoutConstraint.activate([
            previewDoc.leadingAnchor.constraint(equalTo: pvClip.leadingAnchor),
            previewDoc.trailingAnchor.constraint(equalTo: pvClip.trailingAnchor),
            previewDoc.topAnchor.constraint(equalTo: pvClip.topAnchor),
            previewDoc.widthAnchor.constraint(equalTo: pvClip.widthAnchor),
            previewStack.leadingAnchor.constraint(equalTo: previewDoc.leadingAnchor),
            previewStack.trailingAnchor.constraint(equalTo: previewDoc.trailingAnchor),
            previewStack.topAnchor.constraint(equalTo: previewDoc.topAnchor),
            previewStack.bottomAnchor.constraint(equalTo: previewDoc.bottomAnchor),
        ])

        bodyView.addSubview(tableScroll)
        bodyView.addSubview(emptyLabel)
        NSLayoutConstraint.activate([
            emptyLabel.leadingAnchor.constraint(equalTo: bodyView.leadingAnchor, constant: 18),
            emptyLabel.trailingAnchor.constraint(lessThanOrEqualTo: bodyView.trailingAnchor, constant: -18),
            emptyLabel.topAnchor.constraint(equalTo: bodyView.topAnchor, constant: 16),
        ])

        // Footer action bar
        footerBar.translatesAutoresizingMaskIntoConstraints = false
        footerBar.orientation = .horizontal
        footerBar.alignment = .centerY
        footerBar.spacing = 8
        footerBar.edgeInsets = NSEdgeInsets(top: 8, left: 14, bottom: 8, right: 14)
        footerBar.setClippingResistancePriority(.init(1), for: .horizontal)
        footerBar.setContentHuggingPriority(.required, for: .vertical)

        addSubview(headerStack)
        addSubview(topDivider)
        addSubview(bodyView)
        addSubview(bottomDivider)
        addSubview(footerBar)
        rebuildBodyLayout(showSidePreview: false)
        rebuildRootLayout(showFooter: false)
    }

    override func layout() {
        super.layout()
        let targetColW = max(1, tableScroll.contentView.bounds.width)
        if let col = tableView.tableColumns.first, abs(col.width - targetColW) > 0.5 {
            col.width = targetColW
        }
    }

    private func rebuildBodyLayout(showSidePreview: Bool) {
        NSLayoutConstraint.deactivate(bodyConstraints)
        bodyConstraints.removeAll()
        showingSidePreview = showSidePreview
        if showSidePreview {
            if vertRule.superview == nil { bodyView.addSubview(vertRule) }
            if previewScroll.superview == nil { bodyView.addSubview(previewScroll) }
            let pvWidth = previewScroll.widthAnchor.constraint(equalTo: bodyView.widthAnchor, multiplier: 0.38)
            pvWidth.priority = .defaultHigh
            bodyConstraints = [
                tableScroll.leadingAnchor.constraint(equalTo: bodyView.leadingAnchor),
                tableScroll.topAnchor.constraint(equalTo: bodyView.topAnchor),
                tableScroll.bottomAnchor.constraint(equalTo: bodyView.bottomAnchor),
                tableScroll.trailingAnchor.constraint(equalTo: vertRule.leadingAnchor),
                vertRule.widthAnchor.constraint(equalToConstant: 1),
                vertRule.topAnchor.constraint(equalTo: bodyView.topAnchor),
                vertRule.bottomAnchor.constraint(equalTo: bodyView.bottomAnchor),
                vertRule.trailingAnchor.constraint(equalTo: previewScroll.leadingAnchor),
                previewScroll.trailingAnchor.constraint(equalTo: bodyView.trailingAnchor),
                previewScroll.topAnchor.constraint(equalTo: bodyView.topAnchor),
                previewScroll.bottomAnchor.constraint(equalTo: bodyView.bottomAnchor),
                pvWidth,
                previewScroll.widthAnchor.constraint(lessThanOrEqualToConstant: 380),
            ]
        } else {
            vertRule.removeFromSuperview()
            previewScroll.removeFromSuperview()
            bodyConstraints = [
                tableScroll.leadingAnchor.constraint(equalTo: bodyView.leadingAnchor),
                tableScroll.trailingAnchor.constraint(equalTo: bodyView.trailingAnchor),
                tableScroll.topAnchor.constraint(equalTo: bodyView.topAnchor),
                tableScroll.bottomAnchor.constraint(equalTo: bodyView.bottomAnchor),
            ]
        }
        NSLayoutConstraint.activate(bodyConstraints)
    }

    private func rebuildRootLayout(showFooter: Bool) {
        NSLayoutConstraint.deactivate(rootConstraints)
        rootConstraints.removeAll()
        showingFooter = showFooter
        bottomDivider.isHidden = !showFooter
        footerBar.isHidden = !showFooter
        if showFooter {
            rootConstraints = [
                headerStack.leadingAnchor.constraint(equalTo: leadingAnchor),
                headerStack.trailingAnchor.constraint(equalTo: trailingAnchor),
                headerStack.topAnchor.constraint(equalTo: topAnchor),
                topDivider.leadingAnchor.constraint(equalTo: leadingAnchor),
                topDivider.trailingAnchor.constraint(equalTo: trailingAnchor),
                topDivider.topAnchor.constraint(equalTo: headerStack.bottomAnchor),
                bodyView.leadingAnchor.constraint(equalTo: leadingAnchor),
                bodyView.trailingAnchor.constraint(equalTo: trailingAnchor),
                bodyView.topAnchor.constraint(equalTo: topDivider.bottomAnchor),
                bodyView.bottomAnchor.constraint(equalTo: bottomDivider.topAnchor),
                bottomDivider.leadingAnchor.constraint(equalTo: leadingAnchor),
                bottomDivider.trailingAnchor.constraint(equalTo: trailingAnchor),
                bottomDivider.bottomAnchor.constraint(equalTo: footerBar.topAnchor),
                footerBar.leadingAnchor.constraint(equalTo: leadingAnchor),
                footerBar.trailingAnchor.constraint(equalTo: trailingAnchor),
                footerBar.bottomAnchor.constraint(equalTo: bottomAnchor),
            ]
        } else {
            rootConstraints = [
                headerStack.leadingAnchor.constraint(equalTo: leadingAnchor),
                headerStack.trailingAnchor.constraint(equalTo: trailingAnchor),
                headerStack.topAnchor.constraint(equalTo: topAnchor),
                topDivider.leadingAnchor.constraint(equalTo: leadingAnchor),
                topDivider.trailingAnchor.constraint(equalTo: trailingAnchor),
                topDivider.topAnchor.constraint(equalTo: headerStack.bottomAnchor),
                bodyView.leadingAnchor.constraint(equalTo: leadingAnchor),
                bodyView.trailingAnchor.constraint(equalTo: trailingAnchor),
                bodyView.topAnchor.constraint(equalTo: topDivider.bottomAnchor),
                bodyView.bottomAnchor.constraint(equalTo: bottomAnchor),
            ]
        }
        NSLayoutConstraint.activate(rootConstraints)
    }

    func update(
        node: TspNode,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        closeAction: String,
        buildPreviewChild: (TspNode) -> NSView
    ) {
        self.sans = sans
        self.closeAction = closeAction
        let newIsScreen = surface.mode == .screen || node.props["size"]?.stringValue == "screen"
        let newIsCaret = node.props["anchor"]?["caret"] != nil
        let newIsSnug = newIsCaret || (node.props["density"]?.stringValue == "snug")
        let snugChanged = (newIsSnug != isSnug)
        isScreen = newIsScreen
        isCaretAnchored = newIsCaret
        isSnug = newIsSnug
        layer?.backgroundColor = (newIsScreen ? TspPalette.canvasBg : TspPalette.overlayBg).cgColor
        if newIsScreen {
            layer?.cornerRadius = 0
            layer?.borderWidth = 0
        } else {
            layer?.cornerRadius = 10
            layer?.borderWidth = 1
            layer?.borderColor = TspPalette.borderAccent.cgColor
        }

        // 1. Header text (compact for caret-anchored popups like `@` mention picker)
        let title = node.props["title"]?.stringValue ?? ""
        titleLabel.isHidden = title.isEmpty
        if !title.isEmpty && titleLabel.stringValue != title {
            titleLabel.font = TspPalette.bodyFont(sans: sans, size: 15)
            titleLabel.textColor = TspPalette.fg
            titleLabel.stringValue = title
        }
        let subtitle = node.props["subtitle"]?.stringValue ?? ""
        subtitleLabel.isHidden = subtitle.isEmpty
        if !subtitle.isEmpty && subtitleLabel.stringValue != subtitle {
            subtitleLabel.font = TspPalette.bodyFont(sans: sans, size: 13)
            subtitleLabel.textColor = TspPalette.dim
            subtitleLabel.stringValue = subtitle
        }
        titleRow.isHidden = newIsCaret && title.isEmpty && subtitle.isEmpty

        let itemsProp = node.props["items"]
        let itemsArray = itemsProp?.arrayValue ?? []
        let totalCount = node.props["total"]?.intValue ?? itemsArray.count
        let noun = node.props["noun"]?.stringValue ?? "items"
        let countText = "\(totalCount) \(noun)"
        if countLabel.stringValue != countText || lastSans != sans {
            countLabel.font = TspPalette.bodyFont(sans: sans, size: 12.5)
            countLabel.textColor = TspPalette.dim
            countLabel.stringValue = countText
        }

        let searchMode = node.props["search"]?.stringValue
        let hideSearchBox = (searchMode == "none") || (newIsCaret && searchMode == "bar")
        searchBox.isHidden = hideSearchBox
        if !hideSearchBox {
            let query = node.props["query"]?.stringValue ?? ""
            let placeholder = node.props["placeholder"]?.stringValue ?? "Search…"
            let searchText = query.isEmpty ? placeholder : query
            let searchColor = query.isEmpty ? TspPalette.dim : TspPalette.fg
            if searchLabel.stringValue != searchText || searchLabel.textColor != searchColor || lastSans != sans {
                searchLabel.font = TspPalette.bodyFont(sans: sans, size: 13.5)
                searchLabel.textColor = searchColor
                searchLabel.stringValue = searchText
            }
        }

        // 2. Tabs / scopes chips (rebuild only when changed)
        let tabItems = node.props["tabs"]?.arrayValue ?? []
        let scopeItems = node.props["scopes"]?.arrayValue ?? []
        let chipsSig = "\(tabItems)|\(scopeItems)|\(String(describing: node.props["tab"]))|\(String(describing: node.props["scope"]))|\(sans)"
        if chipsSig != lastChipsSignature {
            lastChipsSignature = chipsSig
            chipsRow.arrangedSubviews.forEach {
                chipsRow.removeArrangedSubview($0)
                $0.removeFromSuperview()
            }
            if tabItems.isEmpty && scopeItems.isEmpty {
                chipsScroll.isHidden = true
            } else {
                chipsScroll.isHidden = false
                let isTabs = !tabItems.isEmpty
                let source = isTabs ? tabItems : Array(scopeItems.prefix(12))
                let activeVal = isTabs ? node.props["tab"] : node.props["scope"]
                let actKey = isTabs ? "tab" : "scope"
                for item in source {
                    guard let idStr = item["id"]?.stringValue else { continue }
                    let label = item["label"]?.stringValue ?? idStr
                    let count = item["count"]?.intValue
                    let titleText = count.map { "\(label) \($0)" } ?? label
                    let isActive = (activeVal?.stringValue == idStr)
                    let chip = TspInteractiveBox()
                    chip.translatesAutoresizingMaskIntoConstraints = false
                    chip.wantsLayer = true
                    chip.layer?.cornerRadius = 5
                    chip.layer?.backgroundColor = (isActive ? TspPalette.selectedBg : TspPalette.pillBg).cgColor
                    chip.layer?.borderWidth = 1
                    chip.layer?.borderColor = (isActive ? TspPalette.borderAccent : TspPalette.borderMuted).cgColor
                    chip.onFocusTerminal = { [weak self] in self?.onFocusTerminal?() }
                    chip.onClick = { [weak self] _ in
                        self?.onAction?("\(actKey)=\(idStr)")
                    }
                    let chipLbl = NSTextField(labelWithString: titleText)
                    configureLabel(chipLbl)
                    chipLbl.font = TspPalette.bodyFont(sans: sans, size: 11.5, weight: isActive ? .medium : .regular)
                    chipLbl.textColor = isActive ? TspPalette.fg : TspPalette.muted
                    chip.addSubview(chipLbl)
                    NSLayoutConstraint.activate([
                        chipLbl.leadingAnchor.constraint(equalTo: chip.leadingAnchor, constant: 7),
                        chipLbl.trailingAnchor.constraint(equalTo: chip.trailingAnchor, constant: -7),
                        chipLbl.topAnchor.constraint(equalTo: chip.topAnchor, constant: 3),
                        chipLbl.bottomAnchor.constraint(equalTo: chip.bottomAnchor, constant: -3),
                    ])
                    chipsRow.addArrangedSubview(chip)
                }
                chipsRow.layoutSubtreeIfNeeded()
                let fit = chipsRow.fittingSize
                chipsRow.frame = NSRect(x: 0, y: 0, width: max(1, fit.width), height: 26)
            }
        }
        // 3. Inline confirm banner (e.g. Delete session confirmation in `omp -r`)
        let confirmObj = node.props["confirm"]?.objectValue
        let confirmSig = "\(String(describing: confirmObj))|\(sans)"
        if confirmSig != lastConfirmSignature {
            lastConfirmSignature = confirmSig
            if let confirmObj, let cText = confirmObj["text"]?.stringValue, !cText.isEmpty {
                confirmBox.isHidden = false
                confirmLabel.font = TspPalette.bodyFont(sans: sans, size: 12.5)
                confirmLabel.textColor = TspPalette.fg
                confirmLabel.stringValue = cText
                confirmAction = confirmObj["act"]?.stringValue ?? "confirm"
                confirmBtnLabel.font = TspPalette.bodyFont(sans: sans, size: 12)
                confirmBtnLabel.textColor = TspPalette.fg
                confirmBtnLabel.stringValue = confirmObj["label"]?.stringValue ?? "Confirm"
            } else {
                confirmBox.isHidden = true
            }
        }

        let anyHeaderVisible = !titleRow.isHidden || !searchBox.isHidden || !chipsScroll.isHidden || !confirmBox.isHidden
        topDivider.isHidden = !anyHeaderVisible
        headerStack.edgeInsets = !anyHeaderVisible
            ? NSEdgeInsets()
            : (newIsCaret ? NSEdgeInsets(top: 8, left: 10, bottom: 7, right: 10) : NSEdgeInsets(top: 12, left: 16, bottom: 10, right: 16))

        // 4. Footer actions (rebuild only when changed)
        let actionDefs = node.props["actions"]?.arrayValue ?? []
        let actionsSig = "\(actionDefs)|\(sans)"
        if actionsSig != lastActionsSignature {
            lastActionsSignature = actionsSig
            footerBar.arrangedSubviews.forEach {
                footerBar.removeArrangedSubview($0)
                $0.removeFromSuperview()
            }
            let showFooter = !actionDefs.isEmpty
            if showFooter != showingFooter {
                rebuildRootLayout(showFooter: showFooter)
            }
            if showFooter {
                let leadingActs = actionDefs.filter { $0["end"]?.boolValue != true }
                let trailingActs = actionDefs.filter { $0["end"]?.boolValue == true }
                func makePill(_ act: TspValue) -> NSView? {
                    guard let actId = act["id"]?.stringValue,
                          let label = act["label"]?.stringValue else { return nil }
                    let isPrimary = act["primary"]?.boolValue == true
                    let keys = (act["keys"]?.arrayValue?.compactMap(\.stringValue) ?? []).joined(separator: " ")
                    let text = keys.isEmpty ? label : "\(label)  \(keys)"
                    let pill = TspInteractiveBox()
                    pill.translatesAutoresizingMaskIntoConstraints = false
                    pill.wantsLayer = true
                    pill.layer?.cornerRadius = 5
                    pill.layer?.backgroundColor = (isPrimary ? TspPalette.selectedBg : TspPalette.pillBg).cgColor
                    pill.layer?.borderWidth = 1
                    pill.layer?.borderColor = (isPrimary ? TspPalette.borderAccent : TspPalette.borderMuted).cgColor
                    pill.onFocusTerminal = { [weak self] in self?.onFocusTerminal?() }
                    pill.onClick = { [weak self] _ in
                        self?.onAction?(actId)
                    }
                    let lbl = NSTextField(labelWithString: text)
                    configureLabel(lbl)
                    lbl.font = TspPalette.bodyFont(sans: sans, size: 12)
                    lbl.textColor = isPrimary ? TspPalette.fg : TspPalette.muted
                    pill.addSubview(lbl)
                    NSLayoutConstraint.activate([
                        lbl.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 8),
                        lbl.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -8),
                        lbl.topAnchor.constraint(equalTo: pill.topAnchor, constant: 3),
                        lbl.bottomAnchor.constraint(equalTo: pill.bottomAnchor, constant: -3),
                    ])
                    return pill
                }
                for act in leadingActs {
                    if let p = makePill(act) { footerBar.addArrangedSubview(p) }
                }
                let spacer = NSView()
                spacer.translatesAutoresizingMaskIntoConstraints = false
                spacer.setContentHuggingPriority(.init(1), for: .horizontal)
                spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
                spacer.heightAnchor.constraint(equalToConstant: 0).isActive = true
                footerBar.addArrangedSubview(spacer)
                for act in trailingActs {
                    if let p = makePill(act) { footerBar.addArrangedSubview(p) }
                }
            }
        }

        // 5. Optional side preview pane (rebuild only when preview children change)
        let previewChildren = node.children.compactMap { doc.node($0) }.filter { !$0.isHidden }
        let showSidePreview = (node.props["preview"]?.stringValue == "side") && !previewChildren.isEmpty
        if showSidePreview != showingSidePreview {
            rebuildBodyLayout(showSidePreview: showSidePreview)
        }
        if showSidePreview {
            let pvSig = previewChildren.map { "\($0.id):\($0.subtreeVersion)" }.joined(separator: ",")
            if pvSig != lastPreviewSignature {
                lastPreviewSignature = pvSig
                previewStack.arrangedSubviews.forEach {
                    previewStack.removeArrangedSubview($0)
                    $0.removeFromSuperview()
                }
                for child in previewChildren {
                    let cv = buildPreviewChild(child)
                    previewStack.addArrangedSubview(cv)
                    cv.widthAnchor.constraint(equalTo: previewStack.widthAnchor, constant: -28).isActive = true
                }
            }
        } else {
            lastPreviewSignature = ""
        }

        // 6. Virtualized item list — O(1) selection-only fast path vs reloadData on list changes
        let orderProp = node.props["order"]
        let newColumns = (node.props["columns"]?.arrayValue ?? []).compactMap { $0["id"]?.stringValue }
        let newSelected = node.props["selected"]
        let stateStr = node.props["state"]?.stringValue
        let dataChanged = (itemsProp != lastItemsProp)
            || (orderProp != lastOrderProp)
            || (newColumns != lastColumnsProp)
            || (lastSans != sans)
            || snugChanged

        lastSans = sans
        let oldSelected = selectedVal
        selectedVal = newSelected

        if dataChanged || (entries.isEmpty && stateStr == "loading") {
            lastItemsProp = itemsProp
            lastOrderProp = orderProp
            lastColumnsProp = newColumns
            columns = newColumns
            rebuildEntries(itemsArray: itemsArray, orderArr: orderProp?.arrayValue)

            let emptyText: String
            if stateStr == "loading" {
                emptyText = "Loading…"
            } else {
                emptyText = node.props["message"]?.stringValue ?? node.props["empty"]?.stringValue ?? "No matching items"
            }
            emptyLabel.isHidden = !entries.isEmpty
            tableScroll.isHidden = entries.isEmpty
            if entries.isEmpty {
                emptyLabel.font = TspPalette.bodyFont(sans: sans, size: 13)
                emptyLabel.textColor = TspPalette.dim
                emptyLabel.stringValue = emptyText
            }
            tableView.reloadData()
            if let newSelected, let selRow = rowByItemId[newSelected] {
                tableView.scrollRowToVisible(selRow)
            } else if !entries.isEmpty {
                tableView.scrollRowToVisible(0)
            }
            if isCaretAnchored {
                invalidateIntrinsicContentSize()
            }
        } else if oldSelected != newSelected {
            // O(1) arrow-key fast path: update ONLY the 2 visible row cells & scroll selection into view.
            if let oldSelected, let oldRow = rowByItemId[oldSelected],
               let oldCell = tableView.view(atColumn: 0, row: oldRow, makeIfNecessary: false) as? TspPickerRowCell {
                oldCell.setSelected(false)
            }
            if let newSelected, let newRow = rowByItemId[newSelected] {
                if let newCell = tableView.view(atColumn: 0, row: newRow, makeIfNecessary: false) as? TspPickerRowCell {
                    newCell.setSelected(true)
                }
                tableView.scrollRowToVisible(newRow)
            }
        }
    }

    private func rebuildEntries(itemsArray: [TspValue], orderArr: [TspValue]?) {
        var newEntries: [Entry] = []
        var newMap: [TspValue: Int] = [:]
        if let orderArr, !orderArr.isEmpty {
            var itemById: [String: TspValue] = [:]
            itemById.reserveCapacity(itemsArray.count)
            for item in itemsArray {
                if let idStr = item["id"]?.stringValue {
                    itemById[idStr] = item
                }
            }
            newEntries.reserveCapacity(orderArr.count)
            newMap.reserveCapacity(itemsArray.count)
            for entry in orderArr {
                if let idStr = entry.stringValue, let item = itemById[idStr] {
                    let idVal: TspValue = .string(idStr)
                    let detail = item["detail"]?.stringValue ?? item["desc"]?.stringValue ?? ""
                    newMap[idVal] = newEntries.count
                    newEntries.append(.item(id: idVal, item: item, hasDetail: !detail.isEmpty))
                } else if let obj = entry.objectValue, obj["group"] != nil {
                    newEntries.append(.group(label: obj["label"]?.stringValue ?? "", count: obj["count"]?.intValue))
                }
            }
        } else {
            newEntries.reserveCapacity(itemsArray.count)
            newMap.reserveCapacity(itemsArray.count)
            for (idx, item) in itemsArray.enumerated() {
                let idVal = item["id"] ?? item["value"] ?? .number(Double(idx))
                let detail = item["detail"]?.stringValue ?? item["desc"]?.stringValue ?? ""
                newMap[idVal] = newEntries.count
                newEntries.append(.item(id: idVal, item: item, hasDetail: !detail.isEmpty))
            }
        }
        // Guard against a stale `order` array whose IDs don't match newly updated `items`.
        if newEntries.isEmpty && !itemsArray.isEmpty {
            for (idx, item) in itemsArray.enumerated() {
                let idVal = item["id"] ?? item["value"] ?? .number(Double(idx))
                let detail = item["detail"]?.stringValue ?? item["desc"]?.stringValue ?? ""
                newMap[idVal] = newEntries.count
                newEntries.append(.item(id: idVal, item: item, hasDetail: !detail.isEmpty))
            }
        }
        entries = newEntries
        rowByItemId = newMap
    }

    private func totalRowsHeight() -> CGFloat {
        var total: CGFloat = 0
        for entry in entries {
            switch entry {
            case .group: total += isSnug ? 22 : 26
            case let .item(_, _, hasDetail):
                total += isSnug ? 30 : (hasDetail ? 48 : 32)
            }
        }
        return total
    }

    // MARK: NSTableViewDataSource / NSTableViewDelegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        entries.count
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        guard entries.indices.contains(row) else { return isSnug ? 30 : 32 }
        switch entries[row] {
        case .group: return isSnug ? 22 : 26
        case let .item(_, _, hasDetail):
            return isSnug ? 30 : (hasDetail ? 48 : 32)
        }
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard entries.indices.contains(row) else { return nil }
        switch entries[row] {
        case let .group(label, count):
            let cell = (tableView.makeView(withIdentifier: Self.groupCellId, owner: self) as? TspPickerGroupCell)
                ?? TspPickerGroupCell(identifier: Self.groupCellId)
            cell.configure(text: count.map { "\(label) · \($0)" } ?? label, sans: sans)
            return cell

        case let .item(itemId, item, _):
            let cell = (tableView.makeView(withIdentifier: Self.rowCellId, owner: self) as? TspPickerRowCell)
                ?? TspPickerRowCell(identifier: Self.rowCellId)
            let isSelected = (selectedVal == itemId) || (item["selected"]?.boolValue == true)
            cell.configure(item: item, columns: columns, sans: sans, isSelected: isSelected, snug: isSnug)
            return cell
        }
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        false
    }

    @objc private func handleTableSingleClick() {
        onFocusTerminal?()
        let row = tableView.clickedRow
        guard entries.indices.contains(row) else { return }
        guard case let .item(itemId, _, _) = entries[row] else { return }
        if selectedVal == itemId {
            onActivate?(itemId)
        } else {
            onSelect?(itemId)
        }
    }

    @objc private func handleTableDoubleClick() {
        onFocusTerminal?()
        let row = tableView.clickedRow
        guard entries.indices.contains(row) else { return }
        guard case let .item(itemId, _, _) = entries[row] else { return }
        onActivate?(itemId)
    }
}

@MainActor
private final class TspPickerGroupCell: NSView {
    private let label = NSTextField(labelWithString: "")

    override var isFlipped: Bool { true }

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        label.isEditable = false
        label.isSelectable = false
        label.drawsBackground = false
        label.isBordered = false
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func configure(text: String, sans: Bool) {
        label.font = TspPalette.bodyFont(sans: sans, size: 11.5)
        label.textColor = TspPalette.dim
        label.stringValue = text
        needsLayout = true
    }

    override func layout() {
        super.layout()
        label.frame = NSRect(
            x: TspOptionMenuStyle.contentLeftPadding,
            y: 7,
            width: max(0, bounds.width - TspOptionMenuStyle.contentLeftPadding * 2),
            height: 16
        )
    }
}

@MainActor
private final class TspPickerRowCell: NSView {
    private let highlightBox = NSView()
    private let selectionBar = NSView()
    private let iconView = NSImageView()
    private let dotView = NSView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let factsLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")
    private var hasIcon = false
    private var hasDot = false
    private var hasFacts = false
    private var hasDetail = false
    private var isSnug = false
    private var currentIconName: String?

    override var isFlipped: Bool { true }

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier

        highlightBox.wantsLayer = true
        highlightBox.layer?.cornerRadius = TspOptionMenuStyle.highlightCornerRadius
        addSubview(highlightBox)

        selectionBar.wantsLayer = true
        selectionBar.layer?.cornerRadius = 1
        selectionBar.layer?.backgroundColor = TspPalette.accent.cgColor
        selectionBar.isHidden = true
        addSubview(selectionBar)

        iconView.imageScaling = .scaleProportionallyDown
        iconView.imageAlignment = .alignCenter
        iconView.isHidden = true
        addSubview(iconView)

        dotView.wantsLayer = true
        dotView.layer?.cornerRadius = 3
        dotView.isHidden = true
        addSubview(dotView)

        for lbl in [titleLabel, factsLabel, detailLabel] {
            lbl.isEditable = false
            lbl.isSelectable = false
            lbl.drawsBackground = false
            lbl.isBordered = false
            lbl.lineBreakMode = .byTruncatingTail
            lbl.maximumNumberOfLines = 1
            addSubview(lbl)
        }
        factsLabel.alignment = .right
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func setSelected(_ selected: Bool) {
        highlightBox.layer?.backgroundColor = (selected ? TspPalette.selectedBg : .clear).cgColor
        selectionBar.isHidden = !selected
        if let iconName = currentIconName {
            iconView.contentTintColor = TspPalette.iconTint(forIcon: iconName, isSelected: selected)
            selectionBar.layer?.backgroundColor = (iconName == "skill" ? TspPalette.skill : TspPalette.accent).cgColor
        } else {
            selectionBar.layer?.backgroundColor = TspPalette.accent.cgColor
        }
    }

    func configure(item: TspValue, columns: [String], sans: Bool, isSelected: Bool, snug: Bool = false) {
        isSnug = snug
        currentIconName = item["icon"]?.stringValue
        setSelected(isSelected)

        if let iconName = currentIconName,
           let sym = TspPalette.symbolName(forIcon: iconName),
           let baseImg = NSImage(systemSymbolName: sym, accessibilityDescription: iconName) {
            let cfg = NSImage.SymbolConfiguration(pointSize: snug ? 12.5 : 13, weight: .regular)
            iconView.image = baseImg.withSymbolConfiguration(cfg) ?? baseImg
            iconView.contentTintColor = TspPalette.iconTint(forIcon: iconName, isSelected: isSelected)
            iconView.isHidden = false
            hasIcon = true
        } else {
            iconView.isHidden = true
            hasIcon = false
        }

        if let dotTone = item["dot"]?.stringValue, !dotTone.isEmpty {
            hasDot = true
            dotView.isHidden = false
            dotView.layer?.backgroundColor = TspPalette.color(forTone: dotTone).cgColor
        } else {
            hasDot = false
            dotView.isHidden = true
        }

        let isMono = item["mono"]?.boolValue == true
        let baseFontSize: CGFloat = snug ? 13 : 13.5
        let baseFont = isMono
            ? TspPalette.monoFont(size: snug ? 12.5 : 13)
            : TspPalette.bodyFont(sans: sans, size: baseFontSize)

        let titleAttr: NSMutableAttributedString
        if let spans = item["label"]?.arrayValue {
            titleAttr = NSMutableAttributedString(attributedString: TspTextFormatter.attributedString(forSpans: spans, sans: sans, baseSize: baseFontSize))
        } else {
            let text = item["label"]?.stringValue ?? item.stringValue ?? ""
            titleAttr = NSMutableAttributedString(attributedString: TspTextFormatter.attributedStringReplacingAttachmentGlyphs(
                text,
                attributes: [
                    .font: baseFont,
                    .foregroundColor: TspPalette.fg,
                ],
                font: baseFont
            ))
        }
        for badge in item["badges"]?.arrayValue ?? [] {
            if let bText = badge["text"]?.stringValue, !bText.isEmpty {
                titleAttr.append(NSAttributedString(string: "  \(bText)", attributes: [
                    .font: TspPalette.bodyFont(sans: sans, size: 11),
                    .foregroundColor: TspPalette.muted,
                ]))
            }
        }
        let detailText = item["detail"]?.stringValue ?? item["desc"]?.stringValue ?? ""
        if snug && !detailText.isEmpty {
            titleAttr.append(NSAttributedString(string: "  \(detailText)", attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 12),
                .foregroundColor: TspPalette.dim,
            ]))
            hasDetail = false
            detailLabel.isHidden = true
        } else if !detailText.isEmpty {
            hasDetail = true
            detailLabel.isHidden = false
            detailLabel.font = TspPalette.bodyFont(sans: sans, size: 12)
            detailLabel.textColor = TspPalette.muted
            detailLabel.stringValue = detailText
        } else {
            hasDetail = false
            detailLabel.isHidden = true
        }
        titleLabel.attributedStringValue = titleAttr

        if let factsObj = item["facts"]?.objectValue {
            let keys = columns.isEmpty ? Array(factsObj.keys.sorted()) : columns
            let pieces = keys.compactMap { factsObj[$0]?.stringValue }.filter { !$0.isEmpty }
            if !pieces.isEmpty {
                hasFacts = true
                factsLabel.isHidden = false
                factsLabel.font = TspPalette.bodyFont(sans: sans, size: 11.5)
                factsLabel.textColor = TspPalette.dim
                factsLabel.stringValue = pieces.joined(separator: "  ·  ")
            } else {
                hasFacts = false
                factsLabel.isHidden = true
            }
        } else {
            hasFacts = false
            factsLabel.isHidden = true
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        let insetX: CGFloat = isSnug ? TspOptionMenuStyle.rowInsetX : 8
        highlightBox.frame = NSRect(x: insetX, y: 1, width: max(0, w - insetX * 2), height: max(0, h - 2))
        selectionBar.frame = NSRect(x: insetX, y: 6, width: TspOptionMenuStyle.selectionBarWidth, height: max(0, h - 12))

        var leftX: CGFloat = insetX + 8
        let rightLimit: CGFloat = max(leftX, w - insetX - 8)
        let topY: CGFloat = hasDetail ? 6 : floor((h - 18) / 2)

        if hasIcon {
            iconView.frame = NSRect(x: leftX, y: topY + 1, width: TspOptionMenuStyle.iconSize, height: TspOptionMenuStyle.iconSize)
            leftX += TspOptionMenuStyle.iconSlotWidth
        }
        if hasDot {
            dotView.frame = NSRect(x: leftX, y: topY + 6, width: 6, height: 6)
            leftX += 11
        }

        var factsWidth: CGFloat = 0
        if hasFacts {
            let needed = ceil(factsLabel.attributedStringValue.size().width) + 4
            factsWidth = min(needed, max(0, (rightLimit - leftX) * 0.45))
            factsLabel.frame = NSRect(x: rightLimit - factsWidth, y: topY + 1, width: factsWidth, height: 17)
        }

        let titleRight = hasFacts ? max(leftX, rightLimit - factsWidth - 10) : rightLimit
        titleLabel.frame = NSRect(x: leftX, y: topY, width: max(0, titleRight - leftX), height: 19)

        if hasDetail {
            detailLabel.frame = NSRect(x: insetX + 10, y: 26, width: max(0, rightLimit - (insetX + 10)), height: 16)
        }
    }
}

// MARK: - Virtualized Scrollable List (`/` skills & slash-command `omp.autocomplete` dropdown)

@MainActor
final class TspListView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    struct RowEntry: Equatable {
        var itemId: TspValue
        var nodeId: String?
        var icon: String?
        var tone: String?
        var label: TspValue?
        var detail: TspValue?
        var value: TspValue?
        var itemSelected: Bool
    }

    var onFocusAfterClick: (() -> Void)?
    var onSelect: ((TspValue) -> Void)?
    var onActivate: ((TspValue) -> Void)?

    private(set) var rows: [RowEntry] = []
    private var rowByKey: [TspValue: Int] = [:]
    private var selectedVal: TspValue?
    private var maxLines: Int = 10
    private var sans: Bool = true
    private var lastRowsSignature: [RowEntry] = []
    private var lastSans: Bool?

    let tableScroll = NSScrollView()
    let tableView = NSTableView()
    private let emptyLabel = NSTextField(labelWithString: "")
    private var preferredHeightConstraint: NSLayoutConstraint?

    private static let rowCellId = NSUserInterfaceItemIdentifier("TspListRowCell")
    private static let rowHeight: CGFloat = 30

    override var isFlipped: Bool { true }

    override var intrinsicContentSize: NSSize {
        let h: CGFloat
        if rows.isEmpty {
            h = 36
        } else {
            h = CGFloat(min(rows.count, maxLines)) * Self.rowHeight + 4
        }
        return NSSize(width: NSView.noIntrinsicMetric, height: h)
    }

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setupViews()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    private func setupViews() {
        TspOptionMenuStyle.configureTableView(tableView, dataSource: self, delegate: self, target: self)
        tableView.action = #selector(handleSingleClick)
        tableView.doubleAction = #selector(handleDoubleClick)

        tableScroll.translatesAutoresizingMaskIntoConstraints = false
        tableScroll.drawsBackground = false
        tableScroll.hasVerticalScroller = true
        tableScroll.hasHorizontalScroller = false
        tableScroll.autohidesScrollers = true
        tableScroll.scrollerStyle = .overlay
        tableScroll.borderType = .noBorder
        tableScroll.contentInsets = NSEdgeInsets(top: 2, left: 0, bottom: 2, right: 0)
        tableScroll.automaticallyAdjustsContentInsets = false
        tableScroll.documentView = tableView

        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        emptyLabel.isEditable = false
        emptyLabel.isSelectable = false
        emptyLabel.drawsBackground = false
        emptyLabel.isBordered = false
        emptyLabel.isHidden = true

        addSubview(tableScroll)
        addSubview(emptyLabel)
        let prefH = heightAnchor.constraint(equalToConstant: 36)
        prefH.priority = .defaultHigh
        preferredHeightConstraint = prefH
        NSLayoutConstraint.activate([
            prefH,
            tableScroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            tableScroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            tableScroll.topAnchor.constraint(equalTo: topAnchor),
            tableScroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            emptyLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            emptyLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12),
            emptyLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    override func layout() {
        super.layout()
        let targetColW = max(1, tableScroll.contentView.bounds.width)
        if let col = tableView.tableColumns.first, abs(col.width - targetColW) > 0.5 {
            col.width = targetColW
        }
    }

    func update(node: TspNode, doc: TspDocument, sans: Bool) {
        self.sans = sans
        let newMaxLines = max(1, min(16, node.props["max"]?["lines"]?.intValue ?? 10))
        let maxChanged = (newMaxLines != maxLines)
        maxLines = newMaxLines

        var newRows: [RowEntry] = []
        var newMap: [TspValue: Int] = [:]
        if !node.children.isEmpty {
            newRows.reserveCapacity(node.children.count)
            for cid in node.children {
                guard let child = doc.node(cid), !child.isHidden else { continue }
                let itemVal = child.props["value"] ?? .string(child.id)
                let idx = newRows.count
                newMap[.string(child.id)] = idx
                newMap[itemVal] = idx
                newRows.append(RowEntry(
                    itemId: itemVal,
                    nodeId: child.id,
                    icon: child.props["icon"]?.stringValue,
                    tone: child.props["tone"]?.stringValue,
                    label: child.props["label"] ?? child.props["text"],
                    detail: child.props["detail"] ?? child.props["desc"],
                    value: child.props["value"]?.arrayValue != nil ? child.props["value"] : nil,
                    itemSelected: child.props["selected"]?.boolValue == true || child.props["active"]?.boolValue == true
                ))
            }
        } else if let items = node.props["items"]?.arrayValue {
            newRows.reserveCapacity(items.count)
            for (i, item) in items.enumerated() {
                let itemVal = item["id"] ?? item["value"] ?? .number(Double(i))
                newMap[itemVal] = newRows.count
                newRows.append(RowEntry(
                    itemId: itemVal,
                    nodeId: item["id"]?.stringValue,
                    icon: item["icon"]?.stringValue,
                    tone: item["tone"]?.stringValue,
                    label: item["label"] ?? item,
                    detail: item["detail"] ?? item["desc"],
                    value: item["value"]?.arrayValue != nil ? item["value"] : nil,
                    itemSelected: item["selected"]?.boolValue == true
                ))
            }
        }

        let newSelected = node.props["selected"]
        let oldSelected = selectedVal
        let dataChanged = (newRows != lastRowsSignature) || (lastSans != sans) || maxChanged
        lastSans = sans
        selectedVal = newSelected

        if dataChanged {
            lastRowsSignature = newRows
            rows = newRows
            rowByKey = newMap
            let emptyText = node.props["empty"]?.stringValue ?? "No items"
            emptyLabel.isHidden = !rows.isEmpty
            tableScroll.isHidden = rows.isEmpty
            if rows.isEmpty {
                emptyLabel.font = TspPalette.bodyFont(sans: sans, size: 12.5)
                emptyLabel.textColor = TspPalette.dim
                emptyLabel.stringValue = emptyText
            }
            tableView.reloadData()
            if let newSelected, let selRow = rowByKey[newSelected] {
                tableView.scrollRowToVisible(selRow)
            } else if !rows.isEmpty {
                tableView.scrollRowToVisible(0)
            }
            let targetH: CGFloat = rows.isEmpty ? 36 : (CGFloat(min(rows.count, maxLines)) * Self.rowHeight + 4)
            preferredHeightConstraint?.constant = targetH
            invalidateIntrinsicContentSize()
        } else if oldSelected != newSelected {
            var rowsToReload = IndexSet()
            if let oldSelected, let oldRow = rowByKey[oldSelected] {
                rowsToReload.insert(oldRow)
            }
            if let newSelected, let newRow = rowByKey[newSelected] {
                rowsToReload.insert(newRow)
                tableView.scrollRowToVisible(newRow)
            }
            if !rowsToReload.isEmpty {
                tableView.reloadData(forRowIndexes: rowsToReload, columnIndexes: IndexSet(integer: 0))
            }
        }

    }

    private func isRowSelected(_ entry: RowEntry) -> Bool {
        if entry.itemSelected { return true }
        guard let selectedVal else { return false }
        if let nid = entry.nodeId, selectedVal == .string(nid) { return true }
        return selectedVal == entry.itemId
    }

    func numberOfRows(in tableView: NSTableView) -> Int {
        rows.count
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        Self.rowHeight
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row) else { return nil }
        let cell = (tableView.makeView(withIdentifier: Self.rowCellId, owner: self) as? TspListRowCell)
            ?? TspListRowCell(identifier: Self.rowCellId)
        let entry = rows[row]
        cell.configure(entry: entry, sans: sans, isSelected: isRowSelected(entry))
        return cell
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        false
    }

    @objc private func handleSingleClick() {
        onFocusAfterClick?()
        let row = tableView.clickedRow
        guard rows.indices.contains(row) else { return }
        let entry = rows[row]
        let payload = entry.nodeId.map(TspValue.string) ?? entry.itemId
        onActivate?(payload)
    }

    @objc private func handleDoubleClick() {
        onFocusAfterClick?()
        let row = tableView.clickedRow
        guard rows.indices.contains(row) else { return }
        let entry = rows[row]
        let payload = entry.nodeId.map(TspValue.string) ?? entry.itemId
        onActivate?(payload)
    }
}

@MainActor
private final class TspListRowCell: NSView {
    private let highlightBox = NSView()
    private let selectionBar = NSView()
    private let iconView = NSImageView()
    private let labelField = NSTextField(labelWithString: "")
    private let detailField = NSTextField(labelWithString: "")
    private let valueField = NSTextField(labelWithString: "")
    private var hasIcon = false
    private var hasDetail = false
    private var hasValue = false
    private var currentIconName: String?
    private var currentTone: String?

    override var isFlipped: Bool { true }

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier

        highlightBox.wantsLayer = true
        highlightBox.layer?.cornerRadius = 6
        addSubview(highlightBox)

        selectionBar.wantsLayer = true
        selectionBar.layer?.cornerRadius = 1
        selectionBar.layer?.backgroundColor = TspPalette.skill.cgColor
        selectionBar.isHidden = true
        addSubview(selectionBar)

        iconView.imageScaling = .scaleProportionallyDown
        iconView.imageAlignment = .alignCenter
        iconView.isHidden = true
        addSubview(iconView)

        for lbl in [labelField, detailField, valueField] {
            lbl.isEditable = false
            lbl.isSelectable = false
            lbl.drawsBackground = false
            lbl.isBordered = false
            lbl.lineBreakMode = .byTruncatingTail
            lbl.maximumNumberOfLines = 1
            addSubview(lbl)
        }
        valueField.alignment = .right
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func setSelected(_ selected: Bool) {
        highlightBox.layer?.backgroundColor = (selected ? TspPalette.selectedBg : .clear).cgColor
        selectionBar.isHidden = !selected
        if let iconName = currentIconName {
            iconView.contentTintColor = TspPalette.iconTint(forIcon: iconName, tone: currentTone, isSelected: selected)
            selectionBar.layer?.backgroundColor = (iconName == "skill" ? TspPalette.skill : TspPalette.accent).cgColor
        } else {
            selectionBar.layer?.backgroundColor = TspPalette.accent.cgColor
        }
    }

    func configure(entry: TspListView.RowEntry, sans: Bool, isSelected: Bool) {
        currentIconName = entry.icon
        currentTone = entry.tone
        setSelected(isSelected)

        if let iconName = entry.icon,
           let sym = TspPalette.symbolName(forIcon: iconName),
           let baseImg = NSImage(systemSymbolName: sym, accessibilityDescription: iconName) {
            let cfg = NSImage.SymbolConfiguration(pointSize: 12.5, weight: iconName == "skill" ? .medium : .regular)
            iconView.image = baseImg.withSymbolConfiguration(cfg) ?? baseImg
            iconView.contentTintColor = TspPalette.iconTint(forIcon: iconName, tone: entry.tone, isSelected: isSelected)
            iconView.isHidden = false
            hasIcon = true
        } else {
            iconView.isHidden = true
            hasIcon = false
        }

        if let spans = entry.label?.arrayValue {
            labelField.attributedStringValue = TspTextFormatter.attributedString(forSpans: spans, sans: sans, baseSize: 13)
        } else {
            let text = entry.label?.stringValue ?? ""
            labelField.attributedStringValue = NSAttributedString(string: text, attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 13, weight: isSelected ? .medium : .regular),
                .foregroundColor: TspPalette.fg,
            ])
        }

        if let detailSpans = entry.detail?.arrayValue, !detailSpans.isEmpty {
            hasDetail = true
            detailField.isHidden = false
            detailField.attributedStringValue = TspTextFormatter.attributedString(forSpans: detailSpans, sans: sans, baseSize: 12, baseColor: TspPalette.muted)
        } else if let detailStr = entry.detail?.stringValue, !detailStr.isEmpty {
            hasDetail = true
            detailField.isHidden = false
            detailField.attributedStringValue = NSAttributedString(string: detailStr, attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 12),
                .foregroundColor: TspPalette.muted,
            ])
        } else {
            hasDetail = false
            detailField.isHidden = true
        }

        if let valSpans = entry.value?.arrayValue, !valSpans.isEmpty {
            hasValue = true
            valueField.isHidden = false
            valueField.attributedStringValue = TspTextFormatter.attributedString(forSpans: valSpans, sans: sans, baseSize: 11.5, baseColor: TspPalette.dim)
        } else {
            hasValue = false
            valueField.isHidden = true
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        let insetX = TspOptionMenuStyle.rowInsetX
        highlightBox.frame = NSRect(x: insetX, y: 1, width: max(0, w - insetX * 2), height: max(0, h - 2))
        selectionBar.frame = NSRect(x: insetX, y: 6, width: TspOptionMenuStyle.selectionBarWidth, height: max(0, h - 12))

        var leftX: CGFloat = TspOptionMenuStyle.contentLeftPadding
        let rightLimit: CGFloat = max(leftX, w - TspOptionMenuStyle.contentRightPadding)
        let textY: CGFloat = floor((h - 18) / 2)

        if hasIcon {
            iconView.frame = NSRect(
                x: leftX,
                y: floor((h - TspOptionMenuStyle.iconSize) / 2),
                width: TspOptionMenuStyle.iconSize,
                height: TspOptionMenuStyle.iconSize
            )
            leftX += TspOptionMenuStyle.iconSlotWidth
        }

        var valueWidth: CGFloat = 0
        if hasValue {
            let needed = ceil(valueField.attributedStringValue.size().width) + 4
            valueWidth = min(needed, max(0, (rightLimit - leftX) * 0.30))
            valueField.frame = NSRect(x: rightLimit - valueWidth, y: textY + 1, width: valueWidth, height: 17)
        }

        let contentRight = hasValue ? max(leftX, rightLimit - valueWidth - 10) : rightLimit
        if hasDetail {
            let labelNeeded = ceil(labelField.attributedStringValue.size().width) + 4
            let maxLabelW = max(80, (contentRight - leftX) * 0.55)
            let labelW = min(labelNeeded, maxLabelW)
            labelField.frame = NSRect(x: leftX, y: textY, width: labelW, height: 19)
            let detailX = leftX + labelW + 8
            detailField.frame = NSRect(x: detailX, y: textY + 1, width: max(0, contentRight - detailX), height: 17)
        } else {
            labelField.frame = NSRect(x: leftX, y: textY, width: max(0, contentRight - leftX), height: 19)
        }
    }
}

// MARK: - Unified Option Selection Styling & Effort Popover

@MainActor
enum TspOptionMenuStyle {
    static let cornerRadius: CGFloat = 10
    static let containerPad: CGFloat = 4
    static let rowHeight: CGFloat = 30
    static let rowInsetX: CGFloat = 4
    static let highlightCornerRadius: CGFloat = 6
    static let selectionBarWidth: CGFloat = 2
    static let contentLeftPadding: CGFloat = rowInsetX + 8
    static let contentRightPadding: CGFloat = rowInsetX + 8
    static let iconSize: CGFloat = 14
    static let iconSlotWidth: CGFloat = iconSize + 7

    static func configureTableView(
        _ tableView: NSTableView,
        dataSource: NSTableViewDataSource,
        delegate: NSTableViewDelegate,
        target: AnyObject
    ) {
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("main"))
        col.resizingMask = .autoresizingMask
        tableView.addTableColumn(col)
        tableView.style = .plain
        tableView.headerView = nil
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .none
        tableView.intercellSpacing = .zero
        tableView.usesAutomaticRowHeights = false
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        tableView.focusRingType = .none
        tableView.allowsEmptySelection = true
        tableView.allowsMultipleSelection = false
        tableView.refusesFirstResponder = true
        tableView.dataSource = dataSource
        tableView.delegate = delegate
        tableView.target = target
    }

    static func applyContainerChrome(to view: NSView) {
        view.wantsLayer = true
        view.layer?.backgroundColor = TspPalette.overlayBg.cgColor
        view.layer?.cornerRadius = cornerRadius
        view.layer?.borderWidth = 1
        view.layer?.borderColor = TspPalette.border.cgColor
    }
}

@MainActor
final class TspOptionMenuPopover: NSView, NSTableViewDataSource, NSTableViewDelegate {
    struct Option: Equatable {
        let id: String
        let label: String
        let detail: String?
        let isCurrent: Bool
    }

    var onSelect: ((String) -> Void)?
    let options: [Option]
    let tableView = NSTableView()
    private let tableScroll = NSScrollView()
    private let sans: Bool
    private(set) var highlightedIndex: Int
    private var hoverTrackingArea: NSTrackingArea?

    private static let rowCellId = NSUserInterfaceItemIdentifier("TspOptionMenuRowCell")

    override var isFlipped: Bool { true }

    override var intrinsicContentSize: NSSize {
        let h = CGFloat(max(1, options.count)) * TspOptionMenuStyle.rowHeight + TspOptionMenuStyle.containerPad * 2 + 2
        return NSSize(width: NSView.noIntrinsicMetric, height: h)
    }

    init(options: [Option], sans: Bool) {
        self.options = options
        self.sans = sans
        self.highlightedIndex = options.firstIndex(where: \.isCurrent) ?? 0
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        TspOptionMenuStyle.applyContainerChrome(to: self)
        layer?.masksToBounds = true
        setupViews()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    private func setupViews() {
        TspOptionMenuStyle.configureTableView(tableView, dataSource: self, delegate: self, target: self)
        tableView.action = #selector(handleClick)

        tableScroll.translatesAutoresizingMaskIntoConstraints = false
        tableScroll.drawsBackground = false
        tableScroll.hasVerticalScroller = false
        tableScroll.hasHorizontalScroller = false
        tableScroll.borderType = .noBorder
        tableScroll.documentView = tableView

        addSubview(tableScroll)
        let pad = TspOptionMenuStyle.containerPad
        NSLayoutConstraint.activate([
            tableScroll.leadingAnchor.constraint(equalTo: leadingAnchor, constant: pad),
            tableScroll.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -pad),
            tableScroll.topAnchor.constraint(equalTo: topAnchor, constant: pad),
            tableScroll.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -pad),
        ])
        tableView.reloadData()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea { removeTrackingArea(hoverTrackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        let pt = tableView.convert(event.locationInWindow, from: nil)
        let row = tableView.row(at: pt)
        if options.indices.contains(row), row != highlightedIndex {
            setHighlightedIndex(row)
        }
    }

    override func layout() {
        super.layout()
        let targetW = max(1, tableScroll.contentView.bounds.width)
        if let col = tableView.tableColumns.first, abs(col.width - targetW) > 0.5 {
            col.width = targetW
        }
    }

    func moveSelection(delta: Int) {
        guard !options.isEmpty else { return }
        let next = (highlightedIndex + delta + options.count) % options.count
        setHighlightedIndex(next)
    }

    func confirmSelection() {
        guard options.indices.contains(highlightedIndex) else { return }
        onSelect?(options[highlightedIndex].id)
    }

    private func setHighlightedIndex(_ idx: Int) {
        let old = highlightedIndex
        highlightedIndex = idx
        var rows = IndexSet()
        if options.indices.contains(old) { rows.insert(old) }
        if options.indices.contains(idx) { rows.insert(idx) }
        tableView.reloadData(forRowIndexes: rows, columnIndexes: IndexSet(integer: 0))
    }

    func numberOfRows(in tableView: NSTableView) -> Int {
        options.count
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        TspOptionMenuStyle.rowHeight
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard options.indices.contains(row) else { return nil }
        let cell = (tableView.makeView(withIdentifier: Self.rowCellId, owner: self) as? TspOptionMenuRowCell)
            ?? TspOptionMenuRowCell(identifier: Self.rowCellId)
        cell.configure(option: options[row], sans: sans, isHighlighted: row == highlightedIndex)
        return cell
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        false
    }

    @objc private func handleClick() {
        let row = tableView.clickedRow
        guard options.indices.contains(row) else { return }
        onSelect?(options[row].id)
    }
}

@MainActor
private final class TspOptionMenuRowCell: NSView {
    private let highlightBox = NSView()
    private let selectionBar = NSView()
    private let labelField = NSTextField(labelWithString: "")
    private let currentDot = NSView()
    private var isCurrent = false

    override var isFlipped: Bool { true }

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier

        highlightBox.wantsLayer = true
        highlightBox.layer?.cornerRadius = TspOptionMenuStyle.highlightCornerRadius
        addSubview(highlightBox)

        selectionBar.wantsLayer = true
        selectionBar.layer?.cornerRadius = 1
        selectionBar.layer?.backgroundColor = TspPalette.accent.cgColor
        selectionBar.isHidden = true
        addSubview(selectionBar)

        labelField.isEditable = false
        labelField.isSelectable = false
        labelField.drawsBackground = false
        labelField.isBordered = false
        labelField.lineBreakMode = .byTruncatingTail
        labelField.maximumNumberOfLines = 1
        addSubview(labelField)

        currentDot.wantsLayer = true
        currentDot.layer?.cornerRadius = 3
        currentDot.layer?.backgroundColor = TspPalette.accent.cgColor
        currentDot.isHidden = true
        addSubview(currentDot)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func configure(option: TspOptionMenuPopover.Option, sans: Bool, isHighlighted: Bool) {
        isCurrent = option.isCurrent
        highlightBox.layer?.backgroundColor = (isHighlighted ? TspPalette.selectedBg : .clear).cgColor
        selectionBar.isHidden = !isHighlighted
        currentDot.isHidden = !option.isCurrent
        labelField.font = TspPalette.bodyFont(sans: sans, size: 13, weight: (isHighlighted || option.isCurrent) ? .medium : .regular)
        labelField.textColor = (isHighlighted || option.isCurrent) ? TspPalette.fg : TspPalette.muted
        labelField.stringValue = option.label
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        let insetX = TspOptionMenuStyle.rowInsetX
        highlightBox.frame = NSRect(x: insetX, y: 1, width: max(0, w - insetX * 2), height: max(0, h - 2))
        selectionBar.frame = NSRect(x: insetX, y: 6, width: TspOptionMenuStyle.selectionBarWidth, height: max(0, h - 12))
        let leftX = TspOptionMenuStyle.contentLeftPadding
        let rightLimit = max(leftX, w - TspOptionMenuStyle.contentRightPadding)
        let dotSpace: CGFloat = isCurrent ? 14 : 0
        labelField.frame = NSRect(x: leftX, y: floor((h - 18) / 2), width: max(0, rightLimit - leftX - dotSpace), height: 19)
        if isCurrent {
            currentDot.frame = NSRect(x: rightLimit - 6, y: floor((h - 6) / 2), width: 6, height: 6)
        }
    }
}
