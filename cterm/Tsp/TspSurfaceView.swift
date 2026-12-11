import AppKit

// MARK: - Theme & Semantic Token Palette

private enum TspPalette {
    static let canvasBg = NSColor(srgbRed: 0.035, green: 0.043, blue: 0.055, alpha: 1)
    static let cardBg = NSColor(srgbRed: 0.065, green: 0.078, blue: 0.098, alpha: 1)
    static let userCardBg = NSColor(srgbRed: 0.075, green: 0.095, blue: 0.125, alpha: 1)
    static let codeBg = NSColor(srgbRed: 0.05, green: 0.06, blue: 0.08, alpha: 1)
    static let editorBg = NSColor(srgbRed: 0.075, green: 0.088, blue: 0.11, alpha: 1)
    static let overlayBg = NSColor(srgbRed: 0.08, green: 0.095, blue: 0.12, alpha: 1)
    static let selectedBg = NSColor(srgbRed: 0.0, green: 0.35, blue: 0.50, alpha: 0.45)
    static let errorBg = NSColor(srgbRed: 0.15, green: 0.06, blue: 0.07, alpha: 1)
    static let pillBg = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.07)

    static let border = NSColor(srgbRed: 0.165, green: 0.19, blue: 0.22, alpha: 1)
    static let borderMuted = NSColor(srgbRed: 0.12, green: 0.145, blue: 0.175, alpha: 1)
    static let borderAccent = NSColor(srgbRed: 0.0, green: 0.706, blue: 1.0, alpha: 0.65)

    static let fg = NSColor(srgbRed: 0.90, green: 0.925, blue: 0.955, alpha: 1)
    static let muted = NSColor(srgbRed: 0.61, green: 0.64, blue: 0.69, alpha: 1)
    static let dim = NSColor(srgbRed: 0.42, green: 0.45, blue: 0.50, alpha: 1)
    static let accent = NSColor(srgbRed: 0.0, green: 0.706, blue: 1.0, alpha: 1)
    static let success = NSColor(srgbRed: 0.0, green: 0.95, blue: 0.55, alpha: 1)
    static let warning = NSColor(srgbRed: 1.0, green: 0.70, blue: 0.28, alpha: 1)
    static let error = NSColor(srgbRed: 1.0, green: 0.28, blue: 0.34, alpha: 1)
    static let info = NSColor(srgbRed: 0.35, green: 0.68, blue: 1.0, alpha: 1)
    static let pending = NSColor(srgbRed: 0.85, green: 0.65, blue: 0.20, alpha: 1)
    static let path = NSColor(srgbRed: 0.56, green: 0.78, blue: 0.98, alpha: 1)
    static let number = NSColor(srgbRed: 0.82, green: 0.66, blue: 1.0, alpha: 1)

    static func color(forTone tone: String?) -> NSColor {
        switch tone {
        case "accent": return accent
        case "info": return info
        case "success": return success
        case "warning": return warning
        case "error": return error
        case "pending": return pending
        case "muted": return muted
        case "user": return accent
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
        case "error": return error.withAlphaComponent(0.5)
        case "warning": return warning.withAlphaComponent(0.5)
        case "success": return success.withAlphaComponent(0.45)
        default: return border
        }
    }

    /// Map semantic & `omp` theme tokens (§8.3) to foreground color + font traits.
    static func tokenColor(_ token: String) -> NSColor? {
        switch token {
        case "accent", "statusLineModel", "mdListBullet", "syntaxFunction",
             "customMessageLabel", "thinkingMedium", "btwMode", "borderAccent":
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
            return accent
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

    static func bodyFont(sans: Bool, size: CGFloat = 13, weight: NSFont.Weight = .regular) -> NSFont {
        if sans {
            return NSFont.systemFont(ofSize: size, weight: weight)
        }
        return NSFont.monospacedSystemFont(ofSize: size - 0.5, weight: weight)
    }

    static func monoFont(size: CGFloat = 12, weight: NSFont.Weight = .regular) -> NSFont {
        NSFont.monospacedSystemFont(ofSize: size, weight: weight)
    }
}

// MARK: - Rich Text, Markdown & ANSI SGR Formatting

private enum TspTextFormatter {
    static func attributedString(
        forSpans spans: [TspValue],
        sans: Bool,
        baseSize: CGFloat = 13,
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
            var isBold = false
            var isItalic = false
            var isMono = false
            var isCode = false
            var isIcon = false
            var bg: NSColor?

            for tok in tokens {
                if tok.hasSuffix("Bg") { continue } // fill tokens are background hints (§8.3)
                if let c = TspPalette.tokenColor(tok) { fg = c }
                switch tok {
                case "strong", "title", "mdHeading", "toolTitle": isBold = true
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

            let weight: NSFont.Weight = isBold ? .semibold : .regular
            var font = isMono
                ? TspPalette.monoFont(size: max(11, baseSize - 0.5), weight: weight)
                : TspPalette.bodyFont(sans: sans, size: baseSize, weight: weight)
            if isItalic {
                font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
            }

            var attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: fg,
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
            out.append(NSAttributedString(string: rendered, attributes: attrs))
        }
        return out
    }

    static func attributedString(forMarkdown markdown: String, sans: Bool, baseSize: CGFloat = 13) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let lines = markdown.split(separator: "\n", omittingEmptySubsequences: false)
        var inCodeFence = false

        for (index, rawLine) in lines.enumerated() {
            let line = String(rawLine)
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
                out.append(NSAttributedString(string: "────────────────────────────────" + suffix, attributes: [
                    .font: TspPalette.monoFont(size: baseSize - 2),
                    .foregroundColor: TspPalette.border,
                ]))
                continue
            }

            if trimmed.hasPrefix("### ") {
                out.append(inlineMarkdown(String(trimmed.dropFirst(4)) + suffix, sans: sans, size: baseSize + 0.5, weight: .semibold, color: TspPalette.accent))
                continue
            }
            if trimmed.hasPrefix("## ") {
                out.append(inlineMarkdown(String(trimmed.dropFirst(3)) + suffix, sans: sans, size: baseSize + 1.5, weight: .bold, color: TspPalette.accent))
                continue
            }
            if trimmed.hasPrefix("# ") {
                out.append(inlineMarkdown(String(trimmed.dropFirst(2)) + suffix, sans: sans, size: baseSize + 3, weight: .bold, color: TspPalette.accent))
                continue
            }

            if trimmed.hasPrefix("> ") {
                let pStyle = NSMutableParagraphStyle()
                pStyle.headIndent = 12
                pStyle.firstLineHeadIndent = 12
                let q = NSMutableAttributedString(attributedString: inlineMarkdown(String(trimmed.dropFirst(2)) + suffix, sans: sans, size: baseSize, weight: .regular, color: TspPalette.muted))
                q.addAttribute(.paragraphStyle, value: pStyle, range: NSRange(location: 0, length: q.length))
                out.append(q)
                continue
            }

            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                let leadingSpaces = line.prefix { $0 == " " }.count
                let indent = CGFloat(min(leadingSpaces / 2, 4) * 12)
                let pStyle = NSMutableParagraphStyle()
                pStyle.firstLineHeadIndent = indent
                pStyle.headIndent = indent + 14
                let bullet = NSMutableAttributedString(string: "• ", attributes: [
                    .font: TspPalette.bodyFont(sans: sans, size: baseSize, weight: .bold),
                    .foregroundColor: TspPalette.accent,
                    .paragraphStyle: pStyle,
                ])
                let content = NSMutableAttributedString(attributedString: inlineMarkdown(String(trimmed.dropFirst(2)) + suffix, sans: sans, size: baseSize, weight: .regular, color: TspPalette.fg))
                content.addAttribute(.paragraphStyle, value: pStyle, range: NSRange(location: 0, length: content.length))
                bullet.append(content)
                out.append(bullet)
                continue
            }

            out.append(inlineMarkdown(line + suffix, sans: sans, size: baseSize, weight: .regular, color: TspPalette.fg))
        }
        return out
    }

    private static func inlineMarkdown(
        _ text: String,
        sans: Bool,
        size: CGFloat,
        weight: NSFont.Weight,
        color: NSColor
    ) -> NSAttributedString {
        let baseFont = TspPalette.bodyFont(sans: sans, size: size, weight: weight)
        let boldFont = TspPalette.bodyFont(sans: sans, size: size, weight: .bold)
        let italicFont = NSFontManager.shared.convert(baseFont, toHaveTrait: .italicFontMask)
        let codeFont = TspPalette.monoFont(size: max(11, size - 0.5))

        let out = NSMutableAttributedString()
        var i = text.startIndex
        let end = text.endIndex

        func appendPlain(_ s: Substring) {
            guard !s.isEmpty else { return }
            out.append(NSAttributedString(string: String(s), attributes: [
                .font: baseFont,
                .foregroundColor: color,
            ]))
        }

        var plainStart = i
        while i < end {
            let ch = text[i]
            if ch == "`" {
                let next = text.index(after: i)
                if let close = text[next..<end].firstIndex(of: "`") {
                    appendPlain(text[plainStart..<i])
                    out.append(NSAttributedString(string: String(text[next..<close]), attributes: [
                        .font: codeFont,
                        .foregroundColor: TspPalette.success,
                        .backgroundColor: TspPalette.pillBg,
                    ]))
                    i = text.index(after: close)
                    plainStart = i
                    continue
                }
            } else if ch == "*", text.index(after: i) < end, text[text.index(after: i)] == "*" {
                let contentStart = text.index(i, offsetBy: 2)
                if let closeRange = text[contentStart..<end].range(of: "**") {
                    appendPlain(text[plainStart..<i])
                    out.append(NSAttributedString(string: String(text[contentStart..<closeRange.lowerBound]), attributes: [
                        .font: boldFont,
                        .foregroundColor: color,
                    ]))
                    i = closeRange.upperBound
                    plainStart = i
                    continue
                }
            } else if ch == "*" || ch == "_" {
                let next = text.index(after: i)
                if next < end, text[next] != " ",
                   let close = text[next..<end].firstIndex(of: ch),
                   close > next {
                    appendPlain(text[plainStart..<i])
                    out.append(NSAttributedString(string: String(text[next..<close]), attributes: [
                        .font: italicFont,
                        .foregroundColor: color,
                    ]))
                    i = text.index(after: close)
                    plainStart = i
                    continue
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
        let secs = clamped / 1000.0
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

private final class TspInteractiveBox: NSView {
    var onClick: ((NSEvent) -> Void)?
    var onDoubleClick: ((NSEvent) -> Void)?
    var contextMenuItems: [(id: String, label: String, isSeparator: Bool)] = []
    var onMenuAction: ((String) -> Void)?
    var onFocusTerminal: (() -> Void)?

    override var isFlipped: Bool { true }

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
    var onOutsideClick: (() -> Void)?

    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard hasInteractiveLayerContent else { return nil }
        return super.hitTest(point)
    }

    override func mouseDown(with event: NSEvent) {
        if hasInteractiveLayerContent {
            onOutsideClick?()
        }
    }
}

// MARK: - Main Pure-AppKit TSP Surface View

final class TspSurfaceView: NSView {
    private let session: TspSession
    private let mainScrollView = NSScrollView()
    private let mainContentView = FlippedView()
    private let mainStack = NSStackView()
    private let dockSeparator = NSView()
    private let dockContainer = FlippedView()
    private let layerHost = TspLayerHostView()

    /// Incremental cache of top-level `main` child views keyed by node ID (§5.1).
    private var mainItemCache: [String: (view: NSView, subtreeVersion: UInt64)] = [:]
    private var lastRenderedSurfaceId: String?
    private var lastDockSubtreeVersion: UInt64 = 0
    private var lastLayerSubtreeVersion: UInt64 = 0
    private var lastFocusedId: String?
    private var lastPreeditText: String = ""
    private var renderScheduled = false
    private var clockTimer: Timer?
    private var hasLiveClockNodes = false
    private var clockPhase: Int = 0
    private var caretVisible: Bool = true
    private weak var focusedEditorView: NSView?

    /// Preedit text forwarded from `GhosttySurfaceView` IME composition (§7.1).
    var preeditText: String = "" {
        didSet {
            if preeditText != oldValue {
                scheduleRender()
            }
        }
    }

    /// Callback to keep `GhosttySurfaceView` as first responder when the user clicks inside TSP UI.
    var onRequestTerminalFirstResponder: (() -> Void)?
    /// Current cell geometry provider for `resize` + `ack`.
    var geometryProvider: (() -> (cols: Int, cellW: Double, cellH: Double))?

    init(session: TspSession) {
        self.session = session
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = TspPalette.canvasBg.cgColor
        layer?.zPosition = 1.5
        isHidden = true

        setupHierarchy()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    isolated deinit {
        clockTimer?.invalidate()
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
        mainStack.edgeInsets = NSEdgeInsets(top: 10, left: 14, bottom: 12, right: 14)

        mainContentView.addSubview(mainStack)
        mainScrollView.documentView = mainContentView

        dockSeparator.translatesAutoresizingMaskIntoConstraints = false
        dockSeparator.wantsLayer = true
        dockSeparator.layer?.backgroundColor = TspPalette.borderMuted.cgColor

        dockContainer.translatesAutoresizingMaskIntoConstraints = false
        dockContainer.wantsLayer = true
        dockContainer.layer?.backgroundColor = TspPalette.canvasBg.cgColor

        layerHost.translatesAutoresizingMaskIntoConstraints = false
        layerHost.wantsLayer = true

        addSubview(mainScrollView)
        addSubview(dockSeparator)
        addSubview(dockContainer)
        addSubview(layerHost)

        let clipView = mainScrollView.contentView
        let dockMaxHeight = dockContainer.heightAnchor.constraint(lessThanOrEqualTo: heightAnchor, multiplier: 0.48)
        dockMaxHeight.priority = .defaultHigh

        NSLayoutConstraint.activate([
            mainScrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            mainScrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            mainScrollView.topAnchor.constraint(equalTo: topAnchor),
            mainScrollView.bottomAnchor.constraint(equalTo: dockSeparator.topAnchor),

            mainContentView.leadingAnchor.constraint(equalTo: clipView.leadingAnchor),
            mainContentView.trailingAnchor.constraint(equalTo: clipView.trailingAnchor),
            mainContentView.topAnchor.constraint(equalTo: clipView.topAnchor),
            mainContentView.widthAnchor.constraint(equalTo: clipView.widthAnchor),

            mainStack.leadingAnchor.constraint(equalTo: mainContentView.leadingAnchor),
            mainStack.trailingAnchor.constraint(equalTo: mainContentView.trailingAnchor),
            mainStack.topAnchor.constraint(equalTo: mainContentView.topAnchor),
            mainStack.bottomAnchor.constraint(equalTo: mainContentView.bottomAnchor),

            dockSeparator.leadingAnchor.constraint(equalTo: leadingAnchor),
            dockSeparator.trailingAnchor.constraint(equalTo: trailingAnchor),
            dockSeparator.heightAnchor.constraint(equalToConstant: 1),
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
    }

    override func mouseDown(with event: NSEvent) {
        onRequestTerminalFirstResponder?()
        super.mouseDown(with: event)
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

    /// Coalesce document mutations to at most one render + one `ack` per runloop tick (§6.1).
    func scheduleRender() {
        guard !renderScheduled else { return }
        renderScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.renderNow()
        }
    }

    func renderNow() {
        renderScheduled = false
        guard let surface = session.activeSurface else {
            isHidden = true
            stopClockTimer()
            focusedEditorView = nil
            return
        }

        isHidden = false
        let doc = surface.document
        let sans = surface.font == "sans"

        if lastRenderedSurfaceId != surface.id {
            lastRenderedSurfaceId = surface.id
            mainItemCache.removeAll()
            mainStack.arrangedSubviews.forEach {
                mainStack.removeArrangedSubview($0)
                $0.removeFromSuperview()
            }
            lastDockSubtreeVersion = 0
            lastLayerSubtreeVersion = 0
        }

        let wasNearBottom = isMainScrolledNearBottom()
        hasLiveClockNodes = false
        focusedEditorView = nil

        // 1. Reconcile `main` region incrementally by top-level child `subtreeVersion`.
        reconcileMain(surface: surface, doc: doc, sans: sans)

        // 2. Rebuild `dock` when dirty, focused node changed, preedit changed, or clock ticked.
        let dockVer = doc.dockNode?.subtreeVersion ?? 0
        let focusChanged = lastFocusedId != doc.focusedId || lastPreeditText != preeditText
        if dockVer != lastDockSubtreeVersion || focusChanged || hasLiveClockNodes || dockContainer.subviews.isEmpty {
            rebuildDock(surface: surface, doc: doc, sans: sans)
            lastDockSubtreeVersion = dockVer
        }

        // 3. Rebuild `layer` overlays when dirty.
        let layerVer = doc.layerNode?.subtreeVersion ?? 0
        if layerVer != lastLayerSubtreeVersion || focusChanged {
            rebuildLayer(surface: surface, doc: doc, sans: sans)
            lastLayerSubtreeVersion = layerVer
        }

        lastFocusedId = doc.focusedId
        lastPreeditText = preeditText

        layoutSubtreeIfNeeded()

        // 4. Honor `reveal`, `scroll`, or sticky-bottom scrolling.
        if let pendingScroll = doc.pendingScroll {
            doc.pendingScroll = nil
            applyScrollAmount(pendingScroll.amount)
        } else if let pendingReveal = doc.pendingReveal {
            doc.pendingReveal = nil
            if let targetView = mainItemCache[pendingReveal.id]?.view {
                targetView.scrollToVisible(targetView.bounds)
            }
        } else if wasNearBottom {
            scrollMainToBottom()
        }

        // 5. Manage live clock timer (spinners, elapsed ages, caret blink).
        updateClockTimer(needed: hasLiveClockNodes || doc.focusedId != nil)

        // 6. Emit resize + single coalesced frame `ack` (§6.1).
        if let geom = geometryProvider?() {
            session.didDrawFrame(cols: geom.cols, cellW: geom.cellW, cellH: geom.cellH)
        } else {
            session.didDrawFrame()
        }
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
            clockTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.isHidden else { return }
                    self.clockPhase &+= 1
                    if self.clockPhase % 2 == 0 { self.caretVisible.toggle() }
                    self.lastDockSubtreeVersion = 0 // refresh elapsed/spinner/caret
                    self.scheduleRender()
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

    private func reconcileMain(surface: TspSurface, doc: TspDocument, sans: Bool) {
        let desiredIds = (doc.mainNode?.children ?? []).filter { !(doc.node($0)?.isHidden ?? true) }
        let desiredSet = Set(desiredIds)

        // Evict removed items from cache.
        for existingId in Array(mainItemCache.keys) where !desiredSet.contains(existingId) {
            if let removed = mainItemCache.removeValue(forKey: existingId) {
                mainStack.removeArrangedSubview(removed.view)
                removed.view.removeFromSuperview()
            }
        }

        // Remove all arranged subviews to place in exact current order without rebuilding clean views.
        let currentArranged = mainStack.arrangedSubviews
        for v in currentArranged {
            mainStack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }

        let nowMs = ProcessInfo.processInfo.systemUptime * 1000
        for childId in desiredIds {
            guard let node = doc.node(childId) else { continue }
            let view: NSView
            // Re-render if dirty or if local fold/live clock requires fresh output.
            let containsClock = subtreeHasLiveClock(node, in: doc)
            if containsClock { hasLiveClockNodes = true }

            if let cached = mainItemCache[childId],
               cached.subtreeVersion == node.subtreeVersion,
               !containsClock,
               !subtreeHasFoldable(node, in: doc) {
                view = cached.view
            } else {
                view = buildView(for: node, in: doc, surface: surface, sans: sans, nowMs: nowMs)
                mainItemCache[childId] = (view: view, subtreeVersion: node.subtreeVersion)
            }
            mainStack.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: mainStack.widthAnchor, constant: -28).isActive = true
        }
    }

    private func rebuildDock(surface: TspSurface, doc: TspDocument, sans: Bool) {
        dockContainer.subviews.forEach { $0.removeFromSuperview() }
        guard let dock = doc.dockNode else {
            dockSeparator.isHidden = true
            return
        }
        let visibleChildren = dock.children.compactMap { doc.node($0) }.filter { !$0.isHidden }
        dockSeparator.isHidden = visibleChildren.isEmpty
        guard !visibleChildren.isEmpty else { return }

        let nowMs = ProcessInfo.processInfo.systemUptime * 1000
        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 14, bottom: 10, right: 14)

        for child in visibleChildren {
            if subtreeHasLiveClock(child, in: doc) { hasLiveClockNodes = true }
            let v = buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs)
            stack.addArrangedSubview(v)
            v.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -28).isActive = true
        }
        dockContainer.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: dockContainer.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: dockContainer.trailingAnchor),
            stack.topAnchor.constraint(equalTo: dockContainer.topAnchor),
            stack.bottomAnchor.constraint(equalTo: dockContainer.bottomAnchor),
        ])
    }

    private func rebuildLayer(surface: TspSurface, doc: TspDocument, sans: Bool) {
        layerHost.subviews.forEach { $0.removeFromSuperview() }
        layerHost.hasInteractiveLayerContent = false
        layerHost.layer?.backgroundColor = NSColor.clear.cgColor
        layerHost.onOutsideClick = nil

        guard let layer = doc.layerNode else { return }
        let visibleChildren = layer.children.compactMap { doc.node($0) }.filter { !$0.isHidden }
        guard !visibleChildren.isEmpty else { return }

        layerHost.hasInteractiveLayerContent = true
        let nowMs = ProcessInfo.processInfo.systemUptime * 1000
        let hasModal = visibleChildren.contains {
            $0.props["modal"]?.boolValue == true
                || ($0.role?.hasPrefix("omp.overlay.") ?? false)
        }
        if hasModal {
            layerHost.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.48).cgColor
        }

        // Wire outside-click action from topmost overlay if present.
        if let top = visibleChildren.last,
           let outsideAct = top.props["actions"]?["outside"]?.stringValue {
            layerHost.onOutsideClick = { [weak self] in
                self?.session.sendAction(surfaceId: surface.id, nodeId: top.id, rawAction: outsideAct)
            }
        }

        for child in visibleChildren {
            let v = buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs)
            v.translatesAutoresizingMaskIntoConstraints = false
            layerHost.addSubview(v)

            if child.props["anchor"]?["caret"] != nil {
                // Anchor autocomplete / caret popups cleanly just above dock.
                NSLayoutConstraint.activate([
                    v.leadingAnchor.constraint(equalTo: layerHost.leadingAnchor, constant: 18),
                    v.trailingAnchor.constraint(lessThanOrEqualTo: layerHost.trailingAnchor, constant: -18),
                    v.widthAnchor.constraint(lessThanOrEqualToConstant: 560),
                    v.bottomAnchor.constraint(equalTo: dockSeparator.topAnchor, constant: -6),
                    v.heightAnchor.constraint(lessThanOrEqualTo: layerHost.heightAnchor, multiplier: 0.45),
                ])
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
    }

    private func subtreeHasLiveClock(_ node: TspNode, in doc: TspDocument) -> Bool {
        if node.kind == "spinner" || node.kind == "shimmer" || node.kind == "elapsed" {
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

    // MARK: - Kind Renderers

    private func buildView(
        for node: TspNode,
        in doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double
    ) -> NSView {
        let content: NSView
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
            content = buildText(node, sans: sans)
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
        case "list", "picker":
            content = buildList(node, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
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
            content = buildText(node, sans: sans)
        }

        if let tooltip = node.props["title"]?.stringValue, !tooltip.isEmpty {
            content.toolTip = tooltip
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
        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = orientation
        stack.spacing = gapPoints(node.props["gap"]?.stringValue)
        if orientation == .horizontal {
            switch node.props["align"]?.stringValue {
            case "center": stack.alignment = .centerY
            case "end": stack.alignment = .bottom
            default: stack.alignment = .centerY
            }
        } else {
            stack.alignment = .leading
        }

        for cid in node.children {
            guard let child = doc.node(cid), !child.isHidden else { continue }
            let cv = buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs)
            stack.addArrangedSubview(cv)
            if orientation == .vertical {
                cv.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            } else if child.props["grow"]?.numberValue ?? 0 > 0 {
                cv.setContentHuggingPriority(.defaultLow, for: .horizontal)
                cv.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            }
        }
        return stack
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
        container.layer?.backgroundColor = (isOverlay ? TspPalette.overlayBg : TspPalette.cardBackground(forTone: tone)).cgColor
        container.layer?.cornerRadius = isOverlay ? 10 : 8
        container.layer?.borderWidth = 1
        container.layer?.borderColor = (isOverlay ? TspPalette.borderAccent : TspPalette.cardBorder(forTone: tone)).cgColor

        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 11, bottom: 8, right: 11)

        if let headSpans = node.props["head"]?.arrayValue, !headSpans.isEmpty {
            let headLabel = makeLabel(TspTextFormatter.attributedString(forSpans: headSpans, sans: sans, baseSize: 13))
            stack.addArrangedSubview(headLabel)
            headLabel.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -22).isActive = true
        } else if let title = node.props["title"]?.stringValue, isOverlay, !title.isEmpty {
            let headLabel = makeLabel(NSAttributedString(string: title, attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 13.5, weight: .semibold),
                .foregroundColor: TspPalette.fg,
            ]))
            stack.addArrangedSubview(headLabel)
        }

        for cid in node.children {
            guard let child = doc.node(cid), !child.isHidden else { continue }
            let cv = buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs)
            stack.addArrangedSubview(cv)
            cv.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -22).isActive = true
        }

        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        return container
    }

    private func buildSection(
        _ node: TspNode,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double
    ) -> NSView {
        let collapsible = node.props["collapsible"]?.boolValue ?? true
        let collapsed = collapsible ? session.effectiveCollapsed(node: node, defaultValue: false) : false
        let headNodeId = node.props["head"]?.stringValue

        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4

        let headerBox = TspInteractiveBox()
        headerBox.translatesAutoresizingMaskIntoConstraints = false
        headerBox.onFocusTerminal = { [weak self] in self?.onRequestTerminalFirstResponder?() }
        if collapsible {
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

        if collapsible {
            let chevron = makeLabel(NSAttributedString(string: collapsed ? "▸" : "▾", attributes: [
                .font: TspPalette.monoFont(size: 11),
                .foregroundColor: TspPalette.dim,
            ]), selectable: false)
            headerRow.addArrangedSubview(chevron)
        }

        if let headNodeId, let headNode = doc.node(headNodeId) {
            headerRow.addArrangedSubview(buildView(for: headNode, in: doc, surface: surface, sans: sans, nowMs: nowMs))
        } else if let title = node.props["title"]?.stringValue {
            headerRow.addArrangedSubview(makeLabel(NSAttributedString(string: title, attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 12.5, weight: .medium),
                .foregroundColor: TspPalette.muted,
            ]), selectable: false))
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

        if !collapsed {
            let bodyStack = NSStackView()
            bodyStack.translatesAutoresizingMaskIntoConstraints = false
            bodyStack.orientation = .vertical
            bodyStack.alignment = .leading
            bodyStack.spacing = 4
            bodyStack.edgeInsets = NSEdgeInsets(top: 2, left: 14, bottom: 2, right: 0)
            for cid in node.children where cid != headNodeId {
                guard let child = doc.node(cid), !child.isHidden else { continue }
                let cv = buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs)
                bodyStack.addArrangedSubview(cv)
                cv.widthAnchor.constraint(equalTo: bodyStack.widthAnchor, constant: -14).isActive = true
            }
            stack.addArrangedSubview(bodyStack)
            bodyStack.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        return stack
    }

    private func buildRule() -> NSView {
        let v = NSView()
        v.translatesAutoresizingMaskIntoConstraints = false
        v.wantsLayer = true
        v.layer?.backgroundColor = TspPalette.borderMuted.cgColor
        v.heightAnchor.constraint(equalToConstant: 1).isActive = true
        return v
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

    private func buildText(_ node: TspNode, sans: Bool) -> NSView {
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
        let wrapNone = node.props["wrap"]?.stringValue == "none"
        return makeLabel(attr, wraps: !wrapNone)
    }

    private func buildMarkdown(_ node: TspNode, sans: Bool) -> NSView {
        let text = node.props["text"]?.stringValue ?? ""
        return makeLabel(TspTextFormatter.attributedString(forMarkdown: text, sans: sans))
    }

    private func buildCode(_ node: TspNode) -> NSView {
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
        stack.spacing = 3
        let pairs = node.props["items"]?.arrayValue ?? node.props["entries"]?.arrayValue ?? []
        for entry in pairs {
            let k = entry["k"]?.stringValue ?? entry["key"]?.stringValue ?? ""
            let v = entry["v"]?.stringValue ?? entry["value"]?.stringValue ?? ""
            let row = NSMutableAttributedString(string: "\(k): ", attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 12, weight: .medium),
                .foregroundColor: TspPalette.muted,
            ])
            row.append(NSAttributedString(string: v, attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 12),
                .foregroundColor: TspPalette.fg,
            ]))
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
        let out = NSMutableAttributedString()
        if let headers = node.props["headers"]?.arrayValue ?? node.props["columns"]?.arrayValue {
            let line = headers.compactMap { $0.stringValue ?? $0["label"]?.stringValue }.joined(separator: "  │  ")
            out.append(NSAttributedString(string: line + "\n", attributes: [
                .font: TspPalette.monoFont(size: 11.5, weight: .semibold),
                .foregroundColor: TspPalette.accent,
            ]))
        }
        for rowVal in node.props["rows"]?.arrayValue ?? [] {
            let cells = rowVal.arrayValue ?? rowVal["cells"]?.arrayValue ?? []
            let line = cells.compactMap { $0.stringValue }.joined(separator: "  │  ")
            out.append(NSAttributedString(string: line + "\n", attributes: [
                .font: TspPalette.monoFont(size: 11.5),
                .foregroundColor: TspPalette.fg,
            ]))
        }
        return makeLabel(out)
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

    private func buildIcon(_ node: TspNode) -> NSView {
        let name = node.props["name"]?.stringValue ?? ""
        let color = TspPalette.color(forTone: node.props["tone"]?.stringValue ?? "muted")
        let symbolName: String?
        switch name {
        case "chev", "chevron-down": symbolName = "chevron.down"
        case "chevron-right": symbolName = "chevron.right"
        case "branch", "git": symbolName = "arrow.triangle.branch"
        case "copy": symbolName = "doc.on.doc"
        case "edit": symbolName = "pencil"
        case "refresh": symbolName = "arrow.clockwise"
        case "rewind": symbolName = "backward"
        case "check": symbolName = "checkmark"
        case "x", "close": symbolName = "xmark"
        case "search": symbolName = "magnifyingglass"
        case "terminal": symbolName = "terminal"
        case "file": symbolName = "doc"
        case "folder": symbolName = "folder"
        default: symbolName = nil
        }
        if let symbolName, let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: name) {
            let iv = NSImageView(image: img)
            iv.translatesAutoresizingMaskIntoConstraints = false
            iv.contentTintColor = color
            iv.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11, weight: .medium)
            NSLayoutConstraint.activate([
                iv.widthAnchor.constraint(equalToConstant: 13),
                iv.heightAnchor.constraint(equalToConstant: 13),
            ])
            return iv
        }
        return makeLabel(NSAttributedString(string: name.isEmpty ? "•" : name, attributes: [
            .font: TspPalette.monoFont(size: 11),
            .foregroundColor: color,
        ]), selectable: false, wraps: false)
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
        let alt = node.props["alt"]?.stringValue ?? "[image]"
        return makeLabel(NSAttributedString(string: alt, attributes: [
            .font: TspPalette.monoFont(size: 11.5),
            .foregroundColor: TspPalette.dim,
        ]), wraps: false)
    }

    private func buildList(
        _ node: TspNode,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double
    ) -> NSView {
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

        // Render child nodes if present, otherwise render inline `items` array.
        if !node.children.isEmpty {
            for cid in node.children {
                guard let child = doc.node(cid), !child.isHidden else { continue }
                let v = buildView(for: child, in: doc, surface: surface, sans: sans, nowMs: nowMs)
                stack.addArrangedSubview(v)
                v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            }
        } else if let items = node.props["items"]?.arrayValue {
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
        }
        return stack
    }

    private func buildItem(
        _ node: TspNode,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        nowMs: Double
    ) -> NSView {
        let selected = node.props["selected"]?.boolValue == true || node.props["active"]?.boolValue == true
        let box = TspInteractiveBox()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.wantsLayer = true
        box.layer?.cornerRadius = 5
        box.layer?.backgroundColor = (selected ? TspPalette.selectedBg : .clear).cgColor
        box.onFocusTerminal = { [weak self] in self?.onRequestTerminalFirstResponder?() }

        let parentId = node.parentId ?? node.id
        let itemVal = node.props["value"] ?? .string(node.id)
        box.onClick = { [weak self] _ in
            self?.session.sendSelect(surfaceId: surface.id, nodeId: parentId, item: itemVal)
        }
        box.onDoubleClick = { [weak self] _ in
            self?.session.sendActivate(surfaceId: surface.id, nodeId: parentId, item: itemVal)
        }

        let content: NSView
        if !node.children.isEmpty {
            content = buildStack(node, orientation: .horizontal, doc: doc, surface: surface, sans: sans, nowMs: nowMs)
        } else if let spans = node.props["label"]?.arrayValue {
            content = makeLabel(TspTextFormatter.attributedString(forSpans: spans, sans: sans, baseSize: 12.5), selectable: false)
        } else {
            let label = node.props["label"]?.stringValue ?? node.props["text"]?.stringValue ?? ""
            content = makeLabel(NSAttributedString(string: label, attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 12.5, weight: selected ? .semibold : .regular),
                .foregroundColor: TspPalette.fg,
            ]), selectable: false)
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
        let glyph = frames[clockPhase % frames.count]
        return makeLabel(NSAttributedString(string: glyph, attributes: [
            .font: TspPalette.monoFont(size: 13),
            .foregroundColor: TspPalette.color(forTone: node.props["tone"]?.stringValue ?? "accent"),
        ]), selectable: false, wraps: false)
    }

    private func buildShimmer(_ node: TspNode, sans: Bool) -> NSView {
        hasLiveClockNodes = true
        let text = node.props["text"]?.stringValue ?? ""
        let alpha: CGFloat = (clockPhase % 2 == 0) ? 0.92 : 0.55
        return makeLabel(NSAttributedString(string: text, attributes: [
            .font: TspPalette.bodyFont(sans: sans, size: 12.5, weight: .medium),
            .foregroundColor: TspPalette.accent.withAlphaComponent(alpha),
        ]), selectable: false)
    }

    private func buildElapsed(_ node: TspNode, nowMs: Double) -> NSView {
        hasLiveClockNodes = true
        let ms = node.displayedAgeMs(nowMs: nowMs) ?? node.props["age"]?.numberValue ?? 0
        return makeLabel(NSAttributedString(string: TspTextFormatter.formatDuration(ms), attributes: [
            .font: TspPalette.monoFont(size: 11.5),
            .foregroundColor: TspPalette.muted,
        ]), selectable: false, wraps: false)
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
        let barColor: NSColor = value > 0.85 ? TspPalette.error : (value > 0.65 ? TspPalette.warning : TspPalette.accent)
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
        let level = node.props["level"]?.stringValue ?? "medium"
        let color: NSColor
        switch level {
        case "off": color = TspPalette.dim
        case "minimal": color = TspPalette.muted
        case "low": color = TspPalette.info
        case "medium": color = TspPalette.accent
        case "high": color = TspPalette.warning
        case "xhigh", "max": color = TspPalette.error
        default: color = TspPalette.accent
        }
        return makeLabel(NSAttributedString(string: "● \(level)", attributes: [
            .font: TspPalette.monoFont(size: 11, weight: .medium),
            .foregroundColor: color,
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

        let box = TspInteractiveBox()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.wantsLayer = true
        box.layer?.backgroundColor = TspPalette.editorBg.cgColor
        box.layer?.cornerRadius = 7
        box.layer?.borderWidth = 1
        box.layer?.borderColor = (isFocused ? TspPalette.borderAccent : TspPalette.border).cgColor
        box.onFocusTerminal = { [weak self] in self?.onRequestTerminalFirstResponder?() }
        box.onClick = { [weak self] _ in
            guard let self else { return }
            if !isFocused {
                self.session.sendFocus(surfaceId: surface.id, nodeId: node.id)
            }
        }

        let font = TspPalette.bodyFont(sans: sans, size: 13)
        let attr = NSMutableAttributedString()
        if text.isEmpty && preeditText.isEmpty {
            if isFocused {
                attr.append(NSAttributedString(string: caretVisible ? "▎" : " ", attributes: [
                    .font: font,
                    .foregroundColor: TspPalette.accent,
                ]))
            }
            attr.append(NSAttributedString(string: placeholder, attributes: [
                .font: font,
                .foregroundColor: TspPalette.dim,
            ]))
        } else {
            let utf16 = text.utf16
            let splitUtf16Idx = utf16.index(utf16.startIndex, offsetBy: cursorUtf16)
            let splitIdx = String.Index(splitUtf16Idx, within: text) ?? text.endIndex
            let before = String(text[..<splitIdx])
            let after = String(text[splitIdx...])
            attr.append(NSAttributedString(string: before, attributes: [
                .font: font,
                .foregroundColor: TspPalette.fg,
            ]))
            if isFocused && !preeditText.isEmpty {
                attr.append(NSAttributedString(string: preeditText, attributes: [
                    .font: font,
                    .foregroundColor: TspPalette.fg,
                    .underlineStyle: NSUnderlineStyle.single.rawValue,
                    .backgroundColor: TspPalette.accent.withAlphaComponent(0.22),
                ]))
            }
            if isFocused {
                attr.append(NSAttributedString(string: caretVisible ? "▎" : " ", attributes: [
                    .font: font,
                    .foregroundColor: TspPalette.accent,
                ]))
            }
            attr.append(NSAttributedString(string: after, attributes: [
                .font: font,
                .foregroundColor: TspPalette.fg,
            ]))
        }

        let label = makeLabel(attr, selectable: false)
        box.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 9),
            label.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -9),
            label.topAnchor.constraint(equalTo: box.topAnchor, constant: 7),
            label.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -7),
            box.heightAnchor.constraint(greaterThanOrEqualToConstant: 30),
        ])

        if isFocused {
            focusedEditorView = box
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
        pill.layer?.backgroundColor = (tone == "accent" ? TspPalette.accent.withAlphaComponent(0.24) : TspPalette.pillBg).cgColor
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
        let row = NSStackView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 4
        if let iconName = node.props["icon"]?.stringValue, !iconName.isEmpty {
            let iconNode = TspNode(id: "", kind: "icon", props: ["name": .string(iconName)], parentId: nil, version: 0, nowMs: 0)
            row.addArrangedSubview(buildIcon(iconNode))
        }
        if let spans = node.props["spans"]?.arrayValue, !spans.isEmpty {
            row.addArrangedSubview(makeLabel(TspTextFormatter.attributedString(forSpans: spans, sans: sans, baseSize: 11.5), selectable: false, wraps: false))
        } else if let text = node.props["text"]?.stringValue {
            row.addArrangedSubview(makeLabel(NSAttributedString(string: text, attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 11.5),
                .foregroundColor: TspPalette.muted,
            ]), selectable: false, wraps: false))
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

        let header = NSMutableAttributedString()
        let statusGlyph: String
        let statusColor: NSColor
        switch status {
        case "running", "pending":
            hasLiveClockNodes = true
            let frames = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]
            statusGlyph = frames[clockPhase % frames.count]
            statusColor = TspPalette.accent
        case "error", "failed":
            statusGlyph = "✗"
            statusColor = TspPalette.error
        default:
            statusGlyph = "✓"
            statusColor = TspPalette.success
        }
        header.append(NSAttributedString(string: "\(statusGlyph) ", attributes: [
            .font: TspPalette.monoFont(size: 12, weight: .bold),
            .foregroundColor: statusColor,
        ]))
        header.append(NSAttributedString(string: title, attributes: [
            .font: TspPalette.bodyFont(sans: sans, size: 12, weight: .semibold),
            .foregroundColor: TspPalette.fg,
        ]))
        if !target.isEmpty {
            header.append(NSAttributedString(string: "  \(target)", attributes: [
                .font: TspPalette.monoFont(size: 11.5),
                .foregroundColor: TspPalette.path,
            ]))
        }
        if let took = node.props["took"]?.numberValue {
            header.append(NSAttributedString(string: "  \(TspTextFormatter.formatDuration(took))", attributes: [
                .font: TspPalette.monoFont(size: 11),
                .foregroundColor: TspPalette.dim,
            ]))
        } else if let liveAge = node.displayedAgeMs(nowMs: nowMs), status == "running" {
            header.append(NSAttributedString(string: "  \(TspTextFormatter.formatDuration(liveAge))", attributes: [
                .font: TspPalette.monoFont(size: 11),
                .foregroundColor: TspPalette.dim,
            ]))
        }
        if let meta = node.props["meta"]?.arrayValue?.compactMap(\.stringValue), !meta.isEmpty {
            header.append(NSAttributedString(string: "  ·  " + meta.joined(separator: " · "), attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 11),
                .foregroundColor: TspPalette.muted,
            ]))
        }

        let headerLabel = makeLabel(header, selectable: false)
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
        for item in node.props["items"]?.arrayValue ?? [] {
            let status = item["status"]?.stringValue ?? "pending"
            let text = item["label"]?.stringValue ?? item["text"]?.stringValue ?? ""
            let (glyph, color): (String, NSColor) = switch status {
            case "done", "completed": ("✓", TspPalette.success)
            case "active", "in_progress", "running": ("▸", TspPalette.accent)
            case "error", "failed": ("✗", TspPalette.error)
            default: ("○", TspPalette.dim)
            }
            let s = NSMutableAttributedString(string: "\(glyph) ", attributes: [
                .font: TspPalette.monoFont(size: 12),
                .foregroundColor: color,
            ])
            s.append(NSAttributedString(string: text, attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 12),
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
        let clickAct = actions["click"]?.stringValue
        let dblClickAct = actions["dblclick"]?.stringValue
        let menuRaw = actions["menu"]?.arrayValue ?? actions["hold"]?.arrayValue ?? []

        guard clickAct != nil || dblClickAct != nil || !menuRaw.isEmpty else {
            return view
        }

        let wrapper = TspInteractiveBox()
        wrapper.translatesAutoresizingMaskIntoConstraints = false
        wrapper.onFocusTerminal = { [weak self] in self?.onRequestTerminalFirstResponder?() }

        if let clickAct {
            wrapper.onClick = { [weak self] event in
                self?.performAction(clickAct, node: node, surface: surface, event: event)
            }
        }
        if let dblClickAct {
            wrapper.onDoubleClick = { [weak self] event in
                self?.performAction(dblClickAct, node: node, surface: surface, event: event)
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

    private func performAction(_ actionName: String, node: TspNode, surface: TspSurface, event: NSEvent?) {
        switch actionName {
        case "toggle":
            let cur = session.effectiveCollapsed(node: node, defaultValue: false)
            session.toggleFold(surfaceId: surface.id, nodeId: node.id, key: node.siblingKey, currentlyCollapsed: cur)
        case "copy":
            let copyText = node.props["text"]?.stringValue ?? node.props["href"]?.stringValue ?? ""
            if !copyText.isEmpty {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(copyText, forType: .string)
            }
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
        let field = NSTextField(labelWithAttributedString: attributed)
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
