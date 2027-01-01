import AppKit

// MARK: - Virtualized High-Performance Picker (`omp -r`, `/model`, `/resume`, `Alt+P`, autocomplete)

@MainActor
final class TspPickerView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    enum Entry {
        case group(label: String, count: Int?)
        case item(id: TspValue, item: TspValue, hasDetail: Bool, hasChips: Bool)
        case placeholder(index: Int)
    }

    enum ScopeEntry {
        case group(label: String)
        case scope(id: String, item: TspValue)
    }

    struct ColumnDef: Equatable {
        let id: String
        let head: String
        let format: String
        let priority: Int

        var isRightAligned: Bool {
            id != "model" && format != "text"
        }

        var preferredWidth: CGFloat {
            switch id {
            case "int": return 30
            case "speed": return 42
            case "ctx": return 42
            case "price": return 66
            case "thinking": return 60
            case "model": return 185
            default:
                switch format {
                case "price": return 66
                case "num": return 44
                case "dim": return 60
                default: return 100
                }
            }
        }

        var minWidth: CGFloat {
            id == "model" ? 105 : preferredWidth
        }

        static func resolveVisible(
            defs: [ColumnDef],
            availableRowWidth: CGFloat,
            minLeadingTitleWidth: CGFloat
        ) -> [(def: ColumnDef, width: CGFloat)] {
            guard !defs.isEmpty else { return [] }
            let colGap: CGFloat = 8
            let budget = max(0, availableRowWidth - minLeadingTitleWidth)
            guard budget >= 30 else { return [] }

            // Select columns by descending priority (ties broken by original order).
            let ranked = defs.enumerated().sorted { lhs, rhs in
                if lhs.element.priority != rhs.element.priority {
                    return lhs.element.priority > rhs.element.priority
                }
                return lhs.offset < rhs.offset
            }

            var chosen: [Int: CGFloat] = [:]
            var used: CGFloat = 0
            for (idx, col) in ranked {
                let gap = chosen.isEmpty ? 0 : colGap
                let remaining = budget - used - gap
                if remaining >= col.preferredWidth {
                    chosen[idx] = col.preferredWidth
                    used += gap + col.preferredWidth
                } else if remaining >= col.minWidth {
                    chosen[idx] = floor(remaining)
                    used += gap + floor(remaining)
                }
            }

            // Give flexible `"model"` columns (Roles view) spare width beyond a comfortable
            // leading role column so model IDs don't truncate while the first column sits empty.
            if let modelIdx = defs.firstIndex(where: { $0.id == "model" }), let cur = chosen[modelIdx] {
                let comfortableLeading = max(minLeadingTitleWidth, min(200, floor(availableRowWidth * 0.35)))
                let surplus = max(0, availableRowWidth - comfortableLeading - used)
                if surplus > 0 {
                    chosen[modelIdx] = cur + surplus
                }
            }

            return defs.enumerated().compactMap { idx, col in
                guard let w = chosen[idx] else { return nil }
                return (col, w)
            }
        }

        static func formatValue(_ val: TspValue, col: ColumnDef) -> String? {
            if let s = val.stringValue {
                return s.isEmpty ? nil : s
            }
            guard let n = val.numberValue, n.isFinite else { return nil }
            if col.id == "ctx" || (col.format == "num" && n >= 1000) {
                return formatCompactCount(n)
            }
            if n.rounded() == n {
                return "\(Int(n))"
            }
            return String(format: "%.1f", n)
        }

        static func formatCompactCount(_ n: Double) -> String {
            if n >= 1_000_000 {
                // Exact binary megabytes (e.g. 1,048,576 -> 1M, 2,097,152 -> 2M).
                let mib = n / 1_048_576.0
                if abs(mib - mib.rounded()) < 0.01 {
                    return "\(Int(mib.rounded()))M"
                }
                let m = n / 1_000_000.0
                if abs(m - m.rounded()) < 0.05 {
                    return "\(Int(m.rounded()))M"
                }
                return String(format: "%.1fM", m)
            }
            if n >= 1_000 {
                // Common power-of-2 context windows (131072 -> 128k, 262144 -> 256k, etc.).
                let kib = n / 1024.0
                if kib >= 8, abs(kib - kib.rounded()) < 0.01 {
                    let kInt = Int(kib.rounded())
                    if kInt.nonzeroBitCount == 1 {
                        return "\(kInt)k"
                    }
                }
                return "\(Int((n / 1_000.0).rounded()))k"
            }
            return "\(Int(n.rounded()))"
        }
    }

    var onFocusTerminal: (() -> Void)?
    var onAction: ((String) -> Void)?
    var onSelect: ((TspValue) -> Void)?
    var onActivate: ((TspValue) -> Void)?
    var onRange: ((Int, Int) -> Void)?

    private(set) var entries: [Entry] = []
    private var rowByItemId: [TspValue: Int] = [:]
    private(set) var scopeEntries: [ScopeEntry] = []
    private var scopeRowById: [String: Int] = [:]
    private var selectedVal: TspValue?
    private var currentIds: Set<String> = []
    private var hitsByItemId: [String: [(Int, Int)]] = [:]
    private var columnDefs: [ColumnDef] = []
    private var hasColumnHeaders: Bool = false
    private var focusZone: String? // "scopes" | "list" | "strip" | nil
    private var activeScopeId: String?
    private var sans: Bool = true
    private var isScreen: Bool = false
    private var isCaretAnchored: Bool = false
    private var isSnug: Bool = false
    private var isLargeSize: Bool = false
    private var rowInsetX: CGFloat = 8
    private var fitsContent = false
    private var isQuestion = false
    private var closeAction: String = "close"

    var prefersLargeModal: Bool {
        isLargeSize || (wantsScopesSidebar && wantsSidePreview)
    }

    // Diff signatures so arrow-key navigation skips all view/table rebuilds (O(1) per keystroke).
    private var lastItemsProp: TspValue?
    private var lastOrderProp: TspValue?
    private var lastWindowProp: TspValue?
    private var windowAt: Int = 0
    private var windowLoadedCount: Int = 0
    private var windowTotalSize: Int?
    private var lastRequestedRange: (from: Int, to: Int)?
    private var lastColumnDefs: [ColumnDef] = []
    private var lastHitsProp: TspValue?
    private var lastCurrentIds: Set<String> = []
    private var lastChipsSignature: String = ""
    private var lastScopesProp: TspValue?
    private var lastHeadActionsSignature: String = ""
    private var lastConfirmSignature: String = ""
    private var lastStripItemsSignature: String = ""
    private var lastStripSelected: String?
    private var lastLevelSignature: String = ""
    private var lastActionsSignature: String = ""
    private var lastPreviewSignature: String = ""
    private var lastSans: Bool?
    private var lastFocusZone: String?
    private var lastHighlightedRow: Int?
    private var hoverTrackingArea: NSTrackingArea?
    private var hoveredRow: Int?
    private var chipsScrollHeightConstraint: NSLayoutConstraint?

    // Persistent view hierarchy (built once, updated in-place).
    private let headerStack = NSStackView()
    private var headerChildWidthConstraints: [NSLayoutConstraint] = []
    private let titleRow = NSStackView()
    private let titleIconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private let headActionsRow = NSStackView()
    /// A query-less sheet (a hook's question): the title wraps whole, the subtitle on its lines under it.
    private let questionLabel = NSTextField(wrappingLabelWithString: "")
    private let countLabel = NSTextField(labelWithString: "")
    private let closeBtn = TspInteractiveBox()
    private let searchBox = TspInteractiveBox()
    private let searchIconView = NSImageView()
    private let searchLabel = NSTextField(labelWithString: "")
    private let chipsScroll = NSScrollView()
    private let chipsRow = NSStackView()
    private let confirmBox = FlippedView()
    private let confirmLabel = NSTextField(labelWithString: "")
    private let confirmBtn = TspInteractiveBox()
    private let confirmBtnLabel = NSTextField(labelWithString: "")
    private var confirmBtnLabelCenterY: NSLayoutConstraint?
    private var confirmBtnHeight: NSLayoutConstraint?
    private var confirmAction: String = "confirm"
    private let topDivider = NSView()

    // Body: optional Scopes sidebar + Center (column header + virtualized table) + optional Side preview
    private let bodyView = FlippedView()
    private let scopesScroll = NSScrollView()
    private let scopesTableView = NSTableView()
    private let scopesRule = NSView()
    private let centerBox = FlippedView()
    private let columnHeader = TspPickerColumnHeaderView()
    let tableScroll = NSScrollView()
    let tableView = NSTableView()
    private let emptyLabel = NSTextField(labelWithString: "")
    private let vertRule = NSView()
    private let previewScroll = NSScrollView()
    private let previewDoc = FlippedView()
    private let previewStack = NSStackView()
    private var bodyConstraints: [NSLayoutConstraint] = []
    private var centerConstraints: [NSLayoutConstraint] = []
    private var rootConstraints: [NSLayoutConstraint] = []
    private var wantsScopesSidebar = false
    private var wantsSidePreview = false
    private var showingScopesSidebar = false
    private var showingSidePreview = false
    private var showingColumnHeader = false
    private var showingStrip = false
    private var showingLevel = false
    private var showingFooter = false
    /// `TspPalette.sizeBump` at the last `update`, reapplied when the table lazily builds rows.
    private var sizeBump = TspPalette.sizeBump

    // Inline interactive Strip panel (Role assignment, Thinking level, New role / Compaction / Preset input)
    private let stripDivider = NSView()
    private let stripContainer = FlippedView()
    private let stripHeaderRow = NSStackView()
    private let stripPromptLabel = NSTextField(labelWithString: "")
    private let stripHintLabel = NSTextField(labelWithString: "")
    private let stripInputWell = FlippedView()
    private let stripInputLabel = NSTextField(wrappingLabelWithString: "")
    private let stripFlowScroll = NSScrollView()
    private let stripFlowDoc = FlippedView()
    private let stripFlow = TspFlowView(hSpacing: 6, vSpacing: 6)
    private var stripFlowHeightConstraint: NSLayoutConstraint?
    private var stripChipViews: [String: TspStripChipView] = [:]
    private var stripIsInputMode = false
    private var stripConstraints: [NSLayoutConstraint] = []

    private var providerLabelsBySeed: [String: String] = [:]

    // Thinking level bar (`p.level` in `Alt+P`)
    private let levelDivider = NSView()
    private let levelContainer = FlippedView()
    private let levelBar = NSStackView()
    private let levelIconView = NSImageView()
    private let levelTitleLabel = NSTextField(labelWithString: "")
    private let levelStepsRow = NSStackView()
    private let levelKeysLabel = NSTextField(labelWithString: "")

    // Wrapping footer action bar
    private let bottomDivider = NSView()
    private let footerContainer = TspPickerFooterView()

    private static let rowCellId = NSUserInterfaceItemIdentifier("TspPickerRowCell")
    private static let groupCellId = NSUserInterfaceItemIdentifier("TspPickerGroupCell")
    private static let placeholderCellId = NSUserInterfaceItemIdentifier("TspPickerPlaceholderCell")
    private static let scopeCellId = NSUserInterfaceItemIdentifier("TspPickerScopeCell")
    private static let scopeGroupCellId = NSUserInterfaceItemIdentifier("TspPickerScopeGroupCell")

    override var isFlipped: Bool { true }

    override var intrinsicContentSize: NSSize {
        if isScreen {
            return NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
        }
        if isCaretAnchored {
            let listH = entries.isEmpty ? 42 : min(280, max(38, totalRowsHeight() + 10))
            let headerVisible = !titleRow.isHidden || !searchBox.isHidden || !chipsScroll.isHidden || !confirmBox.isHidden
            let headerH: CGFloat = headerVisible ? max(36, headerStack.fittingSize.height) : 0
            let footerH: CGFloat = showingFooter ? 36 : 0
            return NSSize(width: NSView.noIntrinsicMetric, height: min(380, listH + headerH + footerH + (headerVisible ? 2 : 0)))
        }
        return NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        setupViews()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    private func configureLabel(_ lbl: NSTextField, wraps: Bool = false) {
        lbl.translatesAutoresizingMaskIntoConstraints = false
        lbl.isEditable = false
        lbl.isSelectable = false
        lbl.drawsBackground = false
        lbl.isBordered = false
        lbl.lineBreakMode = wraps ? .byWordWrapping : .byTruncatingTail
        lbl.maximumNumberOfLines = wraps ? 0 : 1
        lbl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        lbl.setContentHuggingPriority(.required, for: .vertical)
    }

    private func setupViews() {
        // MARK: Header
        headerStack.translatesAutoresizingMaskIntoConstraints = false
        headerStack.orientation = .vertical
        headerStack.alignment = .leading
        headerStack.spacing = 8
        headerStack.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 8, right: 12)
        headerStack.setClippingResistancePriority(.init(1), for: .horizontal)
        headerStack.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        headerStack.setContentHuggingPriority(.required, for: .vertical)

        titleRow.translatesAutoresizingMaskIntoConstraints = false
        titleRow.orientation = .horizontal
        titleRow.alignment = .centerY
        titleRow.spacing = 8
        titleRow.setClippingResistancePriority(.init(1), for: .horizontal)

        titleIconView.translatesAutoresizingMaskIntoConstraints = false
        titleIconView.imageScaling = .scaleProportionallyDown
        titleIconView.isHidden = true
        titleIconView.widthAnchor.constraint(equalToConstant: 15).isActive = true
        titleIconView.heightAnchor.constraint(equalToConstant: 15).isActive = true

        configureLabel(titleLabel)
        titleLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        configureLabel(subtitleLabel)
        configureLabel(countLabel)
        countLabel.setContentHuggingPriority(.required, for: .horizontal)
        countLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)

        headActionsRow.translatesAutoresizingMaskIntoConstraints = false
        headActionsRow.orientation = .horizontal
        headActionsRow.alignment = .centerY
        headActionsRow.spacing = 6
        headActionsRow.isHidden = true
        headActionsRow.setContentHuggingPriority(.required, for: .horizontal)

        let titleSpacer = NSView()
        titleSpacer.translatesAutoresizingMaskIntoConstraints = false
        titleSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        titleSpacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        titleSpacer.heightAnchor.constraint(equalToConstant: 0).isActive = true

        closeBtn.translatesAutoresizingMaskIntoConstraints = false
        closeBtn.wantsLayer = true
        closeBtn.layer?.cornerRadius = 4
        closeBtn.layer?.backgroundColor = TspPalette.pillBg.cgColor
        closeBtn.layer?.borderWidth = 1
        closeBtn.layer?.borderColor = TspPalette.borderMuted.cgColor
        closeBtn.onFocusTerminal = { [weak self] in self?.onFocusTerminal?() }
        closeBtn.onClick = { [weak self] _ in
            guard let self else { return }
            self.onAction?(self.closeAction)
        }
        let closeLbl = NSTextField(labelWithString: "esc")
        configureLabel(closeLbl)
        closeLbl.font = TspPalette.monoFont(size: 11)
        closeLbl.textColor = TspPalette.muted
        closeLbl.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        closeLbl.setContentHuggingPriority(.required, for: .horizontal)
        closeBtn.addSubview(closeLbl)
        TspLabelAlignment.pinInkCentered(closeLbl, in: closeBtn, leading: 6, trailing: 6, verticalPadding: 2)

        titleRow.addArrangedSubview(titleIconView)
        titleRow.addArrangedSubview(titleLabel)
        titleRow.addArrangedSubview(subtitleLabel)
        titleRow.addArrangedSubview(titleSpacer)
        titleRow.addArrangedSubview(headActionsRow)
        titleRow.addArrangedSubview(countLabel)
        titleRow.addArrangedSubview(closeBtn)
        headerStack.addArrangedSubview(titleRow)
        let titleRowWidth = titleRow.widthAnchor.constraint(equalTo: headerStack.widthAnchor, constant: -24)
        titleRowWidth.isActive = true
        headerChildWidthConstraints.append(titleRowWidth)

        questionLabel.translatesAutoresizingMaskIntoConstraints = false
        questionLabel.isSelectable = true
        questionLabel.drawsBackground = false
        questionLabel.isBordered = false
        questionLabel.isHidden = true
        questionLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        questionLabel.setContentHuggingPriority(.required, for: .vertical)
        headerStack.addArrangedSubview(questionLabel)
        let questionLabelWidth = questionLabel.widthAnchor.constraint(equalTo: headerStack.widthAnchor, constant: -24)
        questionLabelWidth.isActive = true
        headerChildWidthConstraints.append(questionLabelWidth)

        // Search display box
        searchBox.translatesAutoresizingMaskIntoConstraints = false
        searchBox.wantsLayer = true
        searchBox.layer?.backgroundColor = TspPalette.editorBg.cgColor
        searchBox.layer?.cornerRadius = 6
        searchBox.layer?.borderWidth = 1
        searchBox.layer?.borderColor = TspPalette.border.cgColor
        searchBox.onFocusTerminal = { [weak self] in self?.onFocusTerminal?() }
        searchBox.onClick = { [weak self] _ in self?.onFocusTerminal?() }

        searchIconView.translatesAutoresizingMaskIntoConstraints = false
        searchIconView.imageScaling = .scaleProportionallyDown
        if let img = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: "Search") {
            let cfg = NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)
            searchIconView.image = img.withSymbolConfiguration(cfg) ?? img
            searchIconView.contentTintColor = TspPalette.dim
        }
        configureLabel(searchLabel)
        searchBox.addSubview(searchIconView)
        searchBox.addSubview(searchLabel)
        NSLayoutConstraint.activate([
            searchIconView.leadingAnchor.constraint(equalTo: searchBox.leadingAnchor, constant: 10),
            searchIconView.centerYAnchor.constraint(equalTo: searchBox.centerYAnchor),
            searchIconView.widthAnchor.constraint(equalToConstant: 14),
            searchIconView.heightAnchor.constraint(equalToConstant: 14),
            searchLabel.leadingAnchor.constraint(equalTo: searchIconView.trailingAnchor, constant: 7),
            searchLabel.trailingAnchor.constraint(equalTo: searchBox.trailingAnchor, constant: -10),
            searchLabel.topAnchor.constraint(equalTo: searchBox.topAnchor, constant: 6),
            searchLabel.bottomAnchor.constraint(equalTo: searchBox.bottomAnchor, constant: -6),
        ])
        headerStack.addArrangedSubview(searchBox)
        let searchBoxWidth = searchBox.widthAnchor.constraint(equalTo: headerStack.widthAnchor, constant: -24)
        searchBoxWidth.isActive = true
        headerChildWidthConstraints.append(searchBoxWidth)

        // Tabs / scope chips row wrapped in a borderless horizontal scroller so narrow popups never overflow.
        chipsRow.translatesAutoresizingMaskIntoConstraints = false
        chipsRow.orientation = .horizontal
        chipsRow.alignment = .centerY
        chipsRow.spacing = 6
        chipsRow.setContentHuggingPriority(.required, for: .vertical)

        chipsScroll.identifier = NSUserInterfaceItemIdentifier(ViewLayoutAudit.horizontalScrollExemptIdentifier)
        chipsScroll.translatesAutoresizingMaskIntoConstraints = false
        chipsScroll.drawsBackground = false
        chipsScroll.borderType = .noBorder
        chipsScroll.hasHorizontalScroller = true
        chipsScroll.hasVerticalScroller = false
        chipsScroll.autohidesScrollers = true
        chipsScroll.scrollerStyle = .overlay
        chipsScroll.documentView = chipsRow
        chipsScroll.isHidden = true
        let chipsH = chipsScroll.heightAnchor.constraint(equalToConstant: 26)
        chipsH.isActive = true
        chipsScrollHeightConstraint = chipsH
        headerStack.addArrangedSubview(chipsScroll)
        let chipsScrollWidth = chipsScroll.widthAnchor.constraint(equalTo: headerStack.widthAnchor, constant: -24)
        chipsScrollWidth.isActive = true
        headerChildWidthConstraints.append(chipsScrollWidth)

        // Inline delete / destructive confirm bar (hidden unless `confirm` prop set)
        confirmBox.translatesAutoresizingMaskIntoConstraints = false
        confirmBox.wantsLayer = true
        confirmBox.layer?.backgroundColor = TspPalette.errorBg.cgColor
        confirmBox.layer?.cornerRadius = 6
        confirmBox.layer?.borderWidth = 1
        confirmBox.layer?.borderColor = TspPalette.error.withAlphaComponent(0.55).cgColor
        confirmBox.isHidden = true
        configureLabel(confirmLabel, wraps: true)
        confirmBtn.translatesAutoresizingMaskIntoConstraints = false
        confirmBtn.wantsLayer = true
        confirmBtn.layer?.cornerRadius = 4
        confirmBtn.layer?.backgroundColor = TspPalette.error.withAlphaComponent(0.25).cgColor
        confirmBtn.layer?.borderWidth = 1
        confirmBtn.layer?.borderColor = TspPalette.error.withAlphaComponent(0.6).cgColor
        confirmBtn.onFocusTerminal = { [weak self] in self?.onFocusTerminal?() }
        confirmBtn.onClick = { [weak self] _ in
            guard let self else { return }
            self.onAction?(self.confirmAction)
        }
        configureLabel(confirmBtnLabel)
        confirmBtn.addSubview(confirmBtnLabel)
        confirmBox.addSubview(confirmLabel)
        confirmBox.addSubview(confirmBtn)
        let confirmPinned = TspLabelAlignment.pinInkCentered(
            confirmBtnLabel,
            in: confirmBtn,
            leading: 8,
            trailing: 8,
            verticalPadding: 3
        )
        confirmBtnLabelCenterY = confirmPinned.centerY
        confirmBtnHeight = confirmPinned.height
        NSLayoutConstraint.activate([
            confirmLabel.leadingAnchor.constraint(equalTo: confirmBox.leadingAnchor, constant: 10),
            confirmLabel.topAnchor.constraint(equalTo: confirmBox.topAnchor, constant: 6),
            confirmLabel.bottomAnchor.constraint(equalTo: confirmBox.bottomAnchor, constant: -6),
            confirmLabel.trailingAnchor.constraint(lessThanOrEqualTo: confirmBtn.leadingAnchor, constant: -10),
            confirmBtn.trailingAnchor.constraint(equalTo: confirmBox.trailingAnchor, constant: -8),
            confirmBtn.centerYAnchor.constraint(equalTo: confirmBox.centerYAnchor),
        ])
        headerStack.addArrangedSubview(confirmBox)
        let confirmBoxWidth = confirmBox.widthAnchor.constraint(equalTo: headerStack.widthAnchor, constant: -24)
        confirmBoxWidth.isActive = true
        headerChildWidthConstraints.append(confirmBoxWidth)

        // Dividers
        for div in [topDivider, bottomDivider, vertRule, scopesRule, stripDivider, levelDivider] {
            div.translatesAutoresizingMaskIntoConstraints = false
            div.wantsLayer = true
            div.layer?.backgroundColor = TspPalette.borderMuted.cgColor
        }
        topDivider.heightAnchor.constraint(equalToConstant: 1).isActive = true
        bottomDivider.heightAnchor.constraint(equalToConstant: 1).isActive = true
        stripDivider.heightAnchor.constraint(equalToConstant: 1.5).isActive = true
        levelDivider.heightAnchor.constraint(equalToConstant: 1).isActive = true

        // MARK: Body
        bodyView.translatesAutoresizingMaskIntoConstraints = false
        bodyView.setContentHuggingPriority(.init(1), for: .vertical)
        bodyView.setContentCompressionResistancePriority(.init(1), for: .vertical)

        // Left Scopes Sidebar
        TspOptionMenuStyle.configureTableView(scopesTableView, dataSource: self, delegate: self, target: self)
        scopesTableView.action = #selector(handleScopeSingleClick)
        scopesScroll.translatesAutoresizingMaskIntoConstraints = false
        scopesScroll.drawsBackground = false
        scopesScroll.hasVerticalScroller = true
        scopesScroll.hasHorizontalScroller = false
        scopesScroll.autohidesScrollers = true
        scopesScroll.scrollerStyle = .overlay
        scopesScroll.borderType = .noBorder
        scopesScroll.contentInsets = NSEdgeInsets(top: 4, left: 0, bottom: 4, right: 0)
        scopesScroll.automaticallyAdjustsContentInsets = false
        scopesScroll.documentView = scopesTableView
        scopesScroll.wantsLayer = true
        scopesScroll.layer?.backgroundColor = NSColor(white: 1, alpha: 0.015).cgColor

        // Center Column (Optional Column Header + Main Virtualized Table + Empty State)
        centerBox.translatesAutoresizingMaskIntoConstraints = false
        centerBox.setContentHuggingPriority(.init(1), for: .vertical)
        centerBox.setContentCompressionResistancePriority(.init(1), for: .vertical)
        columnHeader.translatesAutoresizingMaskIntoConstraints = false
        columnHeader.isHidden = true

        TspOptionMenuStyle.configureTableView(tableView, dataSource: self, delegate: self, target: self)
        tableView.action = #selector(handleTableSingleClick)
        tableView.doubleAction = #selector(handleTableDoubleClick)

        tableScroll.translatesAutoresizingMaskIntoConstraints = false
        tableScroll.drawsBackground = false
        tableScroll.hasVerticalScroller = true
        tableScroll.hasHorizontalScroller = false
        tableScroll.autohidesScrollers = true
        tableScroll.scrollerStyle = .overlay
        tableScroll.borderType = .noBorder
        tableScroll.contentInsets = NSEdgeInsets(top: 4, left: 0, bottom: 4, right: 0)
        tableScroll.automaticallyAdjustsContentInsets = false
        tableScroll.documentView = tableView
        tableScroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleTableBoundsChanged(_:)),
            name: NSView.boundsDidChangeNotification,
            object: tableScroll.contentView
        )
        tableScroll.setContentHuggingPriority(.init(1), for: .vertical)
        tableScroll.setContentCompressionResistancePriority(.init(1), for: .vertical)

        configureLabel(emptyLabel, wraps: true)
        emptyLabel.isHidden = true

        centerBox.addSubview(columnHeader)
        centerBox.addSubview(tableScroll)
        centerBox.addSubview(emptyLabel)
        NSLayoutConstraint.activate([
            emptyLabel.leadingAnchor.constraint(equalTo: centerBox.leadingAnchor, constant: 16),
            emptyLabel.trailingAnchor.constraint(lessThanOrEqualTo: centerBox.trailingAnchor, constant: -16),
            emptyLabel.topAnchor.constraint(equalTo: centerBox.topAnchor, constant: 16),
        ])
        rebuildCenterLayout(showColumnHeader: false)

        // Side Preview
        previewScroll.translatesAutoresizingMaskIntoConstraints = false
        previewScroll.drawsBackground = false
        previewScroll.hasVerticalScroller = true
        previewScroll.hasHorizontalScroller = false
        previewScroll.autohidesScrollers = true
        previewScroll.scrollerStyle = .overlay
        previewScroll.borderType = .noBorder
        previewDoc.translatesAutoresizingMaskIntoConstraints = false
        previewStack.translatesAutoresizingMaskIntoConstraints = false
        previewStack.orientation = .vertical
        previewStack.alignment = .leading
        previewStack.spacing = 8
        previewStack.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        previewDoc.addSubview(previewStack)
        previewScroll.documentView = previewDoc
        let pvClip = previewScroll.contentView
        NSLayoutConstraint.activate([
            previewDoc.leadingAnchor.constraint(equalTo: pvClip.leadingAnchor),
            previewDoc.trailingAnchor.constraint(equalTo: pvClip.trailingAnchor),
            previewDoc.topAnchor.constraint(equalTo: pvClip.topAnchor),
            previewDoc.widthAnchor.constraint(equalTo: pvClip.widthAnchor),
            previewStack.leadingAnchor.constraint(equalTo: previewDoc.leadingAnchor),
            previewStack.trailingAnchor.constraint(equalTo: previewDoc.trailingAnchor),
            previewStack.topAnchor.constraint(equalTo: previewDoc.topAnchor),
            previewStack.bottomAnchor.constraint(equalTo: previewDoc.bottomAnchor),
        ])

        bodyView.addSubview(centerBox)

        // MARK: Strip Panel (`p.strip` — Role assignment, Thinking level, Text input)
        stripContainer.translatesAutoresizingMaskIntoConstraints = false
        stripContainer.wantsLayer = true
        stripContainer.layer?.backgroundColor = NSColor(white: 1, alpha: 0.035).cgColor
        stripContainer.setContentHuggingPriority(.required, for: .vertical)
        stripContainer.setContentCompressionResistancePriority(.required, for: .vertical)
        stripContainer.isHidden = true
        stripDivider.isHidden = true

        stripHeaderRow.translatesAutoresizingMaskIntoConstraints = false
        stripHeaderRow.orientation = .horizontal
        stripHeaderRow.alignment = .centerY
        stripHeaderRow.spacing = 8
        stripHeaderRow.setClippingResistancePriority(.init(1), for: .horizontal)

        configureLabel(stripPromptLabel)
        stripPromptLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        configureLabel(stripHintLabel)
        stripHintLabel.setContentHuggingPriority(.required, for: .horizontal)
        stripHintLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let stripSpacer = NSView()
        stripSpacer.translatesAutoresizingMaskIntoConstraints = false
        stripSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        stripSpacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        stripSpacer.heightAnchor.constraint(equalToConstant: 0).isActive = true

        stripHeaderRow.addArrangedSubview(stripPromptLabel)
        stripHeaderRow.addArrangedSubview(stripSpacer)
        stripHeaderRow.addArrangedSubview(stripHintLabel)

        stripInputWell.translatesAutoresizingMaskIntoConstraints = false
        stripInputWell.wantsLayer = true
        stripInputWell.layer?.backgroundColor = TspPalette.editorBg.cgColor
        stripInputWell.layer?.cornerRadius = 6
        stripInputWell.layer?.borderWidth = 1.5
        stripInputWell.layer?.borderColor = TspPalette.accent.withAlphaComponent(0.75).cgColor
        stripInputWell.isHidden = true
        configureLabel(stripInputLabel, wraps: true)
        stripInputWell.addSubview(stripInputLabel)
        NSLayoutConstraint.activate([
            stripInputLabel.leadingAnchor.constraint(equalTo: stripInputWell.leadingAnchor, constant: 10),
            stripInputLabel.trailingAnchor.constraint(equalTo: stripInputWell.trailingAnchor, constant: -10),
            stripInputLabel.topAnchor.constraint(equalTo: stripInputWell.topAnchor, constant: 7),
            stripInputLabel.bottomAnchor.constraint(equalTo: stripInputWell.bottomAnchor, constant: -7),
        ])

        stripFlowScroll.translatesAutoresizingMaskIntoConstraints = false
        stripFlowScroll.drawsBackground = false
        stripFlowScroll.borderType = .noBorder
        stripFlowScroll.hasVerticalScroller = true
        stripFlowScroll.hasHorizontalScroller = false
        stripFlowScroll.autohidesScrollers = true
        stripFlowScroll.scrollerStyle = .overlay
        stripFlowDoc.translatesAutoresizingMaskIntoConstraints = false
        stripFlow.translatesAutoresizingMaskIntoConstraints = false
        stripFlowDoc.addSubview(stripFlow)
        stripFlowScroll.documentView = stripFlowDoc
        let sfClip = stripFlowScroll.contentView
        let sfHeight = stripFlowScroll.heightAnchor.constraint(equalToConstant: 32)
        sfHeight.priority = .init(999)
        stripFlowHeightConstraint = sfHeight
        NSLayoutConstraint.activate([
            sfHeight,
            stripFlowDoc.leadingAnchor.constraint(equalTo: sfClip.leadingAnchor),
            stripFlowDoc.trailingAnchor.constraint(equalTo: sfClip.trailingAnchor),
            stripFlowDoc.topAnchor.constraint(equalTo: sfClip.topAnchor),
            stripFlowDoc.widthAnchor.constraint(equalTo: sfClip.widthAnchor),
            stripFlow.leadingAnchor.constraint(equalTo: stripFlowDoc.leadingAnchor),
            stripFlow.trailingAnchor.constraint(equalTo: stripFlowDoc.trailingAnchor),
            stripFlow.topAnchor.constraint(equalTo: stripFlowDoc.topAnchor),
            stripFlow.bottomAnchor.constraint(equalTo: stripFlowDoc.bottomAnchor),
        ])

        stripContainer.addSubview(stripHeaderRow)
        stripContainer.addSubview(stripFlowScroll)
        stripContainer.addSubview(stripInputWell)
        rebuildStripLayout(isInputMode: false)

        // MARK: Thinking Level Bar (`p.level` in `Alt+P`)
        levelContainer.translatesAutoresizingMaskIntoConstraints = false
        levelContainer.setContentHuggingPriority(.required, for: .vertical)
        levelContainer.setContentCompressionResistancePriority(.required, for: .vertical)
        levelContainer.isHidden = true
        levelDivider.isHidden = true

        levelBar.translatesAutoresizingMaskIntoConstraints = false
        levelBar.orientation = .horizontal
        levelBar.alignment = .centerY
        levelBar.spacing = 8
        levelBar.setClippingResistancePriority(.init(1), for: .horizontal)
        levelBar.setContentHuggingPriority(.required, for: .vertical)
        levelBar.setContentCompressionResistancePriority(.required, for: .vertical)

        levelIconView.translatesAutoresizingMaskIntoConstraints = false
        levelIconView.imageScaling = .scaleProportionallyDown
        levelIconView.widthAnchor.constraint(equalToConstant: 14).isActive = true
        levelIconView.heightAnchor.constraint(equalToConstant: 14).isActive = true

        configureLabel(levelTitleLabel)
        levelTitleLabel.setContentHuggingPriority(.required, for: .horizontal)
        levelTitleLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)

        levelStepsRow.translatesAutoresizingMaskIntoConstraints = false
        levelStepsRow.orientation = .horizontal
        levelStepsRow.alignment = .centerY
        levelStepsRow.spacing = 4
        levelStepsRow.setContentHuggingPriority(.required, for: .horizontal)
        levelStepsRow.setContentHuggingPriority(.required, for: .vertical)
        levelStepsRow.setContentCompressionResistancePriority(.required, for: .vertical)

        let levelSpacer = NSView()
        levelSpacer.translatesAutoresizingMaskIntoConstraints = false
        levelSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        levelSpacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        levelSpacer.heightAnchor.constraint(equalToConstant: 0).isActive = true

        configureLabel(levelKeysLabel)
        levelKeysLabel.setContentHuggingPriority(.required, for: .horizontal)

        levelBar.addArrangedSubview(levelIconView)
        levelBar.addArrangedSubview(levelTitleLabel)
        levelBar.addArrangedSubview(levelStepsRow)
        levelBar.addArrangedSubview(levelSpacer)
        levelBar.addArrangedSubview(levelKeysLabel)

        levelContainer.addSubview(levelBar)
        NSLayoutConstraint.activate([
            levelBar.leadingAnchor.constraint(equalTo: levelContainer.leadingAnchor, constant: 12),
            levelBar.trailingAnchor.constraint(equalTo: levelContainer.trailingAnchor, constant: -12),
            levelBar.topAnchor.constraint(equalTo: levelContainer.topAnchor, constant: 8),
            levelBar.bottomAnchor.constraint(equalTo: levelContainer.bottomAnchor, constant: -8),
        ])

        // MARK: Wrapping Footer Action Bar
        footerContainer.translatesAutoresizingMaskIntoConstraints = false
        footerContainer.setContentHuggingPriority(.required, for: .vertical)
        footerContainer.setContentCompressionResistancePriority(.required, for: .vertical)

        addSubview(headerStack)
        addSubview(topDivider)
        addSubview(bodyView)
        addSubview(stripDivider)
        addSubview(stripContainer)
        addSubview(levelDivider)
        addSubview(levelContainer)
        addSubview(bottomDivider)
        addSubview(footerContainer)
        rebuildBodyLayout(showScopes: false, showSidePreview: false)
        rebuildRootLayout(showStrip: false, showLevel: false, showFooter: false)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea { removeTrackingArea(hoverTrackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        guard !tableScroll.isHidden else {
            setHoveredRow(nil)
            return
        }
        let pt = tableView.convert(event.locationInWindow, from: nil)
        let row = tableView.row(at: pt)
        if entries.indices.contains(row), case .item = entries[row] {
            setHoveredRow(row)
        } else {
            setHoveredRow(nil)
        }
    }

    override func mouseExited(with event: NSEvent) {
        setHoveredRow(nil)
    }

    private func setHoveredRow(_ newRow: Int?) {
        guard newRow != hoveredRow else { return }
        if let oldRow = hoveredRow,
           let oldCell = tableView.view(atColumn: 0, row: oldRow, makeIfNecessary: false) as? TspPickerRowCell {
            oldCell.setHovered(false)
        }
        hoveredRow = newRow
        if let newRow,
           let newCell = tableView.view(atColumn: 0, row: newRow, makeIfNecessary: false) as? TspPickerRowCell {
            newCell.setHovered(true)
        }
    }

    override func layout() {
        let questionWidth = max(1, bounds.width - 32)
        if !questionLabel.isHidden, abs(questionLabel.preferredMaxLayoutWidth - questionWidth) > 0.5 {
            questionLabel.preferredMaxLayoutWidth = questionWidth
        }

        // Responsive collapse of scopes rail / side preview on very narrow panes so nothing overflows.
        let effScopes = wantsScopesSidebar && (bounds.width <= 1 || bounds.width >= 580)
        let effPreview = wantsSidePreview && (bounds.width <= 1 || bounds.width >= (effScopes ? 720 : 540))
        if effScopes != showingScopesSidebar || effPreview != showingSidePreview {
            rebuildBodyLayout(showScopes: effScopes, showSidePreview: effPreview)
        }

        if showingStrip {
            let stripAvailW = max(1, bounds.width - 32)
            if stripIsInputMode {
                let inputW = max(1, stripAvailW - 20)
                if abs(stripInputLabel.preferredMaxLayoutWidth - inputW) > 0.5 {
                    stripInputLabel.preferredMaxLayoutWidth = inputW
                }
            } else if let hc = stripFlowHeightConstraint {
                let needed = ceil(stripFlow.height(forWidth: stripAvailW)) + 2
                let clamped = min(132, max(28, needed))
                if abs(hc.constant - clamped) > 0.5 {
                    hc.constant = clamped
                }
                stripHintLabel.isHidden = stripAvailW < 420
            }
        }

        super.layout()

        let targetColW = max(1, tableScroll.contentView.bounds.width)
        if let col = tableView.tableColumns.first, abs(col.width - targetColW) > 0.5 {
            col.width = targetColW
        }
        if showingScopesSidebar {
            let scopeColW = max(1, scopesScroll.contentView.bounds.width)
            if let col = scopesTableView.tableColumns.first, abs(col.width - scopeColW) > 0.5 {
                col.width = scopeColW
            }
        }
    }

    private func rebuildCenterLayout(showColumnHeader: Bool) {
        NSLayoutConstraint.deactivate(centerConstraints)
        centerConstraints.removeAll()
        showingColumnHeader = showColumnHeader
        columnHeader.isHidden = !showColumnHeader
        if showColumnHeader {
            centerConstraints = [
                columnHeader.leadingAnchor.constraint(equalTo: centerBox.leadingAnchor),
                columnHeader.trailingAnchor.constraint(equalTo: centerBox.trailingAnchor),
                columnHeader.topAnchor.constraint(equalTo: centerBox.topAnchor),
                columnHeader.heightAnchor.constraint(equalToConstant: 24),
                tableScroll.leadingAnchor.constraint(equalTo: centerBox.leadingAnchor),
                tableScroll.trailingAnchor.constraint(equalTo: centerBox.trailingAnchor),
                tableScroll.topAnchor.constraint(equalTo: columnHeader.bottomAnchor),
                tableScroll.bottomAnchor.constraint(equalTo: centerBox.bottomAnchor),
            ]
        } else {
            centerConstraints = [
                tableScroll.leadingAnchor.constraint(equalTo: centerBox.leadingAnchor),
                tableScroll.trailingAnchor.constraint(equalTo: centerBox.trailingAnchor),
                tableScroll.topAnchor.constraint(equalTo: centerBox.topAnchor),
                tableScroll.bottomAnchor.constraint(equalTo: centerBox.bottomAnchor),
            ]
        }
        NSLayoutConstraint.activate(centerConstraints)
    }

    private func rebuildStripLayout(isInputMode: Bool) {
        NSLayoutConstraint.deactivate(stripConstraints)
        stripConstraints.removeAll()
        stripIsInputMode = isInputMode
        stripHeaderRow.isHidden = isInputMode
        stripFlowScroll.isHidden = isInputMode
        stripInputWell.isHidden = !isInputMode
        if isInputMode {
            stripConstraints = [
                stripInputWell.leadingAnchor.constraint(equalTo: stripContainer.leadingAnchor, constant: 12),
                stripInputWell.trailingAnchor.constraint(equalTo: stripContainer.trailingAnchor, constant: -12),
                stripInputWell.topAnchor.constraint(equalTo: stripContainer.topAnchor, constant: 8),
                stripInputWell.bottomAnchor.constraint(equalTo: stripContainer.bottomAnchor, constant: -8),
            ]
        } else {
            stripConstraints = [
                stripHeaderRow.leadingAnchor.constraint(equalTo: stripContainer.leadingAnchor, constant: 12),
                stripHeaderRow.trailingAnchor.constraint(equalTo: stripContainer.trailingAnchor, constant: -12),
                stripHeaderRow.topAnchor.constraint(equalTo: stripContainer.topAnchor, constant: 8),
                stripFlowScroll.leadingAnchor.constraint(equalTo: stripContainer.leadingAnchor, constant: 12),
                stripFlowScroll.trailingAnchor.constraint(equalTo: stripContainer.trailingAnchor, constant: -12),
                stripFlowScroll.topAnchor.constraint(equalTo: stripHeaderRow.bottomAnchor, constant: 8),
                stripFlowScroll.bottomAnchor.constraint(equalTo: stripContainer.bottomAnchor, constant: -8),
            ]
        }
        NSLayoutConstraint.activate(stripConstraints)
    }

    private func rebuildBodyLayout(showScopes: Bool, showSidePreview: Bool) {
        NSLayoutConstraint.deactivate(bodyConstraints)
        bodyConstraints.removeAll()
        showingScopesSidebar = showScopes
        showingSidePreview = showSidePreview

        if showScopes {
            if scopesScroll.superview == nil { bodyView.addSubview(scopesScroll) }
            if scopesRule.superview == nil { bodyView.addSubview(scopesRule) }
            let scopesW = scopesScroll.widthAnchor.constraint(equalToConstant: 174)
            scopesW.priority = .init(999)
            bodyConstraints.append(contentsOf: [
                scopesScroll.leadingAnchor.constraint(equalTo: bodyView.leadingAnchor),
                scopesScroll.topAnchor.constraint(equalTo: bodyView.topAnchor),
                scopesScroll.bottomAnchor.constraint(equalTo: bodyView.bottomAnchor),
                scopesW,
                scopesRule.leadingAnchor.constraint(equalTo: scopesScroll.trailingAnchor),
                scopesRule.widthAnchor.constraint(equalToConstant: 1),
                scopesRule.topAnchor.constraint(equalTo: bodyView.topAnchor),
                scopesRule.bottomAnchor.constraint(equalTo: bodyView.bottomAnchor),
                centerBox.leadingAnchor.constraint(equalTo: scopesRule.trailingAnchor),
            ])
        } else {
            scopesScroll.removeFromSuperview()
            scopesRule.removeFromSuperview()
            bodyConstraints.append(centerBox.leadingAnchor.constraint(equalTo: bodyView.leadingAnchor))
        }

        bodyConstraints.append(contentsOf: [
            centerBox.topAnchor.constraint(equalTo: bodyView.topAnchor),
            centerBox.bottomAnchor.constraint(equalTo: bodyView.bottomAnchor),
        ])

        if showSidePreview {
            if vertRule.superview == nil { bodyView.addSubview(vertRule) }
            if previewScroll.superview == nil { bodyView.addSubview(previewScroll) }
            let multiplier: CGFloat = showScopes ? 0.30 : 0.36
            let pvWidth = previewScroll.widthAnchor.constraint(equalTo: bodyView.widthAnchor, multiplier: multiplier)
            pvWidth.priority = .defaultHigh
            let maxW: CGFloat = showScopes ? 345 : 370
            bodyConstraints.append(contentsOf: [
                centerBox.trailingAnchor.constraint(equalTo: vertRule.leadingAnchor),
                vertRule.widthAnchor.constraint(equalToConstant: 1),
                vertRule.topAnchor.constraint(equalTo: bodyView.topAnchor),
                vertRule.bottomAnchor.constraint(equalTo: bodyView.bottomAnchor),
                vertRule.trailingAnchor.constraint(equalTo: previewScroll.leadingAnchor),
                previewScroll.trailingAnchor.constraint(equalTo: bodyView.trailingAnchor),
                previewScroll.topAnchor.constraint(equalTo: bodyView.topAnchor),
                previewScroll.bottomAnchor.constraint(equalTo: bodyView.bottomAnchor),
                pvWidth,
                previewScroll.widthAnchor.constraint(lessThanOrEqualToConstant: maxW),
            ])
        } else {
            vertRule.removeFromSuperview()
            previewScroll.removeFromSuperview()
            bodyConstraints.append(centerBox.trailingAnchor.constraint(equalTo: bodyView.trailingAnchor))
        }
        NSLayoutConstraint.activate(bodyConstraints)
    }

    private func rebuildRootLayout(showStrip: Bool, showLevel: Bool, showFooter: Bool) {
        NSLayoutConstraint.deactivate(rootConstraints)
        rootConstraints.removeAll()
        showingStrip = showStrip
        showingLevel = showLevel
        showingFooter = showFooter
        stripDivider.isHidden = !showStrip
        stripContainer.isHidden = !showStrip
        levelDivider.isHidden = !showLevel
        levelContainer.isHidden = !showLevel
        bottomDivider.isHidden = !showFooter
        footerContainer.isHidden = !showFooter

        var cs: [NSLayoutConstraint] = [
            headerStack.leadingAnchor.constraint(equalTo: leadingAnchor),
            headerStack.trailingAnchor.constraint(equalTo: trailingAnchor),
            headerStack.topAnchor.constraint(equalTo: topAnchor),
            topDivider.leadingAnchor.constraint(equalTo: leadingAnchor),
            topDivider.trailingAnchor.constraint(equalTo: trailingAnchor),
            topDivider.topAnchor.constraint(equalTo: headerStack.bottomAnchor),
            bodyView.leadingAnchor.constraint(equalTo: leadingAnchor),
            bodyView.trailingAnchor.constraint(equalTo: trailingAnchor),
            bodyView.topAnchor.constraint(equalTo: topDivider.bottomAnchor),
        ]

        // Chain bottom chrome from bottomAnchor upward to bodyView.bottomAnchor.
        var lowerTopAnchor: NSLayoutYAxisAnchor = bottomAnchor

        if showFooter {
            cs.append(contentsOf: [
                footerContainer.leadingAnchor.constraint(equalTo: leadingAnchor),
                footerContainer.trailingAnchor.constraint(equalTo: trailingAnchor),
                footerContainer.bottomAnchor.constraint(equalTo: lowerTopAnchor),
                bottomDivider.leadingAnchor.constraint(equalTo: leadingAnchor),
                bottomDivider.trailingAnchor.constraint(equalTo: trailingAnchor),
                bottomDivider.bottomAnchor.constraint(equalTo: footerContainer.topAnchor),
            ])
            lowerTopAnchor = bottomDivider.topAnchor
        }

        if showLevel {
            cs.append(contentsOf: [
                levelContainer.leadingAnchor.constraint(equalTo: leadingAnchor),
                levelContainer.trailingAnchor.constraint(equalTo: trailingAnchor),
                levelContainer.bottomAnchor.constraint(equalTo: lowerTopAnchor),
                levelDivider.leadingAnchor.constraint(equalTo: leadingAnchor),
                levelDivider.trailingAnchor.constraint(equalTo: trailingAnchor),
                levelDivider.bottomAnchor.constraint(equalTo: levelContainer.topAnchor),
            ])
            lowerTopAnchor = levelDivider.topAnchor
        }

        if showStrip {
            cs.append(contentsOf: [
                stripContainer.leadingAnchor.constraint(equalTo: leadingAnchor),
                stripContainer.trailingAnchor.constraint(equalTo: trailingAnchor),
                stripContainer.bottomAnchor.constraint(equalTo: lowerTopAnchor),
                stripDivider.leadingAnchor.constraint(equalTo: leadingAnchor),
                stripDivider.trailingAnchor.constraint(equalTo: trailingAnchor),
                stripDivider.bottomAnchor.constraint(equalTo: stripContainer.topAnchor),
            ])
            lowerTopAnchor = stripDivider.topAnchor
        }

        cs.append(bodyView.bottomAnchor.constraint(equalTo: lowerTopAnchor))
        rootConstraints = cs
        NSLayoutConstraint.activate(rootConstraints)
    }

    func update(
        node: TspNode,
        doc: TspDocument,
        surface: TspSurface,
        sans: Bool,
        closeAction: String,
        buildPreviewChild: (TspNode) -> NSView
    ) {
        self.sans = sans
        self.closeAction = closeAction
        sizeBump = TspPalette.sizeBump
        let sizeProp = node.props["size"]?.stringValue
        let newIsScreen = !surface.drawsInline || sizeProp == "screen"
        let newIsCaret = node.props["anchor"]?["caret"] != nil
        let newIsSnug = newIsCaret || (node.props["density"]?.stringValue == "snug")
        let snugChanged = (newIsSnug != isSnug)
        isScreen = newIsScreen
        isCaretAnchored = newIsCaret
        isSnug = newIsSnug
        isLargeSize = (sizeProp == "lg")

        let newFocusZone = node.props["focus"]?.stringValue
        let focusChanged = (newFocusZone != lastFocusZone)
        focusZone = newFocusZone
        lastFocusZone = newFocusZone

        layer?.backgroundColor = (newIsScreen ? TspPalette.canvasBg : TspPalette.overlayBg).cgColor
        if newIsScreen {
            layer?.cornerRadius = 0
            layer?.borderWidth = 0
        } else {
            layer?.cornerRadius = 10
            layer?.borderWidth = 1
            layer?.borderColor = TspPalette.borderAccent.cgColor
        }

        // 1. Header text, icon, styled subtitle, and `head: true` action pills
        let title = node.props["title"]?.stringValue ?? ""
        titleLabel.isHidden = title.isEmpty
        if !title.isEmpty && (titleLabel.stringValue != title || lastSans != sans) {
            titleLabel.font = TspPalette.bodyFont(sans: sans, size: 15, weight: .medium)
            titleLabel.textColor = TspPalette.fg
            titleLabel.stringValue = title
        }

        if let iconName = node.props["icon"]?.stringValue,
           !title.isEmpty,
           let sym = TspPalette.symbolName(forIcon: iconName),
           let img = NSImage(systemSymbolName: sym, accessibilityDescription: iconName) {
            let cfg = NSImage.SymbolConfiguration(pointSize: 13.5, weight: .medium)
            titleIconView.image = img.withSymbolConfiguration(cfg) ?? img
            titleIconView.contentTintColor = TspPalette.accent
            titleIconView.isHidden = false
        } else {
            titleIconView.isHidden = true
        }

        let subtitleProp = node.props["subtitle"]
        let subtitlePlain = subtitleProp?.textValue ?? ""
        subtitleLabel.isHidden = subtitlePlain.isEmpty
        if !subtitlePlain.isEmpty {
            if let spans = subtitleProp?.arrayValue, !spans.isEmpty {
                let attr = TspTextFormatter.attributedString(forSpans: spans, sans: sans, baseSize: 13, baseColor: TspPalette.muted)
                if subtitleLabel.attributedStringValue != attr {
                    subtitleLabel.attributedStringValue = attr
                }
            } else if subtitleLabel.stringValue != subtitlePlain || lastSans != sans {
                subtitleLabel.font = TspPalette.bodyFont(sans: sans, size: 13)
                subtitleLabel.textColor = TspPalette.dim
                subtitleLabel.stringValue = subtitlePlain
            }
        }

        let actionDefs = node.props["actions"]?.arrayValue ?? []
        let headActions = actionDefs.filter { $0["head"]?.boolValue == true }
        let footerActions = actionDefs.filter { $0["head"]?.boolValue != true }
        let headSig = "\(headActions)|\(sans)"
        if headSig != lastHeadActionsSignature {
            lastHeadActionsSignature = headSig
            headActionsRow.arrangedSubviews.forEach {
                headActionsRow.removeArrangedSubview($0)
                $0.removeFromSuperview()
            }
            headActionsRow.isHidden = headActions.isEmpty
            for act in headActions {
                if let p = makeActionPill(act, sans: sans) {
                    headActionsRow.addArrangedSubview(p)
                }
            }
        }

        titleRow.isHidden = newIsCaret && title.isEmpty && subtitlePlain.isEmpty && headActions.isEmpty

        let previewProp = node.props["preview"]?.stringValue
        // Only show the side preview pane for full `preview: "side"` pickers;
        // omit the compact `preview: "aside"` Frontier chart so the model list gets full width.
        let hasPreviewProp = (previewProp == "side")

        // No `query` (as opposed to an empty one): nothing to search, the head is the question.
        isQuestion = !newIsCaret && !newIsScreen && node.props["query"] == nil
            && (sizeProp ?? "md") == "md"
            && !hasPreviewProp
            && !(title.isEmpty && subtitlePlain.isEmpty)
        questionLabel.isHidden = !isQuestion
        if isQuestion {
            titleRow.isHidden = true
            let text = NSMutableAttributedString(string: title, attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 15, weight: .medium),
                .foregroundColor: TspPalette.fg,
            ])
            if !subtitlePlain.isEmpty {
                let para = NSMutableParagraphStyle()
                para.paragraphSpacingBefore = 4
                para.lineSpacing = 2
                text.append(NSAttributedString(string: (title.isEmpty ? "" : "\n") + subtitlePlain, attributes: [
                    .font: TspPalette.bodyFont(sans: sans, size: 13),
                    .foregroundColor: TspPalette.muted,
                    .paragraphStyle: para,
                ]))
            }
            if questionLabel.attributedStringValue != text {
                questionLabel.attributedStringValue = text
            }
        }

        let itemsProp = node.props["items"]
        let itemsArray = itemsProp?.arrayValue ?? []
        let windowObj = node.props["window"]?.objectValue
        let layoutProp = node.props["layout"]?.stringValue
        let flowProp = node.props["flow"]?.stringValue
        let activeWindow: (at: Int, size: Int)? = {
            guard layoutProp != "tiles", flowProp != "up",
                  let w = windowObj,
                  let at = w["at"]?.intValue,
                  let size = w["size"]?.intValue,
                  at >= 0, size >= 0 else { return nil }
            return (at: at, size: size)
        }()
        let totalCount = node.props["total"]?.intValue ?? activeWindow?.size ?? itemsArray.count
        let noun = node.props["noun"]?.stringValue ?? "items"
        let countText = totalCount == 1 && noun.hasSuffix("s") ? "1 \(noun.dropLast())" : "\(totalCount) \(noun)"
        if countLabel.stringValue != countText || lastSans != sans {
            countLabel.font = TspPalette.bodyFont(sans: sans, size: 12.5)
            countLabel.textColor = TspPalette.dim
            countLabel.stringValue = countText
        }

        // Search box with live cursor caret
        let searchMode = node.props["search"]?.stringValue
        let hideSearchBox = (searchMode == "none") || (newIsCaret && searchMode == "bar") || isQuestion
        searchBox.isHidden = hideSearchBox
        if !hideSearchBox {
            let query = node.props["query"]?.stringValue ?? ""
            let placeholder = node.props["placeholder"]?.stringValue ?? "Search…"
            let cursorIdx = node.props["cursor"]?.intValue ?? query.count
            let isSearching = !query.isEmpty
            searchBox.layer?.borderColor = (isSearching ? TspPalette.accent.withAlphaComponent(0.65) : TspPalette.border).cgColor
            searchIconView.contentTintColor = isSearching ? TspPalette.accent : TspPalette.dim

            let font = TspPalette.bodyFont(sans: sans, size: 13.5)
            let attr = NSMutableAttributedString()
            if query.isEmpty {
                attr.append(NSAttributedString(string: placeholder, attributes: [
                    .font: font,
                    .foregroundColor: TspPalette.dim,
                ]))
            } else {
                let chars = Array(query)
                let clamped = max(0, min(chars.count, cursorIdx))
                let head = String(chars[..<clamped])
                let tail = String(chars[clamped...])
                if !head.isEmpty {
                    attr.append(NSAttributedString(string: head, attributes: [
                        .font: font,
                        .foregroundColor: TspPalette.fg,
                    ]))
                }
                if newFocusZone != "strip" && newFocusZone != "scopes" {
                    attr.append(NSAttributedString(string: "▏", attributes: [
                        .font: font,
                        .foregroundColor: TspPalette.link,
                    ]))
                }
                if !tail.isEmpty {
                    attr.append(NSAttributedString(string: tail, attributes: [
                        .font: font,
                        .foregroundColor: TspPalette.fg,
                    ]))
                }
            }
            if searchLabel.attributedStringValue != attr {
                searchLabel.attributedStringValue = attr
            }
        }

        // 2. Scopes sidebar vs Tabs/Scope horizontal chips
        let tabItems = node.props["tabs"]?.arrayValue ?? []
        let scopeItems = node.props["scopes"]?.arrayValue ?? []
        var newProviderLabels: [String: String] = [:]
        for scope in scopeItems {
            guard let label = scope["label"]?.stringValue, !label.isEmpty else { continue }
            if let seed = scope["mark"]?["seed"]?.stringValue, !seed.isEmpty {
                newProviderLabels[seed] = label
            }
            if let idStr = scope["id"]?.stringValue, idStr.hasPrefix("provider:") {
                let key = String(idStr.dropFirst("provider:".count))
                if !key.isEmpty {
                    newProviderLabels[key] = label
                }
            }
        }
        let providerLabelsChanged = (newProviderLabels != providerLabelsBySeed)
        providerLabelsBySeed = newProviderLabels
        let newScopeId = node.props["scope"]?.stringValue
        let hasGroupedScopes = scopeItems.contains { $0["group"] != nil }
        wantsScopesSidebar = !scopeItems.isEmpty
            && (!tabItems.isEmpty || hasGroupedScopes)
            && !newIsCaret
            && !isQuestion

        // Rebuild scopes sidebar data when scopes or active scope or focus changes
        let oldScopeId = activeScopeId
        activeScopeId = newScopeId
        if wantsScopesSidebar {
            let scopesDataChanged = (node.props["scopes"] != lastScopesProp) || (lastSans != sans)
            if scopesDataChanged {
                lastScopesProp = node.props["scopes"]
                rebuildScopeEntries(scopeItems)
                scopesTableView.reloadData()
                if let newScopeId, let row = scopeRowById[newScopeId] {
                    scopesTableView.scrollRowToVisible(row <= 2 ? 0 : row)
                }
            } else if oldScopeId != newScopeId || focusChanged {
                let scopesFocused = (newFocusZone == "scopes")
                if let oldScopeId, let oldRow = scopeRowById[oldScopeId],
                   let oldCell = scopesTableView.view(atColumn: 0, row: oldRow, makeIfNecessary: false) as? TspPickerScopeCell {
                    oldCell.setActive(oldScopeId == newScopeId, focused: scopesFocused)
                }
                if let newScopeId, let newRow = scopeRowById[newScopeId] {
                    if let newCell = scopesTableView.view(atColumn: 0, row: newRow, makeIfNecessary: false) as? TspPickerScopeCell {
                        newCell.setActive(true, focused: scopesFocused)
                    }
                    if oldScopeId != newScopeId {
                        scopesTableView.scrollRowToVisible(newRow <= 2 ? 0 : newRow)
                    }
                }
            }
            scopesRule.layer?.backgroundColor = (newFocusZone == "scopes"
                ? TspPalette.link.withAlphaComponent(0.55)
                : TspPalette.borderMuted).cgColor
        } else {
            lastScopesProp = nil
            scopeEntries = []
            scopeRowById = [:]
        }

        // Horizontal chips bar: shows `tabs` when present, else `scopes` when sidebar is not used (e.g. Alt+P, @ mentions).
        let showChipsTabs = !tabItems.isEmpty
        let showChipsScopes = !showChipsTabs && !wantsScopesSidebar && !scopeItems.isEmpty
        let chipsSig = "\(showChipsTabs ? tabItems : (showChipsScopes ? scopeItems : []))|\(String(describing: node.props["tab"]))|\(String(describing: node.props["scope"]))|\(sans)|\(sizeBump)"
        if chipsSig != lastChipsSignature {
            lastChipsSignature = chipsSig
            chipsRow.arrangedSubviews.forEach {
                chipsRow.removeArrangedSubview($0)
                $0.removeFromSuperview()
            }
            if !showChipsTabs && !showChipsScopes {
                chipsScroll.isHidden = true
            } else {
                chipsScroll.isHidden = false
                let source = showChipsTabs ? tabItems : scopeItems
                let activeVal = showChipsTabs ? node.props["tab"]?.stringValue : newScopeId
                let actKey = showChipsTabs ? "tab" : "scope"

                // In compact provider rails (like Alt+P), `scope == "all"` isn't listed in `scopes`:
                // add a leading "All" pill so mouse users can always clear a provider filter.
                if showChipsScopes, !source.contains(where: { $0["id"]?.stringValue == "all" }) {
                    let isAllActive = (activeVal == nil || activeVal == "all")
                    chipsRow.addArrangedSubview(makeChipPill(
                        label: "All",
                        count: nil,
                        markSeed: nil,
                        markText: nil,
                        isActive: isAllActive,
                        sans: sans,
                        action: "scope=all"
                    ))
                }

                for item in source {
                    guard let idStr = item["id"]?.stringValue else { continue }
                    let label = item["label"]?.stringValue ?? idStr
                    let count = item["count"]?.intValue
                    let isActive = (activeVal == idStr)
                    let markObj = item["mark"]?.objectValue
                    chipsRow.addArrangedSubview(makeChipPill(
                        label: label,
                        count: count,
                        markSeed: markObj?["seed"]?.stringValue,
                        markText: markObj?["text"]?.stringValue,
                        isActive: isActive,
                        sans: sans,
                        action: "\(actKey)=\(idStr)"
                    ))
                }
                chipsRow.layoutSubtreeIfNeeded()
                let fit = chipsRow.fittingSize
                let chipH = max(26, ceil(fit.height))
                chipsScrollHeightConstraint?.constant = chipH
                chipsRow.frame = NSRect(x: 0, y: 0, width: max(1, fit.width), height: chipH)
            }
        }

        // 3. Inline confirm banner (e.g. Delete session confirmation in `omp -r`)
        let confirmObj = node.props["confirm"]?.objectValue
        let confirmSig = "\(String(describing: confirmObj))|\(sans)"
        if confirmSig != lastConfirmSignature {
            lastConfirmSignature = confirmSig
            if let confirmObj, let cText = confirmObj["text"]?.stringValue, !cText.isEmpty {
                confirmBox.isHidden = false
                confirmLabel.font = TspPalette.bodyFont(sans: sans, size: 12.5)
                confirmLabel.textColor = TspPalette.fg
                confirmLabel.stringValue = cText
                confirmAction = confirmObj["act"]?.stringValue ?? "confirm"
                confirmBtnLabel.font = TspPalette.bodyFont(sans: sans, size: 12)
                confirmBtnLabel.textColor = TspPalette.fg
                confirmBtnLabel.stringValue = confirmObj["label"]?.stringValue ?? "Confirm"
                if let cy = confirmBtnLabelCenterY, let h = confirmBtnHeight {
                    TspLabelAlignment.updateInkCenteredConstraints(for: confirmBtnLabel, centerY: cy, height: h, verticalPadding: 3)
                }
            } else {
                confirmBox.isHidden = true
            }
        }

        let anyHeaderVisible = !titleRow.isHidden || !questionLabel.isHidden || !searchBox.isHidden
            || !chipsScroll.isHidden || !confirmBox.isHidden
        topDivider.isHidden = !anyHeaderVisible
        headerStack.edgeInsets = !anyHeaderVisible
            ? NSEdgeInsets()
            : (newIsCaret ? NSEdgeInsets(top: 6, left: 8, bottom: 5, right: 8) : NSEdgeInsets(top: 10, left: 12, bottom: 8, right: 12))
        let headerHInset = -(headerStack.edgeInsets.left + headerStack.edgeInsets.right)
        for constraint in headerChildWidthConstraints where constraint.constant != headerHInset {
            constraint.constant = headerHInset
        }
        let newRowInsetX: CGFloat = !newIsCaret
            ? 8
            : (anyHeaderVisible ? 6 : 4)
        let rowInsetChanged = (newRowInsetX != rowInsetX)
        rowInsetX = newRowInsetX

        // 4. Interactive Strip Panel (`p.strip` — Role assignment, Thinking level, Text input)
        let stripObj = node.props["strip"]?.objectValue
        let showStrip = (stripObj != nil)
        if let stripObj {
            let stripItems = stripObj["items"]?.arrayValue ?? []
            let stripLabelVal = stripObj["label"]
            let stripSelected = stripObj["selected"]?.stringValue
            let isInput = stripItems.isEmpty
            let stripFocused = (newFocusZone == "strip")
            stripDivider.layer?.backgroundColor = (stripFocused ? TspPalette.link : TspPalette.borderMuted).cgColor

            if isInput != stripIsInputMode {
                rebuildStripLayout(isInputMode: isInput)
            }

            let itemsSig = "\(String(describing: stripLabelVal))|\(stripItems)|\(sans)"
            if itemsSig != lastStripItemsSignature {
                lastStripItemsSignature = itemsSig
                lastStripSelected = stripSelected

                let promptAttr = Self.attributedStripLabel(stripLabelVal, sans: sans, size: isInput ? 13 : 13)
                if isInput {
                    stripInputLabel.attributedStringValue = promptAttr
                    stripFlow.clear()
                    stripChipViews.removeAll()
                } else {
                    stripPromptLabel.attributedStringValue = promptAttr
                    stripHintLabel.font = TspPalette.bodyFont(sans: sans, size: 11)
                    stripHintLabel.textColor = TspPalette.dim
                    stripHintLabel.stringValue = "← → choose · enter apply · esc cancel"

                    stripFlow.clear()
                    stripChipViews.removeAll(keepingCapacity: true)
                    for item in stripItems {
                        guard let itemId = item["id"]?.stringValue,
                              let label = item["label"]?.stringValue else { continue }
                        let isOn = item["on"]?.boolValue == true
                        let dotTone = item["dot"]?.stringValue
                        let isSel = (stripSelected == itemId)
                        let chip = TspStripChipView(
                            label: label,
                            dotTone: dotTone,
                            isOn: isOn,
                            isSelected: isSel,
                            sans: sans
                        )
                        chip.box.onFocusTerminal = { [weak self] in self?.onFocusTerminal?() }
                        chip.box.onClick = { [weak self] _ in
                            self?.onAction?("strip=\(itemId)")
                        }
                        stripFlow.addItem(chip.box)
                        stripChipViews[itemId] = chip
                    }
                    needsLayout = true
                }
            } else if stripSelected != lastStripSelected {
                // O(1) Left/Right arrow fast path in strip!
                if let oldSel = lastStripSelected, let oldChip = stripChipViews[oldSel] {
                    oldChip.setSelected(false)
                }
                if let newSel = stripSelected, let newChip = stripChipViews[newSel] {
                    newChip.setSelected(true)
                    stripFlow.scrollToVisible(newChip.box.frame)
                }
                lastStripSelected = stripSelected
            }
        } else {
            lastStripItemsSignature = ""
            lastStripSelected = nil
            stripChipViews.removeAll()
        }

        // 5. Thinking Level Bar (`p.level` in `Alt+P`)
        let levelObj = node.props["level"]?.objectValue
        let showLevel = (levelObj != nil) && !showStrip
        if showLevel, let levelObj {
            let levelSig = "\(levelObj)|\(sans)"
            if levelSig != lastLevelSignature {
                lastLevelSignature = levelSig
                let iconName = levelObj["icon"]?.stringValue ?? "brain"
                if let sym = TspPalette.symbolName(forIcon: iconName),
                   let img = NSImage(systemSymbolName: sym, accessibilityDescription: iconName) {
                    let cfg = NSImage.SymbolConfiguration(pointSize: 12.5, weight: .regular)
                    levelIconView.image = img.withSymbolConfiguration(cfg) ?? img
                    levelIconView.contentTintColor = TspPalette.muted
                    levelIconView.isHidden = false
                } else {
                    levelIconView.isHidden = true
                }
                let lblText = levelObj["label"]?.stringValue ?? "Thinking"
                levelTitleLabel.font = TspPalette.bodyFont(sans: sans, size: 12, weight: .medium)
                levelTitleLabel.textColor = TspPalette.muted
                levelTitleLabel.stringValue = lblText

                let activeVal = levelObj["value"]?.stringValue
                levelStepsRow.arrangedSubviews.forEach {
                    levelStepsRow.removeArrangedSubview($0)
                    $0.removeFromSuperview()
                }
                for step in levelObj["steps"]?.arrayValue ?? [] {
                    guard let stepId = step["id"]?.stringValue,
                          let stepLabel = step["label"]?.stringValue else { continue }
                    let isSel = (stepId == activeVal)
                    let dotTone = Self.thinkingTone(forStepId: stepId)
                    let pill = TspStripChipView(
                        label: stepLabel,
                        dotTone: dotTone,
                        isOn: isSel,
                        isSelected: isSel,
                        sans: sans
                    )
                    pill.box.onFocusTerminal = { [weak self] in self?.onFocusTerminal?() }
                    pill.box.onClick = { [weak self] _ in
                        self?.onAction?("level=\(stepId)")
                    }
                    levelStepsRow.addArrangedSubview(pill.box)
                }

                let keys = levelObj["keys"]?.arrayValue?.compactMap(\.stringValue) ?? []
                let hint = keys.isEmpty ? "" : Self.formatKeyGlyphs(keys)
                levelKeysLabel.isHidden = hint.isEmpty
                if !hint.isEmpty {
                    levelKeysLabel.font = TspPalette.monoFont(size: 11)
                    levelKeysLabel.textColor = TspPalette.dim
                    levelKeysLabel.stringValue = hint
                }
            }
        } else {
            lastLevelSignature = ""
        }

        // 6. Wrapping Footer Actions
        let showFooter = !footerActions.isEmpty
        let actionsSig = "\(footerActions)|\(sans)"
        if actionsSig != lastActionsSignature {
            lastActionsSignature = actionsSig
            if showFooter {
                let leadingActs = footerActions.filter { $0["end"]?.boolValue != true }
                let trailingActs = footerActions.filter { $0["end"]?.boolValue == true }
                let leadingViews = leadingActs.compactMap { makeActionPill($0, sans: sans) }
                let trailingViews = trailingActs.compactMap { makeActionPill($0, sans: sans) }
                footerContainer.configure(leading: leadingViews, trailing: trailingViews)
            } else {
                footerContainer.configure(leading: [], trailing: [])
            }
        }

        if showStrip != showingStrip || showLevel != showingLevel || showFooter != showingFooter {
            rebuildRootLayout(showStrip: showStrip, showLevel: showLevel, showFooter: showFooter)
        }

        // 7. Side preview pane (`preview: "side"`)
        let previewChildren = node.children.compactMap { doc.node($0) }.filter { !$0.isHidden }
        wantsSidePreview = hasPreviewProp && !previewChildren.isEmpty
        let effScopes = wantsScopesSidebar && (bounds.width <= 1 || bounds.width >= 580)
        let effPreview = wantsSidePreview && (bounds.width <= 1 || bounds.width >= (effScopes ? 720 : 540))
        if effScopes != showingScopesSidebar || effPreview != showingSidePreview {
            rebuildBodyLayout(showScopes: effScopes, showSidePreview: effPreview)
        }
        fitsContent = !newIsScreen && !newIsCaret && !wantsSidePreview && !wantsScopesSidebar
            && !showStrip && !showLevel
            && (sizeProp ?? "md") == "md"
        if wantsSidePreview {
            let pvSig = previewChildren.map { "\($0.id):\($0.subtreeVersion)" }.joined(separator: ",")
            if pvSig != lastPreviewSignature {
                lastPreviewSignature = pvSig
                previewStack.arrangedSubviews.forEach {
                    previewStack.removeArrangedSubview($0)
                    $0.removeFromSuperview()
                }
                for child in previewChildren {
                    let cv = buildPreviewChild(child)
                    previewStack.addArrangedSubview(cv)
                    cv.widthAnchor.constraint(equalTo: previewStack.widthAnchor, constant: -24).isActive = true
                }
            }
        } else {
            lastPreviewSignature = ""
        }

        // 8. Column definitions & Column header bar
        let newColDefs: [ColumnDef] = (node.props["columns"]?.arrayValue ?? []).compactMap { col in
            guard let id = col["id"]?.stringValue else { return nil }
            return ColumnDef(
                id: id,
                head: col["head"]?.stringValue ?? "",
                format: col["format"]?.stringValue ?? "",
                priority: col["priority"]?.intValue ?? 0
            )
        }
        let newHasHeaders = newColDefs.contains { !$0.head.isEmpty }
        if newHasHeaders != showingColumnHeader {
            rebuildCenterLayout(showColumnHeader: newHasHeaders)
        }
        if newHasHeaders {
            let primaryHead = (newScopeId == "roles") ? "Role" : "Model"
            columnHeader.configure(
                primaryHead: primaryHead,
                columns: newColDefs,
                sans: sans,
                insetX: rowInsetX,
                listFocused: (newFocusZone == nil || newFocusZone == "list")
            )
        }

        // 9. Virtualized item list — O(1) selection-only fast path vs reloadData on list changes
        let orderProp = node.props["order"]
        let windowProp = node.props["window"]
        let newSelected = node.props["selected"]
        let stateStr = node.props["state"]?.stringValue
        let hitsProp = node.props["hits"]
        let newCurrentIds = Set((node.props["current"]?.arrayValue ?? []).compactMap(\.stringValue))

        let dataChanged = (itemsProp != lastItemsProp)
            || (orderProp != lastOrderProp)
            || (windowProp != lastWindowProp)
            || (newColDefs != lastColumnDefs)
            || (hitsProp != lastHitsProp)
            || (newCurrentIds != lastCurrentIds)
            || (lastSans != sans)
            || snugChanged
            || rowInsetChanged
            || providerLabelsChanged

        let wasWindowed = (windowTotalSize != nil)
        let savedScrollOrigin = tableScroll.contentView.bounds.origin
        lastSans = sans
        let oldSelected = selectedVal
        selectedVal = newSelected

        if dataChanged || (entries.isEmpty && stateStr == "loading") {
            let windowSizeChanged = (windowTotalSize != activeWindow?.size)
            lastItemsProp = itemsProp
            lastOrderProp = orderProp
            lastWindowProp = windowProp
            lastColumnDefs = newColDefs
            lastHitsProp = hitsProp
            lastCurrentIds = newCurrentIds
            lastRequestedRange = nil
            columnDefs = newColDefs
            hasColumnHeaders = newHasHeaders
            currentIds = newCurrentIds
            hitsByItemId = Self.parseHits(hitsProp)
            hoveredRow = nil
            rebuildEntries(itemsArray: itemsArray, orderArr: orderProp?.arrayValue, window: activeWindow)

            if let newSelected, let selRow = rowByItemId[newSelected] {
                lastHighlightedRow = selRow
            } else {
                lastHighlightedRow = entries.firstIndex { entry in
                    if case let .item(_, item, _, _) = entry {
                        return item["selected"]?.boolValue == true
                    }
                    return false
                }
            }

            tableView.reloadData()
            if activeWindow != nil && wasWindowed && !windowSizeChanged && oldSelected == newSelected {
                // Preserve scroll position when a new slice of the same windowed list arrives.
                tableScroll.contentView.scroll(to: savedScrollOrigin)
                tableScroll.reflectScrolledClipView(tableScroll.contentView)
            } else if let newSelected, let selRow = rowByItemId[newSelected] {
                tableView.scrollRowToVisible(selRow)
            } else if !entries.isEmpty {
                tableView.scrollRowToVisible(0)
            }
            if isCaretAnchored {
                invalidateIntrinsicContentSize()
            }
            requestVisiblePlaceholderRangeIfNeeded()
        } else if oldSelected != newSelected || focusChanged {
            // O(1) arrow-key / focus-switch fast path: clear any previously highlighted row & update the new one.
            let listFocused = (newFocusZone == nil || newFocusZone == "list")
            let selChanged = (oldSelected != newSelected)
            let newRow = newSelected.flatMap { rowByItemId[$0] }
            if selChanged {
                if let prevRow = lastHighlightedRow, prevRow != newRow,
                   let prevCell = tableView.view(atColumn: 0, row: prevRow, makeIfNecessary: false) as? TspPickerRowCell {
                    prevCell.setSelected(false, listFocused: listFocused)
                }
                if let oldSelected, let oldRow = rowByItemId[oldSelected], oldRow != lastHighlightedRow, oldRow != newRow,
                   let oldCell = tableView.view(atColumn: 0, row: oldRow, makeIfNecessary: false) as? TspPickerRowCell {
                    oldCell.setSelected(false, listFocused: listFocused)
                }
            }
            if let newRow {
                if let newCell = tableView.view(atColumn: 0, row: newRow, makeIfNecessary: false) as? TspPickerRowCell {
                    newCell.setSelected(true, listFocused: listFocused)
                }
                lastHighlightedRow = newRow
                if selChanged {
                    tableView.scrollRowToVisible(newRow)
                }
            } else if selChanged {
                lastHighlightedRow = nil
            }
        }

        emptyLabel.isHidden = !entries.isEmpty
        tableScroll.isHidden = entries.isEmpty
        if entries.isEmpty {
            let emptyText = stateStr == "loading"
                ? "Loading…"
                : (node.props["message"]?.stringValue ?? node.props["empty"]?.stringValue ?? "No matching items")
            if emptyLabel.stringValue != emptyText || dataChanged {
                emptyLabel.font = TspPalette.bodyFont(sans: sans, size: 13)
                emptyLabel.textColor = TspPalette.dim
                emptyLabel.stringValue = emptyText
            }
        }
    }

    private func makeChipPill(
        label: String,
        count: Int?,
        markSeed: String?,
        markText: String?,
        isActive: Bool,
        sans: Bool,
        action: String
    ) -> NSView {
        let chip = TspInteractiveBox()
        chip.translatesAutoresizingMaskIntoConstraints = false
        chip.wantsLayer = true
        chip.layer?.cornerRadius = 5
        chip.layer?.backgroundColor = (isActive ? TspPalette.selectedBg : TspPalette.pillBg).cgColor
        chip.layer?.borderWidth = 1
        chip.layer?.borderColor = (isActive ? TspPalette.borderAccent : TspPalette.borderMuted).cgColor
        chip.onFocusTerminal = { [weak self] in self?.onFocusTerminal?() }
        chip.onClick = { [weak self] _ in
            self?.onAction?(action)
        }

        let titleText = count.map { "\(label) \($0)" } ?? label
        let chipLbl = NSTextField(labelWithString: titleText)
        configureLabel(chipLbl)
        chipLbl.font = TspPalette.bodyFont(sans: sans, size: 11.5, weight: isActive ? .medium : .regular)
        chipLbl.textColor = isActive ? TspPalette.fg : TspPalette.muted
        chipLbl.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        chipLbl.setContentHuggingPriority(.required, for: .horizontal)

        let chipDelta = TspLabelAlignment.inkCenterDelta(for: chipLbl)
        let chipVPad = max(CGFloat(3), ceil(abs(chipDelta)))
        if let seed = markSeed, !seed.isEmpty {
            let dot = NSView()
            dot.translatesAutoresizingMaskIntoConstraints = false
            dot.wantsLayer = true
            dot.layer?.cornerRadius = 3
            dot.layer?.backgroundColor = Self.seedTintColor(for: seed).cgColor
            chip.addSubview(dot)
            chip.addSubview(chipLbl)
            NSLayoutConstraint.activate([
                dot.leadingAnchor.constraint(equalTo: chip.leadingAnchor, constant: 7),
                dot.centerYAnchor.constraint(equalTo: chip.centerYAnchor),
                dot.widthAnchor.constraint(equalToConstant: 6),
                dot.heightAnchor.constraint(equalToConstant: 6),
                chipLbl.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 5),
                chipLbl.trailingAnchor.constraint(equalTo: chip.trailingAnchor, constant: -7),
                chipLbl.centerYAnchor.constraint(equalTo: chip.centerYAnchor, constant: -chipDelta),
                chip.heightAnchor.constraint(equalTo: chipLbl.heightAnchor, constant: 2 * chipVPad),
            ])
        } else {
            chip.addSubview(chipLbl)
            TspLabelAlignment.pinInkCentered(chipLbl, in: chip, leading: 7, trailing: 7, verticalPadding: 3)
        }
        return chip
    }

    private func makeActionPill(_ act: TspValue, sans: Bool) -> NSView? {
        guard let actId = act["id"]?.stringValue,
              let label = act["label"]?.stringValue else { return nil }
        let isPrimary = act["primary"]?.boolValue == true
        let isOn = act["on"]?.boolValue == true
        let emphasized = isPrimary || isOn
        let keys = act["keys"]?.arrayValue?.compactMap(\.stringValue) ?? []
        let keyText = Self.formatKeyGlyphs(keys)

        let pill = TspInteractiveBox()
        pill.translatesAutoresizingMaskIntoConstraints = false
        pill.wantsLayer = true
        pill.layer?.cornerRadius = 5
        pill.layer?.backgroundColor = (emphasized
            ? (isOn ? TspPalette.accent.withAlphaComponent(0.20) : TspPalette.selectedBg)
            : TspPalette.pillBg).cgColor
        pill.layer?.borderWidth = 1
        pill.layer?.borderColor = (emphasized ? TspPalette.borderAccent : TspPalette.borderMuted).cgColor
        pill.onFocusTerminal = { [weak self] in self?.onFocusTerminal?() }
        pill.onClick = { [weak self] _ in
            self?.onAction?(actId)
        }

        let attr = NSMutableAttributedString(string: label, attributes: [
            .font: TspPalette.bodyFont(sans: sans, size: 11.5, weight: emphasized ? .medium : .regular),
            .foregroundColor: emphasized ? TspPalette.fg : TspPalette.muted,
        ])
        if !keyText.isEmpty {
            attr.append(NSAttributedString(string: "  \(keyText)", attributes: [
                .font: TspPalette.monoFont(size: 10.5),
                .foregroundColor: emphasized ? TspPalette.muted : TspPalette.dim,
            ]))
        }

        let lbl = NSTextField(labelWithAttributedString: attr)
        configureLabel(lbl)
        lbl.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        lbl.setContentHuggingPriority(.required, for: .horizontal)

        if let iconName = act["icon"]?.stringValue,
           let sym = TspPalette.symbolName(forIcon: iconName),
           let img = NSImage(systemSymbolName: sym, accessibilityDescription: iconName) {
            let iv = NSImageView()
            iv.translatesAutoresizingMaskIntoConstraints = false
            let cfg = NSImage.SymbolConfiguration(pointSize: 11, weight: .regular)
            iv.image = img.withSymbolConfiguration(cfg) ?? img
            iv.contentTintColor = emphasized ? TspPalette.accent : TspPalette.muted
            let lblDelta = TspLabelAlignment.inkCenterDelta(for: lbl)
            let lblVPad = max(CGFloat(3), ceil(abs(lblDelta)))
            pill.addSubview(iv)
            pill.addSubview(lbl)
            NSLayoutConstraint.activate([
                iv.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 7),
                iv.centerYAnchor.constraint(equalTo: pill.centerYAnchor),
                iv.widthAnchor.constraint(equalToConstant: 12),
                iv.heightAnchor.constraint(equalToConstant: 12),
                lbl.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 5),
                lbl.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -8),
                lbl.centerYAnchor.constraint(equalTo: pill.centerYAnchor, constant: -lblDelta),
                pill.heightAnchor.constraint(equalTo: lbl.heightAnchor, constant: 2 * lblVPad),
            ])
        } else {
            pill.addSubview(lbl)
            TspLabelAlignment.pinInkCentered(lbl, in: pill, leading: 8, trailing: 8, verticalPadding: 3)
        }
        return pill
    }

    private static func formatKeyGlyphs(_ keys: [String]) -> String {
        keys.map { key in
            switch key.lowercased() {
            case "left": return "←"
            case "right": return "→"
            case "up": return "↑"
            case "down": return "↓"
            case "alt": return "⌥"
            default: return key
            }
        }.joined(separator: " ")
    }

    private static func thinkingTone(forStepId stepId: String) -> String? {
        switch stepId.lowercased() {
        case "off": return "thinkingOff"
        case "min", "minimal": return "thinkingMinimal"
        case "low": return "thinkingLow"
        case "medium", "med": return "thinkingMedium"
        case "high": return "thinkingHigh"
        case "xhigh": return "thinkingXhigh"
        case "max": return "thinkingMax"
        default: return nil
        }
    }

    private static func attributedStripLabel(_ val: TspValue?, sans: Bool, size: CGFloat) -> NSAttributedString {
        if let spans = val?.arrayValue, !spans.isEmpty {
            return TspTextFormatter.attributedString(forSpans: spans, sans: sans, baseSize: size, baseColor: TspPalette.fg)
        }
        let text = val?.stringValue ?? ""
        return NSAttributedString(string: text, attributes: [
            .font: TspPalette.bodyFont(sans: sans, size: size, weight: .medium),
            .foregroundColor: TspPalette.fg,
        ])
    }

    private static func parseHits(_ val: TspValue?) -> [String: [(Int, Int)]] {
        guard let obj = val?.objectValue else { return [:] }
        var out: [String: [(Int, Int)]] = [:]
        out.reserveCapacity(obj.count)
        for (id, rangesVal) in obj {
            guard let arr = rangesVal.arrayValue else { continue }
            var ranges: [(Int, Int)] = []
            for r in arr {
                if let pair = r.arrayValue, pair.count >= 2,
                   let s = pair[0].intValue, let e = pair[1].intValue, e > s {
                    ranges.append((s, e))
                }
            }
            if !ranges.isEmpty {
                out[id] = ranges
            }
        }
        return out
    }

    private func rebuildScopeEntries(_ items: [TspValue]) {
        var out: [ScopeEntry] = []
        var map: [String: Int] = [:]
        var lastGroup: String?
        out.reserveCapacity(items.count + 4)
        map.reserveCapacity(items.count)
        for item in items {
            guard let id = item["id"]?.stringValue else { continue }
            let group = item["group"]?.stringValue
            if let group, !group.isEmpty, group != lastGroup {
                out.append(.group(label: group))
                lastGroup = group
            }
            map[id] = out.count
            out.append(.scope(id: id, item: item))
        }
        scopeEntries = out
        scopeRowById = map
    }

    private static func orderIdKey(_ value: TspValue) -> String? {
        switch value {
        case let .string(s): return s
        case let .number(n):
            if n.isFinite, n.rounded() == n, let i = Int(exactly: n) { return String(i) }
            return String(n)
        case let .bool(b): return b ? "true" : "false"
        default: return nil
        }
    }

    private func rebuildEntries(itemsArray: [TspValue], orderArr: [TspValue]?, window: (at: Int, size: Int)?) {
        var newEntries: [Entry] = []
        var newMap: [TspValue: Int] = [:]
        func makeItemEntry(id: TspValue, item: TspValue) -> Entry {
            let detail = item["detail"]?.stringValue ?? item["desc"]?.stringValue ?? ""
            let hasChips = !(item["chips"]?.arrayValue ?? []).isEmpty
            return .item(id: id, item: item, hasDetail: !detail.isEmpty, hasChips: hasChips)
        }

        if let window {
            var itemById: [String: (id: TspValue, item: TspValue)] = [:]
            itemById.reserveCapacity(itemsArray.count)
            for item in itemsArray {
                if let rawId = item["id"], let idStr = Self.orderIdKey(rawId) {
                    itemById[idStr] = (rawId, item)
                }
            }
            let slice = orderArr ?? []
            let total = window.size
            let start = min(window.at, total)
            let loaded = min(slice.count, max(0, total - start))
            windowAt = start
            windowLoadedCount = loaded
            windowTotalSize = total

            newEntries.reserveCapacity(total)
            newMap.reserveCapacity(loaded)
            for idx in 0 ..< total {
                let offset = idx - start
                if offset >= 0, offset < loaded,
                   let idStr = Self.orderIdKey(slice[offset]),
                   let matched = itemById[idStr] {
                    newMap[matched.id] = idx
                    if slice[offset] != matched.id {
                        newMap[slice[offset]] = idx
                    }
                    newEntries.append(makeItemEntry(id: matched.id, item: matched.item))
                } else {
                    newEntries.append(.placeholder(index: idx))
                }
            }
            entries = newEntries
            rowByItemId = newMap
            return
        }

        windowAt = 0
        windowLoadedCount = 0
        windowTotalSize = nil

        if let orderArr, !orderArr.isEmpty {
            var itemById: [String: (id: TspValue, item: TspValue)] = [:]
            itemById.reserveCapacity(itemsArray.count)
            for item in itemsArray {
                if let rawId = item["id"], let idStr = Self.orderIdKey(rawId) {
                    itemById[idStr] = (rawId, item)
                }
            }
            newEntries.reserveCapacity(orderArr.count)
            newMap.reserveCapacity(itemsArray.count)
            for entry in orderArr {
                if let idStr = Self.orderIdKey(entry), let matched = itemById[idStr] {
                    newMap[matched.id] = newEntries.count
                    if entry != matched.id {
                        newMap[entry] = newEntries.count
                    }
                    newEntries.append(makeItemEntry(id: matched.id, item: matched.item))
                } else if let obj = entry.objectValue, obj["group"] != nil {
                    newEntries.append(.group(label: obj["label"]?.stringValue ?? "", count: obj["count"]?.intValue))
                }
            }
        } else {
            newEntries.reserveCapacity(itemsArray.count)
            newMap.reserveCapacity(itemsArray.count)
            for (idx, item) in itemsArray.enumerated() {
                let idVal = item["id"] ?? item["value"] ?? .number(Double(idx))
                newMap[idVal] = newEntries.count
                newEntries.append(makeItemEntry(id: idVal, item: item))
            }
        }
        // Guard against a stale `order` array whose IDs don't match newly updated `items`.
        if newEntries.isEmpty && !itemsArray.isEmpty {
            for (idx, item) in itemsArray.enumerated() {
                let idVal = item["id"] ?? item["value"] ?? .number(Double(idx))
                newMap[idVal] = newEntries.count
                newEntries.append(makeItemEntry(id: idVal, item: item))
            }
        }
        entries = newEntries
        rowByItemId = newMap
    }

    @objc private func handleTableBoundsChanged(_ notification: Notification) {
        requestVisiblePlaceholderRangeIfNeeded()
    }

    /// Emits `onRange(from, to)` when any visible row of a windowed picker is a placeholder.
    func requestVisiblePlaceholderRangeIfNeeded() {
        guard let total = windowTotalSize, total > 0, let onRange else { return }
        let visRect = tableView.visibleRect
        guard visRect.height > 0 else { return }
        let visible = tableView.rows(in: visRect)
        guard visible.length > 0 else { return }
        let visFrom = max(0, visible.location)
        let visTo = min(total, visible.location + visible.length)
        guard visFrom < visTo else { return }

        var hasPlaceholder = false
        for row in visFrom ..< visTo where entries.indices.contains(row) {
            if case .placeholder = entries[row] {
                hasPlaceholder = true
                break
            }
        }
        guard hasPlaceholder else { return }

        let pad = max(12, visible.length)
        let reqFrom = max(0, visFrom - pad)
        let reqTo = min(total, visTo + pad)
        if let last = lastRequestedRange, last.from == reqFrom, last.to == reqTo { return }
        lastRequestedRange = (reqFrom, reqTo)
        onRange(reqFrom, reqTo)
    }

    /// The height a content-fitted sheet needs at `width` (head, rows, footer); nil for sheets that
    /// take their full size (screen, side preview, scopes sidebar, strip, caret popups).
    func fittingHeight(forWidth width: CGFloat) -> CGFloat? {
        guard fitsContent else { return nil }
        if !questionLabel.isHidden {
            questionLabel.preferredMaxLayoutWidth = max(1, width - 32)
        }
        let anyHeaderVisible = !topDivider.isHidden
        let header = anyHeaderVisible ? headerStack.fittingSize.height + 1 : 0
        let colH: CGFloat = showingColumnHeader ? 24 : 0
        let list = entries.isEmpty ? 56 : totalRowsHeight() + 8
        let footer = showingFooter ? 1 + footerContainer.height(forWidth: width) : 0
        return ceil(header + colH + list + footer)
    }

    private func totalRowsHeight() -> CGFloat {
        var total: CGFloat = 0
        for entry in entries {
            total += rowHeight(for: entry)
        }
        return total
    }

    private static let seedPalette: [NSColor] = [
        NSColor(srgbRed: 0.42, green: 0.66, blue: 0.98, alpha: 1), // blue
        NSColor(srgbRed: 0.36, green: 0.78, blue: 0.62, alpha: 1), // emerald
        NSColor(srgbRed: 0.88, green: 0.56, blue: 0.36, alpha: 1), // amber/coral
        NSColor(srgbRed: 0.72, green: 0.54, blue: 0.96, alpha: 1), // violet
        NSColor(srgbRed: 0.90, green: 0.46, blue: 0.64, alpha: 1), // rose
        NSColor(srgbRed: 0.34, green: 0.76, blue: 0.86, alpha: 1), // cyan
        NSColor(srgbRed: 0.82, green: 0.74, blue: 0.38, alpha: 1), // gold
        NSColor(srgbRed: 0.58, green: 0.78, blue: 0.42, alpha: 1), // sage
    ]

    private static func seedTintColor(for seed: String) -> NSColor {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in seed.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return seedPalette[Int(hash % UInt64(seedPalette.count))]
    }

    private func rowHeight(for entry: Entry) -> CGFloat {
        switch entry {
        case .group:
            return isSnug ? 22 : 26
        case let .item(_, _, hasDetail, _):
            let isRoleTable = hasColumnHeaders && columnDefs.contains { $0.id == "model" }
            if isSnug || isRoleTable {
                return isSnug ? 28 : 31
            }
            return hasDetail ? 46 : 31
        case .placeholder:
            return isSnug ? 28 : 31
        }
    }

    // MARK: NSTableViewDataSource / NSTableViewDelegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        if tableView === scopesTableView {
            return scopeEntries.count
        }
        return entries.count
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        if tableView === scopesTableView {
            guard scopeEntries.indices.contains(row) else { return 28 }
            switch scopeEntries[row] {
            case .group: return 24
            case .scope: return 29
            }
        }
        guard entries.indices.contains(row) else { return isSnug ? 28 : 31 }
        return rowHeight(for: entries[row])
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        TspPalette.withSizeBump(sizeBump) {
            if tableView === scopesTableView {
                return scopeRowView(row: row)
            }
            return rowView(row: row)
        }
    }

    private func scopeRowView(row: Int) -> NSView? {
        guard scopeEntries.indices.contains(row) else { return nil }
        switch scopeEntries[row] {
        case let .group(label):
            let cell = (scopesTableView.makeView(withIdentifier: Self.scopeGroupCellId, owner: self) as? TspPickerGroupCell)
                ?? TspPickerGroupCell(identifier: Self.scopeGroupCellId)
            cell.configure(text: label.uppercased(), sans: sans, insetX: 8, isUppercase: true)
            return cell
        case let .scope(id, item):
            let cell = (scopesTableView.makeView(withIdentifier: Self.scopeCellId, owner: self) as? TspPickerScopeCell)
                ?? TspPickerScopeCell(identifier: Self.scopeCellId)
            let isActive = (activeScopeId == id)
            let isFocused = (focusZone == "scopes")
            cell.configure(item: item, sans: sans, isActive: isActive, isFocused: isFocused)
            return cell
        }
    }

    private func rowView(row: Int) -> NSView? {
        guard entries.indices.contains(row) else { return nil }
        switch entries[row] {
        case let .group(label, count):
            let cell = (tableView.makeView(withIdentifier: Self.groupCellId, owner: self) as? TspPickerGroupCell)
                ?? TspPickerGroupCell(identifier: Self.groupCellId)
            cell.configure(text: count.map { "\(label) · \($0)" } ?? label, sans: sans, insetX: rowInsetX, isUppercase: false)
            return cell

        case let .item(itemId, item, _, _):
            let cell = (tableView.makeView(withIdentifier: Self.rowCellId, owner: self) as? TspPickerRowCell)
                ?? TspPickerRowCell(identifier: Self.rowCellId)
            let isSelected = (selectedVal == itemId) || (item["selected"]?.boolValue == true)
            let listFocused = (focusZone == nil || focusZone == "list")
            let idStr = itemId.stringValue
            let isCurrent = idStr.map { currentIds.contains($0) } ?? false
            let hits = idStr.flatMap { hitsByItemId[$0] } ?? []
            let providerLabel: String? = {
                let rawLabel = item["label"]?.stringValue ?? ""
                // Full `/model` rows already embed `Provider/model` in `label`.
                guard !rawLabel.contains("/") else { return nil }
                if let seed = item["mark"]?["seed"]?.stringValue, !seed.isEmpty {
                    return providerLabelsBySeed[seed] ?? seed
                }
                if let idStr, let slash = idStr.firstIndex(of: "/") {
                    let prefix = String(idStr[..<slash])
                    if let mapped = providerLabelsBySeed[prefix] {
                        return mapped
                    }
                }
                return nil
            }()
            cell.configure(
                item: item,
                columnDefs: columnDefs,
                alignedColumns: hasColumnHeaders,
                sans: sans,
                isSelected: isSelected,
                listFocused: listFocused,
                isHovered: row == hoveredRow,
                isCurrent: isCurrent,
                hits: hits,
                providerLabel: providerLabel,
                snug: isSnug,
                insetX: rowInsetX
            )
            return cell

        case .placeholder:
            let cell = (tableView.makeView(withIdentifier: Self.placeholderCellId, owner: self) as? TspPickerPlaceholderCell)
                ?? TspPickerPlaceholderCell(identifier: Self.placeholderCellId)
            cell.configure(insetX: rowInsetX)
            return cell
        }
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        false
    }

    @objc private func handleScopeSingleClick() {
        onFocusTerminal?()
        let row = scopesTableView.clickedRow
        guard scopeEntries.indices.contains(row) else { return }
        guard case let .scope(id, item) = scopeEntries[row] else { return }
        if item["disabled"]?.stringValue != nil { return }
        onAction?("scope=\(id)")
    }

    @objc private func handleTableSingleClick() {
        onFocusTerminal?()
        let row = tableView.clickedRow
        guard entries.indices.contains(row) else { return }
        guard case let .item(itemId, _, _, _) = entries[row] else { return }
        if selectedVal == itemId {
            onActivate?(itemId)
        } else {
            onSelect?(itemId)
        }
    }

    @objc private func handleTableDoubleClick() {
        onFocusTerminal?()
        let row = tableView.clickedRow
        guard entries.indices.contains(row) else { return }
        guard case let .item(itemId, _, _, _) = entries[row] else { return }
        onActivate?(itemId)
    }
}

/// Skeleton row drawn for unloaded entries of a windowed picker (`picker.p.window`).
private final class TspPickerPlaceholderCell: NSView {
    override var isFlipped: Bool { true }

    private let bar = NSView()
    private var leadingConstraint: NSLayoutConstraint?

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.wantsLayer = true
        bar.layer?.cornerRadius = 4
        bar.layer?.backgroundColor = TspPalette.pillBg.withAlphaComponent(0.7).cgColor
        addSubview(bar)
        let lc = bar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12)
        leadingConstraint = lc
        NSLayoutConstraint.activate([
            lc,
            bar.centerYAnchor.constraint(equalTo: centerYAnchor),
            bar.widthAnchor.constraint(equalToConstant: 180),
            bar.heightAnchor.constraint(equalToConstant: 10),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(insetX: CGFloat) {
        leadingConstraint?.constant = insetX + 8
    }
}

// MARK: - Self-Drawn Inline Role Chips Row (`item.chips`)

private final class TspRowChipsView: NSView {
    struct Chip {
        let text: String
        let dotColor: NSColor?
        let isOn: Bool
    }

    override var isFlipped: Bool { true }
    private var chips: [Chip] = []
    private static let chipGap: CGFloat = 5

    func configure(rawChips: [TspValue]) {
        chips = rawChips.compactMap { entry in
            guard let text = entry["text"]?.stringValue, !text.isEmpty else { return nil }
            let isOn = entry["on"]?.boolValue == true
            let dotColor = entry["dot"]?.stringValue.flatMap { $0.isEmpty ? nil : (TspPalette.tokenColor($0) ?? TspPalette.color(forTone: $0)) }
            return Chip(text: text, dotColor: dotColor, isOn: isOn)
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !chips.isEmpty, bounds.width > 12, bounds.height > 8 else { return }
        let chipFont = TspPalette.bodyFont(sans: true, size: 10.5, weight: .regular)
        let h: CGFloat = min(17, bounds.height)
        let y = floor((bounds.height - h) / 2)
        let gap: CGFloat = Self.chipGap
        let overflowReserve: CGFloat = 30
        var x: CGFloat = 0

        for (idx, chip) in chips.enumerated() {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: chipFont,
                .foregroundColor: chip.isOn ? TspPalette.fg : TspPalette.dim,
            ]
            let ns = chip.text as NSString
            let textSz = ns.size(withAttributes: attrs)
            let dotSlot: CGFloat = chip.dotColor != nil ? 9 : 0
            let pillW = ceil(textSz.width) + dotSlot + 11
            let remaining = chips.count - idx - 1
            let limit = remaining > 0 ? (bounds.width - overflowReserve) : bounds.width
            if x + pillW > limit {
                let moreStr = "+\(chips.count - idx)" as NSString
                let moreAttrs: [NSAttributedString.Key: Any] = [
                    .font: chipFont,
                    .foregroundColor: TspPalette.dim,
                ]
                let moreSz = moreStr.size(withAttributes: moreAttrs)
                let moreW = ceil(moreSz.width) + 8
                if x + moreW <= bounds.width {
                    let mr = NSRect(x: x, y: y, width: moreW, height: h)
                    let mp = NSBezierPath(roundedRect: mr, xRadius: 4, yRadius: 4)
                    TspPalette.pillBg.setFill()
                    mp.fill()
                    moreStr.draw(at: NSPoint(x: x + 4, y: y + floor((h - moreSz.height) / 2)), withAttributes: moreAttrs)
                }
                break
            }

            let rect = NSRect(x: x, y: y, width: min(pillW, bounds.width - x), height: h)
            let path = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 4, yRadius: 4)
            if chip.isOn {
                TspPalette.accent.withAlphaComponent(0.14).setFill()
                path.fill()
                TspPalette.accent.withAlphaComponent(0.32).setStroke()
                path.lineWidth = 0.75
                path.stroke()
            } else {
                NSColor(white: 1, alpha: 0.04).setFill()
                path.fill()
                TspPalette.borderMuted.withAlphaComponent(0.6).setStroke()
                path.lineWidth = 0.75
                path.stroke()
            }

            var tx = x + 5.5
            if let dotColor = chip.dotColor {
                let dotR: CGFloat = 5
                let dotRect = NSRect(x: tx, y: y + floor((h - dotR) / 2), width: dotR, height: dotR)
                dotColor.withAlphaComponent(chip.isOn ? 1.0 : 0.45).setFill()
                NSBezierPath(ovalIn: dotRect).fill()
                tx += 9
            }
            ns.draw(at: NSPoint(x: tx, y: y + floor((h - textSz.height) / 2)), withAttributes: attrs)
            x += pillW + gap
        }
    }
}

// MARK: - Interactive Strip / Level Chip (`TspStripChipView`)

@MainActor
private final class TspStripChipView {
    let box = TspInteractiveBox()
    private let dotView = NSView()
    private let labelField = NSTextField(labelWithString: "")
    private let dotTone: String?
    private let isOn: Bool
    private var isSelectedChip: Bool
    private let sans: Bool

    init(label: String, dotTone: String?, isOn: Bool, isSelected: Bool, sans: Bool) {
        self.dotTone = dotTone
        self.isOn = isOn
        self.isSelectedChip = isSelected
        self.sans = sans
        box.translatesAutoresizingMaskIntoConstraints = false
        box.wantsLayer = true
        box.layer?.cornerRadius = 6

        labelField.translatesAutoresizingMaskIntoConstraints = false
        labelField.isEditable = false
        labelField.isSelectable = false
        labelField.drawsBackground = false
        labelField.isBordered = false
        labelField.lineBreakMode = .byTruncatingTail
        labelField.maximumNumberOfLines = 1
        labelField.stringValue = label
        labelField.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        labelField.setContentHuggingPriority(.required, for: .horizontal)
        labelField.setContentHuggingPriority(.required, for: .vertical)

        if let dotTone, !dotTone.isEmpty {
            dotView.translatesAutoresizingMaskIntoConstraints = false
            dotView.wantsLayer = true
            dotView.layer?.cornerRadius = 3.5
            dotView.layer?.backgroundColor = (TspPalette.tokenColor(dotTone) ?? TspPalette.color(forTone: dotTone)).cgColor
            box.addSubview(dotView)
            box.addSubview(labelField)
            NSLayoutConstraint.activate([
                dotView.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 8),
                dotView.centerYAnchor.constraint(equalTo: box.centerYAnchor),
                dotView.widthAnchor.constraint(equalToConstant: 7),
                dotView.heightAnchor.constraint(equalToConstant: 7),
                labelField.leadingAnchor.constraint(equalTo: dotView.trailingAnchor, constant: 5),
                labelField.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -9),
                labelField.topAnchor.constraint(equalTo: box.topAnchor, constant: 4),
                labelField.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -4),
            ])
        } else {
            box.addSubview(labelField)
            NSLayoutConstraint.activate([
                labelField.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 9),
                labelField.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -9),
                labelField.topAnchor.constraint(equalTo: box.topAnchor, constant: 4),
                labelField.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -4),
            ])
        }
        applyVisualState()
    }

    func setSelected(_ selected: Bool) {
        guard selected != isSelectedChip else { return }
        isSelectedChip = selected
        applyVisualState()
    }

    private func applyVisualState() {
        if isSelectedChip {
            box.layer?.backgroundColor = TspPalette.link.withAlphaComponent(0.22).cgColor
            box.layer?.borderWidth = 1.5
            box.layer?.borderColor = TspPalette.link.cgColor
            labelField.font = TspPalette.bodyFont(sans: sans, size: 12, weight: .semibold)
            labelField.textColor = TspPalette.fg
        } else if isOn {
            box.layer?.backgroundColor = TspPalette.selectedBg.cgColor
            box.layer?.borderWidth = 1
            box.layer?.borderColor = TspPalette.borderAccent.withAlphaComponent(0.85).cgColor
            labelField.font = TspPalette.bodyFont(sans: sans, size: 12, weight: .medium)
            labelField.textColor = TspPalette.fg
        } else {
            box.layer?.backgroundColor = TspPalette.pillBg.cgColor
            box.layer?.borderWidth = 1
            box.layer?.borderColor = TspPalette.borderMuted.cgColor
            labelField.font = TspPalette.bodyFont(sans: sans, size: 12, weight: .regular)
            labelField.textColor = TspPalette.muted
        }
    }
}

// MARK: - Column Header Bar (`TspPickerColumnHeaderView`)

@MainActor
private final class TspPickerColumnHeaderView: NSView {
    override var isFlipped: Bool { true }

    private var primaryHead: String = ""
    private var columns: [TspPickerView.ColumnDef] = []
    private var sans: Bool = true
    private var insetX: CGFloat = 12
    private var listFocused: Bool = true

    func configure(
        primaryHead: String,
        columns: [TspPickerView.ColumnDef],
        sans: Bool,
        insetX: CGFloat,
        listFocused: Bool
    ) {
        self.primaryHead = primaryHead
        self.columns = columns
        self.sans = sans
        self.insetX = insetX
        self.listFocused = listFocused
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard bounds.width > 20, bounds.height > 10 else { return }
        NSColor(white: 1, alpha: 0.015).setFill()
        bounds.fill()
        TspPalette.borderMuted.withAlphaComponent(0.7).setFill()
        NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1).fill()

        let leftX = insetX + 8
        let rightLimit = max(leftX, bounds.width - insetX - 8)
        let availW = max(0, rightLimit - leftX)
        let visible = TspPickerView.ColumnDef.resolveVisible(
            defs: columns,
            availableRowWidth: availW,
            minLeadingTitleWidth: primaryHead == "Role" ? 116 : 165
        )

        let font = TspPalette.bodyFont(sans: sans, size: 10.5, weight: .medium)
        let primaryAttrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: listFocused ? TspPalette.muted : TspPalette.dim,
        ]
        let colAttrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: TspPalette.dim,
        ]
        let textY = floor((bounds.height - 14) / 2)

        if !primaryHead.isEmpty {
            (primaryHead.uppercased() as NSString).draw(at: NSPoint(x: leftX, y: textY), withAttributes: primaryAttrs)
        }

        var cursorRight = rightLimit
        for entry in visible.reversed() {
            let colRect = NSRect(x: cursorRight - entry.width, y: textY, width: entry.width, height: 15)
            let headStr = entry.def.head as NSString
            let sz = headStr.size(withAttributes: colAttrs)
            let drawX = entry.def.isRightAligned ? (colRect.maxX - sz.width) : colRect.minX
            headStr.draw(at: NSPoint(x: max(colRect.minX, drawX), y: textY), withAttributes: colAttrs)
            cursorRight -= entry.width + 8
        }
    }
}

// MARK: - Wrapping Footer Container (`TspPickerFooterView`)

@MainActor
private final class TspPickerFooterView: NSView {
    override var isFlipped: Bool { true }

    private let flow = TspFlowView(hSpacing: 6, vSpacing: 5)
    private var trailingViews: [(view: NSView, size: NSSize)] = []
    private var hasLeading = false
    private var lastWidth: CGFloat = 0
    private var computedHeight: CGFloat = 0

    private let padH: CGFloat = 12
    private let padV: CGFloat = 6
    private let trailingSpacing: CGFloat = 6

    override init(frame: NSRect) {
        super.init(frame: frame)
        flow.translatesAutoresizingMaskIntoConstraints = true
        addSubview(flow)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func configure(leading: [NSView], trailing: [NSView]) {
        flow.clear()
        for v in leading { flow.addItem(v) }
        hasLeading = !leading.isEmpty
        flow.isHidden = !hasLeading

        for entry in trailingViews { entry.view.removeFromSuperview() }
        trailingViews.removeAll(keepingCapacity: true)
        for v in trailing {
            let fit = v.fittingSize
            let sz = NSSize(width: max(1, ceil(fit.width)), height: max(1, ceil(fit.height)))
            v.translatesAutoresizingMaskIntoConstraints = true
            v.autoresizingMask = []
            v.frame = NSRect(origin: .zero, size: sz)
            addSubview(v)
            trailingViews.append((v, sz))
        }

        lastWidth = 0
        computedHeight = 0
        needsLayout = true
        invalidateIntrinsicContentSize()
    }

    private func trailingTotalSize() -> NSSize {
        guard !trailingViews.isEmpty else { return .zero }
        var w: CGFloat = 0
        var h: CGFloat = 0
        for (i, entry) in trailingViews.enumerated() {
            if i > 0 { w += trailingSpacing }
            w += entry.size.width
            h = max(h, entry.size.height)
        }
        return NSSize(width: w, height: h)
    }

    func height(forWidth width: CGFloat) -> CGFloat {
        let avail = max(1, width - padH * 2)
        let trailingSize = trailingTotalSize()
        let gap: CGFloat = (hasLeading && !trailingViews.isEmpty) ? 10 : 0
        let flowAvail = max(60, avail - trailingSize.width - gap)
        let flowH = hasLeading ? flow.height(forWidth: flowAvail) : 0
        let contentH = max(flowH, trailingSize.height)
        return contentH > 0 ? ceil(contentH + padV * 2) : 0
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        guard w > 1 else { return }
        let avail = max(1, w - padH * 2)
        let trailingSize = trailingTotalSize()
        let gap: CGFloat = (hasLeading && !trailingViews.isEmpty) ? 10 : 0
        let flowAvail = max(40, avail - trailingSize.width - gap)
        let flowH = hasLeading ? ceil(flow.height(forWidth: flowAvail)) : 0
        let contentH = max(flowH, ceil(trailingSize.height))

        if hasLeading {
            let fy = padV + floor((contentH - flowH) / 2)
            flow.frame = NSRect(x: padH, y: fy, width: flowAvail, height: flowH)
            flow.layoutSubtreeIfNeeded()
        }
        if !trailingViews.isEmpty {
            var x = w - padH - trailingSize.width
            for entry in trailingViews {
                let ty = padV + floor((contentH - entry.size.height) / 2)
                entry.view.frame = NSRect(x: x, y: ty, width: entry.size.width, height: entry.size.height)
                entry.view.layoutSubtreeIfNeeded()
                x += entry.size.width + trailingSpacing
            }
        }

        let newH = contentH > 0 ? ceil(contentH + padV * 2) : 0
        if abs(w - lastWidth) > 0.5 || abs(newH - computedHeight) > 0.5 {
            lastWidth = w
            computedHeight = newH
            invalidateIntrinsicContentSize()
        }
    }

    override var intrinsicContentSize: NSSize {
        let h = computedHeight > 0 ? computedHeight : height(forWidth: bounds.width > 1 ? bounds.width : 600)
        return NSSize(width: NSView.noIntrinsicMetric, height: h)
    }
}

// MARK: - Group Header Cell

@MainActor
private final class TspPickerGroupCell: NSView {
    private let label = NSTextField(labelWithString: "")
    private var insetX: CGFloat = 12

    override var isFlipped: Bool { true }

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        label.isEditable = false
        label.isSelectable = false
        label.drawsBackground = false
        label.isBordered = false
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func configure(text: String, sans: Bool, insetX: CGFloat, isUppercase: Bool = false) {
        self.insetX = insetX
        label.font = TspPalette.bodyFont(sans: sans, size: isUppercase ? 10.5 : 11.5, weight: isUppercase ? .semibold : .regular)
        label.textColor = TspPalette.dim
        label.stringValue = text
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let textX = insetX + 8
        let lblH = max(16, ceil(label.intrinsicContentSize.height))
        label.frame = NSRect(
            x: textX,
            y: max(2, bounds.height - lblH - 2),
            width: max(0, bounds.width - textX * 2),
            height: lblH
        )
    }
}

// MARK: - Scopes Sidebar Row Cell

@MainActor
private final class TspPickerScopeCell: NSView {
    private let highlightBox = NSView()
    private let selectionBar = NSView()
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let countLabel = NSTextField(labelWithString: "")
    private var hasIcon = false
    private var hasCount = false
    private var isDisabled = false

    override var isFlipped: Bool { true }

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier

        highlightBox.wantsLayer = true
        highlightBox.layer?.cornerRadius = 5
        addSubview(highlightBox)

        selectionBar.wantsLayer = true
        selectionBar.layer?.cornerRadius = 1
        selectionBar.isHidden = true
        addSubview(selectionBar)

        iconView.imageScaling = .scaleProportionallyDown
        iconView.imageAlignment = .alignCenter
        iconView.isHidden = true
        addSubview(iconView)

        for lbl in [titleLabel, countLabel] {
            lbl.isEditable = false
            lbl.isSelectable = false
            lbl.drawsBackground = false
            lbl.isBordered = false
            lbl.lineBreakMode = .byTruncatingTail
            lbl.maximumNumberOfLines = 1
            lbl.usesSingleLineMode = true
            addSubview(lbl)
        }
        countLabel.alignment = .right
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func setActive(_ active: Bool, focused: Bool) {
        if active {
            highlightBox.layer?.backgroundColor = (focused
                ? TspPalette.selectedBg
                : NSColor(white: 1, alpha: 0.05)).cgColor
            selectionBar.isHidden = false
            selectionBar.layer?.backgroundColor = (focused
                ? TspPalette.link
                : TspPalette.borderAccent).cgColor
            titleLabel.textColor = TspPalette.fg
        } else {
            highlightBox.layer?.backgroundColor = NSColor.clear.cgColor
            selectionBar.isHidden = true
            titleLabel.textColor = isDisabled ? TspPalette.dim : TspPalette.muted
        }
    }

    func configure(item: TspValue, sans: Bool, isActive: Bool, isFocused: Bool) {
        let disabledMsg = item["disabled"]?.stringValue
        isDisabled = (disabledMsg != nil)
        let label = item["label"]?.stringValue ?? item["id"]?.stringValue ?? ""
        tspDynamicToolTip = disabledMsg ?? label

        if let iconName = item["icon"]?.stringValue,
           let sym = TspPalette.symbolName(forIcon: iconName),
           let baseImg = NSImage(systemSymbolName: sym, accessibilityDescription: iconName) {
            let cfg = NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)
            iconView.image = baseImg.withSymbolConfiguration(cfg) ?? baseImg
            iconView.contentTintColor = isActive ? TspPalette.accent : TspPalette.muted
            iconView.isHidden = false
            hasIcon = true
        } else {
            iconView.isHidden = true
            hasIcon = false
        }

        titleLabel.font = TspPalette.bodyFont(sans: sans, size: 12, weight: isActive ? .medium : .regular)
        titleLabel.stringValue = label

        if let count = item["count"]?.intValue {
            hasCount = true
            countLabel.isHidden = false
            countLabel.font = TspPalette.monoFont(size: 10.5)
            countLabel.textColor = isActive ? TspPalette.muted : TspPalette.dim
            countLabel.stringValue = "\(count)"
        } else {
            hasCount = false
            countLabel.isHidden = true
        }

        setActive(isActive, focused: isFocused)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        let insetX: CGFloat = 8
        highlightBox.frame = NSRect(x: insetX, y: 1, width: max(0, w - insetX * 2), height: max(0, h - 2))
        selectionBar.frame = NSRect(x: insetX, y: 5, width: 2.5, height: max(0, h - 10))

        var leftX: CGFloat = insetX + 7
        let rightLimit: CGFloat = max(leftX, w - insetX - 7)

        if hasIcon {
            iconView.frame = NSRect(x: leftX, y: floor((h - 14) / 2), width: 14, height: 14)
            leftX += 20
        }

        var countW: CGFloat = 0
        if hasCount {
            let attrSz = countLabel.attributedStringValue.size()
            let lblH = max(15, ceil(max(attrSz.height, countLabel.intrinsicContentSize.height)))
            countW = min(46, ceil(max(attrSz.width, countLabel.intrinsicContentSize.width)) + 6)
            countLabel.frame = NSRect(x: rightLimit - countW, y: floor((h - lblH) / 2), width: countW, height: lblH)
        }

        let titleH = max(16, ceil(titleLabel.intrinsicContentSize.height))
        let titleRight = hasCount ? max(leftX, rightLimit - countW - 6) : rightLimit
        titleLabel.frame = NSRect(x: leftX, y: floor((h - titleH) / 2), width: max(0, titleRight - leftX), height: titleH)
    }
}

// MARK: - Main Picker Item Row Cell

@MainActor
private final class TspPickerRowCell: NSView {
    private let highlightBox = NSView()
    private let selectionBar = NSView()
    private let iconView = NSImageView()
    private let dotView = NSView()
    private let currentDotView = NSView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let factsLabel = NSTextField(labelWithString: "")
    private var columnLabels: [NSTextField] = []
    private let detailLabel = NSTextField(labelWithString: "")
    private let chipsView = TspRowChipsView()

    private var hasIcon = false
    private var hasDot = false
    private var hasCurrentDot = false
    private var hasFacts = false
    private var hasDetail = false
    private var hasChips = false
    private var isSnug = false
    private var alignedColumns = false
    private var isSelected = false
    private var isListFocused = true
    private var isHovered = false
    private var columnDefs: [TspPickerView.ColumnDef] = []
    private var columnValues: [String: String] = [:]
    private var insetX: CGFloat = 12
    private var currentIconName: String?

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

        iconView.imageScaling = .scaleProportionallyDown
        iconView.imageAlignment = .alignCenter
        iconView.isHidden = true
        addSubview(iconView)

        dotView.wantsLayer = true
        dotView.layer?.cornerRadius = 3
        dotView.isHidden = true
        addSubview(dotView)

        currentDotView.wantsLayer = true
        currentDotView.layer?.cornerRadius = 3
        currentDotView.layer?.backgroundColor = TspPalette.success.cgColor
        currentDotView.isHidden = true
        addSubview(currentDotView)

        for lbl in [titleLabel, factsLabel, detailLabel] {
            lbl.isEditable = false
            lbl.isSelectable = false
            lbl.drawsBackground = false
            lbl.isBordered = false
            lbl.lineBreakMode = .byTruncatingTail
            lbl.maximumNumberOfLines = 1
            lbl.usesSingleLineMode = true
            addSubview(lbl)
        }
        factsLabel.alignment = .right

        chipsView.isHidden = true
        addSubview(chipsView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func setSelected(_ selected: Bool, listFocused: Bool = true) {
        isSelected = selected
        isListFocused = listFocused
        updateHighlight()
    }

    func setHovered(_ hovered: Bool) {
        isHovered = hovered
        updateHighlight()
    }

    private func updateHighlight() {
        if isSelected {
            highlightBox.layer?.backgroundColor = (isListFocused
                ? TspPalette.selectedBg
                : NSColor(white: 1, alpha: 0.05)).cgColor
            selectionBar.isHidden = false
            let activeColor = (currentIconName == "skill") ? TspPalette.skill : TspPalette.link
            selectionBar.layer?.backgroundColor = (isListFocused
                ? activeColor
                : TspPalette.borderAccent).cgColor
        } else if isHovered {
            highlightBox.layer?.backgroundColor = TspPalette.pillBg.cgColor
            selectionBar.isHidden = true
        } else {
            highlightBox.layer?.backgroundColor = NSColor.clear.cgColor
            selectionBar.isHidden = true
        }
        if let iconName = currentIconName {
            iconView.contentTintColor = TspPalette.iconTint(forIcon: iconName, isSelected: isSelected && isListFocused)
        }
    }

    func configure(
        item: TspValue,
        columnDefs: [TspPickerView.ColumnDef],
        alignedColumns: Bool,
        sans: Bool,
        isSelected: Bool,
        listFocused: Bool,
        isHovered: Bool = false,
        isCurrent: Bool,
        hits: [(Int, Int)],
        providerLabel: String? = nil,
        snug: Bool = false,
        insetX: CGFloat = 12
    ) {
        isSnug = snug
        self.isHovered = isHovered
        self.insetX = insetX
        self.columnDefs = columnDefs
        self.alignedColumns = alignedColumns
        currentIconName = item["icon"]?.stringValue
        tspDynamicToolTip = item["title"]?.stringValue
        setSelected(isSelected, listFocused: listFocused)

        // Leading icon / dot
        if let iconName = currentIconName,
           let sym = TspPalette.symbolName(forIcon: iconName),
           let baseImg = NSImage(systemSymbolName: sym, accessibilityDescription: iconName) {
            let cfg = NSImage.SymbolConfiguration(pointSize: snug ? 12.5 : 13, weight: .regular)
            iconView.image = baseImg.withSymbolConfiguration(cfg) ?? baseImg
            iconView.contentTintColor = TspPalette.iconTint(forIcon: iconName, isSelected: isSelected && listFocused)
            iconView.isHidden = false
            hasIcon = true
        } else {
            iconView.isHidden = true
            hasIcon = false
        }

        if let dotTone = item["dot"]?.stringValue, !dotTone.isEmpty {
            hasDot = true
            dotView.isHidden = false
            dotView.layer?.backgroundColor = (TspPalette.tokenColor(dotTone) ?? TspPalette.color(forTone: dotTone)).cgColor
        } else {
            hasDot = false
            dotView.isHidden = true
        }

        hasCurrentDot = isCurrent
        currentDotView.isHidden = !isCurrent

        // Title + fuzzy search match highlights + inline badges
        let isMono = item["mono"]?.boolValue == true
        let isMutedTone = (item["tone"]?.stringValue == "muted" || item["tone"]?.stringValue == "dim")
        let baseFontSize: CGFloat = snug ? 12.5 : 13
        let baseFont = isMono
            ? TspPalette.monoFont(size: snug ? 12 : 12.5)
            : TspPalette.bodyFont(sans: sans, size: baseFontSize)
        let boldFont = isMono
            ? TspPalette.monoFont(size: snug ? 12 : 12.5, weight: .semibold)
            : TspPalette.bodyFont(sans: sans, size: baseFontSize, weight: .semibold)
        let baseColor = isMutedTone ? TspPalette.dim : TspPalette.fg

        let rawChips = item["chips"]?.arrayValue ?? []
        let detailText = item["detail"]?.stringValue ?? item["desc"]?.stringValue ?? ""
        let badgeList = item["badges"]?.arrayValue ?? []
        let isRoleTable = alignedColumns && columnDefs.contains { $0.id == "model" }
        let inlineDetail = isRoleTable || snug || !rawChips.isEmpty
        let plainLabelText = item["label"]?.stringValue ?? item.stringValue ?? ""

        func appendSuffixes(to attr: NSMutableAttributedString) {
            if let providerLabel, !providerLabel.isEmpty {
                attr.append(NSAttributedString(string: "  \(providerLabel)", attributes: [
                    .font: TspPalette.bodyFont(sans: sans, size: 11),
                    .foregroundColor: TspPalette.dim,
                ]))
            }
            if isRoleTable && !detailText.isEmpty
                && detailText.caseInsensitiveCompare(plainLabelText) != .orderedSame {
                attr.append(NSAttributedString(string: "  \(detailText)", attributes: [
                    .font: TspPalette.bodyFont(sans: sans, size: 11.5),
                    .foregroundColor: TspPalette.dim,
                ]))
            }
            for badge in badgeList {
                if let bText = badge["text"]?.stringValue, !bText.isEmpty {
                    let bTone = badge["tone"]?.stringValue
                    let bColor = bTone.map { TspPalette.color(forTone: $0) } ?? TspPalette.muted
                    attr.append(NSAttributedString(string: "  \(bText)", attributes: [
                        .font: TspPalette.bodyFont(sans: sans, size: 11, weight: bTone != nil ? .medium : .regular),
                        .foregroundColor: bColor,
                    ]))
                }
            }
            if !isRoleTable && !rawChips.isEmpty && !detailText.isEmpty {
                attr.append(NSAttributedString(string: "  \(detailText)", attributes: [
                    .font: TspPalette.bodyFont(sans: sans, size: 11.5),
                    .foregroundColor: TspPalette.dim,
                ]))
            } else if !isRoleTable && rawChips.isEmpty && snug && !detailText.isEmpty {
                attr.append(NSAttributedString(string: "  \(detailText)", attributes: [
                    .font: TspPalette.bodyFont(sans: sans, size: 12),
                    .foregroundColor: TspPalette.dim,
                ]))
            }
        }

        func applyHighlights(_ ranges: [(Int, Int)], shift: Int, to attr: NSMutableAttributedString) {
            guard !ranges.isEmpty else { return }
            let utf16Len = attr.length
            for (start, end) in ranges {
                let s = max(0, min(utf16Len, start - shift))
                let e = max(s, min(utf16Len, end - shift))
                if e > s {
                    attr.addAttributes([
                        .foregroundColor: TspPalette.link,
                        .font: boldFont,
                    ], range: NSRange(location: s, length: e - s))
                }
            }
        }

        let titleAttr: NSMutableAttributedString
        if let spans = item["label"]?.arrayValue {
            titleAttr = NSMutableAttributedString(attributedString: TspTextFormatter.attributedString(forSpans: spans, sans: sans, baseSize: baseFontSize, baseColor: baseColor))
            appendSuffixes(to: titleAttr)
            titleLabel.lineBreakMode = .byTruncatingTail
        } else {
            let text = plainLabelText
            titleAttr = NSMutableAttributedString(attributedString: TspTextFormatter.attributedStringReplacingAttachmentGlyphs(
                text,
                attributes: [
                    .font: baseFont,
                    .foregroundColor: baseColor,
                ],
                font: baseFont
            ))

            // Subtly dim the leading `Provider/` prefix on provider-prefixed model rows.
            if item["mark"]?.objectValue != nil, let slashIdx = text.firstIndex(of: "/") {
                let afterSlash = text.index(after: slashIdx)
                let prefixUtf16 = text[..<afterSlash].utf16.count
                let suffix = String(text[afterSlash...])
                if !suffix.isEmpty && prefixUtf16 < titleAttr.length {
                    titleAttr.addAttribute(.foregroundColor, value: TspPalette.dim, range: NSRange(location: 0, length: prefixUtf16))
                }
                titleLabel.lineBreakMode = .byTruncatingMiddle
            } else {
                titleLabel.lineBreakMode = .byTruncatingTail
            }

            applyHighlights(hits, shift: 0, to: titleAttr)
            appendSuffixes(to: titleAttr)
        }

        if !rawChips.isEmpty {
            hasChips = true
            chipsView.isHidden = false
            chipsView.configure(rawChips: rawChips)
        } else {
            hasChips = false
            chipsView.isHidden = true
        }
        if !inlineDetail && !detailText.isEmpty {
            hasDetail = true
            detailLabel.isHidden = false
            detailLabel.font = TspPalette.bodyFont(sans: sans, size: 11.5)
            detailLabel.textColor = TspPalette.muted
            detailLabel.stringValue = detailText
        } else {
            hasDetail = false
            detailLabel.isHidden = true
        }
        let titlePara = NSMutableParagraphStyle()
        titlePara.lineBreakMode = titleLabel.lineBreakMode
        titleAttr.addAttribute(.paragraphStyle, value: titlePara, range: NSRange(location: 0, length: titleAttr.length))
        titleLabel.attributedStringValue = titleAttr

        // Facts / aligned columns
        columnValues.removeAll(keepingCapacity: true)
        if let factsObj = item["facts"]?.objectValue {
            if alignedColumns && !columnDefs.isEmpty {
                hasFacts = false
                factsLabel.isHidden = true
                for col in columnDefs {
                    if let raw = factsObj[col.id], let formatted = TspPickerView.ColumnDef.formatValue(raw, col: col) {
                        columnValues[col.id] = formatted
                    }
                }
                ensureColumnLabels(count: columnDefs.count, sans: sans)
            } else {
                hideAllColumnLabels()
                let defs = columnDefs.isEmpty
                    ? factsObj.keys.sorted().map { TspPickerView.ColumnDef(id: $0, head: "", format: "", priority: 0) }
                    : columnDefs
                let pieces = defs.compactMap { col -> String? in
                    guard let raw = factsObj[col.id] else { return nil }
                    return TspPickerView.ColumnDef.formatValue(raw, col: col)
                }
                if !pieces.isEmpty {
                    hasFacts = true
                    factsLabel.isHidden = false
                    factsLabel.font = TspPalette.monoFont(size: 11)
                    factsLabel.textColor = TspPalette.dim
                    factsLabel.stringValue = pieces.joined(separator: "  ·  ")
                } else {
                    hasFacts = false
                    factsLabel.isHidden = true
                }
            }
        } else {
            hideAllColumnLabels()
            hasFacts = false
            factsLabel.isHidden = true
        }
        needsLayout = true
    }

    private func ensureColumnLabels(count: Int, sans: Bool) {
        while columnLabels.count < count {
            let lbl = NSTextField(labelWithString: "")
            lbl.isEditable = false
            lbl.isSelectable = false
            lbl.drawsBackground = false
            lbl.isBordered = false
            lbl.lineBreakMode = .byTruncatingTail
            lbl.maximumNumberOfLines = 1
            lbl.usesSingleLineMode = true
            lbl.isHidden = true
            addSubview(lbl)
            columnLabels.append(lbl)
        }
        for (i, col) in columnDefs.enumerated() {
            let lbl = columnLabels[i]
            lbl.alignment = col.isRightAligned ? .right : .left
            lbl.font = (col.format == "num" || col.format == "price" || col.id == "model")
                ? TspPalette.monoFont(size: 11)
                : TspPalette.bodyFont(sans: sans, size: 11)
            lbl.textColor = (col.id == "model") ? TspPalette.muted : TspPalette.dim
            lbl.lineBreakMode = (col.id == "model") ? .byTruncatingMiddle : .byTruncatingTail
        }
        for i in count..<columnLabels.count {
            columnLabels[i].isHidden = true
        }
    }

    private func hideAllColumnLabels() {
        for lbl in columnLabels {
            lbl.isHidden = true
        }
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        highlightBox.frame = NSRect(x: insetX, y: 1, width: max(0, w - insetX * 2), height: max(0, h - 2))
        selectionBar.frame = NSRect(x: insetX, y: 6, width: TspOptionMenuStyle.selectionBarWidth, height: max(0, h - 12))

        var leftX: CGFloat = insetX + 8
        let rightLimit: CGFloat = max(leftX, w - insetX - 8)
        let titleH = max(18, ceil(titleLabel.intrinsicContentSize.height))
        let topY: CGFloat = hasDetail ? 4 : floor((h - titleH) / 2)

        if hasIcon {
            iconView.frame = NSRect(x: leftX, y: topY + floor((titleH - TspOptionMenuStyle.iconSize) / 2), width: TspOptionMenuStyle.iconSize, height: TspOptionMenuStyle.iconSize)
            leftX += TspOptionMenuStyle.iconSlotWidth
        }
        if hasDot {
            dotView.frame = NSRect(x: leftX, y: topY + floor((titleH - 6) / 2), width: 6, height: 6)
            leftX += 11
        }
        if hasCurrentDot {
            currentDotView.frame = NSRect(x: leftX, y: topY + floor((titleH - 6) / 2), width: 6, height: 6)
            leftX += 10
        }

        let contentLeftX = leftX
        var rightEdge = rightLimit

        if alignedColumns && !columnDefs.isEmpty {
            let fullRowW = max(0, rightLimit - (insetX + 8))
            let isRoleTable = columnDefs.contains { $0.id == "model" }
            let visible = TspPickerView.ColumnDef.resolveVisible(
                defs: columnDefs,
                availableRowWidth: fullRowW,
                minLeadingTitleWidth: isRoleTable ? 116 : 165
            )
            let visibleIds = Set(visible.map(\.def.id))
            var cursorRight = rightLimit
            for entry in visible.reversed() {
                if let idx = columnDefs.firstIndex(where: { $0.id == entry.def.id }), idx < columnLabels.count {
                    let lbl = columnLabels[idx]
                    if let val = columnValues[entry.def.id], !val.isEmpty {
                        lbl.stringValue = val
                        lbl.isHidden = false
                        let colH = max(16, ceil(lbl.intrinsicContentSize.height))
                        lbl.frame = NSRect(
                            x: cursorRight - entry.width,
                            y: topY + floor((titleH - colH) / 2),
                            width: entry.width,
                            height: colH
                        )
                    } else {
                        lbl.isHidden = true
                    }
                }
                cursorRight -= entry.width + 8
            }
            for (idx, col) in columnDefs.enumerated() where idx < columnLabels.count {
                if !visibleIds.contains(col.id) {
                    columnLabels[idx].isHidden = true
                }
            }
            if !visible.isEmpty {
                rightEdge = max(leftX, cursorRight)
            }
        } else if hasFacts {
            let needed = ceil(factsLabel.attributedStringValue.size().width) + 4
            let factsW = min(needed, max(0, (rightLimit - leftX) * 0.45))
            let factsH = max(16, ceil(factsLabel.intrinsicContentSize.height))
            factsLabel.frame = NSRect(x: rightLimit - factsW, y: topY + floor((titleH - factsH) / 2), width: factsW, height: factsH)
            rightEdge = max(leftX, rightLimit - factsW - 10)
        }

        let availTitleAreaW = max(0, rightEdge - leftX)
        if hasChips {
            let chipGap: CGFloat = 8
            let naturalTitleW = ceil(titleLabel.attributedStringValue.size().width) + 4
            let titleW = min(naturalTitleW, availTitleAreaW)
            titleLabel.frame = NSRect(x: leftX, y: topY, width: titleW, height: titleH)
            let chipsX = leftX + titleW + chipGap
            let chipsW = max(0, rightEdge - chipsX)
            if chipsW >= 28 {
                chipsView.isHidden = false
                let chipH: CGFloat = 17
                chipsView.frame = NSRect(x: chipsX, y: topY + floor((titleH - chipH) / 2), width: chipsW, height: chipH)
            } else {
                chipsView.isHidden = true
            }
        } else {
            titleLabel.frame = NSRect(x: leftX, y: topY, width: availTitleAreaW, height: titleH)
        }

        if hasDetail {
            let detH = max(16, ceil(detailLabel.intrinsicContentSize.height))
            detailLabel.frame = NSRect(x: contentLeftX, y: 24, width: max(0, rightLimit - contentLeftX), height: detH)
        }
    }
}
