import AppKit

// MARK: - Theme & Semantic Token Palette

enum TspPalette {
    static let canvasBg = NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 1)
    static let cardBg = NSColor(srgbRed: 0.07, green: 0.07, blue: 0.07, alpha: 1)
    static let userCardBg = NSColor(srgbRed: 0.125, green: 0.125, blue: 0.13, alpha: 1)
    static let codeBg = NSColor(srgbRed: 0.042, green: 0.042, blue: 0.045, alpha: 1)
    static let tableHeaderBg = NSColor(srgbRed: 0.065, green: 0.065, blue: 0.07, alpha: 1)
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
    /// Markdown hyperlinks: the vivid system link blue.
    static let hyperlink = NSColor.linkColor
    static let success = NSColor(srgbRed: 0.36, green: 0.80, blue: 0.56, alpha: 1)
    /// Softened green for inline code spans (between sage and `success`); path-like code keeps `success`.
    static let code = NSColor(srgbRed: 0.50, green: 0.76, blue: 0.60, alpha: 1)
    static let warning = NSColor(srgbRed: 0.84, green: 0.65, blue: 0.36, alpha: 1)
    static let error = NSColor(srgbRed: 0.88, green: 0.38, blue: 0.40, alpha: 1)
    static let info = NSColor(srgbRed: 0.62, green: 0.65, blue: 0.70, alpha: 1)
    static let pending = NSColor(srgbRed: 0.78, green: 0.64, blue: 0.34, alpha: 1)
    static let path = NSColor(srgbRed: 0.68, green: 0.74, blue: 0.80, alpha: 1)
    static let number = NSColor(srgbRed: 0.74, green: 0.68, blue: 0.84, alpha: 1)
    /// Distinct vibrant lavender-violet for skill tokens (`customMessageLabel`) and lightbulb icons.
    static let skill = NSColor(srgbRed: 0.80, green: 0.56, blue: 0.96, alpha: 1)
    /// Subtle very-light-orange underline for spellcheck typos in the composer editor.
    static let typoUnderline = NSColor(srgbRed: 0.92, green: 0.68, blue: 0.42, alpha: 0.55)
    /// Short-bar (dotted) underline pattern for spellcheck typos.
    static let typoUnderlineStyle = NSUnderlineStyle.single.rawValue | NSUnderlineStyle.patternDot.rawValue
    static let quoteBg = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.035)
    static let quoteBar = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.22)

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
             "statusLineCost", "syntaxString", "toolDiffAdded":
            return success
        case "mdCode":
            return code
        case "warning", "statusLineGitDirty", "statusLineDirty",
             "bashMode", "thinkingHigh":
            return warning
        case "error", "del", "toolDiffRemoved", "thinkingXhigh", "thinkingMax":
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

    /// Points added to every `bodyFont`/`headingFont`/`monoFont`/`digitFont` size: the conversation
    /// body reads 1pt larger than the composer dock (editor, status rows, footer), which renders
    /// inside `withSizeBump(0)`. Only touched from rendering on the main thread.
    nonisolated(unsafe) private(set) static var sizeBump: CGFloat = 1

    /// Runs `body` with `sizeBump` set to `bump`, restoring the previous value afterwards.
    static func withSizeBump<T>(_ bump: CGFloat, _ body: () throws -> T) rethrows -> T {
        let saved = sizeBump
        sizeBump = bump
        defer { sizeBump = saved }
        return try body()
    }

    /// Proportional UI font (`Geist-Light` / SF Pro `.light`),
    /// with airy light weight by default while honoring explicit medium/semibold/bold weights.
    static func bodyFont(sans: Bool = true, size: CGFloat = 13, weight: NSFont.Weight = .light) -> NSFont {
        unscaledBodyFont(size: size + sizeBump, weight: weight)
    }

    private nonisolated final class BundleToken {}

    /// Registers fonts bundled in `Resources/Fonts/` for the current process so `cTerm.app` and
    /// `ctermTests` always have Geist and Symbols Nerd Font Mono even on clean Macs.
    private nonisolated(unsafe) static let bundledFontsRegistered: Void = {
        let bundles = [Bundle(for: BundleToken.self), Bundle.main]
        for bundle in bundles {
            guard let dir = bundle.url(forResource: "Fonts", withExtension: nil),
                  let files = try? FileManager.default.contentsOfDirectory(
                      at: dir,
                      includingPropertiesForKeys: nil,
                      options: [.skipsHiddenFiles]
                  )
            else { continue }
            for url in files where url.pathExtension == "ttf" || url.pathExtension == "otf" {
                CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
            }
            break
        }
    }()

    /// `bodyFont` at exactly `size`, ignoring `sizeBump` (the composer editor, built outside dock renders).
    static func unscaledBodyFont(size: CGFloat, weight: NSFont.Weight = .light) -> NSFont {
        _ = bundledFontsRegistered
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
                return withNerdFallback(font)
            }
        }
        return withNerdFallback(NSFont.systemFont(ofSize: size, weight: weight))
    }

    /// The Nerd Font fallback, preferring any system-resolved Nerd Font (including the bundled
    /// `SymbolsNerdFontMono-Regular.ttf`) via CoreText's Plane-15 probe (`U+F0001`).
    private nonisolated(unsafe) static let nerdFallbackDescriptor: NSFontDescriptor? = {
        _ = bundledFontsRegistered
        let probe = CTFontCreateForString(NSFont.systemFont(ofSize: 13) as CTFont, "\u{F0001}" as CFString, CFRange(location: 0, length: 2))
        let name = CTFontCopyPostScriptName(probe) as String
        if name != "LastResort" {
            return NSFontDescriptor(name: name, size: 0)
        }
        if NSFont(name: "SymbolsNFM", size: 13) != nil {
            return NSFontDescriptor(name: "SymbolsNFM", size: 0)
        }
        return nil
    }()

    private nonisolated(unsafe) static let nerdFallbackFonts = NSCache<NSFontDescriptor, NSFont>()

    /// `font` cascading to the installed Nerd Font. CoreText's automatic fallback never searches user
    /// fonts for BMP private-use icons (`U+E000`–`U+F8FF`, e.g. omp's `U+F418` branch glyph) and draws a
    /// tofu box; an explicit cascade list does.
    static func withNerdFallback(_ font: NSFont) -> NSFont {
        guard let nerd = nerdFallbackDescriptor else { return font }
        let key = font.fontDescriptor
        if let cached = nerdFallbackFonts.object(forKey: key) { return cached }
        let cascaded = NSFont(descriptor: font.fontDescriptor.addingAttributes([.cascadeList: [nerd]]), size: font.pointSize) ?? font
        nerdFallbackFonts.setObject(cascaded, forKey: key)
        return cascaded
    }

    /// Icon key for a TSP icon name: dotted names (`icon.pin`, `cmd.gear`, `tool.bash`,
    /// `context.compaction`) resolve by their last segment.
    static func iconKey(_ name: String) -> Substring {
        guard let dot = name.lastIndex(of: ".") else { return Substring(name) }
        return name[name.index(after: dot)...]
    }

    /// Maps TSP / `omp` semantic icon names to native macOS SF Symbols.
    static func symbolName(forIcon name: String) -> String? {
        switch iconKey(name) {
        case "chev", "chevron-down": return "chevron.down"
        case "chev-up", "chevron-up": return "chevron.up"
        case "chev-r", "chevron-right": return "chevron.right"
        case "back": return "chevron.left"
        case "branch", "git", "git-branch": return "arrow.triangle.branch"
        case "pr": return "arrow.triangle.pull"
        case "copy", "clipboard": return "doc.on.doc"
        case "edit", "pencil", "pen": return "pencil"
        case "refresh", "loop", "restart": return "arrow.clockwise"
        case "rewind", "history": return "clock.arrow.circlepath"
        case "check": return "checkmark"
        case "x", "close": return "xmark"
        case "x-circle": return "xmark.circle"
        case "slash-circle": return "nosign"
        case "search", "grep": return "magnifyingglass"
        case "terminal", "bash", "shell", "action": return "terminal"
        case "file": return "doc"
        case "read", "doc": return "doc.text"
        case "file-plus": return "doc.badge.plus"
        case "code", "python": return "chevron.left.forwardslash.chevron.right"
        case "braces": return "curlybraces"
        case "write": return "square.and.pencil"
        case "glob": return "folder"
        case "eval": return "play.rectangle"
        case "shield-alert": return "exclamationmark.shield"
        case "folder", "files", "folderMove", "folder-go", "folderPlus", "folderMinus", "scratch-folder": return "folder"
        case "download": return "arrow.down.circle"
        case "lightbulb", "skill": return "lightbulb"
        case "warning", "warn": return "exclamationmark.triangle"
        case "info": return "info.circle"
        case "octagon-alert": return "exclamationmark.octagon"
        case "gear", "settings": return "gearshape"
        case "time", "clock": return "clock"
        case "model", "cpu": return "cpu"
        case "star", "sparkle": return "sparkle"
        case "sparkles", "thinking", "advisor": return "sparkles"
        case "bolt", "fast": return "bolt"
        case "lock", "secrets": return "lock"
        case "eye": return "eye"
        case "trash": return "trash"
        case "plus": return "plus"
        case "minus": return "minus"
        case "shield": return "shield"
        case "plan", "todo", "checklist", "tasks", "list-checks": return "checklist"
        case "list": return "list.bullet"
        case "prompt": return "text.quote"
        case "globe", "web": return "globe"
        case "agents", "users": return "person.2"
        case "agent", "user": return "person"
        case "job": return "terminal"
        case "send", "output": return "paperplane"
        case "database": return "cylinder.split.1x2"
        case "message", "chat": return "bubble.left"
        case "mcp", "extension": return "puzzlepiece.extension"
        case "plug", "extensionTool": return "powerplug"
        case "host", "server", "providers": return "server.rack"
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
        case "wrench": return "wrench.adjustable"
        case "package", "cart", "box", "plugins": return "shippingbox"
        case "voice": return "waveform"
        case "pause": return "pause"
        case "play": return "play"
        case "signIn", "signOut": return "rectangle.portrait.and.arrow.right"
        case "brain", "memory": return "brain"
        case "activity": return "waveform.path.ecg"
        case "commit": return "smallcircle.filled.circle"
        case "corner-down-right": return "arrow.turn.down.right"
        case "link": return "link"
        case "open": return "arrow.up.forward.square"
        case "type": return "textformat"
        case "wand", "compaction": return "wand.and.stars"
        case "speculation": return "selection.pin.in.out"
        case "stop": return "stop.fill"
        case "home": return "house"
        case "image": return "photo"
        case "forward": return "arrowshape.turn.up.right"
        case "key-round": return "key"
        case "appearance", "ink": return "paintbrush"
        case "interaction": return "hand.tap"
        case "omp": return "terminal"
        case "wave": return "hand.wave"
        case "goal": return "target"
        case "prewalk": return "figure.walk"
        case "context": return "square.3.layers.3d"
        case "session": return "rectangle.stack"
        case "jobs": return "play.circle"
        case "news": return "newspaper"
        case "tree": return "list.bullet.indent"
        case "eraser": return "eraser"
        case "compress": return "arrow.down.right.and.arrow.up.left"
        case "expand": return "arrow.up.left.and.arrow.down.right"
        case "vibrate": return "iphone.radiowaves.left.and.right"
        case "handoff": return "arrow.turn.up.right"
        case "rule": return "ruler"
        case "stethoscope": return "stethoscope"
        case "redo": return "arrow.uturn.forward"
        case "computer": return "desktopcomputer"
        case "broadcast": return "antenna.radiowaves.left.and.right"
        default: return nil
        }
    }

    static func iconTint(forIcon name: String, tone: String? = nil, isSelected: Bool = false) -> NSColor {
        if let tone, !tone.isEmpty {
            return color(forTone: tone)
        }
        switch iconKey(name) {
        case "skill", "lightbulb": return skill
        case "folder", "files", "folderMove", "folder-go", "folderPlus", "folderMinus", "scratch-folder": return link
        default: return isSelected ? fg : muted
        }
    }

    static func headingFont(sans: Bool = true, size: CGFloat = 14) -> NSFont {
        _ = bundledFontsRegistered
        let size = size + sizeBump
        if let geist = NSFont(name: "Geist-SemiBold", size: size) ?? NSFont(name: "Geist-Bold", size: size) {
            return withNerdFallback(geist)
        }
        return withNerdFallback(NSFont.systemFont(ofSize: size, weight: .semibold))
    }

    static func monoFont(size: CGFloat = 12, weight: NSFont.Weight = .light) -> NSFont {
        withNerdFallback(NSFont.monospacedSystemFont(ofSize: size + sizeBump, weight: weight))
    }

    /// System font with monospaced digits, for counters and clocks.
    static func digitFont(size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        NSFont.monospacedDigitSystemFont(ofSize: size + sizeBump, weight: weight)
    }

    static func bodyParagraphStyle(lineSpacing: CGFloat = 4.5) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = lineSpacing
        return style
    }
}
