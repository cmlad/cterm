import AppKit

// MARK: - Helper Views

final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// Flipped document view for `mainScrollView` that ignores AppKit's implicit `scrollToVisible`
/// requests triggered by clicking `NSTextField` labels, activating/resigning field editors, or
/// switching pane focus, while still permitting explicit TSP `reveal` ops.
final class TspMainDocumentView: NSView {
    override var isFlipped: Bool { true }
    var allowProgrammaticScrollToVisible = false

    override func scrollToVisible(_ rect: NSRect) -> Bool {
        guard allowProgrammaticScrollToVisible else { return false }
        return super.scrollToVisible(rect)
    }
}

/// The `mainStack` arranged view holding one top-level `main` item. Far from the viewport the item's
/// view is detached and the slot keeps its last height, so AppKit's per-scroll-frame work (tracking
/// areas, safe-area layout, display traversal) covers the items near the viewport, not the whole
/// transcript.
final class TspMainItemSlot: NSView {
    let content: NSView
    private var pins: [NSLayoutConstraint] = []
    private var placeholderHeight: NSLayoutConstraint!
    private(set) var isContentAttached = true

    override var isFlipped: Bool { true }

    /// `hugsWidth`: the item keeps its intrinsic width (leading-aligned) instead of filling the slot.
    init(content: NSView, hugsWidth: Bool) {
        self.content = content
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        let trailing = hugsWidth
            ? content.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor)
            : content.trailingAnchor.constraint(equalTo: trailingAnchor)
        trailing.priority = hugsWidth ? .defaultHigh : .init(998)
        pins = [
            content.leadingAnchor.constraint(equalTo: leadingAnchor),
            trailing,
            content.topAnchor.constraint(equalTo: topAnchor),
            content.bottomAnchor.constraint(equalTo: bottomAnchor),
        ]
        placeholderHeight = heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate(pins)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Replaces the item with a spacer of its current height.
    func detachContent() {
        guard isContentAttached else { return }
        placeholderHeight.constant = bounds.height
        placeholderHeight.isActive = true
        content.removeFromSuperview()
        isContentAttached = false
    }

    /// Puts the item back; the slot takes the item's height again on the next layout pass.
    func attachContent() {
        guard !isContentAttached else { return }
        addSubview(content)
        NSLayoutConstraint.activate(pins)
        placeholderHeight.isActive = false
        isContentAttached = true
    }
}

@MainActor
final class TspHoverRevealContainer: NSView {
    private static weak var activeHovered: TspHoverRevealContainer?
    private static weak var pendingHover: TspHoverRevealContainer?
    private static var pendingTimer: Timer?
    private static var watchdogTimer: Timer?
    private static var resignObservers: [NSObjectProtocol] = []
    private static var scrollSuppressUntil: TimeInterval = 0
    private static var isSimulatedHoverActive = false
    private static let hoverDelaySeconds: TimeInterval = 0.5

    weak var revealedView: NSView?
    private(set) var isHovered = false

    static var currentHovered: TspHoverRevealContainer? { activeHovered }

    /// Triggers hover reveal deterministically for headless/offscreen/`--no-activate` automation.
    @discardableResult
    static func simulateHover(on target: TspHoverRevealContainer) -> Bool {
        cancelPendingHover()
        isSimulatedHoverActive = true
        target.setHovered(true)
        return target.isHovered
    }

    static func clearSimulatedHover() {
        isSimulatedHoverActive = false
        cancelPendingHover()
        activeHovered?.setHovered(false)
    }

    static func findContainer(containing view: NSView) -> TspHoverRevealContainer? {
        var cur: NSView? = view
        while let v = cur {
            if let container = v as? TspHoverRevealContainer {
                return container
            }
            cur = v.superview
        }
        return nil
    }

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

    /// Centralized hover dispatch driven by `TspSurfaceView`'s single shared tracking area
    /// (avoids registering hundreds of per-turn WindowServer `NSTrackingArea`s).
    static func handlePointerHover(container: TspHoverRevealContainer?) {
        guard !isSimulatedHoverActive else { return }
        guard ProcessInfo.processInfo.systemUptime >= scrollSuppressUntil else {
            cancelPendingHover()
            activeHovered?.setHovered(false)
            return
        }
        if let active = activeHovered, active !== container {
            active.setHovered(false)
        }
        guard let container else {
            cancelPendingHover()
            return
        }
        if !container.isHovered {
            container.scheduleHoverReveal()
        }
    }

    static func handlePointerExit(from rootView: NSView) {
        guard !isSimulatedHoverActive else { return }
        if let pending = pendingHover, pending.isDescendant(of: rootView) {
            cancelPendingHover(for: pending)
        }
        if let active = activeHovered, active.isDescendant(of: rootView) {
            active.setHovered(false)
        }
    }

    private func isPointerInsideVisibleRect() -> Bool {
        if Self.isSimulatedHoverActive && Self.activeHovered === self {
            return true
        }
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

final class TspInteractiveBox: NSView {
    var onClick: ((NSEvent) -> Void)?
    var onDoubleClick: ((NSEvent) -> Void)?
    var contextMenuItems: [(id: String, label: String, isSeparator: Bool, isDanger: Bool)] = []
    var onMenuAction: ((String) -> Void)?
    var onFocusTerminal: (() -> Void)?
    /// A text field's static face: clicking focuses it, so the pointer is the I-beam, not the hand.
    var isTextEntry = false

    override var isFlipped: Bool { true }

    /// Clicking a HUD pill / button in a background cterm window acts immediately, like the terminal.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { onClick != nil || onDoubleClick != nil }

    /// A clickable box owns clicks on its passive content (selectable labels, icons, images);
    /// otherwise the label's field editor swallows `mouseDown` and the action never fires.
    /// Nested interactive views (inner boxes, buttons, copy buttons) keep their own clicks.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        guard onClick != nil || onDoubleClick != nil else { return hit }
        var cursor: NSView? = hit
        while let view = cursor, view !== self {
            if view is TspInteractiveBox || view is TspCodeCopyButton
                || (view is NSControl && !(view is NSTextField)) {
                return hit
            }
            cursor = view.superview
        }
        return self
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
                if entry.isDanger {
                    item.attributedTitle = NSAttributedString(string: entry.label, attributes: [
                        .font: NSFont.menuFont(ofSize: 0),
                        .foregroundColor: TspPalette.error,
                    ])
                }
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

final class TspLayerHostView: NSView {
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
/// Compact top-right copy button for fenced code blocks with hover tint and checkmark feedback.
final class TspCodeCopyButton: NSView {
    let codeText: String
    var onFocusTerminal: (() -> Void)?

    private let iconView = NSImageView()
    private var isHovered = false
    private var isCopied = false
    private var resetWorkItem: DispatchWorkItem?

    init(codeText: String) {
        self.codeText = codeText
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 4
        tspDynamicToolTip = "Copy code"
        setAccessibilityIdentifier("tsp.code.copy")

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.imageScaling = .scaleProportionallyDown
        addSubview(iconView)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 20),
            heightAnchor.constraint(equalToConstant: 20),
            iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 12),
            iconView.heightAnchor.constraint(equalToConstant: 12),
        ])
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var isFlipped: Bool { true }

    func setPointerHovered(_ hovered: Bool) {
        guard isHovered != hovered else { return }
        isHovered = hovered
        updateAppearance()
    }

    override func mouseDown(with event: NSEvent) {
        onFocusTerminal?()
        copyCode(to: .general)
    }

    func copyCode(to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        pasteboard.setString(codeText, forType: .string)
        isCopied = true
        updateAppearance()
        resetWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.isCopied = false
            self?.updateAppearance()
        }
        resetWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: work)
    }

    private func updateAppearance() {
        let symbolName = isCopied ? "checkmark" : "doc.on.doc"
        let cfg = NSImage.SymbolConfiguration(pointSize: 10.5, weight: isCopied ? .semibold : .regular)
        let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: "Copy code")?
            .withSymbolConfiguration(cfg)
        img?.isTemplate = true
        iconView.image = img
        iconView.contentTintColor = isCopied ? TspPalette.success : (isHovered ? TspPalette.fg : TspPalette.dim)
        layer?.backgroundColor = isHovered ? TspPalette.pillBg.cgColor : NSColor.clear.cgColor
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

extension NSAttributedString.Key {
    /// Marks a link run (value: its target) that `TspSelectableLabel` underlines only while hovered.
    static let tspHoverUnderline = NSAttributedString.Key("tspHoverUnderline")
}

/// TextKit 2 paints `.link` runs in the system link color whatever the text view's
/// `linkTextAttributes` say; as the field editor's layout delegate this leaves a run its own styling.
private nonisolated final class TspLinkNeutralLayoutDelegate: NSObject, NSTextLayoutManagerDelegate, @unchecked Sendable {
    static let shared = TspLinkNeutralLayoutDelegate()

    func textLayoutManager(
        _ textLayoutManager: NSTextLayoutManager,
        renderingAttributesForLink link: Any,
        at location: any NSTextLocation,
        defaultAttributes renderingAttributes: [NSAttributedString.Key: Any]
    ) -> [NSAttributedString.Key: Any]? {
        [:]
    }
}

/// Field editor of selectable labels: copies and drags leave out the invisible joiners that keep a
/// file path on one line (`TspTextFormatter.locationChip`).
final class TspSelectableFieldEditor: NSTextView {
    override func writeSelection(to pboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
        guard super.writeSelection(to: pboard, types: types) else { return false }
        if let text = pboard.string(forType: .string), text.contains(TspTextFormatter.wordJoiner) {
            pboard.setString(TspTextFormatter.removingJoiners(text), forType: .string)
        }
        return true
    }
}

private nonisolated(unsafe) var tspSelectableFieldEditorKey: UInt8 = 0

private final class TspSelectableLabelCell: NSTextFieldCell {
    /// Set while the cell draws itself: AppKit paints `.link` runs in the system link color, which
    /// would cover a link's own styling until a click hands drawing to the field editor.
    private var isDrawingInterior = false

    /// One `TspSelectableFieldEditor` per window, shared by its selectable labels.
    override func fieldEditor(for controlView: NSView) -> NSTextView? {
        guard let window = controlView.window else { return super.fieldEditor(for: controlView) }
        if let editor = objc_getAssociatedObject(window, &tspSelectableFieldEditorKey) as? TspSelectableFieldEditor {
            return editor
        }
        let editor = TspSelectableFieldEditor()
        editor.isFieldEditor = true
        // Like the window's own field editor and the cell's drawing: no font leading, so lines stay put.
        editor.textLayoutManager?.usesFontLeading = false
        objc_setAssociatedObject(window, &tspSelectableFieldEditorKey, editor, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return editor
    }

    override var attributedStringValue: NSAttributedString {
        get {
            let value = super.attributedStringValue
            guard isDrawingInterior else { return value }
            let full = NSRange(location: 0, length: value.length)
            var hasLink = false
            value.enumerateAttribute(.link, in: full) { link, _, stop in
                if link != nil {
                    hasLink = true
                    stop.pointee = true
                }
            }
            guard hasLink else { return value }
            let plain = NSMutableAttributedString(attributedString: value)
            plain.removeAttribute(.link, range: full)
            return plain
        }
        set { super.attributedStringValue = newValue }
    }

    override func drawInterior(withFrame cellFrame: NSRect, in controlView: NSView) {
        // While selected, the field editor draws the text; drawing it here too doubles it, offset by
        // the editor's own frame and wrap width.
        if (controlView as? NSTextField)?.currentEditor() != nil { return }
        isDrawingInterior = true
        defer { isDrawingInterior = false }
        if drawCachedLayout(withFrame: cellFrame, in: controlView) { return }
        super.drawInterior(withFrame: cellFrame, in: controlView)
    }

    /// Multi-line text laid out once per (text, width) and drawn glyph range by glyph range.
    /// `NSTextFieldCell` typesets its whole string on every draw, and AppKit draws a tall label in
    /// strips as it scrolls in, so long replies, code and tool output re-typeset for every strip.
    private var textLayout: (source: NSAttributedString, width: CGFloat, content: NSTextContentStorage, manager: NSTextLayoutManager)?

    private func drawCachedLayout(withFrame cellFrame: NSRect, in controlView: NSView) -> Bool {
        guard let field = controlView as? NSTextField,
              field.maximumNumberOfLines == 0,
              controlView.isFlipped,
              backgroundStyle == .normal,
              isEnabled,
              let context = NSGraphicsContext.current else { return false }
        let rect = titleRect(forBounds: cellFrame)
        guard rect.width > 0 else { return false }
        let value = attributedStringValue // links already stripped while drawing
        let width = wraps ? rect.width : CGFloat.greatestFiniteMagnitude
        let manager: NSTextLayoutManager
        if let cached = textLayout, cached.width == width,
           cached.source === value || cached.source.isEqual(to: value) {
            manager = cached.manager
        } else {
            let text = NSMutableAttributedString(attributedString: value)
            let full = NSRange(location: 0, length: text.length)
            // Runs without a color draw in the cell's, as `NSTextFieldCell` draws them.
            text.enumerateAttribute(.foregroundColor, in: full) { color, range, _ in
                if color == nil { text.addAttribute(.foregroundColor, value: textColor ?? .labelColor, range: range) }
            }
            // TextKit 2, like the field editor that takes over on click, so text never shifts.
            let content = NSTextContentStorage()
            manager = NSTextLayoutManager()
            // `NSTextFieldCell` (string drawing) ignores font leading; lines must land where it drew them.
            manager.usesFontLeading = false
            content.addTextLayoutManager(manager)
            let container = NSTextContainer(size: NSSize(width: width, height: 0))
            container.lineFragmentPadding = 2
            manager.textContainer = container
            content.attributedString = text
            textLayout = (value, width, content, manager)
        }
        let clip = context.cgContext.boundingBoxOfClipPath
        let visible = clip.isNull || clip.isInfinite ? rect : rect.intersection(clip)
        guard !visible.isEmpty else { return true }
        let top = visible.minY - rect.minY
        let bottom = visible.maxY - rect.minY
        let cg = context.cgContext
        manager.enumerateTextLayoutFragments(from: manager.documentRange.location, options: [.ensuresLayout]) { fragment in
            let frame = fragment.layoutFragmentFrame
            if frame.maxY < top { return true }
            if frame.minY > bottom { return false }
            fragment.draw(at: NSPoint(x: rect.minX + frame.minX, y: rect.minY + frame.minY), in: cg)
            return true
        }
        return true
    }

    private static func configureFieldEditor(_ textObj: NSText) {
        guard let editor = textObj as? NSTextView else { return }
        editor.textContainer?.lineFragmentPadding = 2
        editor.textContainerInset = .zero
        // Links keep their own styling (no system blue + underline) while selected: TextKit 1 reads
        // `linkTextAttributes`, TextKit 2 its layout manager's delegate.
        editor.linkTextAttributes = [:]
        if let layoutManager = editor.textLayoutManager, layoutManager.delegate == nil {
            layoutManager.delegate = TspLinkNeutralLayoutDelegate.shared
        }
    }

    private static func resetFieldEditorScroll(_ textObj: NSText) {
        if let clip = textObj.superview as? NSClipView, abs(clip.bounds.origin.y) > 0.5 {
            clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: 0))
        }
    }

    override func select(
        withFrame rect: NSRect,
        in controlView: NSView,
        editor textObj: NSText,
        delegate: Any?,
        start selStart: Int,
        length selLength: Int
    ) {
        Self.configureFieldEditor(textObj)
        super.select(
            withFrame: rect,
            in: controlView,
            editor: textObj,
            delegate: delegate,
            start: selStart,
            length: selLength
        )
        Self.configureFieldEditor(textObj)
        Self.resetFieldEditorScroll(textObj)
    }

    override func edit(
        withFrame rect: NSRect,
        in controlView: NSView,
        editor textObj: NSText,
        delegate: Any?,
        event: NSEvent?
    ) {
        Self.configureFieldEditor(textObj)
        super.edit(withFrame: rect, in: controlView, editor: textObj, delegate: delegate, event: event)
        Self.configureFieldEditor(textObj)
        Self.resetFieldEditorScroll(textObj)
    }
}

final class TspSelectableLabel: NSTextField, NSTextViewDelegate {
    override class var cellClass: AnyClass? {
        get { TspSelectableLabelCell.self }
        set { super.cellClass = newValue }
    }

    override var attributedStringValue: NSAttributedString {
        didSet {
            guard !isApplyingHoverUnderline else { return }
            cachedMeasuredHeight = nil
            hoverUnderlineRange = nil
        }
    }

    override var stringValue: String {
        didSet {
            cachedMeasuredHeight = nil
            hoverUnderlineRange = nil
        }
    }

    /// The hovered link run currently underlined: baked into `attributedStringValue` when idle,
    /// a temporary layout attribute of the field editor while selecting.
    private var hoverUnderlineRange: NSRange?
    private var isApplyingHoverUnderline = false

    override func becomeFirstResponder() -> Bool {
        // The field editor copies `attributedStringValue`; never let a baked hover underline leak into it.
        clearLinkHover()
        return super.becomeFirstResponder()
    }

    /// Underlines the `.tspHoverUnderline` run under `point` (label coordinates), clearing any other;
    /// returns whether any link lies under `point`.
    func updateLinkHover(at point: NSPoint) -> Bool {
        guard let hit = linkHit(at: point) else {
            clearLinkHover()
            return false
        }
        var range = NSRange(location: NSNotFound, length: 0)
        let marked = hit.storage.attribute(
            .tspHoverUnderline,
            at: hit.index,
            longestEffectiveRange: &range,
            in: NSRange(location: 0, length: hit.storage.length)
        ) != nil
        setHoverUnderline(marked ? range : nil)
        return true
    }

    func clearLinkHover() {
        setHoverUnderline(nil)
    }

    /// Editing starts and ends with the underline cleared (`becomeFirstResponder`, `textDidEndEditing`),
    /// so the current mode always owns `hoverUnderlineRange`.
    private func setHoverUnderline(_ range: NSRange?) {
        guard range != hoverUnderlineRange else { return }
        let underline = NSUnderlineStyle.single.rawValue
        if let editor = currentEditor() as? NSTextView, let layoutManager = editor.layoutManager {
            let length = editor.textStorage?.length ?? 0
            layoutManager.removeTemporaryAttribute(.underlineStyle, forCharacterRange: NSRange(location: 0, length: length))
            if let range, NSMaxRange(range) <= length {
                layoutManager.addTemporaryAttribute(.underlineStyle, value: underline, forCharacterRange: range)
            }
        } else {
            let attr = NSMutableAttributedString(attributedString: attributedStringValue)
            if let old = hoverUnderlineRange, NSMaxRange(old) <= attr.length {
                attr.removeAttribute(.underlineStyle, range: old)
            }
            if let range, NSMaxRange(range) <= attr.length {
                attr.addAttribute(.underlineStyle, value: underline, range: range)
            }
            isApplyingHoverUnderline = true
            attributedStringValue = attr
            isApplyingHoverUnderline = false
        }
        hoverUnderlineRange = range
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard isSelectable else { return nil }
        return super.hitTest(point)
    }

    override func mouseDown(with event: NSEvent) {
        let scrollView = enclosingScrollView
        let savedOrigin = scrollView?.contentView.bounds.origin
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
            editor.textContainerInset = .zero
            if let clip = editor.superview as? NSClipView, abs(clip.bounds.origin.y) > 0.5 {
                clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: 0))
            }
        }
        if let scrollView, let savedOrigin,
           abs(scrollView.contentView.bounds.origin.y - savedOrigin.y) > 0.5 {
            scrollView.contentView.scroll(to: savedOrigin)
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
    }

    override func textDidEndEditing(_ notification: Notification) {
        clearLinkHover()
        let scrollView = enclosingScrollView
        let savedOrigin = scrollView?.contentView.bounds.origin
        super.textDidEndEditing(notification)
        if let scrollView, let savedOrigin,
           abs(scrollView.contentView.bounds.origin.y - savedOrigin.y) > 0.5 {
            scrollView.contentView.scroll(to: savedOrigin)
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
    }

    private var cachedMeasuredHeight: (width: CGFloat, length: Int, height: CGFloat)?

    override func layout() {
        super.layout()
        guard currentEditor() == nil else { return }
        if maximumNumberOfLines == 0, bounds.width > 0, abs(preferredMaxLayoutWidth - bounds.width) > 0.5 {
            preferredMaxLayoutWidth = bounds.width
            cachedMeasuredHeight = nil
            invalidateIntrinsicContentSize()
        }
    }

    private static let sharedMeasureStorage = NSTextStorage()
    private static let sharedMeasureContainer: NSTextContainer = {
        let tc = NSTextContainer(containerSize: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        tc.lineFragmentPadding = 2
        return tc
    }()
    private static let sharedMeasureLayoutManager: NSLayoutManager = {
        let lm = NSLayoutManager()
        lm.addTextContainer(sharedMeasureContainer)
        sharedMeasureStorage.addLayoutManager(lm)
        return lm
    }()

    /// Measures exact multiline height using both `NSTextFieldCell` and `NSLayoutManager`
    /// (`lineFragmentPadding = 2`, matching `TspSelectableLabelCell` and the field editor) so
    /// mixed sans/mono lines with `lineSpacing` never undermeasure and drop the last line when inactive.
    private func measureMultilineHeight(forWidth width: CGFloat) -> CGFloat {
        let cellH = cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: .greatestFiniteMagnitude)).height ?? 0
        let attr = attributedStringValue
        guard attr.length > 0 else { return ceil(cellH) + 4 }
        let storage = Self.sharedMeasureStorage
        let container = Self.sharedMeasureContainer
        let layoutManager = Self.sharedMeasureLayoutManager
        container.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        storage.setAttributedString(attr)
        layoutManager.ensureLayout(for: container)
        let lmH = layoutManager.usedRect(for: container).height
        return ceil(max(cellH, lmH)) + 4
    }


    override var intrinsicContentSize: NSSize {
        guard maximumNumberOfLines == 0 else { return super.intrinsicContentSize }
        let width = preferredMaxLayoutWidth > 0 ? preferredMaxLayoutWidth : bounds.width
        guard width > 0 else { return super.intrinsicContentSize }
        let len = attributedStringValue.length
        if let cached = cachedMeasuredHeight,
           abs(cached.width - width) < 0.5,
           cached.length == len {
            return NSSize(width: NSView.noIntrinsicMetric, height: cached.height)
        }
        let height = measureMultilineHeight(forWidth: width)
        cachedMeasuredHeight = (width: width, length: len, height: height)
        return NSSize(width: NSView.noIntrinsicMetric, height: height)
    }

    /// Whether a `.link` run lies under `point` (label coordinates): the live field editor's layout
    /// when editing, else the cell's title rect laid out like `measureMultilineHeight`.
    func hasLink(at point: NSPoint) -> Bool {
        linkHit(at: point) != nil
    }

    /// The `.link` character under `point` and the text it indexes.
    private func linkHit(at point: NSPoint) -> (storage: NSAttributedString, index: Int)? {
        if let editor = currentEditor() as? NSTextView,
           let layoutManager = editor.layoutManager,
           let container = editor.textContainer,
           let storage = editor.textStorage {
            let p = editor.convert(point, from: self)
            let origin = editor.textContainerOrigin
            return Self.linkIndex(
                in: storage, layoutManager: layoutManager, container: container,
                at: NSPoint(x: p.x - origin.x, y: p.y - origin.y)
            ).map { (storage, $0) }
        }
        let attr = attributedStringValue
        guard attr.length > 0, let cell else { return nil }
        var anyLink = false
        attr.enumerateAttribute(.link, in: NSRange(location: 0, length: attr.length)) { value, _, stop in
            if value != nil {
                anyLink = true
                stop.pointee = true
            }
        }
        guard anyLink else { return nil }
        let rect = cell.titleRect(forBounds: bounds)
        guard rect.width > 0, rect.contains(point) else { return nil }
        let storage = Self.sharedMeasureStorage
        let container = Self.sharedMeasureContainer
        let layoutManager = Self.sharedMeasureLayoutManager
        container.containerSize = NSSize(width: rect.width, height: .greatestFiniteMagnitude)
        storage.setAttributedString(attr)
        let local = NSPoint(x: point.x - rect.minX, y: isFlipped ? point.y - rect.minY : rect.maxY - point.y)
        return Self.linkIndex(in: storage, layoutManager: layoutManager, container: container, at: local)
            .map { (attr, $0) }
    }

    private static func linkIndex(
        in storage: NSTextStorage,
        layoutManager: NSLayoutManager,
        container: NSTextContainer,
        at point: NSPoint
    ) -> Int? {
        guard storage.length > 0 else { return nil }
        layoutManager.ensureLayout(for: container)
        let glyph = layoutManager.glyphIndex(for: point, in: container, fractionOfDistanceThroughGlyph: nil)
        let glyphRect = layoutManager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
        guard glyphRect.contains(point) else { return nil }
        let char = layoutManager.characterIndexForGlyph(at: glyph)
        guard char < storage.length, storage.attribute(.link, at: char, effectiveRange: nil) != nil else { return nil }
        return char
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

private nonisolated(unsafe) var tspDynamicToolTipKey: UInt8 = 0

extension NSView {
    /// Lightweight tooltip text served by `TspSurfaceView`'s single `NSViewToolTipOwner`
    /// rect instead of registering one WindowServer `NSTrackingArea` per conversation node.
    var tspDynamicToolTip: String? {
        get { objc_getAssociatedObject(self, &tspDynamicToolTipKey) as? String }
        set { objc_setAssociatedObject(self, &tspDynamicToolTipKey, newValue, .OBJC_ASSOCIATION_COPY_NONATOMIC) }
    }
}

/// A `chart` node drawn natively: `spark` (one-line bars), `bars` (columns; `size` sets the
/// height), `heatmap` (`cells` grid with `rows`/`cols` labels) and `scatter` (`points`). Bars
/// beyond the width collapse into buckets holding their largest value, as omp's TUI painter does.
final class TspChartView: NSView {
    private struct Bar {
        let value: Double
        let color: NSColor?
    }

    private enum Style {
        case spark, bars, heatmap, scatter
    }

    private let style: Style
    private let bars: [Bar]
    private let marks: [Double]
    private let minValue: Double?
    private let maxValue: Double?
    private let cells: [[Double?]]
    private let rowLabels: [String]
    private let colLabels: [(at: Int, label: String)]
    private let points: [NSPoint]
    private let color: NSColor
    private let plotHeight: CGFloat

    private static let labelFont = TspPalette.monoFont(size: 10)
    private static let barWidth: CGFloat = 4
    private static let barGap: CGFloat = 2
    private static let sparkWidth: CGFloat = 3
    private static let sparkGap: CGFloat = 1
    private static let cellSize: CGFloat = 9
    private static let cellGap: CGFloat = 2
    private static let labelGap: CGFloat = 6
    private static let headerHeight: CGFloat = 13

    private static func color(_ token: String?) -> NSColor? {
        token.flatMap { TspPalette.tokenColor($0) }
    }

    init(props: [String: TspValue]) {
        switch props["kind"]?.stringValue {
        case "spark": style = .spark
        case "heatmap": style = .heatmap
        case "scatter": style = .scatter
        default: style = .bars
        }
        bars = (props["series"]?.arrayValue ?? []).compactMap { item in
            guard let value = item["value"]?.numberValue ?? item.numberValue, value.isFinite else { return nil }
            return Bar(value: value, color: Self.color(item["tone"]?.stringValue))
        }
        marks = (props["marks"]?.arrayValue ?? []).compactMap { $0["value"]?.numberValue ?? $0.numberValue }
        minValue = props["min"]?.numberValue
        maxValue = props["max"]?.numberValue
        cells = (props["cells"]?.arrayValue ?? []).map { row in
            (row.arrayValue ?? []).map { $0.numberValue.map { max(0, min(1, $0)) } }
        }
        rowLabels = (props["rows"]?.arrayValue ?? []).map { $0.stringValue ?? "" }
        colLabels = (props["cols"]?.arrayValue ?? []).compactMap { col in
            guard let at = col["at"]?.intValue, let label = col["label"]?.stringValue else { return nil }
            return (at, label)
        }
        points = (props["points"]?.arrayValue ?? []).compactMap { point in
            guard let x = point["x"]?.numberValue, let y = point["y"]?.numberValue,
                  x.isFinite, y.isFinite else { return nil }
            return NSPoint(x: x, y: y)
        }
        color = Self.color(props["token"]?.stringValue) ?? TspPalette.accent
        let rows: CGFloat
        switch props["size"]?.stringValue {
        case "sm": rows = 3
        case "lg": rows = 8
        default: rows = 5
        }
        plotHeight = style == .spark ? 14 : rows * 9
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    private var labelColumnWidth: CGFloat {
        let widest = rowLabels.map { ($0 as NSString).size(withAttributes: [.font: Self.labelFont]).width }.max() ?? 0
        return widest > 0 ? ceil(widest) + Self.labelGap : 0
    }

    private var heatColumns: Int { cells.map(\.count).max() ?? 0 }

    override var intrinsicContentSize: NSSize {
        switch style {
        case .spark:
            return NSSize(width: CGFloat(bars.count) * (Self.sparkWidth + Self.sparkGap), height: plotHeight)
        case .bars:
            return NSSize(width: CGFloat(bars.count) * (Self.barWidth + Self.barGap), height: plotHeight)
        case .heatmap:
            let pitch = Self.cellSize + Self.cellGap
            let header = colLabels.isEmpty ? 0 : Self.headerHeight
            return NSSize(width: labelColumnWidth + CGFloat(heatColumns) * pitch, height: header + CGFloat(cells.count) * pitch)
        case .scatter:
            return NSSize(width: 320, height: plotHeight)
        }
    }

    /// Fraction of `value` between `lo` and `hi`; 0 when the range is empty.
    private static func fraction(_ value: Double, _ lo: Double, _ hi: Double) -> CGFloat {
        guard hi > lo else { return 0 }
        return CGFloat(max(0, min(1, (value - lo) / (hi - lo))))
    }

    /// At most `limit` bars: each bucket keeps its largest bar.
    private func bucketed(_ limit: Int) -> [Bar] {
        guard bars.count > limit, limit > 0 else { return bars }
        return (0..<limit).map { i in
            let start = i * bars.count / limit
            let end = max(start + 1, (i + 1) * bars.count / limit)
            return bars[start..<end].max { $0.value < $1.value }!
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        switch style {
        case .spark:
            drawBars(width: Self.sparkWidth, gap: Self.sparkGap, floor: 1.0 / 8)
        case .bars:
            drawBars(width: Self.barWidth, gap: Self.barGap, floor: 0)
        case .heatmap:
            drawHeatmap()
        case .scatter:
            drawScatter()
        }
    }

    private func drawBars(width: CGFloat, gap: CGFloat, floor minFraction: CGFloat) {
        let shown = bucketed(Int((bounds.width + gap) / (width + gap)))
        let lo = minValue ?? 0
        let hi = maxValue ?? max(lo, (shown.map(\.value) + marks).max() ?? lo)
        let h = bounds.height
        for mark in marks {
            let y = (h - Self.fraction(mark, lo, hi) * h).rounded() + 0.5
            let line = NSBezierPath()
            line.move(to: NSPoint(x: 0, y: y))
            line.line(to: NSPoint(x: bounds.width, y: y))
            line.lineWidth = 1
            line.setLineDash([2, 2], count: 2, phase: 0)
            TspPalette.muted.setStroke()
            line.stroke()
        }
        for (i, bar) in shown.enumerated() {
            let barHeight = max(minFraction, Self.fraction(bar.value, lo, hi)) * h
            guard barHeight > 0 else { continue }
            (bar.color ?? color).setFill()
            NSRect(x: CGFloat(i) * (width + gap), y: h - barHeight, width: width, height: barHeight).fill()
        }
    }

    private func drawHeatmap() {
        let pitch = Self.cellSize + Self.cellGap
        let labelWidth = labelColumnWidth
        let top: CGFloat = colLabels.isEmpty ? 0 : Self.headerHeight
        let labelAttrs: [NSAttributedString.Key: Any] = [.font: Self.labelFont, .foregroundColor: TspPalette.muted]
        var nextLabelX: CGFloat = 0
        for col in colLabels {
            let x = labelWidth + CGFloat(col.at) * pitch
            let size = (col.label as NSString).size(withAttributes: labelAttrs)
            guard x >= nextLabelX, x + size.width <= bounds.width else { continue }
            (col.label as NSString).draw(at: NSPoint(x: x, y: 0), withAttributes: labelAttrs)
            nextLabelX = x + size.width + 4
        }
        for (r, row) in cells.enumerated() {
            let y = top + CGFloat(r) * pitch
            if r < rowLabels.count {
                let size = (rowLabels[r] as NSString).size(withAttributes: labelAttrs)
                (rowLabels[r] as NSString).draw(
                    at: NSPoint(x: 0, y: y + (Self.cellSize - size.height) / 2),
                    withAttributes: labelAttrs
                )
            }
            for (c, value) in row.enumerated() {
                let rect = NSRect(x: labelWidth + CGFloat(c) * pitch, y: y, width: Self.cellSize, height: Self.cellSize)
                guard rect.maxX <= bounds.width else { break }
                let path = NSBezierPath(roundedRect: rect, xRadius: 2, yRadius: 2)
                if let value {
                    // omp's painter shades four steps (░▒▓█).
                    let step = min(3, Int(value * 4))
                    color.withAlphaComponent(CGFloat(step + 1) / 4).setFill()
                } else {
                    TspPalette.borderMuted.setFill()
                }
                path.fill()
            }
        }
    }

    private func drawScatter() {
        TspPalette.borderMuted.setStroke()
        let axes = NSBezierPath()
        axes.move(to: NSPoint(x: 0.5, y: 0))
        axes.line(to: NSPoint(x: 0.5, y: bounds.height - 0.5))
        axes.line(to: NSPoint(x: bounds.width, y: bounds.height - 0.5))
        axes.lineWidth = 1
        axes.stroke()
        guard !points.isEmpty else { return }
        let xs = points.map(\.x), ys = points.map(\.y)
        let x0 = Double(xs.min()!), x1 = Double(xs.max()!)
        let y0 = Double(ys.min()!), y1 = Double(ys.max()!)
        let radius: CGFloat = 2.5
        let w = bounds.width - 2 * radius - 1, h = bounds.height - 2 * radius - 1
        color.setFill()
        for p in points {
            let cx = 1 + radius + Self.fraction(Double(p.x), x0, x1) * w
            let cy = radius + (1 - Self.fraction(Double(p.y), y0, y1)) * h
            NSBezierPath(ovalIn: NSRect(x: cx - radius, y: cy - radius, width: radius * 2, height: radius * 2)).fill()
        }
    }
}

enum TspTerminalMenuAction {
    case clearTerminal
    case increaseFontSize
    case decreaseFontSize
}

/// Parsed `decor` range on a TSP `editor`/`input` node (UTF-16 offsets).
