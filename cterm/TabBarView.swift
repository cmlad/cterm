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
    private let dropIndicator: NSView
    private var dropIndicatorIndex: Int?
    private let serverLabel: NSTextField
    /// Shows each tab's cmd+option+number shortcut next to its close button.
    var showsShortcutHints = false {
        didSet {
            guard showsShortcutHints != oldValue else { return }
            applyShortcutHints()
        }
    }
    /// X where the first tab starts: past the remote server label when one is shown.
    private var tabsOriginX: CGFloat = TabBarView.leadingPadding

    /// Remote server shown in bold before the first tab; `nil` for the local server.
    var serverName: String? {
        didSet {
            guard serverName != oldValue else { return }
            serverLabel.stringValue = serverName ?? ""
            serverLabel.isHidden = serverName == nil
            for itemView in itemViews { itemView.isRemote = serverName != nil }
            layer?.backgroundColor = serverName == nil ? nil : TabBarPalette.barBackground(remote: true)
            tabsOriginX = serverName == nil
                ? Self.leadingPadding
                : Self.leadingPadding + ceil(serverLabel.fittingSize.width) + 8
            needsLayout = true
        }
    }

    var serverToolTip: String? {
        get { serverLabel.toolTip }
        set { serverLabel.toolTip = newValue }
    }

    override init(frame frameRect: NSRect) {
        serverLabel = NSTextField(labelWithString: "")
        serverLabel.font = .boldSystemFont(ofSize: 12)
        serverLabel.textColor = .white
        serverLabel.lineBreakMode = .byClipping
        serverLabel.isHidden = true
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
        addSubview(serverLabel)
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
            let itemView = TabItemView()
            itemView.isRemote = serverName != nil
            itemView.onMouseDown = { [weak self] event in
                self?.trackDrag(from: index, downEvent: event)
            }
            itemView.onClose = { [weak self] in
                self?.onCloseTab?(index)
            }
            addSubview(itemView, positioned: .below, relativeTo: dropIndicator)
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
        if !serverLabel.isHidden {
            let size = serverLabel.fittingSize
            serverLabel.frame = NSRect(
                x: Self.leadingPadding,
                y: floor((bounds.height - size.height) / 2),
                width: ceil(size.width),
                height: ceil(size.height)
            )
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
        label.font = NSFont.systemFont(ofSize: 12, weight: .medium)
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

/// Title-bar colors; remote-server windows use a red-tinted set so they are recognizable at a glance.
@MainActor
enum TabBarPalette {
    static func barBackground(remote: Bool) -> CGColor {
        remote ? rgb(0x24, 0x0c, 0x0c) : rgb(0x00, 0x00, 0x00)
    }

    static func activeTab(remote: Bool) -> CGColor {
        remote ? rgb(0x4d, 0x1c, 0x1c) : rgb(0x26, 0x26, 0x26)
    }

    static func tabSeparator(remote: Bool) -> CGColor {
        remote ? rgb(0x3d, 0x18, 0x18) : rgb(0x22, 0x22, 0x22)
    }

    static func contentSeparator(remote: Bool) -> CGColor {
        remote ? rgb(0x5c, 0x24, 0x24) : rgb(0x33, 0x33, 0x33)
    }

    private static func rgb(_ r: Int, _ g: Int, _ b: Int) -> CGColor {
        NSColor(srgbRed: CGFloat(r) / 255.0, green: CGFloat(g) / 255.0, blue: CGFloat(b) / 255.0, alpha: 1.0).cgColor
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

    var isRemote = false {
        didSet {
            guard isRemote != oldValue else { return }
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
        rightSeparator.layer?.backgroundColor = TabBarPalette.tabSeparator(remote: false)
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
            ? TabBarPalette.activeTab(remote: isRemote)
            : TabBarPalette.barBackground(remote: isRemote)
        rightSeparator.layer?.backgroundColor = TabBarPalette.tabSeparator(remote: isRemote)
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
