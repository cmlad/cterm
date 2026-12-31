import AppKit

// MARK: - Unified Option Selection Styling & Effort Popover

@MainActor
enum TspOptionMenuStyle {
    static let cornerRadius: CGFloat = 10
    static let containerPad: CGFloat = 3
    static let rowHeight: CGFloat = 28
    static let rowInsetX: CGFloat = 2
    static let highlightCornerRadius: CGFloat = 6
    static let selectionBarWidth: CGFloat = 2
    static let contentLeftPadding: CGFloat = rowInsetX + 8
    static let contentRightPadding: CGFloat = rowInsetX + 8
    static let iconSize: CGFloat = 14
    static let iconSlotWidth: CGFloat = iconSize + 7

    static func configureTableView(
        _ tableView: NSTableView,
        dataSource: NSTableViewDataSource,
        delegate: NSTableViewDelegate,
        target: AnyObject
    ) {
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("main"))
        col.resizingMask = .autoresizingMask
        tableView.addTableColumn(col)
        tableView.style = .plain
        tableView.headerView = nil
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .none
        tableView.intercellSpacing = .zero
        tableView.usesAutomaticRowHeights = false
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        tableView.focusRingType = .none
        tableView.allowsEmptySelection = true
        tableView.allowsMultipleSelection = false
        tableView.refusesFirstResponder = true
        tableView.dataSource = dataSource
        tableView.delegate = delegate
        tableView.target = target
    }

    static func applyContainerChrome(to view: NSView) {
        view.wantsLayer = true
        view.layer?.backgroundColor = TspPalette.overlayBg.cgColor
        view.layer?.cornerRadius = cornerRadius
        view.layer?.borderWidth = 1
        view.layer?.borderColor = TspPalette.border.cgColor
    }
}

@MainActor
final class TspOptionMenuPopover: NSView, NSTableViewDataSource, NSTableViewDelegate {
    struct Option: Equatable {
        let id: String
        let label: String
        let detail: String?
        let isCurrent: Bool
        let isDisabled: Bool
        let isDanger: Bool
        let isHeader: Bool
        let isDivider: Bool

        init(
            id: String,
            label: String,
            detail: String? = nil,
            isCurrent: Bool = false,
            isDisabled: Bool = false,
            isDanger: Bool = false,
            isHeader: Bool = false,
            isDivider: Bool = false
        ) {
            self.id = id
            self.label = label
            self.detail = detail
            self.isCurrent = isCurrent
            self.isDisabled = isDisabled
            self.isDanger = isDanger
            self.isHeader = isHeader
            self.isDivider = isDivider
        }

        var isInteractive: Bool {
            !isDisabled && !isHeader && !isDivider
        }
    }

    var onSelect: ((String) -> Void)?
    var onSelectIndex: ((Int) -> Void)?
    let options: [Option]
    let tableView = NSTableView()
    private let tableScroll = NSScrollView()
    private let sans: Bool
    private(set) var highlightedIndex: Int
    private var hoverTrackingArea: NSTrackingArea?

    private static let rowCellId = NSUserInterfaceItemIdentifier("TspOptionMenuRowCell")

    override var isFlipped: Bool { true }

    static func rowHeight(for option: Option) -> CGFloat {
        if option.isDivider { return 9 }
        if option.isHeader { return 22 }
        if let detail = option.detail, !detail.isEmpty { return 42 }
        return TspOptionMenuStyle.rowHeight
    }

    static func preferredWidth(for options: [Option], sans: Bool) -> CGFloat {
        let labelFont = TspPalette.unscaledBodyFont(size: 13, weight: .medium)
        let detailFont = TspPalette.unscaledBodyFont(size: 11, weight: .regular)
        var widest: CGFloat = 148
        for opt in options where !opt.isDivider {
            let labelW = (opt.label as NSString).size(withAttributes: [.font: labelFont]).width
            let detailW = (opt.detail ?? "").isEmpty
                ? 0
                : ((opt.detail ?? "") as NSString).size(withAttributes: [.font: detailFont]).width
            let pad = TspOptionMenuStyle.contentLeftPadding + TspOptionMenuStyle.contentRightPadding + 28
            widest = max(widest, max(labelW, detailW) + pad)
        }
        return min(320, max(160, ceil(widest)))
    }

    override var intrinsicContentSize: NSSize {
        let contentH = options.reduce(CGFloat(0)) { $0 + Self.rowHeight(for: $1) }
        let h = max(TspOptionMenuStyle.rowHeight, contentH) + TspOptionMenuStyle.containerPad * 2 + 2
        return NSSize(width: NSView.noIntrinsicMetric, height: min(360, h))
    }

    init(options: [Option], sans: Bool, initialHighlightIndex: Int? = nil) {
        self.options = options
        self.sans = sans
        if let idx = initialHighlightIndex, options.indices.contains(idx), options[idx].isInteractive {
            self.highlightedIndex = idx
        } else {
            self.highlightedIndex = options.firstIndex(where: { $0.isCurrent && $0.isInteractive })
                ?? options.firstIndex(where: \.isInteractive)
                ?? -1
        }
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        TspOptionMenuStyle.applyContainerChrome(to: self)
        layer?.masksToBounds = true
        setupViews()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    private func setupViews() {
        TspOptionMenuStyle.configureTableView(tableView, dataSource: self, delegate: self, target: self)

        tableScroll.translatesAutoresizingMaskIntoConstraints = false
        tableScroll.drawsBackground = false
        tableScroll.hasVerticalScroller = true
        tableScroll.autohidesScrollers = true
        tableScroll.hasHorizontalScroller = false
        tableScroll.borderType = .noBorder
        tableScroll.documentView = tableView

        addSubview(tableScroll)
        let pad = TspOptionMenuStyle.containerPad
        NSLayoutConstraint.activate([
            tableScroll.leadingAnchor.constraint(equalTo: leadingAnchor, constant: pad),
            tableScroll.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -pad),
            tableScroll.topAnchor.constraint(equalTo: topAnchor, constant: pad),
            tableScroll.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -pad),
        ])
        tableView.reloadData()
        if options.indices.contains(highlightedIndex) {
            tableView.scrollRowToVisible(highlightedIndex)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea { removeTrackingArea(hoverTrackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        let idx = rowIndex(at: event)
        if options.indices.contains(idx), options[idx].isInteractive, idx != highlightedIndex {
            setHighlightedIndex(idx)
        }
    }

    /// The popover owns its clicks: an interactive row picks on mouse-down, first click included,
    /// without the table's tracking loop (which drops the first click in a window that is not key).
    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        let idx = rowIndex(at: event)
        guard options.indices.contains(idx), options[idx].isInteractive else { return }
        if let onSelectIndex {
            onSelectIndex(idx)
        } else {
            onSelect?(options[idx].id)
        }
    }

    private func rowIndex(at event: NSEvent) -> Int {
        tableView.row(at: tableView.convert(event.locationInWindow, from: nil))
    }

    override func layout() {
        super.layout()
        let targetW = max(1, tableScroll.contentView.bounds.width)
        if let col = tableView.tableColumns.first, abs(col.width - targetW) > 0.5 {
            col.width = targetW
        }
    }

    func moveSelection(delta: Int) {
        guard options.contains(where: \.isInteractive) else { return }
        let step = delta >= 0 ? 1 : -1
        var idx = highlightedIndex
        for _ in 0..<options.count {
            idx = (idx + step + options.count) % options.count
            if options[idx].isInteractive {
                setHighlightedIndex(idx)
                return
            }
        }
    }

    func confirmSelection() {
        guard options.indices.contains(highlightedIndex), options[highlightedIndex].isInteractive else { return }
        if let onSelectIndex {
            onSelectIndex(highlightedIndex)
        } else {
            onSelect?(options[highlightedIndex].id)
        }
    }

    private func setHighlightedIndex(_ idx: Int) {
        let old = highlightedIndex
        highlightedIndex = idx
        var rows = IndexSet()
        if options.indices.contains(old) { rows.insert(old) }
        if options.indices.contains(idx) { rows.insert(idx) }
        tableView.reloadData(forRowIndexes: rows, columnIndexes: IndexSet(integer: 0))
        if options.indices.contains(idx) {
            tableView.scrollRowToVisible(idx)
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int {
        options.count
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        guard options.indices.contains(row) else { return TspOptionMenuStyle.rowHeight }
        return Self.rowHeight(for: options[row])
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard options.indices.contains(row) else { return nil }
        let cell = (tableView.makeView(withIdentifier: Self.rowCellId, owner: self) as? TspOptionMenuRowCell)
            ?? TspOptionMenuRowCell(identifier: Self.rowCellId)
        cell.configure(option: options[row], sans: sans, isHighlighted: row == highlightedIndex)
        return cell
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        false
    }
}

@MainActor
private final class TspOptionMenuRowCell: NSView {
    private let highlightBox = NSView()
    private let selectionBar = NSView()
    private let dividerLine = NSView()
    private let labelField = NSTextField(labelWithString: "")
    private let detailField = NSTextField(labelWithString: "")
    private let currentDot = NSView()
    private var isCurrent = false
    private var hasDetail = false
    private var isDivider = false
    private var isHeader = false

    override var isFlipped: Bool { true }

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier

        highlightBox.wantsLayer = true
        highlightBox.layer?.cornerRadius = TspOptionMenuStyle.highlightCornerRadius
        addSubview(highlightBox)

        selectionBar.wantsLayer = true
        selectionBar.layer?.cornerRadius = 1
        selectionBar.layer?.backgroundColor = TspPalette.accent.cgColor
        selectionBar.isHidden = true
        addSubview(selectionBar)

        dividerLine.wantsLayer = true
        dividerLine.layer?.backgroundColor = TspPalette.border.cgColor
        dividerLine.isHidden = true
        addSubview(dividerLine)

        labelField.isEditable = false
        labelField.isSelectable = false
        labelField.drawsBackground = false
        labelField.isBordered = false
        labelField.lineBreakMode = .byTruncatingTail
        labelField.maximumNumberOfLines = 1
        addSubview(labelField)

        detailField.isEditable = false
        detailField.isSelectable = false
        detailField.drawsBackground = false
        detailField.isBordered = false
        detailField.lineBreakMode = .byTruncatingTail
        detailField.maximumNumberOfLines = 1
        detailField.isHidden = true
        addSubview(detailField)

        currentDot.wantsLayer = true
        currentDot.layer?.cornerRadius = 3
        currentDot.layer?.backgroundColor = TspPalette.accent.cgColor
        currentDot.isHidden = true
        addSubview(currentDot)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func configure(option: TspOptionMenuPopover.Option, sans: Bool, isHighlighted: Bool) {
        isDivider = option.isDivider
        isHeader = option.isHeader
        isCurrent = option.isCurrent && !isDivider && !isHeader
        let detail = option.detail?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        hasDetail = !detail.isEmpty && !isDivider && !isHeader

        dividerLine.isHidden = !isDivider
        labelField.isHidden = isDivider
        detailField.isHidden = !hasDetail
        let showHighlight = isHighlighted && option.isInteractive
        highlightBox.layer?.backgroundColor = (showHighlight ? TspPalette.selectedBg : .clear).cgColor
        selectionBar.isHidden = !showHighlight
        currentDot.isHidden = !isCurrent

        if isHeader {
            labelField.font = TspPalette.unscaledBodyFont(size: 11, weight: .semibold)
            labelField.textColor = TspPalette.dim
            labelField.stringValue = option.label
        } else if !isDivider {
            labelField.font = TspPalette.unscaledBodyFont(size: 13, weight: (showHighlight || isCurrent) ? .medium : .regular)
            if option.isDisabled {
                labelField.textColor = TspPalette.dim
            } else if option.isDanger {
                labelField.textColor = TspPalette.error
            } else {
                labelField.textColor = (showHighlight || isCurrent) ? TspPalette.fg : TspPalette.muted
            }
            labelField.stringValue = option.label
            if hasDetail {
                detailField.font = TspPalette.unscaledBodyFont(size: 11, weight: .regular)
                detailField.textColor = option.isDisabled ? TspPalette.dim : TspPalette.muted
                detailField.stringValue = detail
            }
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        let insetX = TspOptionMenuStyle.rowInsetX
        if isDivider {
            dividerLine.frame = NSRect(x: insetX + 6, y: floor(h / 2), width: max(0, w - (insetX + 6) * 2), height: 1)
            return
        }
        highlightBox.frame = NSRect(x: insetX, y: 1, width: max(0, w - insetX * 2), height: max(0, h - 2))
        selectionBar.frame = NSRect(x: insetX, y: 6, width: TspOptionMenuStyle.selectionBarWidth, height: max(0, h - 12))
        let leftX = TspOptionMenuStyle.contentLeftPadding
        let rightLimit = max(leftX, w - TspOptionMenuStyle.contentRightPadding)
        let dotSpace: CGFloat = isCurrent ? 14 : 0
        let textW = max(0, rightLimit - leftX - dotSpace)
        if isHeader {
            labelField.frame = NSRect(x: leftX, y: floor((h - 15) / 2), width: textW, height: 16)
        } else if hasDetail {
            labelField.frame = NSRect(x: leftX, y: 4, width: textW, height: 18)
            detailField.frame = NSRect(x: leftX, y: 22, width: textW, height: 16)
        } else {
            labelField.frame = NSRect(x: leftX, y: floor((h - 18) / 2), width: textW, height: 19)
        }
        if isCurrent {
            currentDot.frame = NSRect(x: rightLimit - 6, y: floor((h - 6) / 2), width: 6, height: 6)
        }
    }
}
