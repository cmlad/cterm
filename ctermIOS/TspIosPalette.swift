import SwiftUI
import UIKit

/// SwiftUI bridge over the shared cross-platform `TspPalette` so macOS and iOS share identical
/// obsidian colors, semantic tokens, SF Symbol icon mappings, and bundled Geist + Nerd Font typography.
enum TspIosPalette {
    static let canvasBg = Color(uiColor: TspPalette.canvasBg)
    static let cardBg = Color(uiColor: TspPalette.cardBg)
    static let userCardBg = Color(uiColor: TspPalette.userCardBg)
    static let codeBg = Color(uiColor: TspPalette.codeBg)
    static let tableHeaderBg = Color(uiColor: TspPalette.tableHeaderBg)
    static let editorBg = Color(uiColor: TspPalette.editorBg)
    static let overlayBg = Color(uiColor: TspPalette.overlayBg)
    static let selectedBg = Color(uiColor: TspPalette.selectedBg)
    static let errorBg = Color(uiColor: TspPalette.errorBg)
    static let pillBg = Color(uiColor: TspPalette.pillBg)
    static let border = Color(uiColor: TspPalette.border)
    static let borderMuted = Color(uiColor: TspPalette.borderMuted)
    static let borderAccent = Color(uiColor: TspPalette.borderAccent)
    static let fg = Color(uiColor: TspPalette.fg)
    static let muted = Color(uiColor: TspPalette.muted)
    static let footerFg = Color(uiColor: TspPalette.footerFg)
    static let dim = Color(uiColor: TspPalette.dim)
    static let accent = Color(uiColor: TspPalette.accent)
    static let link = Color(uiColor: TspPalette.link)
    static let success = Color(uiColor: TspPalette.success)
    static let code = Color(uiColor: TspPalette.code)
    static let warning = Color(uiColor: TspPalette.warning)
    static let error = Color(uiColor: TspPalette.error)
    static let info = Color(uiColor: TspPalette.info)
    static let pending = Color(uiColor: TspPalette.pending)
    static let path = Color(uiColor: TspPalette.path)
    static let number = Color(uiColor: TspPalette.number)
    static let skill = Color(uiColor: TspPalette.skill)
    static let quoteBg = Color(uiColor: TspPalette.quoteBg)
    static let quoteBar = Color(uiColor: TspPalette.quoteBar)

    static func color(forTone tone: String?) -> Color {
        switch tone?.lowercased() {
        case "muted", "dim", "subtle": muted
        case "accent": accent
        case "info", "primary": info
        case "ok", "success", "good", "added": success
        case "warn", "warning": warning
        case "err", "error", "danger", "removed": error
        case "pending", "running", "active": pending
        case "user": fg
        default: Color(uiColor: TspPalette.color(forTone: tone))
        }
    }

    static func tokenColor(_ token: String) -> Color? {
        TspPalette.tokenColor(token).map { Color(uiColor: $0) }
    }

    static func cardBackground(forTone tone: String?) -> Color {
        Color(uiColor: TspPalette.cardBackground(forTone: tone))
    }

    static func cardBorder(forTone tone: String?) -> Color {
        Color(uiColor: TspPalette.cardBorder(forTone: tone))
    }

    static func iconTint(forIcon name: String, tone: String? = nil, isSelected: Bool = false) -> Color {
        Color(uiColor: TspPalette.iconTint(forIcon: name, tone: tone, isSelected: isSelected))
    }

    static func bodyFont(size: CGFloat = 15, weight: UIFont.Weight = .regular) -> Font {
        Font(TspPalette.unscaledBodyFont(size: size, weight: weight))
    }

    static func systemFont(size: CGFloat = 17, weight: UIFont.Weight = .regular) -> Font {
        Font(TspPalette.withNerdFallback(UIFont.systemFont(ofSize: size, weight: weight)))
    }

    static func monoFont(size: CGFloat = 13, weight: UIFont.Weight = .regular) -> Font {
        Font(TspPalette.withNerdFallback(UIFont.monospacedSystemFont(ofSize: size, weight: weight)))
    }

    static func digitFont(size: CGFloat = 13, weight: UIFont.Weight = .regular) -> Font {
        Font(UIFont.monospacedDigitSystemFont(ofSize: size, weight: weight))
    }

    /// Renders text while replacing Nerd Font PUA codepoints (`TspPalette.nerdSymbolNames`) with
    /// native SF Symbols so omp icons never appear as `[?]` tofu boxes on iOS.
    static func richText(
        _ raw: String,
        font: Font = bodyFont(),
        color: Color = fg
    ) -> Text {
        guard raw.unicodeScalars.contains(where: { TspPalette.nerdSymbolNames[$0.value] != nil }) else {
            return Text(raw).font(font).foregroundStyle(color)
        }
        var result = Text("")
        var buffer = ""
        for ch in raw {
            let scalars = ch.unicodeScalars
            if scalars.count == 1, let v = scalars.first?.value, let sym = TspPalette.nerdSymbolNames[v] {
                if !buffer.isEmpty {
                    result = result + Text(buffer).font(font).foregroundStyle(color)
                    buffer.removeAll(keepingCapacity: true)
                }
                let iconColor = (v == 0xF0EB) ? skill : color
                result = result + Text(Image(systemName: sym)).font(font).foregroundStyle(iconColor)
            } else {
                buffer.append(ch)
            }
        }
        if !buffer.isEmpty {
            result = result + Text(buffer).font(font).foregroundStyle(color)
        }
        return result
    }

    /// Formats a TSP styled-span array (`[{t, s, href?}]`) into a SwiftUI `Text`, honoring
    /// `TspPalette.tokenColor`, `strong`/`em`/`code`/`mono`/`hide`, and PUA-to-SF-Symbol replacement.
    static func styledSpansText(
        _ spans: [TspValue],
        baseSize: CGFloat = 15,
        baseColor: Color = fg,
        defaultWeight: UIFont.Weight = .regular
    ) -> Text {
        var result = Text("")
        var hasContent = false
        for (idx, span) in spans.enumerated() {
            guard let obj = span.objectValue,
                  let text = obj["t"]?.stringValue, !text.isEmpty else { continue }
            let tokens = (obj["s"]?.stringValue ?? "").split(separator: " ").map(String.init)
            if tokens.contains("hide") { continue }

            var fgColor = baseColor
            var isStrong = false
            var isItalic = false
            var isMono = false
            var isIcon = false
            for tok in tokens {
                if tok.hasSuffix("Bg") { continue }
                if let c = tokenColor(tok) { fgColor = c }
                switch tok {
                case "strong": isStrong = true
                case "em": isItalic = true
                case "code", "mono", "key", "path": isMono = true
                case "icon": isIcon = true; isMono = true
                default: break
                }
            }

            let weight: UIFont.Weight = isStrong ? .semibold : defaultWeight
            var font = isMono
                ? monoFont(size: max(11, baseSize - 1), weight: weight)
                : bodyFont(size: baseSize, weight: weight)
            if isItalic {
                font = font.italic()
            }

            var rendered = isIcon && idx < spans.count - 1 ? "\(text) " : text
            if isIcon && hasContent && !rendered.hasPrefix(" ") {
                rendered = " " + rendered
            }
            result = result + richText(rendered, font: font, color: fgColor)
            hasContent = true
        }
        return result
    }

    /// Formats inline markdown (`code`, **bold**, *italic*, links) with shared palette colors.
    static func inlineMarkdownText(
        _ raw: String,
        size: CGFloat = 15,
        color: Color = fg,
        weight: UIFont.Weight = .regular
    ) -> Text {
        let baseFont = bodyFont(size: size, weight: weight)
        guard !raw.isEmpty else { return Text("") }
        if raw.unicodeScalars.contains(where: { TspPalette.nerdSymbolNames[$0.value] != nil }) {
            return richText(raw, font: baseFont, color: color)
        }
        if var attributed = try? AttributedString(
            markdown: raw,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            for run in attributed.runs {
                if let intent = run.inlinePresentationIntent, intent.contains(.code) {
                    attributed[run.range].foregroundColor = code
                    attributed[run.range].font = monoFont(size: max(11, size - 1))
                } else if run.link != nil {
                    attributed[run.range].foregroundColor = link
                }
            }
            return Text(attributed)
                .font(baseFont)
                .foregroundStyle(color)
        }
        return Text(raw).font(baseFont).foregroundStyle(color)
    }

    /// Syntax-highlights source code using the shared `TspSyntaxHighlighter` into a SwiftUI `AttributedString`.
    static func highlightedCode(
        _ codeText: String,
        lang: String?,
        path: String? = nil,
        fontSize: CGFloat = 12.5
    ) -> AttributedString {
        let font = TspPalette.withNerdFallback(UIFont.monospacedSystemFont(ofSize: fontSize, weight: .regular))
        let attr = NSMutableAttributedString(
            string: codeText,
            attributes: [
                .font: font,
                .foregroundColor: TspPalette.fg,
            ]
        )
        if let language = TspSyntaxHighlighter.language(lang: lang, path: path) {
            let spans = TspSyntaxHighlighter.spans(for: codeText, language: language)
            TspSyntaxHighlighter.apply(spans, to: attr)
        }
        return AttributedString(attr)
    }
}

/// Host tint colors matching macOS `TabBarPalette` (same FNV-1a host hash and OKLCH hue rotation)
/// so every host has the exact same color identity on iOS and macOS.
enum HostTintPalette {
    static let tintCount = 8

    static func tint(forHost host: String) -> Int {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in host.lowercased().utf8 {
            hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01b3
        }
        return Int(hash % UInt64(tintCount))
    }

    static func barBackground(forHost host: String) -> Color {
        tinted[tint(forHost: host)][0]
    }

    static func badgeBackground(forHost host: String) -> Color {
        tinted[tint(forHost: host)][1]
    }

    static func border(forHost host: String) -> Color {
        tinted[tint(forHost: host)][2]
    }

    static func accent(forHost host: String) -> Color {
        tinted[tint(forHost: host)][3]
    }

    /// Tint 0 red anchors matching `TabBarPalette.red` (bar, activeTab/badge, contentSeparator/border)
    /// plus a brighter foreground icon accent at the same OKLCH hue.
    private static let red: [(Int, Int, Int)] = [
        (0x24, 0x0c, 0x0c),
        (0x4d, 0x1c, 0x1c),
        (0x5c, 0x24, 0x24),
        (0xd9, 0x5c, 0x5c),
    ]

    private static let tinted: [[Color]] = (0..<tintCount).map { tint in
        let rotation = Double(tint) * 2 * .pi / Double(tintCount)
        return red.map { hueRotated($0, by: rotation) }
    }

    private static func hueRotated(_ srgb: (Int, Int, Int), by rotation: Double) -> Color {
        let (l, a, b) = oklab(fromLinear: (linear(srgb.0), linear(srgb.1), linear(srgb.2)))
        let chroma = (a * a + b * b).squareRoot()
        let hue = atan2(b, a) + rotation
        func atChroma(_ c: Double) -> (Double, Double, Double) {
            linearRGB(fromOklab: (l, c * cos(hue), c * sin(hue)))
        }
        func inGamut(_ rgb: (Double, Double, Double)) -> Bool {
            [rgb.0, rgb.1, rgb.2].allSatisfy { $0 >= -1e-6 && $0 <= 1 + 1e-6 }
        }
        var rgb = atChroma(chroma)
        if !inGamut(rgb) {
            var low = 0.0, high = chroma
            for _ in 0..<24 {
                let mid = (low + high) / 2
                if inGamut(atChroma(mid)) { low = mid } else { high = mid }
            }
            rgb = atChroma(low)
        }
        return Color(
            .sRGB,
            red: gamma(rgb.0),
            green: gamma(rgb.1),
            blue: gamma(rgb.2),
            opacity: 1.0
        )
    }

    private static func linear(_ component: Int) -> Double {
        let c = Double(component) / 255.0
        return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
    }

    private static func gamma(_ c: Double) -> Double {
        let clamped = min(max(c, 0), 1)
        return clamped <= 0.0031308 ? 12.92 * clamped : 1.055 * pow(clamped, 1 / 2.4) - 0.055
    }

    private static func oklab(fromLinear rgb: (Double, Double, Double)) -> (Double, Double, Double) {
        let l = cbrt(0.4122214708 * rgb.0 + 0.5363325363 * rgb.1 + 0.0514459929 * rgb.2)
        let m = cbrt(0.2119034982 * rgb.0 + 0.6806995451 * rgb.1 + 0.1073969566 * rgb.2)
        let s = cbrt(0.0883024619 * rgb.0 + 0.2817188376 * rgb.1 + 0.6299787005 * rgb.2)
        return (
            0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
            1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
            0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s
        )
    }

    private static func linearRGB(fromOklab lab: (Double, Double, Double)) -> (Double, Double, Double) {
        let l = pow(lab.0 + 0.3963377774 * lab.1 + 0.2158037573 * lab.2, 3)
        let m = pow(lab.0 - 0.1055613458 * lab.1 - 0.0638541728 * lab.2, 3)
        let s = pow(lab.0 - 0.0894841775 * lab.1 - 1.2914855480 * lab.2, 3)
        return (
            4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
            -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
            -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s
        )
    }
}
