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

    /// Replaces Nerd Font PUA dollar/subscription glyphs (`U+F067A`, `U+F155`) that `omp` emits
    /// in cost/usage chips with a plain ASCII `$` so they render cleanly in standard system fonts.
    static func normalizeCurrencyGlyphs(_ raw: String) -> String {
        guard raw.unicodeScalars.contains(where: { $0.value == 0xF067A || $0.value == 0xF155 }) else {
            return raw
        }
        return raw
            .replacingOccurrences(of: "\u{F067A} ", with: "$")
            .replacingOccurrences(of: "\u{F067A}", with: "$")
            .replacingOccurrences(of: "\u{F155} ", with: "$")
            .replacingOccurrences(of: "\u{F155}", with: "$")
    }

    /// Renders text while replacing Nerd Font PUA codepoints (`TspPalette.nerdSymbolNames`) with
    /// native SF Symbols so omp icons never appear as `[?]` tofu boxes on iOS.
    static func richText(
        _ raw: String,
        font: Font = bodyFont(),
        color: Color = fg
    ) -> Text {
        let normalized = normalizeCurrencyGlyphs(raw)
        guard normalized.unicodeScalars.contains(where: { TspPalette.nerdSymbolNames[$0.value] != nil }) else {
            return Text(normalized).font(font).foregroundStyle(color)
        }
        var result = Text("")
        var buffer = ""
        for ch in normalized {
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

