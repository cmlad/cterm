#if canImport(AppKit)
import AppKit
typealias TspColor = NSColor
typealias TspFont = NSFont
typealias TspFontWeight = NSFont.Weight
typealias TspFontDescriptor = NSFontDescriptor
typealias TspImage = NSImage
#elseif canImport(UIKit)
import CoreText
import UIKit
typealias TspColor = UIColor
typealias TspFont = UIFont
typealias TspFontWeight = UIFont.Weight
typealias TspFontDescriptor = UIFontDescriptor
typealias TspImage = UIImage
#endif

extension NSAttributedString.Key {
    /// Marks a link run (value: its target) that `TspSelectableLabel` underlines only while hovered.
    static let tspHoverUnderline = NSAttributedString.Key("tspHoverUnderline")
    /// Cross-platform tooltip metadata key (aliases AppKit `.toolTip` on macOS).
    #if canImport(AppKit)
    static let tspToolTip = NSAttributedString.Key.toolTip
    #else
    static let tspToolTip = NSAttributedString.Key("tspToolTip")
    #endif
}

// MARK: - Theme & Semantic Token Palette

enum TspPalette {
    static func srgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> TspColor {
        #if canImport(AppKit)
        return NSColor(srgbRed: r, green: g, blue: b, alpha: a)
        #else
        return UIColor(red: r, green: g, blue: b, alpha: a)
        #endif
    }

    static func blend(_ color: TspColor, withFraction fraction: CGFloat, of other: TspColor) -> TspColor {
        #if canImport(AppKit)
        return color.blended(withFraction: fraction, of: other) ?? color
        #else
        var r1: CGFloat = 0, g1: CGFloat = 0, b1: CGFloat = 0, a1: CGFloat = 0
        var r2: CGFloat = 0, g2: CGFloat = 0, b2: CGFloat = 0, a2: CGFloat = 0
        guard color.getRed(&r1, green: &g1, blue: &b1, alpha: &a1),
              other.getRed(&r2, green: &g2, blue: &b2, alpha: &a2) else { return color }
        let t = max(0, min(1, fraction))
        return UIColor(
            red: r1 + (r2 - r1) * t,
            green: g1 + (g2 - g1) * t,
            blue: b1 + (b2 - b1) * t,
            alpha: a1 + (a2 - a1) * t
        )
        #endif
    }

    static let canvasBg = srgb(0.0, 0.0, 0.0, 1)
    static let cardBg = srgb(0.07, 0.07, 0.07, 1)
    static let userCardBg = srgb(0.125, 0.125, 0.13, 1)
    static let codeBg = srgb(0.042, 0.042, 0.045, 1)
    static let tableHeaderBg = srgb(0.065, 0.065, 0.07, 1)
    static let editorBg = srgb(0.125, 0.125, 0.13, 1)
    static let overlayBg = srgb(0.09, 0.09, 0.09, 1)
    static let selectedBg = srgb(1, 1, 1, 0.12)
    static let editorSelectionBg = srgb(0.28, 0.30, 0.34, 1)
    static let errorBg = srgb(0.14, 0.06, 0.065, 1)
    static let pillBg = srgb(1, 1, 1, 0.06)

    static let border = srgb(0.17, 0.17, 0.17, 1)
    static let borderMuted = srgb(0.125, 0.125, 0.125, 1)
    static let borderAccent = srgb(0.27, 0.27, 0.27, 1)

    static let fg = srgb(0.88, 0.88, 0.88, 1)
    static let muted = srgb(0.56, 0.57, 0.59, 1)
    static let footerFg = srgb(0.68, 0.70, 0.74, 1)
    static let dim = srgb(0.40, 0.41, 0.43, 1)
    static let accent = srgb(0.72, 0.75, 0.79, 1)
    static let link = srgb(0.54, 0.70, 0.88, 1)
    /// Markdown hyperlinks: the vivid system link blue.
    #if canImport(AppKit)
    static let hyperlink = NSColor.linkColor
    #else
    static let hyperlink = UIColor.link
    #endif
    static let success = srgb(0.36, 0.80, 0.56, 1)
    /// Softened green for inline code spans (between sage and `success`); path-like code keeps `success`.
    static let code = srgb(0.50, 0.76, 0.60, 1)
    static let warning = srgb(0.84, 0.65, 0.36, 1)
    static let error = srgb(0.88, 0.38, 0.40, 1)
    static let info = srgb(0.62, 0.65, 0.70, 1)
    static let pending = srgb(0.78, 0.64, 0.34, 1)
    static let path = srgb(0.68, 0.74, 0.80, 1)
    static let number = srgb(0.74, 0.68, 0.84, 1)
    /// Distinct vibrant lavender-violet for skill tokens (`customMessageLabel`) and lightbulb icons.
    static let skill = srgb(0.80, 0.56, 0.96, 1)
    /// Subtle very-light-orange underline for spellcheck typos in the composer editor.
    static let typoUnderline = srgb(0.92, 0.68, 0.42, 0.55)
    /// Short-bar (dotted) underline pattern for spellcheck typos.
    static let typoUnderlineStyle = NSUnderlineStyle.single.rawValue | NSUnderlineStyle.patternDot.rawValue
    static let quoteBg = srgb(1, 1, 1, 0.035)
    static let quoteBar = srgb(1, 1, 1, 0.22)

    static func color(forTone tone: String?) -> TspColor {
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

    static func cardBackground(forTone tone: String?) -> TspColor {
        switch tone {
        case "user": return userCardBg
        case "error": return errorBg
        default: return cardBg
        }
    }

    static func cardBorder(forTone tone: String?) -> TspColor {
        switch tone {
        case "accent", "user": return borderAccent
        case "error": return error.withAlphaComponent(0.45)
        case "warning": return warning.withAlphaComponent(0.45)
        case "success": return success.withAlphaComponent(0.40)
        default: return border
        }
    }
    /// Map semantic & `omp` theme tokens (§8.3) to foreground color + font traits.
    static func tokenColor(_ token: String) -> TspColor? {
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
    static func bodyFont(sans: Bool = true, size: CGFloat = 13, weight: TspFontWeight = .light) -> TspFont {
        unscaledBodyFont(size: size + sizeBump, weight: weight)
    }

    private nonisolated final class BundleToken {}

    /// Registers fonts bundled in `Resources/Fonts/` for the current process so `cTerm.app` and
    /// `ctermTests` always have Geist and Symbols Nerd Font Mono even on clean Macs.
    private nonisolated static let bundledFontsRegistered: Void = {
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

    /// Returns `true` for Unicode Private Use Area scalars (BMP, Plane 15, Plane 16),
    /// where Nerd Font icon codepoints live.
    static func isPrivateUseScalar(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        return (0xE000...0xF8FF).contains(v)
            || (0xF0000...0xFFFFD).contains(v)
            || (0x100000...0x10FFFD).contains(v)
    }

    /// Strips Nerd Font / Unicode Private Use Area glyphs for system chrome that cannot use
    /// cTerm's bundled Nerd Font fallback (macOS Window menu, Notification Center, iOS titles).
    /// Collapses spaces left behind by removed glyphs while preserving newlines and standard emoji.
    static func strippingPrivateUseGlyphs(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: isPrivateUseScalar) else {
            return text
        }
        var out = String.UnicodeScalarView()
        out.reserveCapacity(text.unicodeScalars.count)
        var justStrippedPUA = false

        for scalar in text.unicodeScalars {
            if isPrivateUseScalar(scalar) {
                justStrippedPUA = true
                continue
            }
            if justStrippedPUA && (scalar.value == 0xFE0E || scalar.value == 0xFE0F) {
                continue
            }
            if justStrippedPUA && (scalar == " " || scalar == "\t") {
                if let last = out.last, last != " ", last != "\t", last != "\n", last != "\r" {
                    out.append(scalar)
                }
                justStrippedPUA = false
                continue
            }
            if justStrippedPUA && (scalar == "\n" || scalar == "\r") {
                while let last = out.last, last == " " || last == "\t" {
                    out.removeLast()
                }
            }
            out.append(scalar)
            justStrippedPUA = false
        }
        while let last = out.last, last == " " || last == "\t" {
            out.removeLast()
        }
        return String(out).trimmingCharacters(in: .whitespacesAndNewlines)
    }


    /// `bodyFont` at exactly `size`, ignoring `sizeBump` (the composer editor, built outside dock renders).
    static func unscaledBodyFont(size: CGFloat, weight: TspFontWeight = .light) -> TspFont {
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
            if let font = TspFont(name: name, size: size) {
                return withNerdFallback(font)
            }
        }
        return withNerdFallback(TspFont.systemFont(ofSize: size, weight: weight))
    }

    /// The Nerd Font fallback, preferring any system-resolved Nerd Font (including the bundled
    /// `SymbolsNerdFontMono-Regular.ttf`) via CoreText's Plane-15 probe (`U+F0001`).
    private nonisolated(unsafe) static let nerdFallbackDescriptor: TspFontDescriptor? = {
        _ = bundledFontsRegistered
        let probe = CTFontCreateForString(TspFont.systemFont(ofSize: 13) as CTFont, "\u{F0001}" as CFString, CFRange(location: 0, length: 2))
        let name = CTFontCopyPostScriptName(probe) as String
        if name != "LastResort" {
            return TspFontDescriptor(name: name, size: 0)
        }
        if TspFont(name: "SymbolsNFM", size: 13) != nil {
            return TspFontDescriptor(name: "SymbolsNFM", size: 0)
        }
        return nil
    }()

    private nonisolated(unsafe) static let nerdFallbackFonts = NSCache<TspFontDescriptor, TspFont>()

    /// `font` cascading to the installed Nerd Font. CoreText's automatic fallback never searches user
    /// fonts for BMP private-use icons (`U+E000`–`U+F8FF`, e.g. omp's `U+F418` branch glyph) and draws a
    /// tofu box; an explicit cascade list does.
    static func withNerdFallback(_ font: TspFont) -> TspFont {
        guard let nerd = nerdFallbackDescriptor else { return font }
        let key = font.fontDescriptor
        if let cached = nerdFallbackFonts.object(forKey: key) { return cached }
        #if canImport(AppKit)
        let cascaded = NSFont(descriptor: font.fontDescriptor.addingAttributes([.cascadeList: [nerd]]), size: font.pointSize) ?? font
        #else
        let cascadedDesc = font.fontDescriptor.addingAttributes([.cascadeList: [nerd]])
        let cascaded = UIFont(descriptor: cascadedDesc, size: font.pointSize)
        #endif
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
        case "error": return "xmark.circle"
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
        case "mic": return "mic"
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

    static func iconTint(forIcon name: String, tone: String? = nil, isSelected: Bool = false) -> TspColor {
        if let tone, !tone.isEmpty {
            return color(forTone: tone)
        }
        switch iconKey(name) {
        case "skill", "lightbulb": return skill
        case "folder", "files", "folderMove", "folder-go", "folderPlus", "folderMinus", "scratch-folder": return link
        default: return isSelected ? fg : muted
        }
    }

    static func headingFont(sans: Bool = true, size: CGFloat = 14) -> TspFont {
        _ = bundledFontsRegistered
        let size = size + sizeBump
        if let geist = TspFont(name: "Geist-SemiBold", size: size) ?? TspFont(name: "Geist-Bold", size: size) {
            return withNerdFallback(geist)
        }
        return withNerdFallback(TspFont.systemFont(ofSize: size, weight: .semibold))
    }

    static func monoFont(size: CGFloat = 12, weight: TspFontWeight = .light) -> TspFont {
        withNerdFallback(TspFont.monospacedSystemFont(ofSize: size + sizeBump, weight: weight))
    }

    /// System font with monospaced digits, for counters and clocks.
    static func digitFont(size: CGFloat, weight: TspFontWeight = .regular) -> TspFont {
        TspFont.monospacedDigitSystemFont(ofSize: size + sizeBump, weight: weight)
    }

    /// Baseline-relative `bounds.origin.y` that centers an inline `NSTextAttachment` of `height`
    /// vertically on `font`'s cap-height band (`capHeight / 2`).
    static func centeredAttachmentY(height: CGFloat, font: TspFont) -> CGFloat {
        (font.capHeight - height) / 2
    }

    static func bodyParagraphStyle(lineSpacing: CGFloat = 3.5) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = lineSpacing
        return style
    }

    static func italicFont(_ font: TspFont) -> TspFont {
        #if canImport(AppKit)
        return NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
        #else
        var traits = font.fontDescriptor.symbolicTraits
        traits.insert(.traitItalic)
        if let desc = font.fontDescriptor.withSymbolicTraits(traits) {
            return UIFont(descriptor: desc, size: font.pointSize)
        }
        return font
        #endif
    }

    static func isFixedPitch(_ font: TspFont) -> Bool {
        #if canImport(AppKit)
        return font.isFixedPitch
        #else
        return font.fontDescriptor.symbolicTraits.contains(.traitMonoSpace)
        #endif
    }

    static func symbolImage(
        named name: String,
        pointSize: CGFloat,
        weight: TspFontWeight = .regular,
        color: TspColor
    ) -> TspImage? {
        #if canImport(AppKit)
        guard let raw = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return nil }
        let cfg = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
            .applying(.init(paletteColors: [color]))
        return raw.withSymbolConfiguration(cfg) ?? raw
        #else
        let uiWeight: UIImage.SymbolWeight = {
            if weight >= .bold { return .bold }
            if weight >= .semibold { return .semibold }
            if weight >= .medium { return .medium }
            if weight >= .regular { return .regular }
            return .light
        }()
        let cfg = UIImage.SymbolConfiguration(pointSize: pointSize, weight: uiWeight)
        guard let raw = UIImage(systemName: name, withConfiguration: cfg) else { return nil }
        return raw.withTintColor(color, renderingMode: .alwaysOriginal)
        #endif
    }

    static func renderPillImage(
        size: CGSize,
        cornerRadius: CGFloat,
        fill: TspColor,
        stroke: TspColor? = nil,
        drawContent: @escaping (CGRect) -> Void
    ) -> TspImage {
        #if canImport(AppKit)
        return NSImage(size: size, flipped: false) { rect in
            let inset = stroke != nil ? rect.insetBy(dx: 0.5, dy: 0.5) : rect
            let shape = NSBezierPath(roundedRect: inset, xRadius: cornerRadius, yRadius: cornerRadius)
            fill.setFill()
            shape.fill()
            if let stroke {
                stroke.setStroke()
                shape.lineWidth = 1
                shape.stroke()
            }
            drawContent(rect)
            return true
        }
        #else
        let format = UIGraphicsImageRendererFormat()
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { _ in
            let rect = CGRect(origin: .zero, size: size)
            let inset = stroke != nil ? rect.insetBy(dx: 0.5, dy: 0.5) : rect
            let shape = UIBezierPath(roundedRect: inset, cornerRadius: cornerRadius)
            fill.setFill()
            shape.fill()
            if let stroke {
                stroke.setStroke()
                shape.lineWidth = 1
                shape.stroke()
            }
            drawContent(rect)
        }
        #endif
    }
}
