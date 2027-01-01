import AppKit

@MainActor
final class TabBarAccessoryViewController: NSTitlebarAccessoryViewController {
    let tabBarView: TabBarView

    init(tabBarView: TabBarView) {
        self.tabBarView = tabBarView
        super.init(nibName: nil, bundle: nil)
        layoutAttribute = .leading
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func loadView() {
        view = tabBarView
    }
}

/// How a remote server is reached: over SSH, or through `cterm-net` via the relay or directly (a
/// peer connection usually starts on the relay and moves to a direct path).
enum ServerRoute: Equatable {
    case ssh
    case relay
    case direct
}

@MainActor
final class TabBarView: NSView {
    static let maxTabWidth: CGFloat = 200
    static let leadingPadding: CGFloat = 6
    struct Item: Equatable {
        let title: String
        let isSelected: Bool
        let isMaximized: Bool
        let attention: AgentAttentionState?

        init(
            title: String,
            isSelected: Bool,
            isMaximized: Bool,
            attention: AgentAttentionState? = nil
        ) {
            self.title = title
            self.isSelected = isSelected
            self.isMaximized = isMaximized
            self.attention = attention
        }
    }

    var onSelectTab: ((Int) -> Void)?
    var onCloseTab: ((Int) -> Void)?
    var onMoveTab: ((Int, Int) -> Void)?
    var onDragUpdate: ((Int, NSPoint) -> Void)?
    var onDragEnd: ((Int, NSPoint, Bool) -> Void)?
    private var items: [Item] = []
    private var itemViews: [TabItemView] = []
    private var currentTabWidth: CGFloat = maxTabWidth
    private let dimmingView = InactiveWindowDimmingView()
    private let dropIndicator: NSView
    private var dropIndicatorIndex: Int?
    private let serverLabel: NSTextField
    private let serverRouteIcon: NSImageView
    private let serverUpdateIcon: NSImageView
    private static let serverIconSize: CGFloat = 12
    private static let serverLabelToIconGap: CGFloat = 3
    private static let serverIconToIconGap: CGFloat = 3
    private static let serverTrailingGap: CGFloat = 6
    private static let serverBadgeColor = NSColor.white.withAlphaComponent(0.58)

    private static func badgeWidth(for icon: NSImageView) -> CGFloat {
        let fit = ceil(icon.fittingSize.width)
        return fit > 0 ? min(serverIconSize, fit) : serverIconSize
    }
    /// Shows each tab's cmd+option+number shortcut next to its close button.
    var showsShortcutHints = false {
        didSet {
            guard showsShortcutHints != oldValue else { return }
            applyShortcutHints()
        }
    }
    /// False while the owning window is not key; strongly dims the tab bar while leaving contents undimmed.
    var isWindowActive = true {
        didSet {
            guard isWindowActive != oldValue else { return }
            dimmingView.isHidden = isWindowActive
        }
    }
    /// X where the first tab starts: past the remote server label when one is shown.
    private var tabsOriginX: CGFloat = TabBarView.leadingPadding

    /// Remote-server tint from `TabBarPalette.tint(forHost:)`; `nil` for the local server.
    var serverTint: Int? {
        didSet {
            guard serverTint != oldValue else { return }
            for itemView in itemViews { itemView.tint = serverTint }
            layer?.backgroundColor = TabBarPalette.barBackground(tint: serverTint)
        }
    }

    /// Remote server shown in bold before the first tab; `nil` for the local server.
    var serverName: String? {
        didSet {
            guard serverName != oldValue else { return }
            serverLabel.stringValue = serverName ?? ""
            serverLabel.isHidden = serverName == nil
            updateTabsOrigin()
        }
    }

    /// How the remote server is reached, shown as an icon after its name; `nil` hides the icon.
    var serverRoute: ServerRoute? {
        didSet {
            guard serverRoute != oldValue else { return }
            let spec: (name: String, pointSize: CGFloat, weight: NSFont.Weight, toolTip: String)? = switch serverRoute {
            case .ssh: ("key.fill", 9.5, .medium, "Connected over SSH")
            case .relay: ("point.3.filled.connected.trianglepath.dotted", 10.5, .medium, "Connected through the relay")
            case .direct: ("bolt.fill", 10.0, .medium, "Connected directly")
            case nil: nil
            }
            serverRouteIcon.symbolConfiguration = spec.map {
                .init(pointSize: $0.pointSize, weight: $0.weight)
            }
            serverRouteIcon.image = spec.flatMap {
                NSImage(systemSymbolName: $0.name, accessibilityDescription: $0.toolTip)
            }
            serverRouteIcon.toolTip = spec?.toolTip
            updateTabsOrigin()
        }
    }

    /// Shows an upgrade icon after the server name/route when the remote daemon is outdated.
    var serverNeedsUpdate = false {
        didSet {
            guard serverNeedsUpdate != oldValue else { return }
            updateTabsOrigin()
        }
    }

    private func updateTabsOrigin() {
        serverRouteIcon.isHidden = serverName == nil || serverRouteIcon.image == nil
        serverUpdateIcon.isHidden = serverName == nil || !serverNeedsUpdate
        guard serverName != nil else {
            tabsOriginX = Self.leadingPadding
            needsLayout = true
            return
        }
        var width = ceil(serverLabel.fittingSize.width)
        var hasBadge = false
        if !serverRouteIcon.isHidden {
            width += Self.serverLabelToIconGap + Self.badgeWidth(for: serverRouteIcon)
            hasBadge = true
        }
        if !serverUpdateIcon.isHidden {
            width += (hasBadge ? Self.serverIconToIconGap : Self.serverLabelToIconGap)
                + Self.badgeWidth(for: serverUpdateIcon)
        }
        tabsOriginX = Self.leadingPadding + width + Self.serverTrailingGap
        needsLayout = true
    }

    var serverToolTip: String? {
        get { serverLabel.toolTip }
        set {
            serverLabel.toolTip = newValue
            serverUpdateIcon.toolTip = newValue
        }
    }

    override init(frame frameRect: NSRect) {
        serverLabel = NSTextField(labelWithString: "")
        serverLabel.font = .boldSystemFont(ofSize: 12)
        serverLabel.textColor = .white
        serverLabel.lineBreakMode = .byClipping
        serverLabel.isHidden = true
        serverRouteIcon = ServerBadgeImageView()
        serverRouteIcon.symbolConfiguration = .init(pointSize: 10.5, weight: .medium)
        serverRouteIcon.contentTintColor = Self.serverBadgeColor
        serverRouteIcon.imageScaling = .scaleProportionallyDown
        serverRouteIcon.isHidden = true
        serverUpdateIcon = ServerBadgeImageView()
        serverUpdateIcon.symbolConfiguration = .init(pointSize: 10.5, weight: .medium)
        serverUpdateIcon.contentTintColor = Self.serverBadgeColor
        serverUpdateIcon.imageScaling = .scaleProportionallyDown
        serverUpdateIcon.image = NSImage(
            systemSymbolName: "arrow.up.circle",
            accessibilityDescription: "Server update available"
        )
        serverUpdateIcon.isHidden = true
        dropIndicator = NSView()
        dropIndicator.wantsLayer = true
        dropIndicator.layer?.backgroundColor = NSColor(
            srgbRed: 0x57 / 255.0,
            green: 0x83 / 255.0,
            blue: 0xdd / 255.0,
            alpha: 1.0
        ).cgColor
        dropIndicator.isHidden = true
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = TabBarPalette.barBackground(tint: nil)
        dimmingView.isHidden = true
        dimmingView.frame = bounds
        addSubview(serverLabel)
        addSubview(serverRouteIcon)
        addSubview(serverUpdateIcon)
        addSubview(dimmingView)
        addSubview(dropIndicator)
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// cmd+option+1…8 select tabs 1…8; cmd+option+9 selects the last tab. Window numbers (cmd+1…9) reuse this mapping.
    static func tabIndex(forShortcutNumber number: Int, count: Int) -> Int? {
        if number == 9 { return count > 0 ? count - 1 : nil }
        return (1...8).contains(number) && number <= count ? number - 1 : nil
    }

    static func shortcutNumber(forTabAt index: Int, count: Int) -> Int? {
        if index < 8 { return index + 1 }
        return index == count - 1 ? 9 : nil
    }

    static func tabWidth(count: Int, availableWidth: CGFloat) -> CGFloat {
        guard count > 0, availableWidth > 0 else { return 0 }
        return min(maxTabWidth, floor(availableWidth / CGFloat(count)))
    }

    @discardableResult
    func update(items: [Item], availableWidth: CGFloat) -> Bool {
        let countChanged = itemViews.count != items.count
        let usableWidth = max(0, availableWidth - tabsOriginX)
        let width = Self.tabWidth(count: items.count, availableWidth: usableWidth)
        let widthChanged = abs(currentTabWidth - width) > 0.5
        self.items = items
        currentTabWidth = width

        while itemViews.count < items.count {
            let index = itemViews.count
            let itemView = TabItemView(
                frame: NSRect(
                    x: 0,
                    y: 0,
                    width: max(36, floor(width)),
                    height: max(28, bounds.height)
                )
            )
            itemView.tint = serverTint
            itemView.onMouseDown = { [weak self] event in
                self?.trackDrag(from: index, downEvent: event)
            }
            itemView.onClose = { [weak self] in
                self?.onCloseTab?(index)
            }
            addSubview(itemView, positioned: .below, relativeTo: dimmingView)
            itemViews.append(itemView)
        }
        while itemViews.count > items.count {
            itemViews.removeLast().removeFromSuperview()
        }

        for (index, item) in items.enumerated() {
            itemViews[index].configure(item)
        }
        if countChanged, showsShortcutHints {
            applyShortcutHints()
        }

        let targetWidth = max(1, tabsOriginX + width * CGFloat(items.count))
        let frameWidthChanged = abs(frame.size.width - targetWidth) > 0.5
        if frameWidthChanged {
            var updatedFrame = frame
            updatedFrame.size.width = targetWidth
            frame = updatedFrame
        }
        if countChanged || widthChanged || frameWidthChanged || needsLayout {
            needsLayout = true
            layoutSubtreeIfNeeded()
        }
        return countChanged || widthChanged || frameWidthChanged
    }


    func insertionIndex(for screenPoint: NSPoint) -> Int {
        guard let window, !items.isEmpty else { return 0 }
        let windowPoint = window.convertPoint(fromScreen: screenPoint)
        let localX = convert(windowPoint, from: nil).x - tabsOriginX
        let width = max(1, currentTabWidth)
        let raw = Int(round(localX / width))
        return max(0, min(items.count, raw))
    }

    func containsTab(atWindowPoint point: NSPoint) -> Bool {
        let local = convert(point, from: nil)
        return itemViews.contains { $0.frame.contains(local) }
    }

    private func applyShortcutHints() {
        for (index, itemView) in itemViews.enumerated() {
            let number = showsShortcutHints
                ? Self.shortcutNumber(forTabAt: index, count: itemViews.count)
                : nil
            itemView.setShortcutHint(number.map(String.init))
        }
    }

    func setDropIndicator(at index: Int?) {
        dropIndicatorIndex = index
        updateDropIndicatorFrame()
    }

    override func layout() {
        super.layout()
        dimmingView.frame = bounds
        if !serverLabel.isHidden {
            let size = serverLabel.fittingSize
            serverLabel.frame = NSRect(
                x: Self.leadingPadding,
                y: floor((bounds.height - size.height) / 2),
                width: ceil(size.width),
                height: ceil(size.height)
            )
            var cursorX = serverLabel.frame.maxX
            let iconSize = Self.serverIconSize
            let labelInkMidY = serverLabel.frame.midY - TspLabelAlignment.inkCenterDelta(for: serverLabel)
            let iconY = round(labelInkMidY - iconSize / 2)
            var hasBadge = false
            if !serverRouteIcon.isHidden {
                let w = Self.badgeWidth(for: serverRouteIcon)
                serverRouteIcon.frame = NSRect(
                    x: cursorX + Self.serverLabelToIconGap,
                    y: iconY,
                    width: w,
                    height: iconSize
                )
                cursorX = serverRouteIcon.frame.maxX
                hasBadge = true
            }
            if !serverUpdateIcon.isHidden {
                let gap = hasBadge ? Self.serverIconToIconGap : Self.serverLabelToIconGap
                let w = Self.badgeWidth(for: serverUpdateIcon)
                serverUpdateIcon.frame = NSRect(
                    x: cursorX + gap,
                    y: iconY,
                    width: w,
                    height: iconSize
                )
            }
        }
        guard !itemViews.isEmpty else { return }
        let height = bounds.height
        let usableWidth = max(0, bounds.width - tabsOriginX)
        let width = currentTabWidth > 0
            ? min(currentTabWidth, usableWidth / CGFloat(itemViews.count))
            : usableWidth / CGFloat(itemViews.count)
        for (index, itemView) in itemViews.enumerated() {
            itemView.frame = NSRect(
                x: tabsOriginX + floor(CGFloat(index) * width),
                y: 0,
                width: floor(width),
                height: height
            )
        }
        updateDropIndicatorFrame()
    }

    private func updateDropIndicatorFrame() {
        guard let index = dropIndicatorIndex else {
            dropIndicator.isHidden = true
            return
        }
        let width = max(1, currentTabWidth)
        let x = tabsOriginX + floor(CGFloat(index) * width) - 1
        dropIndicator.frame = NSRect(x: max(0, min(bounds.width - 2, x)), y: 2, width: 2, height: max(0, bounds.height - 4))
        dropIndicator.isHidden = false
    }

    private func trackDrag(from initialIndex: Int, downEvent: NSEvent) {
        guard items.indices.contains(initialIndex), let window else { return }
        onSelectTab?(initialIndex)
        let startPoint = NSEvent.mouseLocation
        var currentIndex = initialIndex
        var dragStarted = false
        var detached = false
        var previewWindow: NSWindow?
        var finalScreenPoint = startPoint

        window.trackEvents(
            matching: [.leftMouseDragged, .leftMouseUp],
            timeout: .greatestFiniteMagnitude,
            mode: .eventTracking
        ) { [weak self] event, stop in
            guard let self, let event else {
                previewWindow?.orderOut(nil)
                stop.pointee = true
                return
            }
            let screenPoint = NSEvent.mouseLocation
            switch event.type {
            case .leftMouseDragged:
                if !dragStarted {
                    guard hypot(screenPoint.x - startPoint.x, screenPoint.y - startPoint.y) >= 6 else { return }
                    dragStarted = true
                }
                let inSourceBar = abs(screenPoint.y - startPoint.y) < 36
                    && screenPoint.x >= window.frame.minX - 16
                    && screenPoint.x <= window.frame.maxX + 16
                if inSourceBar {
                    if detached {
                        detached = false
                        previewWindow?.orderOut(nil)
                        self.onDragUpdate?(currentIndex, NSPoint(x: -1e9, y: -1e9))
                    }
                    let localX = self.convert(window.convertPoint(fromScreen: screenPoint), from: nil).x - self.tabsOriginX
                    let width = max(1, self.currentTabWidth)
                    let target = max(0, min(self.items.count - 1, Int(floor(localX / width))))
                    if target != currentIndex {
                        self.onMoveTab?(currentIndex, target)
                        currentIndex = target
                    }
                } else {
                    detached = true
                    if previewWindow == nil, self.items.indices.contains(currentIndex) {
                        previewWindow = Self.makeDragPreviewWindow(title: self.items[currentIndex].title)
                    }
                    if let preview = previewWindow {
                        let origin = NSPoint(
                            x: floor(screenPoint.x - preview.frame.width / 2),
                            y: floor(screenPoint.y - preview.frame.height / 2)
                        )
                        preview.setFrameOrigin(origin)
                        preview.orderFront(nil)
                    }
                    self.onDragUpdate?(currentIndex, screenPoint)
                }
            case .leftMouseUp:
                finalScreenPoint = screenPoint
                previewWindow?.orderOut(nil)
                stop.pointee = true
            default:
                break
            }
        }

        previewWindow?.orderOut(nil)
        previewWindow = nil
        if dragStarted {
            onDragEnd?(currentIndex, finalScreenPoint, detached)
        }
    }

    private static func makeDragPreviewWindow(title: String) -> NSWindow {
        let size = NSSize(width: 180, height: 28)
        let panel = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.ignoresMouseEvents = true
        panel.hasShadow = true
        panel.alphaValue = 0.92
        let content = NSView(frame: NSRect(origin: .zero, size: size))
        content.wantsLayer = true
        content.layer?.backgroundColor = NSColor(srgbRed: 0x26 / 255.0, green: 0x26 / 255.0, blue: 0x26 / 255.0, alpha: 1.0).cgColor
        content.layer?.cornerRadius = 6
        content.layer?.borderColor = NSColor(srgbRed: 0x55 / 255.0, green: 0x55 / 255.0, blue: 0x55 / 255.0, alpha: 1.0).cgColor
        content.layer?.borderWidth = 1

        let label = NSTextField(labelWithString: title)
        label.font = TspPalette.withNerdFallback(NSFont.systemFont(ofSize: 12, weight: .medium))
        label.textColor = NSColor(srgbRed: 0xe0 / 255.0, green: 0xe0 / 255.0, blue: 0xe0 / 255.0, alpha: 1.0)
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        label.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 10),
            label.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -10),
            label.centerYAnchor.constraint(equalTo: content.centerYAnchor),
        ])
        panel.contentView = content
        return panel
    }
}

@MainActor
private final class NonInteractiveImageView: NSImageView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private final class ServerBadgeImageView: NSImageView {
    override var mouseDownCanMoveWindow: Bool { true }
}

/// Rounded 10×10 color swatch button shown inline after each hosting member's name in Remote Access.
@MainActor
final class MemberColorSwatchButton: NSButton {
    static let size: CGFloat = 10

    init(tint: Int) {
        super.init(frame: NSRect(x: 0, y: 0, width: Self.size, height: Self.size))
        isBordered = false
        title = ""
        bezelStyle = .regularSquare
        focusRingType = .none
        wantsLayer = true
        layer?.cornerRadius = 2.5
        layer?.backgroundColor = TabBarPalette.swatchColor(tint: tint).cgColor
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.white.withAlphaComponent(0.28).cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var isEnabled: Bool {
        didSet { alphaValue = isEnabled ? 1.0 : 0.45 }
    }
}

/// 8×2 swatch grid for picking any of the 16 vivid OKLCH server tints inside an `NSMenu`.
@MainActor
final class ServerColorSwatchGridView: NSView {
    static let columns = 8
    static let rows = 2
    static let swatchSize: CGFloat = 24
    static let gap: CGFloat = 6
    static let insetX: CGFloat = 14
    static let insetY: CGFloat = 8

    private let selectedTint: Int?
    private let onSelect: (Int) -> Void
    private var hoveredTint: Int? {
        didSet {
            guard hoveredTint != oldValue else { return }
            needsDisplay = true
        }
    }
    private var trackingArea: NSTrackingArea?

    static var intrinsicSize: NSSize {
        NSSize(
            width: insetX * 2 + CGFloat(columns) * swatchSize + CGFloat(columns - 1) * gap,
            height: insetY * 2 + CGFloat(rows) * swatchSize + CGFloat(rows - 1) * gap
        )
    }

    init(selectedTint: Int?, onSelect: @escaping (Int) -> Void) {
        self.selectedTint = selectedTint.map(TabBarPalette.normalizedTint)
        self.onSelect = onSelect
        super.init(frame: NSRect(origin: .zero, size: Self.intrinsicSize))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var isFlipped: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    private func rect(forTint tint: Int) -> NSRect {
        let row = tint / Self.columns
        let col = tint % Self.columns
        return NSRect(
            x: Self.insetX + CGFloat(col) * (Self.swatchSize + Self.gap),
            y: Self.insetY + CGFloat(row) * (Self.swatchSize + Self.gap),
            width: Self.swatchSize,
            height: Self.swatchSize
        )
    }

    func tint(at point: NSPoint) -> Int? {
        for tint in 0..<TabBarPalette.tintCount {
            if rect(forTint: tint).contains(point) { return tint }
        }
        return nil
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        hoveredTint = tint(at: point)
    }

    override func mouseExited(with event: NSEvent) {
        hoveredTint = nil
    }

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let chosen = tint(at: point) {
            onSelect(chosen)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        for tint in 0..<TabBarPalette.tintCount {
            let cell = rect(forTint: tint)
            guard cell.intersects(dirtyRect) else { continue }
            let path = NSBezierPath(roundedRect: cell, xRadius: 5, yRadius: 5)
            TabBarPalette.swatchColor(tint: tint).setFill()
            path.fill()

            if tint == selectedTint {
                NSColor.white.setStroke()
                let ring = NSBezierPath(roundedRect: cell.insetBy(dx: 1, dy: 1), xRadius: 4, yRadius: 4)
                ring.lineWidth = 2
                ring.stroke()
            } else if tint == hoveredTint {
                NSColor.white.withAlphaComponent(0.75).setStroke()
                let ring = NSBezierPath(roundedRect: cell.insetBy(dx: 0.75, dy: 0.75), xRadius: 4.5, yRadius: 4.5)
                ring.lineWidth = 1.5
                ring.stroke()
            }
        }
    }
}

/// Title-bar colors. Remote-server windows are tinted so they are recognizable at a glance; swarm
/// peers use their color from `cterm-net` (configured in Remote Access), falling back to a 16-hue
/// OKLCH hash of the host name. A `nil` tint is the neutral local palette.
@MainActor
enum TabBarPalette {
    static let tintCount = 16

    static func normalizedTint(_ raw: Int) -> Int {
        ((raw % tintCount) + tintCount) % tintCount
    }

    /// Stable across launches (64-bit FNV-1a + MurmurHash3 fmix64 avalanche).
    static func tint(forHost host: String) -> Int {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in host.lowercased().utf8 {
            hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01b3
        }
        hash ^= hash >> 33
        hash &*= 0xff51_afd7_ed55_8ccd
        hash ^= hash >> 33
        hash &*= 0xc4ce_b9fe_1a85_ec53
        hash ^= hash >> 33
        return Int(hash % UInt64(tintCount))
    }

    static func barBackground(tint: Int?) -> CGColor { color(.bar, tint) }
    static func activeTab(tint: Int?) -> CGColor { color(.activeTab, tint) }
    static func tabSeparator(tint: Int?) -> CGColor { color(.tabSeparator, tint) }
    static func contentSeparator(tint: Int?) -> CGColor { color(.contentSeparator, tint) }

    /// Vivid swatch color for the 8×2 picker grid and Remote Access member rows, matching the hue of `tint`.
    static func swatchColor(tint: Int) -> NSColor {
        swatches[normalizedTint(tint)]
    }

    private enum Role: Int { case bar, activeTab, tabSeparator, contentSeparator }

    private static let local: [CGColor] = [
        rgb(0x00, 0x00, 0x00), rgb(0x26, 0x26, 0x26), rgb(0x22, 0x22, 0x22), rgb(0x33, 0x33, 0x33),
    ]

    /// Tint 0 is this vivid red set; tint n keeps each color's OKLCH lightness and maximizes chroma
    /// within sRGB while rotating hue by n/tintCount of a turn, so all 16 tints read vividly and equally bright.
    private static let red: [(Int, Int, Int)] = [
        (0x52, 0x10, 0x10), (0x82, 0x1e, 0x1e), (0x6c, 0x18, 0x18), (0x98, 0x28, 0x28),
    ]

    private static let swatchRed: (Int, Int, Int) = (0xd8, 0x34, 0x34)

    private static let tinted: [[CGColor]] = (0..<tintCount).map { tint in
        let rotation = Double(tint) * 2.0 * .pi / Double(tintCount)
        return red.map { hueRotated($0, by: rotation).cgColor }
    }

    private static let swatches: [NSColor] = (0..<tintCount).map { tint in
        hueRotated(swatchRed, by: Double(tint) * 2.0 * .pi / Double(tintCount))
    }

    private static func color(_ role: Role, _ tint: Int?) -> CGColor {
        guard let tint else { return local[role.rawValue] }
        return tinted[normalizedTint(tint)][role.rawValue]
    }

    private static func rgb(_ r: Int, _ g: Int, _ b: Int) -> CGColor {
        NSColor(srgbRed: CGFloat(r) / 255.0, green: CGFloat(g) / 255.0, blue: CGFloat(b) / 255.0, alpha: 1.0).cgColor
    }

    /// Rotates an sRGB color's OKLCH hue, lowering chroma only as far as needed to stay inside sRGB.
    private static func hueRotated(_ srgb: (Int, Int, Int), by rotation: Double) -> NSColor {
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
        return NSColor(srgbRed: gamma(rgb.0), green: gamma(rgb.1), blue: gamma(rgb.2), alpha: 1.0)
    }

    private static func linear(_ component: Int) -> Double {
        let c = Double(component) / 255.0
        return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
    }

    private static func gamma(_ c: Double) -> CGFloat {
        let c = min(max(c, 0), 1)
        return CGFloat(c <= 0.0031308 ? 12.92 * c : 1.055 * pow(c, 1 / 2.4) - 0.055)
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

@MainActor
private final class TabItemView: NSView {
    private static let activeTextColor = NSColor(
        srgbRed: 0xf2 / 255.0,
        green: 0xf2 / 255.0,
        blue: 0xf2 / 255.0,
        alpha: 1.0
    )
    private static let inactiveTextColor = NSColor(
        srgbRed: 0x88 / 255.0,
        green: 0x88 / 255.0,
        blue: 0x88 / 255.0,
        alpha: 1.0
    )

    var tint: Int? {
        didSet {
            guard tint != oldValue else { return }
            applyBackgroundColors()
        }
    }

    var onMouseDown: ((NSEvent) -> Void)?
    var onClose: (() -> Void)?

    private static let waitingDotColor = NSColor(srgbRed: 0xe5 / 255.0, green: 0xa9 / 255.0, blue: 0x3c / 255.0, alpha: 1.0).cgColor
    private static let failedDotColor = NSColor(srgbRed: 0xe0 / 255.0, green: 0x5a / 255.0, blue: 0x5a / 255.0, alpha: 1.0).cgColor
    private static let shortcutHintColor = NSColor(srgbRed: 0x4e / 255.0, green: 0xcb / 255.0, blue: 0x71 / 255.0, alpha: 1.0)
    private static let finishedDotColor = shortcutHintColor.cgColor

    private let attentionDot: NSView
    private let titleField: NSTextField
    private let maximizeIndicator: NonInteractiveImageView
    private let shortcutLabel: NSTextField
    /// Bordered square around `shortcutLabel`; owns visibility and layout of the cmd+N hint.
    private let shortcutBadge: NSView
    private let closeButton: NSButton
    private let rightSeparator: NSView
    private var titleLeadingConstraint: NSLayoutConstraint!
    private var titleToCloseConstraint: NSLayoutConstraint!
    private var titleToMaximizeConstraint: NSLayoutConstraint!
    private var titleToShortcutConstraint: NSLayoutConstraint!
    private var maximizeToCloseConstraint: NSLayoutConstraint!
    private var maximizeToShortcutConstraint: NSLayoutConstraint!
    private var lastItem: TabBarView.Item?
    override var mouseDownCanMoveWindow: Bool { false }

    override init(frame frameRect: NSRect) {
        attentionDot = NSView()
        attentionDot.wantsLayer = true
        attentionDot.layer?.cornerRadius = 3
        attentionDot.isHidden = true
        attentionDot.translatesAutoresizingMaskIntoConstraints = false
        titleField = NSTextField(labelWithString: "")
        titleField.lineBreakMode = .byTruncatingTail
        titleField.maximumNumberOfLines = 1
        titleField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleField.translatesAutoresizingMaskIntoConstraints = false
        maximizeIndicator = NonInteractiveImageView()
        maximizeIndicator.imageScaling = .scaleNone
        if let symbol = NSImage(systemSymbolName: "square.on.square", accessibilityDescription: nil) {
            let config = NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold)
            maximizeIndicator.image = symbol.withSymbolConfiguration(config) ?? symbol
        }
        maximizeIndicator.isHidden = true
        maximizeIndicator.translatesAutoresizingMaskIntoConstraints = false

        shortcutLabel = NSTextField(labelWithString: "")
        shortcutLabel.font = .monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
        shortcutLabel.textColor = Self.shortcutHintColor
        shortcutLabel.alignment = .center
        shortcutLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        shortcutLabel.translatesAutoresizingMaskIntoConstraints = false

        shortcutBadge = NSView()
        shortcutBadge.wantsLayer = true
        shortcutBadge.layer?.cornerRadius = 3
        shortcutBadge.layer?.borderWidth = 1
        shortcutBadge.layer?.borderColor = Self.shortcutHintColor.cgColor
        shortcutBadge.layer?.backgroundColor = Self.shortcutHintColor.withAlphaComponent(0.14).cgColor
        shortcutBadge.isHidden = true
        shortcutBadge.setContentCompressionResistancePriority(.required, for: .horizontal)
        shortcutBadge.translatesAutoresizingMaskIntoConstraints = false
        shortcutBadge.addSubview(shortcutLabel)

        closeButton = NSButton()
        closeButton.isBordered = false
        closeButton.bezelStyle = .inline
        closeButton.focusRingType = .none
        closeButton.imagePosition = .imageOnly
        if let symbol = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close Tab") {
            let config = NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold)
            closeButton.image = symbol.withSymbolConfiguration(config) ?? symbol
        } else {
            closeButton.title = "×"
            closeButton.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        }
        closeButton.translatesAutoresizingMaskIntoConstraints = false

        rightSeparator = NSView()
        rightSeparator.wantsLayer = true
        rightSeparator.layer?.backgroundColor = TabBarPalette.tabSeparator(tint: nil)
        rightSeparator.translatesAutoresizingMaskIntoConstraints = false

        super.init(frame: frameRect)
        wantsLayer = true
        closeButton.target = self
        closeButton.action = #selector(closeClicked)
        addSubview(attentionDot)
        addSubview(titleField)
        addSubview(maximizeIndicator)
        addSubview(shortcutBadge)
        addSubview(closeButton)
        addSubview(rightSeparator)

        titleLeadingConstraint = titleField.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10)
        titleToCloseConstraint = titleField.trailingAnchor.constraint(
            equalTo: closeButton.leadingAnchor,
            constant: -4
        )
        titleToMaximizeConstraint = titleField.trailingAnchor.constraint(
            equalTo: maximizeIndicator.leadingAnchor,
            constant: -4
        )
        titleToShortcutConstraint = titleField.trailingAnchor.constraint(
            equalTo: shortcutBadge.leadingAnchor,
            constant: -4
        )
        maximizeToCloseConstraint = maximizeIndicator.trailingAnchor.constraint(
            equalTo: closeButton.leadingAnchor,
            constant: -2
        )
        maximizeToShortcutConstraint = maximizeIndicator.trailingAnchor.constraint(
            equalTo: shortcutBadge.leadingAnchor,
            constant: -2
        )

        NSLayoutConstraint.activate([
            attentionDot.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 9),
            attentionDot.centerYAnchor.constraint(equalTo: centerYAnchor, constant: 1),
            attentionDot.widthAnchor.constraint(equalToConstant: 6),
            attentionDot.heightAnchor.constraint(equalToConstant: 6),
            titleLeadingConstraint,
            titleToCloseConstraint,
            titleField.centerYAnchor.constraint(equalTo: centerYAnchor, constant: 1),
            maximizeToCloseConstraint,
            maximizeIndicator.centerYAnchor.constraint(equalTo: centerYAnchor, constant: 1),
            shortcutBadge.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor, constant: -2),
            shortcutBadge.centerYAnchor.constraint(equalTo: centerYAnchor, constant: 1),
            shortcutBadge.heightAnchor.constraint(equalToConstant: 15),
            shortcutBadge.widthAnchor.constraint(equalTo: shortcutBadge.heightAnchor),
            shortcutLabel.centerXAnchor.constraint(equalTo: shortcutBadge.centerXAnchor),
            shortcutLabel.centerYAnchor.constraint(equalTo: shortcutBadge.centerYAnchor),
            maximizeIndicator.widthAnchor.constraint(equalToConstant: 12),
            maximizeIndicator.heightAnchor.constraint(equalToConstant: 12),
            closeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            closeButton.centerYAnchor.constraint(equalTo: centerYAnchor, constant: 1),
            closeButton.widthAnchor.constraint(equalToConstant: 16),
            closeButton.heightAnchor.constraint(equalToConstant: 16),
            rightSeparator.trailingAnchor.constraint(equalTo: trailingAnchor),
            rightSeparator.topAnchor.constraint(equalTo: topAnchor),
            rightSeparator.bottomAnchor.constraint(equalTo: bottomAnchor),
            rightSeparator.widthAnchor.constraint(equalToConstant: 1),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func configure(_ item: TabBarView.Item) {
        let prev = lastItem
        guard prev != item else { return }
        lastItem = item

        if prev?.title != item.title {
            titleField.stringValue = item.title
        }
        if prev?.isSelected != item.isSelected {
            titleField.font = TspPalette.withNerdFallback(NSFont.systemFont(ofSize: 12, weight: item.isSelected ? .medium : .regular))
            titleField.textColor = item.isSelected ? Self.activeTextColor : Self.inactiveTextColor
            let iconTint = item.isSelected ? Self.activeTextColor.withAlphaComponent(0.7) : Self.inactiveTextColor
            maximizeIndicator.contentTintColor = iconTint
            closeButton.contentTintColor = iconTint
            applyBackgroundColors()
        }
        if prev?.isMaximized != item.isMaximized {
            maximizeIndicator.isHidden = !item.isMaximized
            updateTrailingAccessoryConstraints()
        }
        if prev?.attention != item.attention {
            switch item.attention {
            case .waiting:
                attentionDot.layer?.backgroundColor = Self.waitingDotColor
                attentionDot.isHidden = false
                if titleLeadingConstraint.constant != 20 { titleLeadingConstraint.constant = 20 }
            case .failed:
                attentionDot.layer?.backgroundColor = Self.failedDotColor
                attentionDot.isHidden = false
                if titleLeadingConstraint.constant != 20 { titleLeadingConstraint.constant = 20 }
            case .finished:
                attentionDot.layer?.backgroundColor = Self.finishedDotColor
                attentionDot.isHidden = false
                if titleLeadingConstraint.constant != 20 { titleLeadingConstraint.constant = 20 }
            case .working, .idle, nil:
                attentionDot.isHidden = true
                if titleLeadingConstraint.constant != 10 { titleLeadingConstraint.constant = 10 }
            }
        }
    }

    private func applyBackgroundColors() {
        layer?.backgroundColor = lastItem?.isSelected == true
            ? TabBarPalette.activeTab(tint: tint)
            : TabBarPalette.barBackground(tint: tint)
        rightSeparator.layer?.backgroundColor = TabBarPalette.tabSeparator(tint: tint)
    }

    func setShortcutHint(_ hint: String?) {
        let text = hint ?? ""
        guard shortcutLabel.stringValue != text else { return }
        shortcutLabel.stringValue = text
        shortcutBadge.isHidden = text.isEmpty
        updateTrailingAccessoryConstraints()
    }

    /// Lays out `title [maximize] [shortcut] x` with only the visible accessories.
    private func updateTrailingAccessoryConstraints() {
        let maximized = !maximizeIndicator.isHidden
        let hinted = !shortcutBadge.isHidden
        NSLayoutConstraint.deactivate([
            titleToCloseConstraint, titleToMaximizeConstraint, titleToShortcutConstraint,
            maximizeToCloseConstraint, maximizeToShortcutConstraint,
        ])
        NSLayoutConstraint.activate([
            maximized ? titleToMaximizeConstraint : hinted ? titleToShortcutConstraint : titleToCloseConstraint,
            hinted ? maximizeToShortcutConstraint : maximizeToCloseConstraint,
        ])
    }

    @objc private func closeClicked() {
        onClose?()
    }

    override func mouseDown(with event: NSEvent) {
        onMouseDown?(event)
    }
}

/// Translucent black wash over the header (tab bar and titlebar strip) of a non-key window.
/// Ignores hits so clicks still reach (and focus) the controls underneath.
@MainActor
final class InactiveWindowDimmingView: NSView {
    static let alpha: CGFloat = 0.55

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = NSColor(white: 0, alpha: Self.alpha).cgColor
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Large white window-number square (the tab shortcut badge, scaled up) overlaid on a window's center; never takes mouse input.
final class WindowNumberBadgeView: NSView {
    private static let side: CGFloat = 132
    private let label = NSTextField(labelWithString: "")

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 18
        layer?.borderWidth = 4
        layer?.borderColor = NSColor.white.cgColor
        layer?.backgroundColor = NSColor(white: 0.08, alpha: 0.85).cgColor
        isHidden = true
        translatesAutoresizingMaskIntoConstraints = false
        label.font = .monospacedDigitSystemFont(ofSize: 80, weight: .semibold)
        label.textColor = .white
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Self.side),
            heightAnchor.constraint(equalToConstant: Self.side),
            label.centerXAnchor.constraint(equalTo: centerXAnchor),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func setNumber(_ number: Int?) {
        label.stringValue = number.map(String.init) ?? ""
        isHidden = number == nil
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
