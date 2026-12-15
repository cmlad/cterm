import AppKit

// MARK: - Virtualized Scrollable List (`/` skills & slash-command `omp.autocomplete` dropdown)

@MainActor
final class TspListView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    struct RowEntry: Equatable {
        var itemId: TspValue
        var nodeId: String?
        var icon: String?
        var tone: String?
        var label: TspValue?
        var detail: TspValue?
        var value: TspValue?
        var itemSelected: Bool
    }

    var onFocusAfterClick: (() -> Void)?
    var onSelect: ((TspValue) -> Void)?
    var onActivate: ((TspValue) -> Void)?

    private(set) var rows: [RowEntry] = []
    private var rowByKey: [TspValue: Int] = [:]
    private var selectedVal: TspValue?
    private var maxLines: Int = 10
    private var sans: Bool = true
    /// `TspPalette.sizeBump` at the last `update`, reapplied when the table lazily builds rows.
    private var sizeBump = TspPalette.sizeBump
    private var lastRowsSignature: [RowEntry] = []
    private var lastSans: Bool?

    let tableScroll = NSScrollView()
    let tableView = NSTableView()
    private let emptyLabel = NSTextField(labelWithString: "")
    private var preferredHeightConstraint: NSLayoutConstraint?

    private static let rowCellId = NSUserInterfaceItemIdentifier("TspListRowCell")
    private static let rowHeight: CGFloat = 30

    override var isFlipped: Bool { true }

    override var intrinsicContentSize: NSSize {
        let h: CGFloat
        if rows.isEmpty {
            h = 36
        } else {
            h = CGFloat(min(rows.count, maxLines)) * Self.rowHeight + 4
        }
        return NSSize(width: NSView.noIntrinsicMetric, height: h)
    }

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setupViews()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    private func setupViews() {
        TspOptionMenuStyle.configureTableView(tableView, dataSource: self, delegate: self, target: self)
        tableView.action = #selector(handleSingleClick)
        tableView.doubleAction = #selector(handleDoubleClick)

        tableScroll.translatesAutoresizingMaskIntoConstraints = false
        tableScroll.drawsBackground = false
        tableScroll.hasVerticalScroller = true
        tableScroll.hasHorizontalScroller = false
        tableScroll.autohidesScrollers = true
        tableScroll.scrollerStyle = .overlay
        tableScroll.borderType = .noBorder
        tableScroll.contentInsets = NSEdgeInsets(top: 2, left: 0, bottom: 2, right: 0)
        tableScroll.automaticallyAdjustsContentInsets = false
        tableScroll.documentView = tableView

        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        emptyLabel.isEditable = false
        emptyLabel.isSelectable = false
        emptyLabel.drawsBackground = false
        emptyLabel.isBordered = false
        emptyLabel.isHidden = true

        addSubview(tableScroll)
        addSubview(emptyLabel)
        let prefH = heightAnchor.constraint(equalToConstant: 36)
        prefH.priority = .defaultHigh
        preferredHeightConstraint = prefH
        NSLayoutConstraint.activate([
            prefH,
            tableScroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            tableScroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            tableScroll.topAnchor.constraint(equalTo: topAnchor),
            tableScroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            emptyLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            emptyLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12),
            emptyLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    override func layout() {
        super.layout()
        let targetColW = max(1, tableScroll.contentView.bounds.width)
        if let col = tableView.tableColumns.first, abs(col.width - targetColW) > 0.5 {
            col.width = targetColW
        }
    }

    func update(node: TspNode, doc: TspDocument, sans: Bool) {
        self.sans = sans
        sizeBump = TspPalette.sizeBump
        let newMaxLines = max(1, min(16, node.props["max"]?["lines"]?.intValue ?? 10))
        let maxChanged = (newMaxLines != maxLines)
        maxLines = newMaxLines

        var newRows: [RowEntry] = []
        var newMap: [TspValue: Int] = [:]
        if !node.children.isEmpty {
            newRows.reserveCapacity(node.children.count)
            for cid in node.children {
                guard let child = doc.node(cid), !child.isHidden else { continue }
                let itemVal = child.props["value"] ?? .string(child.id)
                let idx = newRows.count
                newMap[.string(child.id)] = idx
                newMap[itemVal] = idx
                newRows.append(RowEntry(
                    itemId: itemVal,
                    nodeId: child.id,
                    icon: child.props["icon"]?.stringValue,
                    tone: child.props["tone"]?.stringValue,
                    label: child.props["label"] ?? child.props["text"],
                    detail: child.props["detail"] ?? child.props["desc"],
                    value: child.props["value"]?.arrayValue != nil ? child.props["value"] : nil,
                    itemSelected: child.props["selected"]?.boolValue == true || child.props["active"]?.boolValue == true
                ))
            }
        } else if let items = node.props["items"]?.arrayValue {
            newRows.reserveCapacity(items.count)
            for (i, item) in items.enumerated() {
                let itemVal = item["id"] ?? item["value"] ?? .number(Double(i))
                newMap[itemVal] = newRows.count
                newRows.append(RowEntry(
                    itemId: itemVal,
                    nodeId: item["id"]?.stringValue,
                    icon: item["icon"]?.stringValue,
                    tone: item["tone"]?.stringValue,
                    label: item["label"] ?? item,
                    detail: item["detail"] ?? item["desc"],
                    value: item["value"]?.arrayValue != nil ? item["value"] : nil,
                    itemSelected: item["selected"]?.boolValue == true
                ))
            }
        }

        let newSelected = node.props["selected"]
        let oldSelected = selectedVal
        let dataChanged = (newRows != lastRowsSignature) || (lastSans != sans) || maxChanged
        lastSans = sans
        selectedVal = newSelected

        if dataChanged {
            lastRowsSignature = newRows
            rows = newRows
            rowByKey = newMap
            let emptyText = node.props["empty"]?.stringValue ?? "No items"
            emptyLabel.isHidden = !rows.isEmpty
            tableScroll.isHidden = rows.isEmpty
            if rows.isEmpty {
                emptyLabel.font = TspPalette.bodyFont(sans: sans, size: 12.5)
                emptyLabel.textColor = TspPalette.dim
                emptyLabel.stringValue = emptyText
            }
            tableView.reloadData()
            if let newSelected, let selRow = rowByKey[newSelected] {
                tableView.scrollRowToVisible(selRow)
            } else if !rows.isEmpty {
                tableView.scrollRowToVisible(0)
            }
            let targetH: CGFloat = rows.isEmpty ? 36 : (CGFloat(min(rows.count, maxLines)) * Self.rowHeight + 4)
            preferredHeightConstraint?.constant = targetH
            invalidateIntrinsicContentSize()
        } else if oldSelected != newSelected {
            var rowsToReload = IndexSet()
            if let oldSelected, let oldRow = rowByKey[oldSelected] {
                rowsToReload.insert(oldRow)
            }
            if let newSelected, let newRow = rowByKey[newSelected] {
                rowsToReload.insert(newRow)
                tableView.scrollRowToVisible(newRow)
            }
            if !rowsToReload.isEmpty {
                tableView.reloadData(forRowIndexes: rowsToReload, columnIndexes: IndexSet(integer: 0))
            }
        }

    }

    private func isRowSelected(_ entry: RowEntry) -> Bool {
        if entry.itemSelected { return true }
        guard let selectedVal else { return false }
        if let nid = entry.nodeId, selectedVal == .string(nid) { return true }
        return selectedVal == entry.itemId
    }

    func numberOfRows(in tableView: NSTableView) -> Int {
        rows.count
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        Self.rowHeight
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row) else { return nil }
        let cell = (tableView.makeView(withIdentifier: Self.rowCellId, owner: self) as? TspListRowCell)
            ?? TspListRowCell(identifier: Self.rowCellId)
        let entry = rows[row]
        TspPalette.withSizeBump(sizeBump) {
            cell.configure(entry: entry, sans: sans, isSelected: isRowSelected(entry))
        }
        return cell
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        false
    }

    @objc private func handleSingleClick() {
        onFocusAfterClick?()
        let row = tableView.clickedRow
        guard rows.indices.contains(row) else { return }
        let entry = rows[row]
        let payload = entry.nodeId.map(TspValue.string) ?? entry.itemId
        onActivate?(payload)
    }

    @objc private func handleDoubleClick() {
        onFocusAfterClick?()
        let row = tableView.clickedRow
        guard rows.indices.contains(row) else { return }
        let entry = rows[row]
        let payload = entry.nodeId.map(TspValue.string) ?? entry.itemId
        onActivate?(payload)
    }
}

@MainActor
private final class TspListRowCell: NSView {
    private let highlightBox = NSView()
    private let selectionBar = NSView()
    private let iconView = NSImageView()
    private let labelField = NSTextField(labelWithString: "")
    private let detailField = NSTextField(labelWithString: "")
    private let valueField = NSTextField(labelWithString: "")
    private var hasIcon = false
    private var hasDetail = false
    private var hasValue = false
    private var currentIconName: String?
    private var currentTone: String?

    override var isFlipped: Bool { true }

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier

        highlightBox.wantsLayer = true
        highlightBox.layer?.cornerRadius = 6
        addSubview(highlightBox)

        selectionBar.wantsLayer = true
        selectionBar.layer?.cornerRadius = 1
        selectionBar.layer?.backgroundColor = TspPalette.skill.cgColor
        selectionBar.isHidden = true
        addSubview(selectionBar)

        iconView.imageScaling = .scaleProportionallyDown
        iconView.imageAlignment = .alignCenter
        iconView.isHidden = true
        addSubview(iconView)

        for lbl in [labelField, detailField, valueField] {
            lbl.isEditable = false
            lbl.isSelectable = false
            lbl.drawsBackground = false
            lbl.isBordered = false
            lbl.lineBreakMode = .byTruncatingTail
            lbl.maximumNumberOfLines = 1
            addSubview(lbl)
        }
        valueField.alignment = .right
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func setSelected(_ selected: Bool) {
        highlightBox.layer?.backgroundColor = (selected ? TspPalette.selectedBg : .clear).cgColor
        selectionBar.isHidden = !selected
        if let iconName = currentIconName {
            iconView.contentTintColor = TspPalette.iconTint(forIcon: iconName, tone: currentTone, isSelected: selected)
            selectionBar.layer?.backgroundColor = (iconName == "skill" ? TspPalette.skill : TspPalette.accent).cgColor
        } else {
            selectionBar.layer?.backgroundColor = TspPalette.accent.cgColor
        }
    }

    func configure(entry: TspListView.RowEntry, sans: Bool, isSelected: Bool) {
        currentIconName = entry.icon
        currentTone = entry.tone
        setSelected(isSelected)

        if let iconName = entry.icon,
           let sym = TspPalette.symbolName(forIcon: iconName),
           let baseImg = NSImage(systemSymbolName: sym, accessibilityDescription: iconName) {
            let cfg = NSImage.SymbolConfiguration(pointSize: 12.5, weight: iconName == "skill" ? .medium : .regular)
            iconView.image = baseImg.withSymbolConfiguration(cfg) ?? baseImg
            iconView.contentTintColor = TspPalette.iconTint(forIcon: iconName, tone: entry.tone, isSelected: isSelected)
            iconView.isHidden = false
            hasIcon = true
        } else {
            iconView.isHidden = true
            hasIcon = false
        }

        if let spans = entry.label?.arrayValue {
            labelField.attributedStringValue = TspTextFormatter.attributedString(forSpans: spans, sans: sans, baseSize: 13)
        } else {
            let text = entry.label?.stringValue ?? ""
            labelField.attributedStringValue = NSAttributedString(string: text, attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 13, weight: isSelected ? .medium : .regular),
                .foregroundColor: TspPalette.fg,
            ])
        }

        if let detailSpans = entry.detail?.arrayValue, !detailSpans.isEmpty {
            hasDetail = true
            detailField.isHidden = false
            detailField.attributedStringValue = TspTextFormatter.attributedString(forSpans: detailSpans, sans: sans, baseSize: 12, baseColor: TspPalette.muted)
        } else if let detailStr = entry.detail?.stringValue, !detailStr.isEmpty {
            hasDetail = true
            detailField.isHidden = false
            detailField.attributedStringValue = NSAttributedString(string: detailStr, attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 12),
                .foregroundColor: TspPalette.muted,
            ])
        } else {
            hasDetail = false
            detailField.isHidden = true
        }

        if let valSpans = entry.value?.arrayValue, !valSpans.isEmpty {
            hasValue = true
            valueField.isHidden = false
            valueField.attributedStringValue = TspTextFormatter.attributedString(forSpans: valSpans, sans: sans, baseSize: 11.5, baseColor: TspPalette.dim)
        } else {
            hasValue = false
            valueField.isHidden = true
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        let insetX = TspOptionMenuStyle.rowInsetX
        highlightBox.frame = NSRect(x: insetX, y: 1, width: max(0, w - insetX * 2), height: max(0, h - 2))
        selectionBar.frame = NSRect(x: insetX, y: 6, width: TspOptionMenuStyle.selectionBarWidth, height: max(0, h - 12))

        var leftX: CGFloat = TspOptionMenuStyle.contentLeftPadding
        let rightLimit: CGFloat = max(leftX, w - TspOptionMenuStyle.contentRightPadding)
        let textY: CGFloat = floor((h - 18) / 2)

        if hasIcon {
            iconView.frame = NSRect(
                x: leftX,
                y: floor((h - TspOptionMenuStyle.iconSize) / 2),
                width: TspOptionMenuStyle.iconSize,
                height: TspOptionMenuStyle.iconSize
            )
            leftX += TspOptionMenuStyle.iconSlotWidth
        }

        var valueWidth: CGFloat = 0
        if hasValue {
            let needed = ceil(valueField.attributedStringValue.size().width) + 4
            valueWidth = min(needed, max(0, (rightLimit - leftX) * 0.30))
            valueField.frame = NSRect(x: rightLimit - valueWidth, y: textY + 1, width: valueWidth, height: 17)
        }

        let contentRight = hasValue ? max(leftX, rightLimit - valueWidth - 10) : rightLimit
        if hasDetail {
            let labelNeeded = ceil(labelField.attributedStringValue.size().width) + 4
            let maxLabelW = max(80, (contentRight - leftX) * 0.55)
            let labelW = min(labelNeeded, maxLabelW)
            labelField.frame = NSRect(x: leftX, y: textY, width: labelW, height: 19)
            let detailX = leftX + labelW + 8
            detailField.frame = NSRect(x: detailX, y: textY + 1, width: max(0, contentRight - detailX), height: 17)
        } else {
            labelField.frame = NSRect(x: leftX, y: textY, width: max(0, contentRight - leftX), height: 19)
        }
    }
}
