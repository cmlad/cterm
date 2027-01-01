import AppKit

/// Lightweight per-tab container whose visibility toggles via `CALayer.isHidden` in O(1)
/// instead of `NSView.isHidden`, avoiding multi-thousand-view AppKit tree walks and Core
/// Animation backing-store evictions on tab switches while blocking hit-testing and
/// accessibility for inactive tabs.
@MainActor
final class TabHostView: NSView {
    weak var hostedView: NSView?

    var isTabActive: Bool = true {
        didSet {
            guard isTabActive != oldValue else { return }
            layer?.isHidden = !isTabActive
            layer?.zPosition = isTabActive ? 1 : 0
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.zPosition = 1
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func mount(_ view: NSView) {
        hostedView = view
        view.translatesAutoresizingMaskIntoConstraints = true
        view.autoresizingMask = []
        view.frame = bounds
        if view.superview !== self {
            addSubview(view)
        }
    }

    override func layout() {
        guard isTabActive else { return }
        super.layout()
        if let hostedView, hostedView.frame != bounds {
            hostedView.frame = bounds
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard isTabActive else { return nil }
        return super.hitTest(point)
    }

    override func isAccessibilityElement() -> Bool { false }

    override func accessibilityChildren() -> [Any]? {
        isTabActive ? super.accessibilityChildren() : []
    }

    static func isViewInActiveTab(_ view: NSView) -> Bool {
        var cursor: NSView? = view
        while let current = cursor {
            if let host = current as? TabHostView {
                return host.isTabActive
            }
            cursor = current.superview
        }
        return true
    }
}

@MainActor
private final class TerminalSplitView: NSSplitView {
    private static let lineColor = NSColor(
        srgbRed: 0x2a / 255.0,
        green: 0x2a / 255.0,
        blue: 0x2a / 255.0,
        alpha: 1.0
    )

    override var dividerColor: NSColor { Self.lineColor }

    var onDividerTrackingEnded: (() -> Void)?

    override func resetCursorRects() {
        guard TabHostView.isViewInActiveTab(self) else {
            discardCursorRects()
            return
        }
        super.resetCursorRects()
    }

    override func mouseDown(with event: NSEvent) {
        let before = arrangedSubviews.map(\.frame)
        super.mouseDown(with: event)
        if before != arrangedSubviews.map(\.frame) {
            onDividerTrackingEnded?()
        }
    }
}

@MainActor
private final class MaximizedBadgeView: NSView {
    private static let fillColor = NSColor(
        srgbRed: 0x26 / 255.0,
        green: 0x26 / 255.0,
        blue: 0x26 / 255.0,
        alpha: 0.85
    ).cgColor
    private static let borderColor = NSColor(
        srgbRed: 0x55 / 255.0,
        green: 0x55 / 255.0,
        blue: 0x55 / 255.0,
        alpha: 1.0
    ).cgColor
    private static let iconTint = NSColor(
        srgbRed: 0xe0 / 255.0,
        green: 0xe0 / 255.0,
        blue: 0xe0 / 255.0,
        alpha: 1.0
    )

    override var wantsUpdateLayer: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        let iconView = NSImageView()
        iconView.imageScaling = .scaleNone
        if let symbol = NSImage(systemSymbolName: "square.on.square", accessibilityDescription: nil) {
            let config = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
            iconView.image = symbol.withSymbolConfiguration(config) ?? symbol
        }
        iconView.contentTintColor = Self.iconTint
        iconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)
        NSLayoutConstraint.activate([
            iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func updateLayer() {
        layer?.backgroundColor = Self.fillColor
        layer?.borderColor = Self.borderColor
        layer?.borderWidth = 1
        layer?.cornerRadius = 5
        layer?.zPosition = 2
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

@MainActor
private final class LinkPreviewView: NSView {
    private static let fillColor = NSColor(
        srgbRed: 0x1e / 255.0,
        green: 0x1e / 255.0,
        blue: 0x1e / 255.0,
        alpha: 0.92
    ).cgColor
    private static let borderColor = NSColor(
        srgbRed: 0x4a / 255.0,
        green: 0x4a / 255.0,
        blue: 0x4a / 255.0,
        alpha: 1.0
    ).cgColor
    private static let textColor = NSColor(
        srgbRed: 0xd8 / 255.0,
        green: 0xd8 / 255.0,
        blue: 0xd8 / 255.0,
        alpha: 1.0
    )

    private let label: NSTextField

    override var wantsUpdateLayer: Bool { true }

    override init(frame frameRect: NSRect) {
        label = NSTextField(labelWithString: "")
        label.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        label.textColor = Self.textColor
        label.lineBreakMode = .byTruncatingMiddle
        label.maximumNumberOfLines = 1
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.translatesAutoresizingMaskIntoConstraints = false

        super.init(frame: frameRect)
        wantsLayer = true
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func update(url: String?) {
        if let url, !url.isEmpty {
            label.stringValue = url
            isHidden = false
        } else {
            label.stringValue = ""
            isHidden = true
        }
    }

    override func updateLayer() {
        layer?.backgroundColor = Self.fillColor
        layer?.borderColor = Self.borderColor
        layer?.borderWidth = 1
        layer?.cornerRadius = 4
        layer?.zPosition = 2
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

@MainActor
final class SearchBarView: NSView, NSTextFieldDelegate {
    private static let fillColor = NSColor(
        srgbRed: 0x1e / 255.0,
        green: 0x1e / 255.0,
        blue: 0x1e / 255.0,
        alpha: 0.95
    ).cgColor
    private static let borderColor = NSColor(
        srgbRed: 0x4a / 255.0,
        green: 0x4a / 255.0,
        blue: 0x4a / 255.0,
        alpha: 1.0
    ).cgColor
    private static let textColor = NSColor(
        srgbRed: 0xf0 / 255.0,
        green: 0xf0 / 255.0,
        blue: 0xf0 / 255.0,
        alpha: 1.0
    )
    private static let mutedColor = NSColor(
        srgbRed: 0x99 / 255.0,
        green: 0x99 / 255.0,
        blue: 0x99 / 255.0,
        alpha: 1.0
    )

    var onQueryChanged: ((String) -> Void)?
    var onNext: (() -> Void)?
    var onPrevious: (() -> Void)?
    var onClose: (() -> Void)?
    var onVisibilityChanged: (() -> Void)?

    override var isHidden: Bool {
        didSet {
            guard isHidden != oldValue else { return }
            onVisibilityChanged?()
        }
    }

    let textField: NSTextField
    private let countLabel: NSTextField
    private let previousButton: NSButton
    private let nextButton: NSButton
    private let closeButton: NSButton
    private var totalMatches: Int?
    private var selectedMatch: Int?

    var query: String { textField.stringValue }
    var countText: String { countLabel.stringValue }

    override var wantsUpdateLayer: Bool { true }

    override init(frame frameRect: NSRect) {
        textField = NSTextField()
        textField.isEditable = true
        textField.isSelectable = true
        textField.isBezeled = false
        textField.drawsBackground = false
        textField.focusRingType = .none
        textField.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        textField.textColor = Self.textColor
        textField.placeholderString = "Find…"
        textField.usesSingleLineMode = true
        textField.lineBreakMode = .byClipping
        textField.cell?.isScrollable = true
        textField.cell?.wraps = false
        textField.translatesAutoresizingMaskIntoConstraints = false

        countLabel = NSTextField(labelWithString: "")
        countLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        countLabel.textColor = Self.mutedColor
        countLabel.alignment = .right
        countLabel.setContentHuggingPriority(.required, for: .horizontal)
        countLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        countLabel.translatesAutoresizingMaskIntoConstraints = false

        previousButton = Self.makeIconButton(symbol: "chevron.up", fallback: "↑", toolTip: "Previous Match")
        nextButton = Self.makeIconButton(symbol: "chevron.down", fallback: "↓", toolTip: "Next Match")
        closeButton = Self.makeIconButton(symbol: "xmark", fallback: "×", toolTip: "Close Search")

        super.init(frame: frameRect)
        wantsLayer = true
        textField.delegate = self
        previousButton.target = self
        previousButton.action = #selector(previousClicked)
        nextButton.target = self
        nextButton.action = #selector(nextClicked)
        closeButton.target = self
        closeButton.action = #selector(closeClicked)

        addSubview(textField)
        addSubview(countLabel)
        addSubview(previousButton)
        addSubview(nextButton)
        addSubview(closeButton)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 28),
            textField.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            textField.centerYAnchor.constraint(equalTo: centerYAnchor),
            textField.widthAnchor.constraint(greaterThanOrEqualToConstant: 120),
            textField.widthAnchor.constraint(lessThanOrEqualToConstant: 220),
            countLabel.leadingAnchor.constraint(equalTo: textField.trailingAnchor, constant: 6),
            countLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            previousButton.leadingAnchor.constraint(equalTo: countLabel.trailingAnchor, constant: 4),
            previousButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            previousButton.widthAnchor.constraint(equalToConstant: 18),
            previousButton.heightAnchor.constraint(equalToConstant: 18),
            nextButton.leadingAnchor.constraint(equalTo: previousButton.trailingAnchor, constant: 2),
            nextButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            nextButton.widthAnchor.constraint(equalToConstant: 18),
            nextButton.heightAnchor.constraint(equalToConstant: 18),
            closeButton.leadingAnchor.constraint(equalTo: nextButton.trailingAnchor, constant: 2),
            closeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            closeButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 18),
            closeButton.heightAnchor.constraint(equalToConstant: 18),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    private static func makeIconButton(symbol: String, fallback: String, toolTip: String) -> NSButton {
        let button = NSButton()
        button.isBordered = false
        button.bezelStyle = .inline
        button.focusRingType = .none
        button.imagePosition = .imageOnly
        button.toolTip = toolTip
        button.contentTintColor = mutedColor
        if let image = NSImage(systemSymbolName: symbol, accessibilityDescription: toolTip) {
            let config = NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold)
            button.image = image.withSymbolConfiguration(config) ?? image
        } else {
            button.title = fallback
        }
        button.translatesAutoresizingMaskIntoConstraints = false
        return button
    }

    override func updateLayer() {
        layer?.backgroundColor = Self.fillColor
        layer?.borderColor = Self.borderColor
        layer?.borderWidth = 1
        layer?.cornerRadius = 6
        layer?.zPosition = 2
    }

    func setQuery(_ value: String) {
        textField.stringValue = value
        if value.isEmpty {
            totalMatches = nil
            selectedMatch = nil
        }
        refreshCountLabel()
    }

    func setTotal(_ total: Int?) {
        totalMatches = total
        refreshCountLabel()
    }

    func setSelected(_ selected: Int?) {
        selectedMatch = selected
        refreshCountLabel()
    }

    func focusField(selectAll: Bool = true) {
        window?.makeFirstResponder(textField)
        if selectAll {
            textField.currentEditor()?.selectAll(nil)
        }
    }

    func containsFirstResponder(in window: NSWindow?) -> Bool {
        guard let responder = window?.firstResponder else { return false }
        if responder === textField { return true }
        if let view = responder as? NSView {
            return view.isDescendant(of: self)
        }
        return false
    }

    static func formatMatchCount(query: String, selected: Int?, total: Int?) -> String {
        guard !query.isEmpty, let total else { return "" }
        if total == 0 { return "0/0" }
        if let selected, selected >= 0 {
            return "\(selected + 1)/\(total)"
        }
        return "-/\(total)"
    }

    private func refreshCountLabel() {
        countLabel.stringValue = Self.formatMatchCount(
            query: textField.stringValue,
            selected: selectedMatch,
            total: totalMatches
        )
    }

    func controlTextDidChange(_ obj: Notification) {
        if textField.stringValue.isEmpty {
            totalMatches = nil
            selectedMatch = nil
            refreshCountLabel()
        }
        onQueryChanged?(textField.stringValue)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            if NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
                onPrevious?()
            } else {
                onNext?()
            }
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            onClose?()
            return true
        }
        return false
    }

    @objc private func previousClicked() { onPrevious?() }
    @objc private func nextClicked() { onNext?() }
    @objc private func closeClicked() { onClose?() }
}

enum ShellEscape {
    private static let unsafeCharacters = CharacterSet(
        charactersIn: " \t\n\r'\"\\$`()[]{}*?;&|<>!#~"
    )

    static func escape(_ path: String) -> String {
        if path.isEmpty { return "''" }
        var out = ""
        out.reserveCapacity(path.count + 8)
        for scalar in path.unicodeScalars {
            if unsafeCharacters.contains(scalar) {
                out.append("\\")
            }
            out.unicodeScalars.append(scalar)
        }
        return out
    }
}

enum PaneProgressState: Equatable {
    case hidden
    case set(Int)
    case error(Int?)
    case pause(Int?)
    case indeterminate
}

@MainActor
final class ProgressBarView: NSView {
    private static let activeColor = NSColor(
        srgbRed: 0x57 / 255.0,
        green: 0x83 / 255.0,
        blue: 0xdd / 255.0,
        alpha: 1.0
    ).cgColor
    private static let errorColor = NSColor(
        srgbRed: 0xff / 255.0,
        green: 0x45 / 255.0,
        blue: 0x3a / 255.0,
        alpha: 1.0
    ).cgColor
    private static let pauseColor = NSColor(
        srgbRed: 0xff / 255.0,
        green: 0xd6 / 255.0,
        blue: 0x0a / 255.0,
        alpha: 1.0
    ).cgColor

    private let barLayer = CALayer()
    private(set) var state: PaneProgressState = .hidden

    var fillWidth: CGFloat { barLayer.frame.width }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.zPosition = 2
        layer?.masksToBounds = true
        layer?.addSublayer(barLayer)
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func update(state: PaneProgressState) {
        self.state = state
        isHidden = state == .hidden
        applyBarLayout()
    }

    override func layout() {
        super.layout()
        applyBarLayout()
    }

    private func applyBarLayout() {
        layer?.zPosition = 2
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        barLayer.removeAnimation(forKey: "indeterminate")
        let width = bounds.width
        let height = bounds.height

        switch state {
        case .hidden:
            barLayer.frame = .zero
        case .set(let pct):
            let fraction = CGFloat(max(0, min(100, pct))) / 100.0
            barLayer.backgroundColor = Self.activeColor
            barLayer.frame = CGRect(x: 0, y: 0, width: width * fraction, height: height)
        case .error(let pct):
            let fraction = pct.map { CGFloat(max(0, min(100, $0))) / 100.0 } ?? 1.0
            barLayer.backgroundColor = Self.errorColor
            barLayer.frame = CGRect(x: 0, y: 0, width: width * fraction, height: height)
        case .pause(let pct):
            let fraction = pct.map { CGFloat(max(0, min(100, $0))) / 100.0 } ?? 1.0
            barLayer.backgroundColor = Self.pauseColor
            barLayer.frame = CGRect(x: 0, y: 0, width: width * fraction, height: height)
        case .indeterminate:
            let segmentWidth = max(32, width * 0.28)
            barLayer.backgroundColor = Self.activeColor
            barLayer.frame = CGRect(x: -segmentWidth, y: 0, width: segmentWidth, height: height)
            if width > 0 {
                let anim = CABasicAnimation(keyPath: "position.x")
                anim.fromValue = -segmentWidth / 2
                anim.toValue = width + segmentWidth / 2
                anim.duration = 1.2
                anim.repeatCount = .infinity
                barLayer.add(anim, forKey: "indeterminate")
            }
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

@MainActor
final class PaneScrollerView: NSScroller {
    var onScrollToRow: ((UInt64) -> Void)?

    private var totalRows: UInt64 = 0
    private var visibleRows: UInt64 = 0
    private var offsetRow: UInt64 = 0
    private var lastSentRow: UInt64?
    private var isDraggingKnob = false
    private var isHovering = false
    private var hideWorkItem: DispatchWorkItem?
    private var hoverTrackingArea: NSTrackingArea?

    var isScrollable: Bool { totalRows > visibleRows }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        scrollerStyle = .overlay
        controlSize = .regular
        isEnabled = true
        wantsLayer = true
        layer?.zPosition = 2
        alphaValue = 0
        isHidden = true
        setContentHuggingPriority(.defaultLow, for: .vertical)
        setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        target = self
        action = #selector(scrollerMoved)
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var intrinsicContentSize: NSSize {
        NSSize(
            width: NSScroller.scrollerWidth(for: .regular, scrollerStyle: .overlay),
            height: NSView.noIntrinsicMetric
        )
    }

    static func metrics(
        total: UInt64,
        offset: UInt64,
        len: UInt64
    ) -> (visible: Bool, proportion: CGFloat, value: Double) {
        guard total > len, len > 0 else { return (false, 1.0, 1.0) }
        let maxOffset = total - len
        let proportion = max(0.05, min(1.0, CGFloat(len) / CGFloat(total)))
        let value = min(1.0, max(0.0, Double(offset) / Double(maxOffset)))
        return (true, proportion, value)
    }

    func update(total: UInt64, offset: UInt64, len: UInt64) {
        let m = Self.metrics(total: total, offset: offset, len: len)
        guard m.visible else {
            hideWorkItem?.cancel()
            hideWorkItem = nil
            totalRows = total
            visibleRows = len
            offsetRow = offset
            lastSentRow = nil
            alphaValue = 0
            isHidden = true
            return
        }

        let offsetChanged = offset != offsetRow
        let sizeChanged = total != totalRows || len != visibleRows
        totalRows = total
        visibleRows = len
        offsetRow = offset
        if !isDraggingKnob {
            knobProportion = m.proportion
            doubleValue = m.value
            lastSentRow = nil
        }
        isHidden = false
        if offsetChanged || (sizeChanged && alphaValue > 0) || isHovering || isDraggingKnob {
            revealTemporarily()
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard TabHostView.isViewInActiveTab(self) else { return }
        isHovering = true
        if isScrollable {
            hideWorkItem?.cancel()
            hideWorkItem = nil
            animator().alphaValue = 1
        }
    }

    override func mouseExited(with event: NSEvent) {
        guard isHovering else { return }
        isHovering = false
        scheduleHide()
    }

    override func mouseDown(with event: NSEvent) {
        guard isScrollable else { return }
        isDraggingKnob = true
        hideWorkItem?.cancel()
        hideWorkItem = nil
        alphaValue = 1
        super.mouseDown(with: event)
        isDraggingKnob = false
        lastSentRow = nil
        scheduleHide()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, isScrollable else { return nil }
        return super.hitTest(point)
    }

    private func revealTemporarily() {
        layer?.zPosition = 2
        hideWorkItem?.cancel()
        hideWorkItem = nil
        alphaValue = 1
        scheduleHide()
    }

    private func scheduleHide() {
        hideWorkItem?.cancel()
        hideWorkItem = nil
        guard !isHovering, !isDraggingKnob else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isHovering, !self.isDraggingKnob else { return }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.2
                self.animator().alphaValue = 0
            }
        }
        hideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
    }

    @objc private func scrollerMoved() {
        guard isScrollable else { return }
        let maxOffset = totalRows - visibleRows
        let targetRow: UInt64
        switch hitPart {
        case .knob, .knobSlot:
            targetRow = UInt64(round(min(1.0, max(0.0, doubleValue)) * Double(maxOffset)))
        case .decrementPage:
            targetRow = offsetRow > visibleRows ? offsetRow - visibleRows : 0
        case .incrementPage:
            targetRow = min(maxOffset, offsetRow + visibleRows)
        case .decrementLine:
            targetRow = offsetRow > 0 ? offsetRow - 1 : 0
        case .incrementLine:
            targetRow = min(maxOffset, offsetRow + 1)
        default:
            return
        }
        if targetRow != lastSentRow {
            lastSentRow = targetRow
            onScrollToRow?(targetRow)
        }
    }
}

@MainActor
final class PaneTree<Leaf: NSView> {
    enum Axis {
        case sideBySide
        case stacked
    }

    enum Direction {
        case left
        case right
        case up
        case down
    }

    @MainActor
    class Node {
        weak var parent: BranchNode?
        let viewController: NSViewController

        init(viewController: NSViewController) {
            self.viewController = viewController
        }

        func detachViewControllerForReparenting() {
            if let splitController = viewController.parent as? NSSplitViewController,
               let item = splitController.splitViewItems.first(where: {
                   $0.viewController === viewController
               }) {
                splitController.removeSplitViewItem(item)
            }
            viewController.view.removeFromSuperview()
            viewController.removeFromParent()
        }
    }

    final class LeafNode: Node {
        let leaf: Leaf
        let dimmingView: DimmingView
        private let maximizedBadge: MaximizedBadgeView
        private let attentionDot: NSView
        private let linkPreview: LinkPreviewView
        let searchBar: SearchBarView
        let progressBar: ProgressBarView
        let scroller: PaneScrollerView
        let dictationHud: RawDictationHudView
        private(set) var tspOverlay: NSView?
        private let searchBarTrailingConstraint: NSLayoutConstraint
        private var currentAttentionState: AgentAttentionState?

        var isMaximizedBadgeVisible: Bool {
            get { !maximizedBadge.isHidden }
            set {
                maximizedBadge.isHidden = !newValue
                searchBarTrailingConstraint.constant = newValue ? -36 : -8
            }
        }

        func setLinkPreview(_ url: String?) {
            linkPreview.update(url: url)
        }

        func setAttention(_ state: AgentAttentionState?) {
            guard currentAttentionState != state else { return }
            currentAttentionState = state
            applyAttentionDot()
        }

        private func applyAttentionDot() {
            switch currentAttentionState {
            case .waiting:
                attentionDot.layer?.backgroundColor = NSColor(srgbRed: 0xe5 / 255.0, green: 0xa9 / 255.0, blue: 0x3c / 255.0, alpha: 1.0).cgColor
                attentionDot.setAccessibilityLabel("Waiting")
                attentionDot.isHidden = !searchBar.isHidden
            case .failed:
                attentionDot.layer?.backgroundColor = NSColor(srgbRed: 0xe0 / 255.0, green: 0x5a / 255.0, blue: 0x5a / 255.0, alpha: 1.0).cgColor
                attentionDot.setAccessibilityLabel("Failed")
                attentionDot.isHidden = !searchBar.isHidden
            case .finished:
                attentionDot.layer?.backgroundColor = NSColor(srgbRed: 0x4e / 255.0, green: 0xcb / 255.0, blue: 0x71 / 255.0, alpha: 1.0).cgColor
                attentionDot.setAccessibilityLabel("Finished")
                attentionDot.isHidden = !searchBar.isHidden
            case .working, .idle, nil:
                attentionDot.setAccessibilityLabel(nil)
                attentionDot.isHidden = true
            }
        }

        func installTspOverlay(_ overlay: NSView) {
            guard tspOverlay !== overlay else { return }
            tspOverlay?.removeFromSuperview()
            overlay.translatesAutoresizingMaskIntoConstraints = false
            let container = viewController.view
            container.addSubview(overlay, positioned: .above, relativeTo: leaf)
            NSLayoutConstraint.activate([
                overlay.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                overlay.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                overlay.topAnchor.constraint(equalTo: container.topAnchor),
                overlay.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            ])
            tspOverlay = overlay
        }

        init(leaf: Leaf) {
            self.leaf = leaf
            let controller = NSViewController()
            let container = NSView()
            container.wantsLayer = true
            controller.view = container

            leaf.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(leaf)

            let overlay = DimmingView()
            overlay.translatesAutoresizingMaskIntoConstraints = false
            overlay.wantsLayer = true
            overlay.isHidden = true
            container.addSubview(overlay)

            let progress = ProgressBarView()
            progress.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(progress)

            let scrollerWidth = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .overlay)
            let scrollerView = PaneScrollerView(
                frame: NSRect(x: 0, y: 0, width: scrollerWidth, height: 100)
            )
            scrollerView.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(scrollerView)

            let badge = MaximizedBadgeView()
            badge.translatesAutoresizingMaskIntoConstraints = false
            badge.isHidden = true
            container.addSubview(badge)
            let paneDot = NSView()
            paneDot.translatesAutoresizingMaskIntoConstraints = false
            paneDot.wantsLayer = true
            paneDot.layer?.cornerRadius = 3.5
            paneDot.setAccessibilityElement(true)
            paneDot.setAccessibilityRole(.image)
            paneDot.isHidden = true
            container.addSubview(paneDot)

            let preview = LinkPreviewView()
            preview.translatesAutoresizingMaskIntoConstraints = false
            preview.isHidden = true
            container.addSubview(preview)

            let search = SearchBarView()
            search.translatesAutoresizingMaskIntoConstraints = false
            search.isHidden = true
            container.addSubview(search)

            let hud = RawDictationHudView()
            hud.translatesAutoresizingMaskIntoConstraints = false
            hud.isHidden = true
            container.addSubview(hud)

            let searchTrailing = search.trailingAnchor.constraint(
                equalTo: container.trailingAnchor,
                constant: -8
            )

            NSLayoutConstraint.activate([
                leaf.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                leaf.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                leaf.topAnchor.constraint(equalTo: container.topAnchor),
                leaf.bottomAnchor.constraint(equalTo: container.bottomAnchor),
                overlay.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                overlay.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                overlay.topAnchor.constraint(equalTo: container.topAnchor),
                overlay.bottomAnchor.constraint(equalTo: container.bottomAnchor),
                progress.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                progress.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                progress.topAnchor.constraint(equalTo: container.topAnchor),
                progress.heightAnchor.constraint(equalToConstant: 2),
                scrollerView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                scrollerView.topAnchor.constraint(equalTo: container.topAnchor),
                scrollerView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
                scrollerView.widthAnchor.constraint(equalToConstant: scrollerWidth),
                badge.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),
                badge.topAnchor.constraint(equalTo: container.topAnchor, constant: 8),
                badge.widthAnchor.constraint(equalToConstant: 22),
                badge.heightAnchor.constraint(equalToConstant: 22),
                paneDot.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -10),
                paneDot.topAnchor.constraint(equalTo: container.topAnchor, constant: 10),
                paneDot.widthAnchor.constraint(equalToConstant: 7),
                paneDot.heightAnchor.constraint(equalToConstant: 7),
                preview.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 6),
                preview.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -6),
                preview.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -6),
                searchTrailing,
                search.topAnchor.constraint(equalTo: container.topAnchor, constant: 8),
                search.leadingAnchor.constraint(greaterThanOrEqualTo: container.leadingAnchor, constant: 8),
                hud.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -10),
                hud.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -10),
                hud.leadingAnchor.constraint(greaterThanOrEqualTo: container.leadingAnchor, constant: 10),
                hud.widthAnchor.constraint(lessThanOrEqualToConstant: 420),
            ])
            dimmingView = overlay
            maximizedBadge = badge
            attentionDot = paneDot
            linkPreview = preview
            searchBar = search
            progressBar = progress
            scroller = scrollerView
            dictationHud = hud
            searchBarTrailingConstraint = searchTrailing
            super.init(viewController: controller)
            searchBar.onVisibilityChanged = { [weak self] in
                self?.applyAttentionDot()
            }
        }
    }

    static var minPaneThickness: CGFloat { 80 }

    final class BranchNode: Node {
        private enum DividerWrite {
            case position(CGFloat)
            case midpoint
        }

        let axis: Axis
        var first: Node
        var second: Node
        let splitController: NSSplitViewController
        private var dividerWriteGeneration: UInt = 0
        private var lastValidFirstFraction = 0.5
        /// A restored ratio waiting for the tree's mount (`PaneTree.applyPendingFractions`).
        private(set) var pendingFirstFraction: Double?

        init(axis: Axis, first: Node, second: Node) {
            self.axis = axis
            self.first = first
            self.second = second
            let controller = NSSplitViewController()
            let splitView = TerminalSplitView()
            splitView.isVertical = axis == .sideBySide
            splitView.dividerStyle = .thin
            controller.splitView = splitView
            first.detachViewControllerForReparenting()
            second.detachViewControllerForReparenting()

            let firstItem = NSSplitViewItem(viewController: first.viewController)
            firstItem.canCollapse = false
            firstItem.minimumThickness = PaneTree.minPaneThickness
            let secondItem = NSSplitViewItem(viewController: second.viewController)
            secondItem.canCollapse = false
            secondItem.minimumThickness = PaneTree.minPaneThickness
            controller.addSplitViewItem(firstItem)
            controller.addSplitViewItem(secondItem)
            splitController = controller
            super.init(viewController: controller)
            first.parent = self
            second.parent = self
        }

        func childIndex(_ node: Node) -> Int? {
            if first === node { return 0 }
            if second === node { return 1 }
            return nil
        }

        func replace(_ old: Node, with new: Node) {
            guard let index = childIndex(old) else { return }
            invalidateDividerWrites()
            if let oldItem = splitController.splitViewItems.first(where: {
                $0.viewController === old.viewController
            }) {
                splitController.removeSplitViewItem(oldItem)
                old.viewController.view.removeFromSuperview()
                old.viewController.removeFromParent()
            }
            new.detachViewControllerForReparenting()
            let item = NSSplitViewItem(viewController: new.viewController)
            item.canCollapse = false
            item.minimumThickness = PaneTree.minPaneThickness
            splitController.insertSplitViewItem(item, at: index)
            if index == 0 { first = new } else { second = new }
            new.parent = self
            old.parent = nil
        }

        func item(for node: Node) -> NSSplitViewItem? {
            guard let index = childIndex(node) else { return nil }
            return splitController.splitViewItems[index]
        }

        var dividerPosition: CGFloat {
            let splitView = splitController.splitView
            guard let firstView = splitView.arrangedSubviews.first else { return 0 }
            return splitView.isVertical ? firstView.frame.maxX : firstView.frame.maxY
        }

        var firstFraction: Double {
            // Not laid out yet: the on-screen ratio is meaningless and must not overwrite the saved one.
            if let pendingFirstFraction { return pendingFirstFraction }
            let splitView = splitController.splitView
            let total = splitView.isVertical ? splitView.bounds.width : splitView.bounds.height
            guard total > 0 else { return lastValidFirstFraction }
            let measured = Double(dividerPosition / total)
            // Zoom temporarily collapses split items to 0/1. Preserve the
            // last actual divider ratio so serialized manifests stay valid.
            guard measured > 0, measured < 1 else { return lastValidFirstFraction }
            lastValidFirstFraction = measured
            return measured
        }

        /// Holds a saved ratio until the tree is mounted at its real size: a size the split view has
        /// before then is a placeholder that its parent's first layout throws away.
        func restoreFirstFraction(_ fraction: Double) {
            let normalized = max(0.001, min(0.999, fraction))
            lastValidFirstFraction = normalized
            pendingFirstFraction = normalized
        }

        func setFallbackFirstFraction(_ fraction: Double) {
            lastValidFirstFraction = max(0.001, min(0.999, fraction))
        }

        func clearPendingFirstFraction() {
            pendingFirstFraction = nil
        }

        /// Places the divider at the pending ratio once the split view has a size; returns whether it did.
        func applyPendingFirstFraction() -> Bool {
            guard let pending = pendingFirstFraction else { return false }
            let splitView = splitController.splitView
            splitController.view.layoutSubtreeIfNeeded()
            let total = splitView.isVertical ? splitView.bounds.width : splitView.bounds.height
            guard total > 0 else { return false }
            pendingFirstFraction = nil
            splitView.setPosition(CGFloat(pending) * total, ofDividerAt: 0)
            splitController.view.layoutSubtreeIfNeeded()
            return true
        }

        func invalidateDividerWrites() {
            dividerWriteGeneration &+= 1
        }

        func setDividerPosition(_ position: CGFloat) {
            scheduleDividerWrite(.position(position))
        }

        func setEqualDivider() {
            scheduleDividerWrite(.midpoint)
        }

        func invalidateAndIncrementGeneration() -> UInt {
            invalidateDividerWrites()
            return dividerWriteGeneration
        }

        func matchesGeneration(_ generation: UInt) -> Bool {
            dividerWriteGeneration == generation
        }

        private func scheduleDividerWrite(_ write: DividerWrite) {
            // An explicit divider write supersedes a restored ratio still waiting for layout.
            pendingFirstFraction = nil
            invalidateDividerWrites()
            let generation = dividerWriteGeneration
            applyDividerWrite(write)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.dividerWriteGeneration == generation else { return }
                self.applyDividerWrite(write)
            }
        }

        private func applyDividerWrite(_ write: DividerWrite) {
            let splitView = splitController.splitView
            splitController.view.layoutSubtreeIfNeeded()
            let dimension = splitView.isVertical ? splitView.bounds.width : splitView.bounds.height
            guard dimension > 0 else { return }
            let position: CGFloat
            switch write {
            case .position(let value):
                position = value
            case .midpoint:
                position = dimension / 2
            }
            splitView.setPosition(position, ofDividerAt: 0)
        }
    }

    @MainActor
    final class DimmingView: NSView {
        override var wantsUpdateLayer: Bool { true }

        override func updateLayer() {
            layer?.backgroundColor = NSColor(
                srgbRed: 0x55 / 255.0,
                green: 0x55 / 255.0,
                blue: 0x55 / 255.0,
                alpha: 0.30
            ).cgColor
            layer?.zPosition = 1
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    enum Mutation: Equatable {
        case notFound
        case updated
    }

    enum Removal {
        case notFound
        case emptied
        case surviving(Leaf)
    }

    private struct ZoomCollapse {
        let branch: BranchNode
        let item: NSSplitViewItem
        let dividerPosition: CGFloat
    }

    private struct NeighborCandidate {
        let leaf: Leaf
        let distance: CGFloat
        let overlap: CGFloat
        let centerDistance: CGFloat
    }

    private(set) var root: Node?
    var rootViewController: NSViewController? { root?.viewController }
    private(set) var zoomedLeaf: Leaf?
    private var zoomCollapses: [ZoomCollapse] = []
    var onDividerTrackingEnded: (() -> Void)? {
        didSet { installDividerCallbacks(in: root) }
    }

    init(root leaf: Leaf) {
        root = LeafNode(leaf: leaf)
    }

    convenience init(muxNode: MuxPaneNode, leaf: (MuxPaneID) -> Leaf) {
        self.init(rootNode: Self.makeNode(muxNode, leaf: leaf))
        restoreFractions(muxNode, node: root)
    }

    private init(rootNode: Node) {
        root = rootNode
        rootNode.parent = nil
    }

    private static func makeNode(_ node: MuxPaneNode, leaf: (MuxPaneID) -> Leaf) -> Node {
        switch node {
        case .pane(let id):
            return LeafNode(leaf: leaf(id))
        case .split(let axis, _, let first, let second):
            return BranchNode(
                axis: axis == MuxSplitAxis.sideBySide ? Axis.sideBySide : Axis.stacked,
                first: makeNode(first, leaf: leaf),
                second: makeNode(second, leaf: leaf)
            )
        }
    }

    func muxNode(paneID: (Leaf) -> MuxPaneID) -> MuxPaneNode? {
        root.map { muxNode($0, paneID: paneID) }
    }

    private func muxNode(_ node: Node, paneID: (Leaf) -> MuxPaneID) -> MuxPaneNode {
        if let leaf = node as? LeafNode { return .pane(paneID(leaf.leaf)) }
        let branch = node as! BranchNode
        return .split(
            axis: branch.axis == Axis.sideBySide ? MuxSplitAxis.sideBySide : MuxSplitAxis.stacked,
            firstFraction: branch.firstFraction,
            first: muxNode(branch.first, paneID: paneID),
            second: muxNode(branch.second, paneID: paneID)
        )
    }

    private func restoreFractions(_ manifest: MuxPaneNode, node: Node?) {
        guard let node, case .split(_, let fraction, let first, let second) = manifest,
              let branch = node as? BranchNode else { return }
        branch.restoreFirstFraction(fraction)
        restoreFractions(first, node: branch.first)
        restoreFractions(second, node: branch.second)
    }

    func applySplitFractionsIfChanged(from manifest: MuxPaneNode, tolerance: Double = 0.01) {
        guard let root else { return }
        var changed = false
        updateFractionsIfChanged(manifest, node: root, tolerance: tolerance, changed: &changed)
        if changed {
            applyPendingFractions()
        }
    }

    private func updateFractionsIfChanged(
        _ manifest: MuxPaneNode,
        node: Node,
        tolerance: Double,
        changed: inout Bool
    ) {
        guard case .split(_, let fraction, let first, let second) = manifest,
              let branch = node as? BranchNode else { return }
        if abs(branch.firstFraction - fraction) > tolerance {
            branch.restoreFirstFraction(fraction)
            changed = true
        }
        updateFractionsIfChanged(first, node: branch.first, tolerance: tolerance, changed: &changed)
        updateFractionsIfChanged(second, node: branch.second, tolerance: tolerance, changed: &changed)
    }

    /// Moves every divider still holding a restored ratio into place, outer splits first so each
    /// inner split works from its final size. Call once the tree is mounted at its real size; a
    /// no-op once applied, while zoomed (`restoreZoom` calls it again), or before the views have a size.
    func applyPendingFractions() {
        guard zoomedLeaf == nil, let rootBranch = root as? BranchNode, hasPendingFraction(rootBranch) else { return }
        applyPendingFractions(rootBranch)
        // NSSplitView may re-resolve positions on the next pass; settle them again unless a newer
        // divider write (drag, split, equalize) happened in between.
        var writes: [(BranchNode, UInt, Double)] = []
        collectBranches(rootBranch) { branch in
            writes.append((branch, branch.invalidateAndIncrementGeneration(), branch.firstFraction))
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.zoomedLeaf == nil else { return }
            for (branch, generation, fraction) in writes where branch.matchesGeneration(generation) {
                let splitView = branch.splitController.splitView
                branch.splitController.view.layoutSubtreeIfNeeded()
                let total = splitView.isVertical ? splitView.bounds.width : splitView.bounds.height
                guard total > 0 else { continue }
                splitView.setPosition(CGFloat(fraction) * total, ofDividerAt: 0)
            }
        }
    }

    private func applyPendingFractions(_ branch: BranchNode) {
        _ = branch.applyPendingFirstFraction()
        if let first = branch.first as? BranchNode { applyPendingFractions(first) }
        if let second = branch.second as? BranchNode { applyPendingFractions(second) }
    }

    private func hasPendingFraction(_ branch: BranchNode) -> Bool {
        if branch.pendingFirstFraction != nil { return true }
        if let first = branch.first as? BranchNode, hasPendingFraction(first) { return true }
        if let second = branch.second as? BranchNode, hasPendingFraction(second) { return true }
        return false
    }

    private func collectBranches(_ branch: BranchNode, _ body: (BranchNode) -> Void) {
        body(branch)
        if let first = branch.first as? BranchNode { collectBranches(first, body) }
        if let second = branch.second as? BranchNode { collectBranches(second, body) }
    }

    private func installDividerCallbacks(in node: Node?) {
        guard let branch = node as? BranchNode else { return }
        (branch.splitController.splitView as? TerminalSplitView)?.onDividerTrackingEnded = { [weak self] in
            self?.onDividerTrackingEnded?()
        }
        installDividerCallbacks(in: branch.first)
        installDividerCallbacks(in: branch.second)
    }

    var leaves: [Leaf] {
        guard let root else { return [] }
        var result: [Leaf] = []
        collectLeaves(root, into: &result)
        return result
    }

    var splitViews: [NSSplitView] {
        guard let root else { return [] }
        var result: [NSSplitView] = []
        collectSplitViews(root, into: &result)
        return result
    }

    private func collectSplitViews(_ node: Node, into result: inout [NSSplitView]) {
        guard let branch = node as? BranchNode else { return }
        result.append(branch.splitController.splitView)
        collectSplitViews(branch.first, into: &result)
        collectSplitViews(branch.second, into: &result)
    }

    func contains(_ leaf: Leaf) -> Bool {
        leafNode(for: leaf) != nil
    }

    func split(_ leaf: Leaf, with newLeaf: Leaf, axis: Axis) -> Mutation {
        guard let existing = leafNode(for: leaf) else { return .notFound }
        let oldParent = existing.parent
        let oldDividerPosition = oldParent?.dividerPosition
        var oldTopSameAxis: BranchNode?
        if let oldParent, oldParent.axis == axis {
            var top = oldParent
            while let parent = top.parent, parent.axis == axis {
                top = parent
            }
            oldTopSameAxis = top
        }
        let shouldEqualize = oldTopSameAxis.map { isEvenSameAxis($0, axis: axis) } ?? false

        let replacement = BranchNode(
            axis: axis,
            first: existing,
            second: LeafNode(leaf: newLeaf)
        )
        installDividerCallbacks(in: replacement)

        if let oldParent {
            oldParent.replace(existing, with: replacement)
            replacement.first.parent = replacement
            replacement.second.parent = replacement
            if !shouldEqualize, let oldDividerPosition {
                oldParent.setDividerPosition(oldDividerPosition)
            }
        } else {
            root = replacement
            replacement.parent = nil
        }

        var topSameAxis = replacement
        while let parent = topSameAxis.parent, parent.axis == axis {
            topSameAxis = parent
        }
        updateMinimumThicknesses(in: topSameAxis, axis: axis)
        if shouldEqualize {
            equalizeSameAxis(topSameAxis, axis: axis)
        } else {
            replacement.setEqualDivider()
        }
        return .updated
    }

    private func isEvenSameAxis(_ branch: BranchNode, axis: Axis) -> Bool {
        let firstWeight = sameAxisWeight(branch.first, axis: axis)
        let secondWeight = sameAxisWeight(branch.second, axis: axis)
        let totalWeight = firstWeight + secondWeight
        guard totalWeight > 0 else { return false }

        let splitView = branch.splitController.splitView
        branch.splitController.view.layoutSubtreeIfNeeded()
        let dimension = splitView.isVertical ? splitView.bounds.width : splitView.bounds.height
        if branch.pendingFirstFraction == nil, dimension > 0 {
            let divider = splitView.dividerThickness
            let usable = max(0, dimension - CGFloat(totalWeight - 1) * divider)
            let slot = usable / CGFloat(totalWeight)
            let expected = CGFloat(firstWeight) * slot + CGFloat(firstWeight - 1) * divider
            let tolerance = max(3.0, dimension * 0.005)
            guard abs(branch.dividerPosition - expected) <= tolerance else { return false }
        } else {
            let expected = Double(firstWeight) / Double(totalWeight)
            guard abs(branch.firstFraction - expected) <= 0.01 else { return false }
        }

        if let firstBranch = branch.first as? BranchNode, firstBranch.axis == axis,
           !isEvenSameAxis(firstBranch, axis: axis) {
            return false
        }
        if let secondBranch = branch.second as? BranchNode, secondBranch.axis == axis,
           !isEvenSameAxis(secondBranch, axis: axis) {
            return false
        }
        return true
    }

    private func equalizeSameAxis(_ topBranch: BranchNode, axis: Axis) {
        var writes: [(BranchNode, UInt)] = []
        collectSameAxisBranches(topBranch, axis: axis) { branch in
            branch.clearPendingFirstFraction()
            writes.append((branch, branch.invalidateAndIncrementGeneration()))
        }
        applySameAxisBalance(topBranch, axis: axis)
        DispatchQueue.main.async { [weak self, weak topBranch] in
            guard let self, let topBranch, self.zoomedLeaf == nil,
                  writes.allSatisfy({ $0.0.matchesGeneration($0.1) }) else { return }
            self.applySameAxisBalance(topBranch, axis: axis)
        }
    }

    private func collectSameAxisBranches(
        _ branch: BranchNode,
        axis: Axis,
        _ body: (BranchNode) -> Void
    ) {
        body(branch)
        if let firstBranch = branch.first as? BranchNode, firstBranch.axis == axis {
            collectSameAxisBranches(firstBranch, axis: axis, body)
        }
        if let secondBranch = branch.second as? BranchNode, secondBranch.axis == axis {
            collectSameAxisBranches(secondBranch, axis: axis, body)
        }
    }

    private func applySameAxisBalance(_ branch: BranchNode, axis: Axis) {
        let firstWeight = sameAxisWeight(branch.first, axis: axis)
        let secondWeight = sameAxisWeight(branch.second, axis: axis)
        let totalWeight = firstWeight + secondWeight
        let splitView = branch.splitController.splitView
        branch.splitController.view.layoutSubtreeIfNeeded()
        let dimension = splitView.isVertical ? splitView.bounds.width : splitView.bounds.height
        if totalWeight > 0 {
            if dimension > 0 {
                let divider = splitView.dividerThickness
                let usable = max(0, dimension - CGFloat(totalWeight - 1) * divider)
                let slot = usable / CGFloat(totalWeight)
                let position = round(CGFloat(firstWeight) * slot + CGFloat(firstWeight - 1) * divider)
                splitView.setPosition(position, ofDividerAt: 0)
                branch.splitController.view.layoutSubtreeIfNeeded()
            } else {
                branch.setFallbackFirstFraction(Double(firstWeight) / Double(totalWeight))
            }
        }
        if let firstBranch = branch.first as? BranchNode, firstBranch.axis == axis {
            applySameAxisBalance(firstBranch, axis: axis)
        }
        if let secondBranch = branch.second as? BranchNode, secondBranch.axis == axis {
            applySameAxisBalance(secondBranch, axis: axis)
        }
    }

    private func updateMinimumThicknesses(in branch: BranchNode, axis: Axis) {
        let divider = branch.splitController.splitView.dividerThickness
        let firstWeight = sameAxisWeight(branch.first, axis: axis)
        let secondWeight = sameAxisWeight(branch.second, axis: axis)
        if let firstItem = branch.item(for: branch.first) {
            firstItem.minimumThickness =
                CGFloat(firstWeight) * Self.minPaneThickness + CGFloat(max(0, firstWeight - 1)) * divider
        }
        if let secondItem = branch.item(for: branch.second) {
            secondItem.minimumThickness =
                CGFloat(secondWeight) * Self.minPaneThickness + CGFloat(max(0, secondWeight - 1)) * divider
        }
        if let firstBranch = branch.first as? BranchNode, firstBranch.axis == axis {
            updateMinimumThicknesses(in: firstBranch, axis: axis)
        }
        if let secondBranch = branch.second as? BranchNode, secondBranch.axis == axis {
            updateMinimumThicknesses(in: secondBranch, axis: axis)
        }
    }

    func equalizeAllPanes() {
        guard zoomedLeaf == nil, let rootBranch = root as? BranchNode else { return }
        invalidateAllDividerWrites(in: rootBranch)
        let generation = rootBranch.invalidateAndIncrementGeneration()
        applyFullBalance(rootBranch)
        DispatchQueue.main.async { [weak self, weak rootBranch] in
            guard let self, let rootBranch, self.zoomedLeaf == nil,
                  rootBranch.matchesGeneration(generation) else { return }
            self.applyFullBalance(rootBranch)
        }
    }

    private func invalidateAllDividerWrites(in branch: BranchNode) {
        branch.invalidateDividerWrites()
        if let firstBranch = branch.first as? BranchNode {
            invalidateAllDividerWrites(in: firstBranch)
        }
        if let secondBranch = branch.second as? BranchNode {
            invalidateAllDividerWrites(in: secondBranch)
        }
    }

    private func sameAxisWeight(_ node: Node, axis: Axis) -> Int {
        guard let branch = node as? BranchNode, branch.axis == axis else { return 1 }
        return sameAxisWeight(branch.first, axis: axis) + sameAxisWeight(branch.second, axis: axis)
    }

    private func applyFullBalance(_ branch: BranchNode) {
        let axis = branch.axis
        let firstWeight = sameAxisWeight(branch.first, axis: axis)
        let secondWeight = sameAxisWeight(branch.second, axis: axis)
        let totalWeight = firstWeight + secondWeight
        let splitView = branch.splitController.splitView
        branch.splitController.view.layoutSubtreeIfNeeded()
        let dimension = splitView.isVertical ? splitView.bounds.width : splitView.bounds.height
        if dimension > 0, totalWeight > 0 {
            let divider = splitView.dividerThickness
            let usable = max(0, dimension - CGFloat(totalWeight - 1) * divider)
            let slot = usable / CGFloat(totalWeight)
            let position = round(CGFloat(firstWeight) * slot + CGFloat(firstWeight - 1) * divider)
            splitView.setPosition(position, ofDividerAt: 0)
            branch.splitController.view.layoutSubtreeIfNeeded()
        }
        if let firstBranch = branch.first as? BranchNode {
            applyFullBalance(firstBranch)
        }
        if let secondBranch = branch.second as? BranchNode {
            applyFullBalance(secondBranch)
        }
    }

    func remove(_ leaf: Leaf) -> Removal {
        guard let node = leafNode(for: leaf) else { return .notFound }
        guard let parent = node.parent else {
            root = nil
            zoomedLeaf = nil
            zoomCollapses.removeAll()
            return .emptied
        }

        let axis = parent.axis
        var oldTopSameAxis = parent
        while let ancestor = oldTopSameAxis.parent, ancestor.axis == axis {
            oldTopSameAxis = ancestor
        }
        let shouldEqualize = isEvenSameAxis(oldTopSameAxis, axis: axis)

        let sibling = parent.first === node ? parent.second : parent.first
        let focusLeaf = nearestLeaf(in: sibling)
        if let grandparent = parent.parent {
            let dividerPosition = grandparent.dividerPosition
            grandparent.replace(parent, with: sibling)
            var topSameAxis = grandparent
            while let ancestor = topSameAxis.parent, ancestor.axis == grandparent.axis {
                topSameAxis = ancestor
            }
            updateMinimumThicknesses(in: topSameAxis, axis: grandparent.axis)
            if grandparent.axis == axis {
                if shouldEqualize {
                    equalizeSameAxis(topSameAxis, axis: axis)
                } else {
                    grandparent.setDividerPosition(dividerPosition)
                }
            } else {
                grandparent.setDividerPosition(dividerPosition)
                if shouldEqualize, let siblingBranch = sibling as? BranchNode, siblingBranch.axis == axis {
                    equalizeSameAxis(siblingBranch, axis: axis)
                }
            }
            return .surviving(focusLeaf)
        }

        sibling.detachViewControllerForReparenting()
        parent.first.parent = nil
        parent.second.parent = nil
        sibling.parent = nil
        root = sibling
        if shouldEqualize, let siblingBranch = sibling as? BranchNode, siblingBranch.axis == axis {
            equalizeSameAxis(siblingBranch, axis: axis)
        }
        return .surviving(focusLeaf)
    }

    @discardableResult
    func setZoomed(_ leaf: Leaf?) -> [Leaf] {
        if leaf == nil {
            restoreZoom()
            return []
        }
        guard let leaf, leaves.count > 1, let node = leafNode(for: leaf) else { return [] }
        if zoomedLeaf === leaf {
            var hidden: [Leaf] = []
            for collapse in zoomCollapses {
                let sibling = collapse.branch.first.viewController === collapse.item.viewController
                    ? collapse.branch.first : collapse.branch.second
                collectLeaves(sibling, into: &hidden)
            }
            return hidden
        }
        restoreZoom()

        var hidden: [Leaf] = []
        var current: Node = node
        while let parent = current.parent {
            let sibling = parent.first === current ? parent.second : parent.first
            if let item = parent.item(for: sibling) {
                zoomCollapses.append(ZoomCollapse(
                    branch: parent,
                    item: item,
                    dividerPosition: parent.dividerPosition
                ))
                parent.invalidateDividerWrites()
                item.isCollapsed = true
                collectLeaves(sibling, into: &hidden)
            }
            current = parent
        }
        zoomedLeaf = leaf
        updateZoomIndicator()
        return hidden
    }

    func neighbor(
        of leaf: Leaf,
        direction: Direction,
        rects: [ObjectIdentifier: CGRect]
    ) -> Leaf? {
        guard let source = rects[ObjectIdentifier(leaf)] else { return nil }
        var best: NeighborCandidate?
        for candidate in leaves where candidate !== leaf {
            guard let rect = rects[ObjectIdentifier(candidate)] else { continue }
            let perpendicularOverlap: CGFloat
            let axisDistance: CGFloat
            let centerDistance: CGFloat
            switch direction {
            case .left:
                guard rect.maxX <= source.minX + 0.5 else { continue }
                perpendicularOverlap = min(source.maxY, rect.maxY) - max(source.minY, rect.minY)
                axisDistance = source.minX - rect.maxX
                centerDistance = abs(source.midY - rect.midY)
            case .right:
                guard rect.minX >= source.maxX - 0.5 else { continue }
                perpendicularOverlap = min(source.maxY, rect.maxY) - max(source.minY, rect.minY)
                axisDistance = rect.minX - source.maxX
                centerDistance = abs(source.midY - rect.midY)
            case .up:
                guard rect.minY >= source.maxY - 0.5 else { continue }
                perpendicularOverlap = min(source.maxX, rect.maxX) - max(source.minX, rect.minX)
                axisDistance = rect.minY - source.maxY
                centerDistance = abs(source.midX - rect.midX)
            case .down:
                guard rect.maxY <= source.minY + 0.5 else { continue }
                perpendicularOverlap = min(source.maxX, rect.maxX) - max(source.minX, rect.minX)
                axisDistance = source.minY - rect.maxY
                centerDistance = abs(source.midX - rect.midX)
            }
            guard perpendicularOverlap > 0 else { continue }
            let value = NeighborCandidate(
                leaf: candidate,
                distance: max(0, axisDistance),
                overlap: perpendicularOverlap,
                centerDistance: centerDistance
            )
            if best.map({ isBetterNeighbor(value, than: $0) }) ?? true {
                best = value
            }
        }
        return best?.leaf
    }

    private func isBetterNeighbor(
        _ candidate: NeighborCandidate,
        than current: NeighborCandidate
    ) -> Bool {
        if abs(candidate.distance - current.distance) > 0.5 {
            return candidate.distance < current.distance
        }
        if abs(candidate.overlap - current.overlap) > 0.5 {
            return candidate.overlap > current.overlap
        }
        return candidate.centerDistance < current.centerDistance
    }

    func updateDimming(activeLeaf: Leaf?, enabled: Bool) {
        let shouldDim = enabled && zoomedLeaf == nil && leaves.count > 1
        for node in leafNodes() {
            let shouldHide = !(shouldDim && node.leaf !== activeLeaf)
            if node.dimmingView.isHidden != shouldHide {
                node.dimmingView.isHidden = shouldHide
            }
        }
    }

    func isDimmed(_ leaf: Leaf) -> Bool {
        guard let node = leafNode(for: leaf) else { return false }
        return !node.dimmingView.isHidden
    }

    func isMaximizedBadgeVisible(_ leaf: Leaf) -> Bool {
        guard let node = leafNode(for: leaf) else { return false }
        return node.isMaximizedBadgeVisible
    }

    func setLinkPreview(_ url: String?, for leaf: Leaf) {
        leafNode(for: leaf)?.setLinkPreview(url)
    }

    func setProgress(_ state: PaneProgressState, for leaf: Leaf) {
        leafNode(for: leaf)?.progressBar.update(state: state)
    }

    func setAttention(_ state: AgentAttentionState?, for leaf: Leaf) {
        leafNode(for: leaf)?.setAttention(state)
    }

    func progressBar(for leaf: Leaf) -> ProgressBarView? {
        leafNode(for: leaf)?.progressBar
    }

    func scroller(for leaf: Leaf) -> PaneScrollerView? {
        leafNode(for: leaf)?.scroller
    }

    func searchBar(for leaf: Leaf) -> SearchBarView? {
        leafNode(for: leaf)?.searchBar
    }

    func dictationHud(for leaf: Leaf) -> RawDictationHudView? {
        leafNode(for: leaf)?.dictationHud
    }

    func setDictationState(_ state: TspDictationUiState, for leaf: Leaf) {
        leafNode(for: leaf)?.dictationHud.update(state: state)
    }

    func installTspOverlay(_ overlay: NSView, for leaf: Leaf) {
        leafNode(for: leaf)?.installTspOverlay(overlay)
    }

    func tspOverlay(for leaf: Leaf) -> NSView? {
        leafNode(for: leaf)?.tspOverlay
    }

    func isSearchVisible(for leaf: Leaf) -> Bool {
        guard let bar = leafNode(for: leaf)?.searchBar else { return false }
        return !bar.isHidden
    }

    private func updateZoomIndicator() {
        for node in leafNodes() {
            node.isMaximizedBadgeVisible = zoomedLeaf != nil && node.leaf === zoomedLeaf
        }
    }

    private func restoreZoom() {
        let hadZoom = !zoomCollapses.isEmpty
        for collapse in zoomCollapses.reversed() {
            collapse.item.isCollapsed = false
            // Zoomed before its first layout: the recorded position is meaningless; keep the pending ratio.
            if collapse.branch.pendingFirstFraction == nil {
                collapse.branch.setDividerPosition(collapse.dividerPosition)
            }
        }
        zoomCollapses.removeAll()
        zoomedLeaf = nil
        updateZoomIndicator()
        if hadZoom { applyPendingFractions() }
    }
    private func leafNode(for leaf: Leaf) -> LeafNode? {
        leafNodes().first { $0.leaf === leaf }
    }

    private func leafNodes() -> [LeafNode] {
        guard let root else { return [] }
        var result: [LeafNode] = []
        collectLeafNodes(root, into: &result)
        return result
    }

    private func collectLeafNodes(_ node: Node, into result: inout [LeafNode]) {
        if let leaf = node as? LeafNode {
            result.append(leaf)
        } else if let branch = node as? BranchNode {
            collectLeafNodes(branch.first, into: &result)
            collectLeafNodes(branch.second, into: &result)
        }
    }

    private func collectLeaves(_ node: Node, into result: inout [Leaf]) {
        if let leaf = node as? LeafNode {
            result.append(leaf.leaf)
        } else if let branch = node as? BranchNode {
            collectLeaves(branch.first, into: &result)
            collectLeaves(branch.second, into: &result)
        }
    }

    private func nearestLeaf(in node: Node) -> Leaf {
        if let leaf = node as? LeafNode { return leaf.leaf }
        return nearestLeaf(in: (node as! BranchNode).first)
    }
}

/// Compact bottom-right dictation HUD pill for raw terminal panes (shells, vim, claude, SSH).
@MainActor
final class RawDictationHudView: NSView {
    var onStop: (() -> Void)?
    var onCancel: (() -> Void)?

    private let outerStack = NSStackView()
    private let headerRow = NSStackView()
    private let waveView = TspDictationWaveView()
    private let clockLabel = NSTextField(labelWithString: "0:00")
    private let statusLabel = NSTextField(labelWithString: "")
    private let stopButton = NSButton(title: "Stop", target: nil, action: nil)
    private let cancelButton = NSButton(title: "×", target: nil, action: nil)
    private let previewLabel = NSTextField(wrappingLabelWithString: "")

    private var currentState: TspDictationUiState = .idle
    private var clockTimer: Timer?
    private var lastDownloadPercent: Int?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = NSUserInterfaceItemIdentifier("pane.dictation.hud")
        wantsLayer = true
        layer?.backgroundColor = NSColor(srgbRed: 0x1E / 255.0, green: 0x1E / 255.0, blue: 0x1E / 255.0, alpha: 0.94).cgColor
        layer?.borderColor = NSColor(srgbRed: 0x4A / 255.0, green: 0x4A / 255.0, blue: 0x4A / 255.0, alpha: 1.0).cgColor
        layer?.borderWidth = 1
        layer?.cornerRadius = 8
        layer?.zPosition = 2

        outerStack.translatesAutoresizingMaskIntoConstraints = false
        outerStack.orientation = .vertical
        outerStack.alignment = .leading
        outerStack.spacing = 5
        outerStack.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 8)
        addSubview(outerStack)
        NSLayoutConstraint.activate([
            outerStack.leadingAnchor.constraint(equalTo: leadingAnchor),
            outerStack.trailingAnchor.constraint(equalTo: trailingAnchor),
            outerStack.topAnchor.constraint(equalTo: topAnchor),
            outerStack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        headerRow.translatesAutoresizingMaskIntoConstraints = false
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 7

        waveView.translatesAutoresizingMaskIntoConstraints = false
        waveView.tintColor = TspPalette.error
        waveView.setContentHuggingPriority(.required, for: .horizontal)
        waveView.setContentCompressionResistancePriority(.required, for: .horizontal)

        clockLabel.translatesAutoresizingMaskIntoConstraints = false
        clockLabel.font = TspPalette.digitFont(size: 11.5, weight: .medium)
        clockLabel.textColor = TspPalette.error
        clockLabel.setContentHuggingPriority(.required, for: .horizontal)
        clockLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        statusLabel.textColor = NSColor(srgbRed: 0xD4 / 255.0, green: 0xD4 / 255.0, blue: 0xD4 / 255.0, alpha: 1.0)
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        stopButton.translatesAutoresizingMaskIntoConstraints = false
        stopButton.bezelStyle = .inline
        stopButton.isBordered = false
        stopButton.wantsLayer = true
        stopButton.layer?.backgroundColor = TspPalette.error.withAlphaComponent(0.18).cgColor
        stopButton.layer?.cornerRadius = 4
        stopButton.attributedTitle = NSAttributedString(string: " Stop ", attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: TspPalette.error,
        ])
        stopButton.target = self
        stopButton.action = #selector(stopClicked)
        stopButton.setContentHuggingPriority(.required, for: .horizontal)
        stopButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        cancelButton.translatesAutoresizingMaskIntoConstraints = false
        cancelButton.bezelStyle = .inline
        cancelButton.isBordered = false
        cancelButton.attributedTitle = NSAttributedString(string: "×", attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
            .foregroundColor: NSColor(srgbRed: 0x9E / 255.0, green: 0x9E / 255.0, blue: 0x9E / 255.0, alpha: 1.0),
        ])
        cancelButton.toolTip = "Cancel dictation (Esc)"
        cancelButton.target = self
        cancelButton.action = #selector(cancelClicked)
        cancelButton.setContentHuggingPriority(.required, for: .horizontal)
        cancelButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        headerRow.addArrangedSubview(waveView)
        headerRow.addArrangedSubview(clockLabel)
        headerRow.addArrangedSubview(statusLabel)
        headerRow.addArrangedSubview(stopButton)
        headerRow.addArrangedSubview(cancelButton)

        previewLabel.translatesAutoresizingMaskIntoConstraints = false
        previewLabel.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        previewLabel.textColor = NSColor(srgbRed: 0xEE / 255.0, green: 0xEE / 255.0, blue: 0xEE / 255.0, alpha: 1.0)
        previewLabel.maximumNumberOfLines = 2
        previewLabel.usesSingleLineMode = false
        previewLabel.lineBreakMode = .byWordWrapping
        previewLabel.cell?.wraps = true
        previewLabel.cell?.truncatesLastVisibleLine = true
        previewLabel.preferredMaxLayoutWidth = 380
        previewLabel.isHidden = true
        previewLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        outerStack.addArrangedSubview(headerRow)
        outerStack.addArrangedSubview(previewLabel)

        NSLayoutConstraint.activate([
            stopButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 18),
            cancelButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 16),
            cancelButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 18),
            previewLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 400),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    isolated deinit {
        clockTimer?.invalidate()
    }

    override func removeFromSuperview() {
        stopClockTimer()
        super.removeFromSuperview()
    }

    @objc private func stopClicked() {
        onStop?()
    }

    @objc private func cancelClicked() {
        onCancel?()
    }

    func update(state: TspDictationUiState) {
        currentState = state
        switch state {
        case .idle:
            lastDownloadPercent = nil
            isHidden = true
            stopClockTimer()
            previewLabel.stringValue = ""
            previewLabel.isHidden = true

        case .downloading(let progress):
            let pct = Int((max(0, min(1, progress)) * 100).rounded())
            if !isHidden, lastDownloadPercent == pct, !statusLabel.isHidden {
                return
            }
            lastDownloadPercent = pct
            if isHidden { isHidden = false }
            stopClockTimer()
            if !waveView.isHidden { waveView.isHidden = true }
            if !clockLabel.isHidden { clockLabel.isHidden = true }
            statusLabel.textColor = NSColor(srgbRed: 0xD4 / 255.0, green: 0xD4 / 255.0, blue: 0xD4 / 255.0, alpha: 1.0)
            statusLabel.stringValue = "Downloading \(pct)%"
            if statusLabel.isHidden { statusLabel.isHidden = false }
            if !stopButton.isHidden { stopButton.isHidden = true }
            if cancelButton.isHidden { cancelButton.isHidden = false }
            if !previewLabel.stringValue.isEmpty { previewLabel.stringValue = "" }
            if !previewLabel.isHidden { previewLabel.isHidden = true }

        case .starting:
            lastDownloadPercent = nil
            isHidden = true
            stopClockTimer()

        case .recording(let level, let startedAt, let preview):
            lastDownloadPercent = nil
            if isHidden { isHidden = false }
            if waveView.isHidden { waveView.isHidden = false }
            waveView.level = level
            if clockLabel.isHidden { clockLabel.isHidden = false }
            updateClock(startedAtUptime: startedAt)
            if !statusLabel.isHidden { statusLabel.isHidden = true }
            if stopButton.isHidden { stopButton.isHidden = false }
            if cancelButton.isHidden { cancelButton.isHidden = false }
            let trimmed = preview.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                if !previewLabel.stringValue.isEmpty { previewLabel.stringValue = "" }
                if !previewLabel.isHidden { previewLabel.isHidden = true }
            } else {
                if previewLabel.stringValue != trimmed { previewLabel.stringValue = trimmed }
                if previewLabel.isHidden { previewLabel.isHidden = false }
            }
            startClockTimerIfNeeded()

        case .finalizing:
            lastDownloadPercent = nil
            stopClockTimer()
            waveView.level = 0

        case .error(let message):
            lastDownloadPercent = nil
            isHidden = false
            stopClockTimer()
            waveView.isHidden = true
            clockLabel.isHidden = true
            statusLabel.textColor = TspPalette.error
            statusLabel.stringValue = message
            statusLabel.isHidden = false
            stopButton.isHidden = true
            cancelButton.isHidden = true
            previewLabel.stringValue = ""
            previewLabel.isHidden = true
        }
    }

    private func updateClock(startedAtUptime: TimeInterval) {
        let elapsedMs = max(0, (ProcessInfo.processInfo.systemUptime - startedAtUptime) * 1000.0)
        let formatted = TspTextFormatter.formatDuration(elapsedMs, clock: true)
        if clockLabel.stringValue != formatted {
            clockLabel.stringValue = formatted
        }
    }

    private func startClockTimerIfNeeded() {
        guard clockTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, case .recording(_, let startedAt, _) = self.currentState else { return }
                self.updateClock(startedAtUptime: startedAt)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        clockTimer = timer
    }

    private func stopClockTimer() {
        clockTimer?.invalidate()
        clockTimer = nil
    }
}
