import AppKit

// MARK: - Unified Option Selection Styling & Effort Popover

@MainActor
enum TspOptionMenuStyle {
    static let cornerRadius: CGFloat = 10
    static let containerPad: CGFloat = 4
    static let rowHeight: CGFloat = 30
    static let rowInsetX: CGFloat = 4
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
    }

    var onSelect: ((String) -> Void)?
    let options: [Option]
    let tableView = NSTableView()
    private let tableScroll = NSScrollView()
    private let sans: Bool
    private(set) var highlightedIndex: Int
    private var hoverTrackingArea: NSTrackingArea?

    private static let rowCellId = NSUserInterfaceItemIdentifier("TspOptionMenuRowCell")

    override var isFlipped: Bool { true }

    override var intrinsicContentSize: NSSize {
        let h = CGFloat(max(1, options.count)) * TspOptionMenuStyle.rowHeight + TspOptionMenuStyle.containerPad * 2 + 2
        return NSSize(width: NSView.noIntrinsicMetric, height: h)
    }

    init(options: [Option], sans: Bool) {
        self.options = options
        self.sans = sans
        self.highlightedIndex = options.firstIndex(where: \.isCurrent) ?? 0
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
        tableScroll.hasVerticalScroller = false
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
        if options.indices.contains(idx), idx != highlightedIndex {
            setHighlightedIndex(idx)
        }
    }

    /// The popover owns its clicks: a row picks on mouse-down, first click included, without the
    /// table's tracking loop (which drops the first click in a window that is not key).
    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        let idx = rowIndex(at: event)
        guard options.indices.contains(idx) else { return }
        onSelect?(options[idx].id)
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
        guard !options.isEmpty else { return }
        let next = (highlightedIndex + delta + options.count) % options.count
        setHighlightedIndex(next)
    }

    func confirmSelection() {
        guard options.indices.contains(highlightedIndex) else { return }
        onSelect?(options[highlightedIndex].id)
    }

    private func setHighlightedIndex(_ idx: Int) {
        let old = highlightedIndex
        highlightedIndex = idx
        var rows = IndexSet()
        if options.indices.contains(old) { rows.insert(old) }
        if options.indices.contains(idx) { rows.insert(idx) }
        tableView.reloadData(forRowIndexes: rows, columnIndexes: IndexSet(integer: 0))
    }

    func numberOfRows(in tableView: NSTableView) -> Int {
        options.count
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        TspOptionMenuStyle.rowHeight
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
    private let labelField = NSTextField(labelWithString: "")
    private let currentDot = NSView()
    private var isCurrent = false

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

        labelField.isEditable = false
        labelField.isSelectable = false
        labelField.drawsBackground = false
        labelField.isBordered = false
        labelField.lineBreakMode = .byTruncatingTail
        labelField.maximumNumberOfLines = 1
        addSubview(labelField)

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
        isCurrent = option.isCurrent
        highlightBox.layer?.backgroundColor = (isHighlighted ? TspPalette.selectedBg : .clear).cgColor
        selectionBar.isHidden = !isHighlighted
        currentDot.isHidden = !option.isCurrent
        labelField.font = TspPalette.unscaledBodyFont(size: 13, weight: (isHighlighted || option.isCurrent) ? .medium : .regular)
        labelField.textColor = (isHighlighted || option.isCurrent) ? TspPalette.fg : TspPalette.muted
        labelField.stringValue = option.label
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        let insetX = TspOptionMenuStyle.rowInsetX
        highlightBox.frame = NSRect(x: insetX, y: 1, width: max(0, w - insetX * 2), height: max(0, h - 2))
        selectionBar.frame = NSRect(x: insetX, y: 6, width: TspOptionMenuStyle.selectionBarWidth, height: max(0, h - 12))
        let leftX = TspOptionMenuStyle.contentLeftPadding
        let rightLimit = max(leftX, w - TspOptionMenuStyle.contentRightPadding)
        let dotSpace: CGFloat = isCurrent ? 14 : 0
        labelField.frame = NSRect(x: leftX, y: floor((h - 18) / 2), width: max(0, rightLimit - leftX - dotSpace), height: 19)
        if isCurrent {
            currentDot.frame = NSRect(x: rightLimit - 6, y: floor((h - 6) / 2), width: 6, height: 6)
        }
    }
}
