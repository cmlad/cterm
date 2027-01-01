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

    private struct FontCacheKey: Hashable {
        let kind: UInt8
        let sizeTenths: Int
        let weightRaw: CGFloat
    }

    @MainActor private static var fontCache: [FontCacheKey: Font] = [:]

    @MainActor
    private static func cachedFont(kind: UInt8, size: CGFloat, weight: UIFont.Weight, make: () -> UIFont) -> Font {
        let key = FontCacheKey(kind: kind, sizeTenths: Int((size * 10).rounded()), weightRaw: weight.rawValue)
        if let hit = fontCache[key] { return hit }
        let built = Font(make())
        if fontCache.count > 128 { fontCache.removeAll(keepingCapacity: true) }
        fontCache[key] = built
        return built
    }

    @MainActor
    static func bodyFont(size: CGFloat = 15, weight: UIFont.Weight = .regular) -> Font {
        cachedFont(kind: 0, size: size, weight: weight) {
            TspPalette.unscaledBodyFont(size: size, weight: weight)
        }
    }

    @MainActor
    static func systemFont(size: CGFloat = 17, weight: UIFont.Weight = .regular) -> Font {
        cachedFont(kind: 1, size: size, weight: weight) {
            TspPalette.withNerdFallback(UIFont.systemFont(ofSize: size, weight: weight))
        }
    }

    @MainActor
    static func monoFont(size: CGFloat = 13, weight: UIFont.Weight = .regular) -> Font {
        cachedFont(kind: 2, size: size, weight: weight) {
            TspPalette.withNerdFallback(UIFont.monospacedSystemFont(ofSize: size, weight: weight))
        }
    }

    @MainActor
    static func digitFont(size: CGFloat = 13, weight: UIFont.Weight = .regular) -> Font {
        cachedFont(kind: 3, size: size, weight: weight) {
            UIFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
        }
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

    /// Applies `.link` attributes for every unlinked bare URL in `attributed`.
    static func applyDetectedURLs(
        to attributed: inout AttributedString,
        preserveColor: Bool = false
    ) {
        let plain = String(attributed.characters)
        let matches = TspTextFormatter.detectedURLs(in: plain)
        guard !matches.isEmpty else { return }
        for match in matches {
            let startOffset = plain.distance(from: plain.startIndex, to: match.range.lowerBound)
            let length = plain.distance(from: match.range.lowerBound, to: match.range.upperBound)
            let lower = attributed.characters.index(attributed.startIndex, offsetBy: startOffset)
            let upper = attributed.characters.index(lower, offsetBy: length)
            let subrange = lower..<upper
            if attributed[subrange].runs.contains(where: { $0.link != nil }) { continue }
            attributed[subrange].link = match.url
            if preserveColor {
                attributed[subrange].underlineStyle = .single
            } else {
                attributed[subrange].foregroundColor = link
            }
        }
    }

    /// Returns an `AttributedString` with bare URLs annotated as `.link` runs.
    static func linkifiedAttributedString(
        _ text: String,
        preserveColor: Bool = false
    ) -> AttributedString {
        var attributed = AttributedString(text)
        applyDetectedURLs(to: &attributed, preserveColor: preserveColor)
        return attributed
    }

    /// Renders `text` with any bare URLs (`http://`, `https://`, `file://`, `www.`) converted into
    /// clickable SwiftUI `AttributedString` link runs.
    static func linkifiedText(
        _ text: String,
        font: Font,
        color: Color,
        strikethrough: Bool = false,
        preserveColor: Bool = false
    ) -> Text {
        let matches = TspTextFormatter.detectedURLs(in: text)
        if matches.isEmpty {
            var t = Text(text).font(font).foregroundStyle(color)
            if strikethrough { t = t.strikethrough(true, color: color) }
            return t
        }
        let attributed = linkifiedAttributedString(text, preserveColor: preserveColor)
        var t = Text(attributed).font(font).foregroundStyle(color)
        if strikethrough { t = t.strikethrough(true, color: color) }
        return t
    }

    /// Renders text while translating Nerd Font PUA currency glyphs (`U+F067A` → struck-through
    /// `$amount`, `U+F155` → `$`) and replacing `TspPalette.nerdSymbolNames` with native SF Symbols
    /// so omp icons never appear as `[?]` tofu boxes on iOS.
    static func richText(
        _ raw: String,
        font: Font = bodyFont(),
        color: Color = fg
    ) -> Text {
        let runs = TspTextFormatter.currencyRuns(from: raw)
        let hasNerd = raw.unicodeScalars.contains(where: { TspPalette.nerdSymbolNames[$0.value] != nil })
        if runs.count == 1, !runs[0].strikethrough, !hasNerd {
            return linkifiedText(runs[0].text, font: font, color: color)
        }
        var result = Text("")
        for run in runs {
            let styled: (String) -> Text = { segment in
                linkifiedText(segment, font: font, color: color, strikethrough: run.strikethrough)
            }
            guard hasNerd else {
                result = result + styled(run.text)
                continue
            }
            var buffer = ""
            for ch in run.text {
                let scalars = ch.unicodeScalars
                if scalars.count == 1, let v = scalars.first?.value, let sym = TspPalette.nerdSymbolNames[v] {
                    if !buffer.isEmpty {
                        result = result + styled(buffer)
                        buffer.removeAll(keepingCapacity: true)
                    }
                    let iconColor = (v == 0xF0EB) ? skill : color
                    result = result + Text(Image(systemName: sym)).font(font).foregroundStyle(iconColor)
                } else {
                    buffer.append(ch)
                }
            }
            if !buffer.isEmpty {
                result = result + styled(buffer)
            }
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
            var isStrike = false
            for tok in tokens {
                if tok.hasSuffix("Bg") { continue }
                if let c = tokenColor(tok) { fgColor = c }
                switch tok {
                case "strong": isStrong = true
                case "em": isItalic = true
                case "code", "mono", "key", "path": isMono = true
                case "icon": isIcon = true; isMono = true
                case "strike": isStrike = true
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
            var piece: Text
            if let href = obj["href"]?.stringValue, !href.isEmpty, let url = URL(string: href) {
                var linked = AttributedString(rendered)
                linked.link = url
                linked.foregroundColor = (fgColor == baseColor) ? link : fgColor
                piece = Text(linked).font(font)
            } else {
                piece = richText(rendered, font: font, color: fgColor)
            }
            if isStrike {
                piece = piece.strikethrough(true, color: fgColor)
            }
            result = result + piece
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
        if TspTextFormatter.containsCurrencyGlyph(raw)
            || raw.unicodeScalars.contains(where: { TspPalette.nerdSymbolNames[$0.value] != nil }) {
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
            applyDetectedURLs(to: &attributed)
            return Text(attributed)
                .font(baseFont)
                .foregroundStyle(color)
        }
        return linkifiedText(raw, font: baseFont, color: color)
    }

    private final class HighlightBox: NSObject {
        let value: AttributedString
        init(_ value: AttributedString) { self.value = value }
    }

    @MainActor
    private static let highlightCache: NSCache<NSString, HighlightBox> = {
        let cache = NSCache<NSString, HighlightBox>()
        cache.countLimit = 256
        cache.totalCostLimit = 8 * 1024 * 1024
        return cache
    }()

    /// Syntax-highlights source code using the shared `TspSyntaxHighlighter` into a SwiftUI `AttributedString`.
    @MainActor
    static func highlightedCode(
        _ codeText: String,
        lang: String?,
        path: String? = nil,
        fontSize: CGFloat = 12.5
    ) -> AttributedString {
        let shouldCache = codeText.utf8.count <= 65_536
        let key: NSString? = shouldCache
            ? "\(lang ?? "")\u{1}\(path ?? "")\u{1}\(Int((fontSize * 10).rounded()))\u{1}\(codeText)" as NSString
            : nil
        if let key, let cached = highlightCache.object(forKey: key) {
            return cached.value
        }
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
        TspTextFormatter.applyDetectedURLs(to: attr, underline: true)
        let built = AttributedString(attr)
        if let key {
            highlightCache.setObject(HighlightBox(built), forKey: key, cost: max(1, codeText.utf8.count))
        }
        return built
    }
}

