import CoreText
import GhosttyVt
import SwiftUI
import UIKit

struct GhosttyTerminalView: UIViewRepresentable {
    let pane: IosPaneModel
    let revision: UInt64
    let onResize: (MuxPaneSize) -> Void

    func makeUIView(context: Context) -> GhosttyTerminalUIView {
        let view = GhosttyTerminalUIView()
        view.configure(pane: pane, onResize: onResize)
        return view
    }

    func updateUIView(_ uiView: GhosttyTerminalUIView, context: Context) {
        uiView.configure(pane: pane, onResize: onResize)
        uiView.setNeedsDisplay()
    }
}

final class GhosttyTerminalUIView: UIView, UIKeyInput {
    private weak var pane: IosPaneModel?
    private var onResize: ((MuxPaneSize) -> Void)?
    private nonisolated(unsafe) var keyEncoder: GhosttyKeyEncoder?
    private nonisolated(unsafe) var rowIterator: GhosttyRenderStateRowIterator?
    private nonisolated(unsafe) var rowCells: GhosttyRenderStateRowCells?

    private let baseFont = TspPalette.withNerdFallback(UIFont.monospacedSystemFont(ofSize: 12, weight: .regular))
    private let boldFont = TspPalette.withNerdFallback(UIFont.monospacedSystemFont(ofSize: 12, weight: .bold))
    private let italicFont = TspPalette.italicFont(TspPalette.withNerdFallback(UIFont.monospacedSystemFont(ofSize: 12, weight: .regular)))
    private let boldItalicFont = TspPalette.italicFont(TspPalette.withNerdFallback(UIFont.monospacedSystemFont(ofSize: 12, weight: .bold)))
    private var cellWidth: CGFloat = 8
    private var cellHeight: CGFloat = 17
    private var fontAscent: CGFloat = 13
    private var lastReportedSize: MuxPaneSize?
    private var scrollAccumulator: CGFloat = 0
    private var stickyCtrl = false
    private var stickyAlt = false
    private var stickyShift = false

    private lazy var accessoryBar: TerminalAccessoryBar = {
        let bar = TerminalAccessoryBar(frame: CGRect(x: 0, y: 0, width: 320, height: 42))
        bar.onSendKey = { [weak self] key in
            self?.sendSpecialKey(key)
        }
        bar.onToggleCtrl = { [weak self] enabled in
            self?.stickyCtrl = enabled
        }
        bar.onToggleAlt = { [weak self] enabled in
            self?.stickyAlt = enabled
        }
        bar.onToggleShift = { [weak self] enabled in
            self?.stickyShift = enabled
        }
        bar.onDismissKeyboard = { [weak self] in
            self?.resignFirstResponder()
        }
        return bar
    }()

    private func clearStickyModifiers() {
        if stickyCtrl {
            stickyCtrl = false
            accessoryBar.setCtrlActive(false)
        }
        if stickyAlt {
            stickyAlt = false
            accessoryBar.setAltActive(false)
        }
        if stickyShift {
            stickyShift = false
            accessoryBar.setShiftActive(false)
        }
    }

    override var inputAccessoryView: UIView? { pane?.isExited == true ? nil : accessoryBar }
    override var canBecomeFirstResponder: Bool { pane?.isExited != true }
    var hasText: Bool { true }
    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    var keyboardAppearance: UIKeyboardAppearance = .dark

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor(red: 0.08, green: 0.09, blue: 0.11, alpha: 1.0)
        isOpaque = true
        contentMode = .redraw
        computeCellMetrics()

        var enc: GhosttyKeyEncoder?
        if ghostty_key_encoder_new(nil, &enc) == GHOSTTY_SUCCESS {
            keyEncoder = enc
        }
        var iter: GhosttyRenderStateRowIterator?
        if ghostty_render_state_row_iterator_new(nil, &iter) == GHOSTTY_SUCCESS {
            rowIterator = iter
        }
        var cells: GhosttyRenderStateRowCells?
        if ghostty_render_state_row_cells_new(nil, &cells) == GHOSTTY_SUCCESS {
            rowCells = cells
        }

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap))
        addGestureRecognizer(tap)

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.delegate = self
        addGestureRecognizer(pan)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let keyEncoder { ghostty_key_encoder_free(keyEncoder) }
        if let rowIterator { ghostty_render_state_row_iterator_free(rowIterator) }
        if let rowCells { ghostty_render_state_row_cells_free(rowCells) }
    }

    func configure(pane: IosPaneModel, onResize: @escaping (MuxPaneSize) -> Void) {
        let changed = self.pane !== pane
        self.pane = pane
        self.onResize = onResize
        if pane.isExited, isFirstResponder {
            resignFirstResponder()
        }
        if changed {
            lastReportedSize = nil
            reportGridSizeIfNeeded()
        }
    }

    private func computeCellMetrics() {
        let ctFont = baseFont as CTFont
        let glyph = CTFontGetGlyphWithName(ctFont, "M" as CFString)
        var advance = CGSize.zero
        if glyph != 0 {
            var g = glyph
            CTFontGetAdvancesForGlyphs(ctFont, .horizontal, &g, &advance, 1)
        }
        cellWidth = max(6, ceil(advance.width > 0 ? advance.width : ("M" as NSString).size(withAttributes: [.font: baseFont]).width))
        fontAscent = ceil(CTFontGetAscent(ctFont))
        let descent = ceil(CTFontGetDescent(ctFont))
        let leading = ceil(CTFontGetLeading(ctFont))
        cellHeight = max(12, fontAscent + descent + leading + 2)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        reportGridSizeIfNeeded()
    }

    static func glyphPositions(startCol: Int, count: Int, cellWidth: CGFloat) -> [CGPoint] {
        (0..<count).map { offset in
            CGPoint(x: CGFloat(startCol + offset) * cellWidth, y: 0)
        }
    }

    private func reportGridSizeIfNeeded() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let cols = UInt16(max(10, Int(floor(bounds.width / cellWidth))))
        let rows = UInt16(max(4, Int(floor(bounds.height / cellHeight))))
        let scale = max(1, window?.screen.scale ?? traitCollection.displayScale)
        let size = MuxPaneSize(
            rows: rows,
            columns: cols,
            cellWidthPixels: UInt16(max(1, Int((cellWidth * scale).rounded()))),
            cellHeightPixels: UInt16(max(1, Int((cellHeight * scale).rounded()))),
            cellWidthPoints: Double(cellWidth),
            cellHeightPoints: Double(cellHeight)
        )
        if size != lastReportedSize {
            lastReportedSize = size
            onResize?(size)
        }
    }

    // MARK: - Rendering

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        guard let pane,
              let terminal = pane.terminal,
              let renderState = pane.renderState,
              let rowIterator,
              let rowCells else {
            ctx.setFillColor(backgroundColor?.cgColor ?? UIColor.black.cgColor)
            ctx.fill(rect)
            return
        }

        guard ghostty_render_state_update(renderState, terminal) == GHOSTTY_SUCCESS else {
            ctx.setFillColor(backgroundColor?.cgColor ?? UIColor.black.cgColor)
            ctx.fill(rect)
            return
        }
        defer { _ = ghostty_render_state_clean(renderState) }

        var defaultBg = GhosttyColorRgb(r: 20, g: 23, b: 28)
        var defaultFg = GhosttyColorRgb(r: 229, g: 233, b: 240)
        _ = ghostty_render_state_get(renderState, GHOSTTY_RENDER_STATE_DATA_COLOR_BACKGROUND, &defaultBg)
        _ = ghostty_render_state_get(renderState, GHOSTTY_RENDER_STATE_DATA_COLOR_FOREGROUND, &defaultFg)

        let defaultBgColor = UIColor(
            red: CGFloat(defaultBg.r) / 255.0,
            green: CGFloat(defaultBg.g) / 255.0,
            blue: CGFloat(defaultBg.b) / 255.0,
            alpha: 1.0
        )
        let defaultFgColor = UIColor(
            red: CGFloat(defaultFg.r) / 255.0,
            green: CGFloat(defaultFg.g) / 255.0,
            blue: CGFloat(defaultFg.b) / 255.0,
            alpha: 1.0
        )

        ctx.setFillColor(defaultBgColor.cgColor)
        ctx.fill(rect)

        var iterPtr: GhosttyRenderStateRowIterator? = rowIterator
        guard ghostty_render_state_get(renderState, GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR, &iterPtr) == GHOSTTY_SUCCESS else {
            return
        }

        struct CellRun {
            var startCol: Int
            var text: String
            var isAscii: Bool
            var isBold: Bool
            var isItalic: Bool
            var isFaint: Bool
            var isUnderline: Bool
            var isStrikethrough: Bool
            var fgKey: UInt32
            var fgColor: UIColor
        }

        var colorCache: [UInt32: UIColor] = [:]
        func cachedColor(_ rgb: GhosttyColorRgb) -> (UInt32, UIColor) {
            let key = (UInt32(rgb.r) << 16) | (UInt32(rgb.g) << 8) | UInt32(rgb.b)
            if let existing = colorCache[key] { return (key, existing) }
            let color = UIColor(
                red: CGFloat(rgb.r) / 255.0,
                green: CGFloat(rgb.g) / 255.0,
                blue: CGFloat(rgb.b) / 255.0,
                alpha: 1.0
            )
            colorCache[key] = color
            return (key, color)
        }
        let defaultFgKey = (UInt32(defaultFg.r) << 16) | (UInt32(defaultFg.g) << 8) | UInt32(defaultFg.b)
        colorCache[defaultFgKey] = defaultFgColor

        var rowIdx = 0
        var codepoints = [UInt32](repeating: 0, count: 16)
        var runs: [CellRun] = []
        while ghostty_render_state_row_iterator_next(rowIterator) {
            let rowY = CGFloat(rowIdx) * cellHeight
            if rowY > bounds.height { break }

            var cellsPtr: GhosttyRenderStateRowCells? = rowCells
            if ghostty_render_state_row_get(rowIterator, GHOSTTY_RENDER_STATE_ROW_DATA_CELLS, &cellsPtr) == GHOSTTY_SUCCESS {
                runs.removeAll(keepingCapacity: true)
                var colIdx = 0
                while ghostty_render_state_row_cells_next(rowCells) {
                    let cellX = CGFloat(colIdx) * cellWidth
                    if cellX > bounds.width { break }

                    var bg = GhosttyColorRgb(r: 0, g: 0, b: 0)
                    if ghostty_render_state_row_cells_get(rowCells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_BG_COLOR, &bg) == GHOSTTY_SUCCESS {
                        let (_, bgColor) = cachedColor(bg)
                        ctx.setFillColor(bgColor.cgColor)
                        ctx.fill(CGRect(x: cellX, y: rowY, width: cellWidth, height: cellHeight))
                    }

                    var gLen: UInt32 = 0
                    if ghostty_render_state_row_cells_get(rowCells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_LEN, &gLen) == GHOSTTY_SUCCESS,
                       gLen > 0 {
                        if Int(gLen) > codepoints.count {
                            codepoints = [UInt32](repeating: 0, count: Int(gLen))
                        }
                        let got = codepoints.withUnsafeMutableBufferPointer { buf in
                            ghostty_render_state_row_cells_get(rowCells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_BUF, buf.baseAddress)
                        }
                        if got == GHOSTTY_SUCCESS {
                            var str = ""
                            str.unicodeScalars.reserveCapacity(Int(gLen))
                            for i in 0..<Int(gLen) {
                                if let scalar = UnicodeScalar(codepoints[i]) {
                                    str.unicodeScalars.append(scalar)
                                }
                            }
                            if !str.isEmpty && str != " " {
                                var fg = defaultFg
                                let hasFg = ghostty_render_state_row_cells_get(rowCells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_FG_COLOR, &fg) == GHOSTTY_SUCCESS
                                let (fgKey, fgColor) = hasFg ? cachedColor(fg) : (defaultFgKey, defaultFgColor)

                                var hasStyle = false
                                var style = GhosttyStyle()
                                ghostty_style_default(&style)
                                var isBold = false
                                var isItalic = false
                                var isFaint = false
                                var isUnderline = false
                                var isStrikethrough = false
                                if ghostty_render_state_row_cells_get(rowCells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_HAS_STYLING, &hasStyle) == GHOSTTY_SUCCESS,
                                   hasStyle,
                                   ghostty_render_state_row_cells_get(rowCells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_STYLE, &style) == GHOSTTY_SUCCESS {
                                    isBold = style.bold
                                    isItalic = style.italic
                                    isFaint = style.faint
                                    isUnderline = style.underline != 0
                                    isStrikethrough = style.strikethrough
                                    if style.invisible { continue }
                                }

                                // Batch contiguous single-column ASCII runs sharing style and color.
                                let isAscii = (str.count == 1 && str.utf8.count == 1)
                                if let lastIdx = runs.indices.last,
                                   isAscii,
                                   runs[lastIdx].isAscii,
                                   runs[lastIdx].startCol + runs[lastIdx].text.count == colIdx,
                                   runs[lastIdx].isBold == isBold,
                                   runs[lastIdx].isItalic == isItalic,
                                   runs[lastIdx].isFaint == isFaint,
                                   runs[lastIdx].isUnderline == isUnderline,
                                   runs[lastIdx].isStrikethrough == isStrikethrough,
                                   runs[lastIdx].fgKey == fgKey {
                                    runs[lastIdx].text.append(str)
                                } else {
                                    runs.append(CellRun(
                                        startCol: colIdx,
                                        text: str,
                                        isAscii: isAscii,
                                        isBold: isBold,
                                        isItalic: isItalic,
                                        isFaint: isFaint,
                                        isUnderline: isUnderline,
                                        isStrikethrough: isStrikethrough,
                                        fgKey: fgKey,
                                        fgColor: isFaint ? fgColor.withAlphaComponent(0.6) : fgColor
                                    ))
                                }
                            }
                        }
                    }
                    colIdx += 1
                }

                if !runs.isEmpty {
                    ctx.saveGState()
                    ctx.textMatrix = .identity
                    ctx.translateBy(x: 0, y: rowY + fontAscent)
                    ctx.scaleBy(x: 1, y: -1)
                    for run in runs {
                        let font: UIFont = switch (run.isBold, run.isItalic) {
                        case (true, true): boldItalicFont
                        case (true, false): boldFont
                        case (false, true): italicFont
                        case (false, false): baseFont
                        }
                        let ctFont = font as CTFont
                        let utf16 = Array(run.text.utf16)
                        // Reset textMatrix before every run: CTLineDraw advances textPosition (textMatrix.tx),
                        // and CTFontDrawGlyphs adds positions[] on top of textMatrix, which otherwise double-shifts
                        // any ASCII run drawn after a non-ASCII glyph (e.g. PS1 symbols before `~/path`).
                        ctx.textMatrix = .identity
                        var drewGlyphs = false
                        if run.isAscii, !utf16.isEmpty {
                            var glyphs = [CGGlyph](repeating: 0, count: utf16.count)
                            if CTFontGetGlyphsForCharacters(ctFont, utf16, &glyphs, utf16.count) {
                                let positions = Self.glyphPositions(
                                    startCol: run.startCol,
                                    count: utf16.count,
                                    cellWidth: cellWidth
                                )
                                ctx.setFillColor(run.fgColor.cgColor)
                                CTFontDrawGlyphs(ctFont, glyphs, positions, utf16.count, ctx)
                                drewGlyphs = true
                            }
                        }
                        if !drewGlyphs {
                            let attr = NSAttributedString(string: run.text, attributes: [
                                .font: font,
                                .foregroundColor: run.fgColor,
                            ])
                            let line = CTLineCreateWithAttributedString(attr)
                            ctx.textPosition = CGPoint(x: CGFloat(run.startCol) * cellWidth, y: 0)
                            CTLineDraw(line, ctx)
                        }
                        if run.isUnderline || run.isStrikethrough {
                            let runX = CGFloat(run.startCol) * cellWidth
                            let runW = CGFloat(max(1, run.isAscii ? utf16.count : 1)) * cellWidth
                            ctx.setFillColor(run.fgColor.cgColor)
                            if run.isUnderline {
                                ctx.fill(CGRect(x: runX, y: -2, width: runW, height: 1))
                            }
                            if run.isStrikethrough {
                                ctx.fill(CGRect(x: runX, y: fontAscent * 0.35, width: runW, height: 1))
                            }
                        }
                    }
                    ctx.restoreGState()
                }
            }
            rowIdx += 1
        }

        // Draw cursor if visible in viewport.
        var cursorVisible = false
        var cursorInViewport = false
        _ = ghostty_render_state_get(renderState, GHOSTTY_RENDER_STATE_DATA_CURSOR_VISIBLE, &cursorVisible)
        _ = ghostty_render_state_get(renderState, GHOSTTY_RENDER_STATE_DATA_CURSOR_VIEWPORT_HAS_VALUE, &cursorInViewport)
        if cursorVisible && cursorInViewport {
            var cx: UInt16 = 0
            var cy: UInt16 = 0
            _ = ghostty_render_state_get(renderState, GHOSTTY_RENDER_STATE_DATA_CURSOR_VIEWPORT_X, &cx)
            _ = ghostty_render_state_get(renderState, GHOSTTY_RENDER_STATE_DATA_CURSOR_VIEWPORT_Y, &cy)
            let cursorRect = CGRect(
                x: CGFloat(cx) * cellWidth,
                y: CGFloat(cy) * cellHeight,
                width: cellWidth,
                height: cellHeight
            )
            ctx.setFillColor(defaultFgColor.withAlphaComponent(0.65).cgColor)
            ctx.fill(cursorRect)
        }
    }

    // MARK: - Gestures

    @objc private func handleTap() {
        _ = becomeFirstResponder()
    }

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        let translation = gesture.translation(in: self)
        let velocity = gesture.velocity(in: self)
        if isFirstResponder && (translation.y > 0 || (gesture.state == .began && velocity.y > 0)) {
            resignFirstResponder()
        }
        gesture.setTranslation(.zero, in: self)
        scrollAccumulator += translation.y
        let rows = Int32(scrollAccumulator / cellHeight)
        if rows != 0 {
            scrollAccumulator -= CGFloat(rows) * cellHeight
            // Dragging down reveals earlier scrollback (negative delta).
            pane?.scrollViewport(deltaRows: -rows)
        }
        if gesture.state == .ended || gesture.state == .cancelled {
            scrollAccumulator = 0
        }
    }

    // MARK: - UIKeyInput & Hardware Keyboard

    func insertText(_ text: String) {
        if text == "\n" {
            if stickyCtrl || stickyAlt || stickyShift {
                sendSpecialKey(GHOSTTY_KEY_ENTER)
            } else {
                pane?.sendTerminalInput(Data([0x0D]))
            }
            return
        }

        let ctrl = stickyCtrl
        let alt = stickyAlt
        let shift = stickyShift
        if ctrl || alt || shift {
            clearStickyModifiers()
        }

        if ctrl, text.count == 1, let ascii = text.lowercased().utf8.first,
           ascii >= UInt8(ascii: "a"), ascii <= UInt8(ascii: "z") {
            let ctrlByte = ascii - UInt8(ascii: "a") + 1
            let payload = alt ? Data([0x1B, ctrlByte]) : Data([ctrlByte])
            pane?.sendTerminalInput(payload)
            return
        }

        let effectiveText = shift ? text.uppercased() : text
        if alt {
            var payload = Data([0x1B])
            payload.append(contentsOf: effectiveText.utf8)
            pane?.sendTerminalInput(payload)
            return
        }

        pane?.sendTerminalInput(Data(effectiveText.utf8))
    }

    func deleteBackward() {
        pane?.sendTerminalInput(Data([0x7F]))
    }

    override func paste(_ sender: Any?) {
        guard let pane, !pane.isExited, let str = UIPasteboard.general.string, !str.isEmpty else { return }
        switch pane.encodePaste(str, allowUnsafe: false) {
        case .encoded(let data):
            pane.sendTerminalInput(data)
        case .requiresConfirmation:
            confirmUnsafePaste(str)
        case .failed:
            // Never fall back to sending raw unencoded clipboard bytes.
            break
        }
    }

    private func confirmUnsafePaste(_ text: String) {
        guard let presenter = nearestViewController() else { return }
        let alert = UIAlertController(
            title: "Paste multi-line text?",
            message: "Bracketed paste is off. This text contains newlines or control characters that may run commands immediately.",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Paste", style: .destructive) { [weak self] _ in
            guard let pane = self?.pane else { return }
            if case .encoded(let data) = pane.encodePaste(text, allowUnsafe: true) {
                pane.sendTerminalInput(data)
            }
        })
        presenter.present(alert, animated: true)
    }

    private func nearestViewController() -> UIViewController? {
        var responder: UIResponder? = self
        while let current = responder {
            if let vc = current as? UIViewController { return vc }
            responder = current.next
        }
        return window?.rootViewController
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var handled = false
        for press in presses {
            guard let key = press.key else { continue }
            if let encoded = encodeHardwareKey(key) {
                pane?.sendTerminalInput(encoded)
                handled = true
            }
        }
        if !handled {
            super.pressesBegan(presses, with: event)
        }
    }

    private func sendSpecialKey(_ key: GhosttyKey) {
        guard let pane, let terminal = pane.terminal, let keyEncoder else { return }
        ghostty_key_encoder_setopt_from_terminal(keyEncoder, terminal)
        var event: GhosttyKeyEvent?
        guard ghostty_key_event_new(nil, &event) == GHOSTTY_SUCCESS, let event else { return }
        defer { ghostty_key_event_free(event) }
        ghostty_key_event_set_action(event, GHOSTTY_KEY_ACTION_PRESS)
        ghostty_key_event_set_key(event, key)
        var mods: GhosttyMods = 0
        if stickyCtrl { mods |= GhosttyMods(GHOSTTY_MODS_CTRL) }
        if stickyAlt { mods |= GhosttyMods(GHOSTTY_MODS_ALT) }
        if stickyShift { mods |= GhosttyMods(GHOSTTY_MODS_SHIFT) }
        if mods != 0 {
            clearStickyModifiers()
        }
        ghostty_key_event_set_mods(event, mods)

        var buf = [CChar](repeating: 0, count: 64)
        var written: Int = 0
        let rc = buf.withUnsafeMutableBufferPointer { ptr in
            ghostty_key_encoder_encode(keyEncoder, event, ptr.baseAddress, ptr.count, &written)
        }
        if rc == GHOSTTY_SUCCESS, written > 0 {
            let data = Data(buf.prefix(written).map { UInt8(bitPattern: $0) })
            pane.sendTerminalInput(data)
        }
    }

    private func encodeHardwareKey(_ key: UIKey) -> Data? {
        switch key.keyCode {
        case .keyboardEscape: return encodeKey(GHOSTTY_KEY_ESCAPE, modifiers: key.modifierFlags)
        case .keyboardTab: return encodeKey(GHOSTTY_KEY_TAB, modifiers: key.modifierFlags)
        case .keyboardUpArrow: return encodeKey(GHOSTTY_KEY_ARROW_UP, modifiers: key.modifierFlags)
        case .keyboardDownArrow: return encodeKey(GHOSTTY_KEY_ARROW_DOWN, modifiers: key.modifierFlags)
        case .keyboardLeftArrow: return encodeKey(GHOSTTY_KEY_ARROW_LEFT, modifiers: key.modifierFlags)
        case .keyboardRightArrow: return encodeKey(GHOSTTY_KEY_ARROW_RIGHT, modifiers: key.modifierFlags)
        default:
            if key.modifierFlags.contains(.control),
               let ch = key.charactersIgnoringModifiers.lowercased().utf8.first,
               ch >= UInt8(ascii: "a"), ch <= UInt8(ascii: "z") {
                return Data([ch - UInt8(ascii: "a") + 1])
            }
            return nil
        }
    }

    private func encodeKey(_ ghosttyKey: GhosttyKey, modifiers: UIKeyModifierFlags) -> Data? {
        guard let pane, let terminal = pane.terminal, let keyEncoder else { return nil }
        ghostty_key_encoder_setopt_from_terminal(keyEncoder, terminal)
        var event: GhosttyKeyEvent?
        guard ghostty_key_event_new(nil, &event) == GHOSTTY_SUCCESS, let event else { return nil }
        defer { ghostty_key_event_free(event) }
        ghostty_key_event_set_action(event, GHOSTTY_KEY_ACTION_PRESS)
        ghostty_key_event_set_key(event, ghosttyKey)
        var mods: GhosttyMods = 0
        if modifiers.contains(.shift) { mods |= GhosttyMods(GHOSTTY_MODS_SHIFT) }
        if modifiers.contains(.control) { mods |= GhosttyMods(GHOSTTY_MODS_CTRL) }
        if modifiers.contains(.alternate) { mods |= GhosttyMods(GHOSTTY_MODS_ALT) }
        ghostty_key_event_set_mods(event, mods)

        var buf = [CChar](repeating: 0, count: 64)
        var written: Int = 0
        let rc = buf.withUnsafeMutableBufferPointer { ptr in
            ghostty_key_encoder_encode(keyEncoder, event, ptr.baseAddress, ptr.count, &written)
        }
        guard rc == GHOSTTY_SUCCESS, written > 0 else { return nil }
        return Data(buf.prefix(written).map { UInt8(bitPattern: $0) })
    }
}

extension GhosttyTerminalUIView: UIGestureRecognizerDelegate {
    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if let pan = gestureRecognizer as? UIPanGestureRecognizer {
            let v = pan.velocity(in: self)
            // Only claim predominantly vertical drags so horizontal swipes switch panes.
            return abs(v.y) > abs(v.x)
        }
        return true
    }
}

private final class TerminalAccessoryBar: UIInputView {
    var onSendKey: ((GhosttyKey) -> Void)?
    var onToggleCtrl: ((Bool) -> Void)?
    var onToggleAlt: ((Bool) -> Void)?
    var onToggleShift: ((Bool) -> Void)?
    var onDismissKeyboard: (() -> Void)?

    private var ctrlActive = false
    private var altActive = false
    private var shiftActive = false
    private let ctrlButton = UIButton(type: .system)
    private let altButton = UIButton(type: .system)
    private let shiftButton = UIButton(type: .system)

    init(frame: CGRect) {
        super.init(frame: frame, inputViewStyle: .keyboard)
        allowsSelfSizing = true
        let stack = UIStackView()
        stack.axis = .horizontal
        stack.spacing = 4
        stack.distribution = .fillEqually
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 4),
            stack.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -4),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
        ])

        stack.addArrangedSubview(makeKeyButton("Esc") { [weak self] in self?.onSendKey?(GHOSTTY_KEY_ESCAPE) })
        stack.addArrangedSubview(makeKeyButton("Tab") { [weak self] in self?.onSendKey?(GHOSTTY_KEY_TAB) })

        styleButton(ctrlButton, title: "Ctrl")
        ctrlButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.setCtrlActive(!self.ctrlActive)
            self.onToggleCtrl?(self.ctrlActive)
        }, for: .touchUpInside)
        stack.addArrangedSubview(ctrlButton)

        styleButton(altButton, title: "Alt")
        altButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.setAltActive(!self.altActive)
            self.onToggleAlt?(self.altActive)
        }, for: .touchUpInside)
        stack.addArrangedSubview(altButton)

        styleButton(shiftButton, title: "Shift")
        shiftButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.setShiftActive(!self.shiftActive)
            self.onToggleShift?(self.shiftActive)
        }, for: .touchUpInside)
        stack.addArrangedSubview(shiftButton)

        stack.addArrangedSubview(makeKeyButton("↑") { [weak self] in self?.onSendKey?(GHOSTTY_KEY_ARROW_UP) })
        stack.addArrangedSubview(makeKeyButton("↓") { [weak self] in self?.onSendKey?(GHOSTTY_KEY_ARROW_DOWN) })
        stack.addArrangedSubview(makeKeyButton("←") { [weak self] in self?.onSendKey?(GHOSTTY_KEY_ARROW_LEFT) })
        stack.addArrangedSubview(makeKeyButton("→") { [weak self] in self?.onSendKey?(GHOSTTY_KEY_ARROW_RIGHT) })
        stack.addArrangedSubview(makeIconButton(
            systemName: "keyboard.chevron.compact.down",
            accessibilityLabel: "Hide Keyboard"
        ) { [weak self] in
            self?.onDismissKeyboard?()
        })
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setCtrlActive(_ active: Bool) {
        ctrlActive = active
        applyToggleStyle(ctrlButton, active: active)
    }

    func setAltActive(_ active: Bool) {
        altActive = active
        applyToggleStyle(altButton, active: active)
    }

    func setShiftActive(_ active: Bool) {
        shiftActive = active
        applyToggleStyle(shiftButton, active: active)
    }

    private func applyToggleStyle(_ button: UIButton, active: Bool) {
        button.backgroundColor = active
            ? UIColor.systemBlue.withAlphaComponent(0.85)
            : UIColor.secondarySystemFill
    }

    private func makeKeyButton(_ title: String, action: @escaping () -> Void) -> UIButton {
        let button = UIButton(type: .system)
        styleButton(button, title: title)
        button.addAction(UIAction { _ in action() }, for: .touchUpInside)
        return button
    }

    private func makeIconButton(
        systemName: String,
        accessibilityLabel: String,
        action: @escaping () -> Void
    ) -> UIButton {
        let button = UIButton(type: .system)
        let config = UIImage.SymbolConfiguration(pointSize: 15, weight: .medium)
        button.setImage(UIImage(systemName: systemName, withConfiguration: config), for: .normal)
        button.tintColor = .label
        button.backgroundColor = .secondarySystemFill
        button.layer.cornerRadius = 6
        button.accessibilityLabel = accessibilityLabel
        button.addAction(UIAction { _ in action() }, for: .touchUpInside)
        return button
    }

    private func styleButton(_ button: UIButton, title: String) {
        button.setTitle(title, for: .normal)
        button.setTitleColor(.label, for: .normal)
        button.titleLabel?.font = .monospacedSystemFont(ofSize: 12, weight: .medium)
        button.titleLabel?.adjustsFontSizeToFitWidth = true
        button.titleLabel?.minimumScaleFactor = 0.75
        button.backgroundColor = .secondarySystemFill
        button.layer.cornerRadius = 6
    }
}
