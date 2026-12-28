import AppKit

// MARK: - Virtualized High-Performance Picker (`omp -r`, `/model`, `/resume`, autocomplete)

@MainActor
final class TspPickerView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    enum Entry {
        case group(label: String, count: Int?)
        case item(id: TspValue, item: TspValue, hasDetail: Bool)
    }

    var onFocusTerminal: (() -> Void)?
    var onAction: ((String) -> Void)?
    var onSelect: ((TspValue) -> Void)?
    var onActivate: ((TspValue) -> Void)?

    private(set) var entries: [Entry] = []
    private var rowByItemId: [TspValue: Int] = [:]
    private var selectedVal: TspValue?
    private var columns: [String] = []
    private var sans: Bool = true
    private var isScreen: Bool = false
    private var isCaretAnchored: Bool = false
    private var isSnug: Bool = false
    private var rowInsetX: CGFloat = 16
    private var fitsContent = false
    private var isQuestion = false
    private var closeAction: String = "close"

    // Diff signatures so arrow-key navigation skips all view/table rebuilds (O(1) per keystroke).
    private var lastItemsProp: TspValue?
    private var lastOrderProp: TspValue?
    private var lastColumnsProp: [String] = []
    private var lastChipsSignature: String = ""
    private var lastConfirmSignature: String = ""
    private var lastActionsSignature: String = ""
    private var lastPreviewSignature: String = ""
    private var lastSans: Bool?

    // Persistent view hierarchy (built once, updated in-place).
    private let headerStack = NSStackView()
    private let titleRow = NSStackView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    /// A query-less sheet (a hook's question): the title wraps whole, the subtitle on its lines under it.
    private let questionLabel = NSTextField(wrappingLabelWithString: "")
    private let countLabel = NSTextField(labelWithString: "")
    private let closeBtn = TspInteractiveBox()
    private let searchBox = FlippedView()
    private let searchLabel = NSTextField(labelWithString: "")
    private let chipsScroll = NSScrollView()
    private let chipsRow = NSStackView()
    private let confirmBox = FlippedView()
    private let confirmLabel = NSTextField(labelWithString: "")
    private let confirmBtn = TspInteractiveBox()
    private let confirmBtnLabel = NSTextField(labelWithString: "")
    private var confirmAction: String = "confirm"
    private let topDivider = NSView()

    private let bodyView = FlippedView()
    let tableScroll = NSScrollView()
    let tableView = NSTableView()
    private let emptyLabel = NSTextField(labelWithString: "")
    private let vertRule = NSView()
    private let previewScroll = NSScrollView()
    private let previewDoc = FlippedView()
    private let previewStack = NSStackView()
    private var bodyConstraints: [NSLayoutConstraint] = []
    private var rootConstraints: [NSLayoutConstraint] = []
    private var showingSidePreview = false
    private var showingFooter = false
    /// `TspPalette.sizeBump` at the last `update`, reapplied when the table lazily builds rows.
    private var sizeBump = TspPalette.sizeBump

    private let bottomDivider = NSView()
    private let footerBar = NSStackView()

    private static let rowCellId = NSUserInterfaceItemIdentifier("TspPickerRowCell")
    private static let groupCellId = NSUserInterfaceItemIdentifier("TspPickerGroupCell")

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
        // Header
        headerStack.translatesAutoresizingMaskIntoConstraints = false
        headerStack.orientation = .vertical
        headerStack.alignment = .leading
        headerStack.spacing = 8
        headerStack.edgeInsets = NSEdgeInsets(top: 12, left: 16, bottom: 10, right: 16)
        headerStack.setClippingResistancePriority(.init(1), for: .horizontal)
        headerStack.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        headerStack.setContentHuggingPriority(.required, for: .vertical)

        titleRow.translatesAutoresizingMaskIntoConstraints = false
        titleRow.orientation = .horizontal
        titleRow.alignment = .centerY
        titleRow.spacing = 8
        titleRow.setClippingResistancePriority(.init(1), for: .horizontal)

        configureLabel(titleLabel)
        configureLabel(subtitleLabel)
        configureLabel(countLabel)
        countLabel.setContentHuggingPriority(.required, for: .horizontal)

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
        closeBtn.addSubview(closeLbl)
        NSLayoutConstraint.activate([
            closeLbl.leadingAnchor.constraint(equalTo: closeBtn.leadingAnchor, constant: 6),
            closeLbl.trailingAnchor.constraint(equalTo: closeBtn.trailingAnchor, constant: -6),
            closeLbl.topAnchor.constraint(equalTo: closeBtn.topAnchor, constant: 2),
            closeLbl.bottomAnchor.constraint(equalTo: closeBtn.bottomAnchor, constant: -2),
        ])

        titleRow.addArrangedSubview(titleLabel)
        titleRow.addArrangedSubview(subtitleLabel)
        titleRow.addArrangedSubview(titleSpacer)
        titleRow.addArrangedSubview(countLabel)
        titleRow.addArrangedSubview(closeBtn)
        headerStack.addArrangedSubview(titleRow)
        titleRow.widthAnchor.constraint(equalTo: headerStack.widthAnchor, constant: -32).isActive = true

        questionLabel.translatesAutoresizingMaskIntoConstraints = false
        questionLabel.isSelectable = true
        questionLabel.drawsBackground = false
        questionLabel.isBordered = false
        questionLabel.isHidden = true
        questionLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        questionLabel.setContentHuggingPriority(.required, for: .vertical)
        headerStack.addArrangedSubview(questionLabel)
        questionLabel.widthAnchor.constraint(equalTo: headerStack.widthAnchor, constant: -32).isActive = true

        // Search display box
        searchBox.translatesAutoresizingMaskIntoConstraints = false
        searchBox.wantsLayer = true
        searchBox.layer?.backgroundColor = TspPalette.editorBg.cgColor
        searchBox.layer?.cornerRadius = 6
        searchBox.layer?.borderWidth = 1
        searchBox.layer?.borderColor = TspPalette.border.cgColor
        configureLabel(searchLabel)
        searchBox.addSubview(searchLabel)
        NSLayoutConstraint.activate([
            searchLabel.leadingAnchor.constraint(equalTo: searchBox.leadingAnchor, constant: 10),
            searchLabel.trailingAnchor.constraint(equalTo: searchBox.trailingAnchor, constant: -10),
            searchLabel.topAnchor.constraint(equalTo: searchBox.topAnchor, constant: 6),
            searchLabel.bottomAnchor.constraint(equalTo: searchBox.bottomAnchor, constant: -6),
        ])
        headerStack.addArrangedSubview(searchBox)
        searchBox.widthAnchor.constraint(equalTo: headerStack.widthAnchor, constant: -32).isActive = true

        // Tabs / scopes row wrapped in a borderless horizontal scroller so narrow popups never overflow.
        chipsRow.translatesAutoresizingMaskIntoConstraints = false
        chipsRow.orientation = .horizontal
        chipsRow.alignment = .centerY
        chipsRow.spacing = 6
        chipsRow.setContentHuggingPriority(.required, for: .vertical)

        chipsScroll.identifier = NSUserInterfaceItemIdentifier(ViewLayoutAudit.horizontalScrollExemptIdentifier)
        chipsScroll.translatesAutoresizingMaskIntoConstraints = false
        chipsScroll.drawsBackground = false
        chipsScroll.borderType = .noBorder
        chipsScroll.hasHorizontalScroller = false
        chipsScroll.hasVerticalScroller = false
        chipsScroll.documentView = chipsRow
        chipsScroll.isHidden = true
        chipsScroll.heightAnchor.constraint(equalToConstant: 26).isActive = true
        headerStack.addArrangedSubview(chipsScroll)
        chipsScroll.widthAnchor.constraint(equalTo: headerStack.widthAnchor, constant: -32).isActive = true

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
        NSLayoutConstraint.activate([
            confirmBtnLabel.leadingAnchor.constraint(equalTo: confirmBtn.leadingAnchor, constant: 8),
            confirmBtnLabel.trailingAnchor.constraint(equalTo: confirmBtn.trailingAnchor, constant: -8),
            confirmBtnLabel.topAnchor.constraint(equalTo: confirmBtn.topAnchor, constant: 3),
            confirmBtnLabel.bottomAnchor.constraint(equalTo: confirmBtn.bottomAnchor, constant: -3),
            confirmLabel.leadingAnchor.constraint(equalTo: confirmBox.leadingAnchor, constant: 10),
            confirmLabel.topAnchor.constraint(equalTo: confirmBox.topAnchor, constant: 6),
            confirmLabel.bottomAnchor.constraint(equalTo: confirmBox.bottomAnchor, constant: -6),
            confirmLabel.trailingAnchor.constraint(lessThanOrEqualTo: confirmBtn.leadingAnchor, constant: -10),
            confirmBtn.trailingAnchor.constraint(equalTo: confirmBox.trailingAnchor, constant: -8),
            confirmBtn.centerYAnchor.constraint(equalTo: confirmBox.centerYAnchor),
        ])
        headerStack.addArrangedSubview(confirmBox)
        confirmBox.widthAnchor.constraint(equalTo: headerStack.widthAnchor, constant: -32).isActive = true

        // Dividers
        for div in [topDivider, bottomDivider, vertRule] {
            div.translatesAutoresizingMaskIntoConstraints = false
            div.wantsLayer = true
            div.layer?.backgroundColor = TspPalette.borderMuted.cgColor
        }
        topDivider.heightAnchor.constraint(equalToConstant: 1).isActive = true
        bottomDivider.heightAnchor.constraint(equalToConstant: 1).isActive = true

        // Body: virtualized NSTableView + optional side preview
        bodyView.translatesAutoresizingMaskIntoConstraints = false
        bodyView.setContentHuggingPriority(.init(1), for: .vertical)
        bodyView.setContentCompressionResistancePriority(.init(1), for: .vertical)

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
        tableScroll.setContentHuggingPriority(.init(1), for: .vertical)
        tableScroll.setContentCompressionResistancePriority(.init(1), for: .vertical)

        configureLabel(emptyLabel, wraps: true)
        emptyLabel.isHidden = true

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
        previewStack.spacing = 10
        previewStack.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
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

        bodyView.addSubview(tableScroll)
        bodyView.addSubview(emptyLabel)
        NSLayoutConstraint.activate([
            emptyLabel.leadingAnchor.constraint(equalTo: bodyView.leadingAnchor, constant: 16),
            emptyLabel.trailingAnchor.constraint(lessThanOrEqualTo: bodyView.trailingAnchor, constant: -16),
            emptyLabel.topAnchor.constraint(equalTo: bodyView.topAnchor, constant: 16),
        ])

        // Footer action bar
        footerBar.translatesAutoresizingMaskIntoConstraints = false
        footerBar.orientation = .horizontal
        footerBar.alignment = .centerY
        footerBar.spacing = 8
        footerBar.edgeInsets = NSEdgeInsets(top: 8, left: 16, bottom: 8, right: 16)
        footerBar.setClippingResistancePriority(.init(1), for: .horizontal)
        footerBar.setContentHuggingPriority(.required, for: .vertical)

        addSubview(headerStack)
        addSubview(topDivider)
        addSubview(bodyView)
        addSubview(bottomDivider)
        addSubview(footerBar)
        rebuildBodyLayout(showSidePreview: false)
        rebuildRootLayout(showFooter: false)
    }

    override func layout() {
        let questionWidth = max(1, bounds.width - 32)
        if !questionLabel.isHidden, abs(questionLabel.preferredMaxLayoutWidth - questionWidth) > 0.5 {
            questionLabel.preferredMaxLayoutWidth = questionWidth
        }
        super.layout()
        let targetColW = max(1, tableScroll.contentView.bounds.width)
        if let col = tableView.tableColumns.first, abs(col.width - targetColW) > 0.5 {
            col.width = targetColW
        }
    }

    private func rebuildBodyLayout(showSidePreview: Bool) {
        NSLayoutConstraint.deactivate(bodyConstraints)
        bodyConstraints.removeAll()
        showingSidePreview = showSidePreview
        if showSidePreview {
            if vertRule.superview == nil { bodyView.addSubview(vertRule) }
            if previewScroll.superview == nil { bodyView.addSubview(previewScroll) }
            let pvWidth = previewScroll.widthAnchor.constraint(equalTo: bodyView.widthAnchor, multiplier: 0.38)
            pvWidth.priority = .defaultHigh
            bodyConstraints = [
                tableScroll.leadingAnchor.constraint(equalTo: bodyView.leadingAnchor),
                tableScroll.topAnchor.constraint(equalTo: bodyView.topAnchor),
                tableScroll.bottomAnchor.constraint(equalTo: bodyView.bottomAnchor),
                tableScroll.trailingAnchor.constraint(equalTo: vertRule.leadingAnchor),
                vertRule.widthAnchor.constraint(equalToConstant: 1),
                vertRule.topAnchor.constraint(equalTo: bodyView.topAnchor),
                vertRule.bottomAnchor.constraint(equalTo: bodyView.bottomAnchor),
                vertRule.trailingAnchor.constraint(equalTo: previewScroll.leadingAnchor),
                previewScroll.trailingAnchor.constraint(equalTo: bodyView.trailingAnchor),
                previewScroll.topAnchor.constraint(equalTo: bodyView.topAnchor),
                previewScroll.bottomAnchor.constraint(equalTo: bodyView.bottomAnchor),
                pvWidth,
                previewScroll.widthAnchor.constraint(lessThanOrEqualToConstant: 380),
            ]
        } else {
            vertRule.removeFromSuperview()
            previewScroll.removeFromSuperview()
            bodyConstraints = [
                tableScroll.leadingAnchor.constraint(equalTo: bodyView.leadingAnchor),
                tableScroll.trailingAnchor.constraint(equalTo: bodyView.trailingAnchor),
                tableScroll.topAnchor.constraint(equalTo: bodyView.topAnchor),
                tableScroll.bottomAnchor.constraint(equalTo: bodyView.bottomAnchor),
            ]
        }
        NSLayoutConstraint.activate(bodyConstraints)
    }

    private func rebuildRootLayout(showFooter: Bool) {
        NSLayoutConstraint.deactivate(rootConstraints)
        rootConstraints.removeAll()
        showingFooter = showFooter
        bottomDivider.isHidden = !showFooter
        footerBar.isHidden = !showFooter
        if showFooter {
            rootConstraints = [
                headerStack.leadingAnchor.constraint(equalTo: leadingAnchor),
                headerStack.trailingAnchor.constraint(equalTo: trailingAnchor),
                headerStack.topAnchor.constraint(equalTo: topAnchor),
                topDivider.leadingAnchor.constraint(equalTo: leadingAnchor),
                topDivider.trailingAnchor.constraint(equalTo: trailingAnchor),
                topDivider.topAnchor.constraint(equalTo: headerStack.bottomAnchor),
                bodyView.leadingAnchor.constraint(equalTo: leadingAnchor),
                bodyView.trailingAnchor.constraint(equalTo: trailingAnchor),
                bodyView.topAnchor.constraint(equalTo: topDivider.bottomAnchor),
                bodyView.bottomAnchor.constraint(equalTo: bottomDivider.topAnchor),
                bottomDivider.leadingAnchor.constraint(equalTo: leadingAnchor),
                bottomDivider.trailingAnchor.constraint(equalTo: trailingAnchor),
                bottomDivider.bottomAnchor.constraint(equalTo: footerBar.topAnchor),
                footerBar.leadingAnchor.constraint(equalTo: leadingAnchor),
                footerBar.trailingAnchor.constraint(equalTo: trailingAnchor),
                footerBar.bottomAnchor.constraint(equalTo: bottomAnchor),
            ]
        } else {
            rootConstraints = [
                headerStack.leadingAnchor.constraint(equalTo: leadingAnchor),
                headerStack.trailingAnchor.constraint(equalTo: trailingAnchor),
                headerStack.topAnchor.constraint(equalTo: topAnchor),
                topDivider.leadingAnchor.constraint(equalTo: leadingAnchor),
                topDivider.trailingAnchor.constraint(equalTo: trailingAnchor),
                topDivider.topAnchor.constraint(equalTo: headerStack.bottomAnchor),
                bodyView.leadingAnchor.constraint(equalTo: leadingAnchor),
                bodyView.trailingAnchor.constraint(equalTo: trailingAnchor),
                bodyView.topAnchor.constraint(equalTo: topDivider.bottomAnchor),
                bodyView.bottomAnchor.constraint(equalTo: bottomAnchor),
            ]
        }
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
        let newIsScreen = !surface.drawsInline || node.props["size"]?.stringValue == "screen"
        let newIsCaret = node.props["anchor"]?["caret"] != nil
        let newIsSnug = newIsCaret || (node.props["density"]?.stringValue == "snug")
        let snugChanged = (newIsSnug != isSnug)
        isScreen = newIsScreen
        isCaretAnchored = newIsCaret
        isSnug = newIsSnug
        layer?.backgroundColor = (newIsScreen ? TspPalette.canvasBg : TspPalette.overlayBg).cgColor
        if newIsScreen {
            layer?.cornerRadius = 0
            layer?.borderWidth = 0
        } else {
            layer?.cornerRadius = 10
            layer?.borderWidth = 1
            layer?.borderColor = TspPalette.borderAccent.cgColor
        }

        // 1. Header text (compact for caret-anchored popups like `@` mention picker)
        let title = node.props["title"]?.stringValue ?? ""
        titleLabel.isHidden = title.isEmpty
        if !title.isEmpty && titleLabel.stringValue != title {
            titleLabel.font = TspPalette.bodyFont(sans: sans, size: 15)
            titleLabel.textColor = TspPalette.fg
            titleLabel.stringValue = title
        }
        let subtitle = node.props["subtitle"]?.stringValue ?? ""
        subtitleLabel.isHidden = subtitle.isEmpty
        if !subtitle.isEmpty && subtitleLabel.stringValue != subtitle {
            subtitleLabel.font = TspPalette.bodyFont(sans: sans, size: 13)
            subtitleLabel.textColor = TspPalette.dim
            subtitleLabel.stringValue = subtitle
        }
        titleRow.isHidden = newIsCaret && title.isEmpty && subtitle.isEmpty

        // No `query` (as opposed to an empty one): nothing to search, the head is the question.
        isQuestion = !newIsCaret && !newIsScreen && node.props["query"]?.stringValue == nil
            && (node.props["size"]?.stringValue ?? "md") == "md"
            && node.props["preview"]?.stringValue != "side"
            && !(title.isEmpty && subtitle.isEmpty)
        questionLabel.isHidden = !isQuestion
        if isQuestion {
            titleRow.isHidden = true
            let text = NSMutableAttributedString(string: title, attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 15, weight: .medium),
                .foregroundColor: TspPalette.fg,
            ])
            if !subtitle.isEmpty {
                let para = NSMutableParagraphStyle()
                para.paragraphSpacingBefore = 4
                para.lineSpacing = 2
                text.append(NSAttributedString(string: (title.isEmpty ? "" : "\n") + subtitle, attributes: [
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
        let totalCount = node.props["total"]?.intValue ?? itemsArray.count
        let noun = node.props["noun"]?.stringValue ?? "items"
        let countText = totalCount == 1 && noun.hasSuffix("s") ? "1 \(noun.dropLast())" : "\(totalCount) \(noun)"
        if countLabel.stringValue != countText || lastSans != sans {
            countLabel.font = TspPalette.bodyFont(sans: sans, size: 12.5)
            countLabel.textColor = TspPalette.dim
            countLabel.stringValue = countText
        }

        let searchMode = node.props["search"]?.stringValue
        let hideSearchBox = (searchMode == "none") || (newIsCaret && searchMode == "bar") || isQuestion
        searchBox.isHidden = hideSearchBox
        if !hideSearchBox {
            let query = node.props["query"]?.stringValue ?? ""
            let placeholder = node.props["placeholder"]?.stringValue ?? "Search…"
            let searchText = query.isEmpty ? placeholder : query
            let searchColor = query.isEmpty ? TspPalette.dim : TspPalette.fg
            if searchLabel.stringValue != searchText || searchLabel.textColor != searchColor || lastSans != sans {
                searchLabel.font = TspPalette.bodyFont(sans: sans, size: 13.5)
                searchLabel.textColor = searchColor
                searchLabel.stringValue = searchText
            }
        }

        // 2. Tabs / scopes chips (rebuild only when changed)
        let tabItems = node.props["tabs"]?.arrayValue ?? []
        let scopeItems = node.props["scopes"]?.arrayValue ?? []
        let chipsSig = "\(tabItems)|\(scopeItems)|\(String(describing: node.props["tab"]))|\(String(describing: node.props["scope"]))|\(sans)"
        if chipsSig != lastChipsSignature {
            lastChipsSignature = chipsSig
            chipsRow.arrangedSubviews.forEach {
                chipsRow.removeArrangedSubview($0)
                $0.removeFromSuperview()
            }
            if tabItems.isEmpty && scopeItems.isEmpty {
                chipsScroll.isHidden = true
            } else {
                chipsScroll.isHidden = false
                let isTabs = !tabItems.isEmpty
                let source = isTabs ? tabItems : Array(scopeItems.prefix(12))
                let activeVal = isTabs ? node.props["tab"] : node.props["scope"]
                let actKey = isTabs ? "tab" : "scope"
                for item in source {
                    guard let idStr = item["id"]?.stringValue else { continue }
                    let label = item["label"]?.stringValue ?? idStr
                    let count = item["count"]?.intValue
                    let titleText = count.map { "\(label) \($0)" } ?? label
                    let isActive = (activeVal?.stringValue == idStr)
                    let chip = TspInteractiveBox()
                    chip.translatesAutoresizingMaskIntoConstraints = false
                    chip.wantsLayer = true
                    chip.layer?.cornerRadius = 5
                    chip.layer?.backgroundColor = (isActive ? TspPalette.selectedBg : TspPalette.pillBg).cgColor
                    chip.layer?.borderWidth = 1
                    chip.layer?.borderColor = (isActive ? TspPalette.borderAccent : TspPalette.borderMuted).cgColor
                    chip.onFocusTerminal = { [weak self] in self?.onFocusTerminal?() }
                    chip.onClick = { [weak self] _ in
                        self?.onAction?("\(actKey)=\(idStr)")
                    }
                    let chipLbl = NSTextField(labelWithString: titleText)
                    configureLabel(chipLbl)
                    chipLbl.font = TspPalette.bodyFont(sans: sans, size: 11.5, weight: isActive ? .medium : .regular)
                    chipLbl.textColor = isActive ? TspPalette.fg : TspPalette.muted
                    chip.addSubview(chipLbl)
                    NSLayoutConstraint.activate([
                        chipLbl.leadingAnchor.constraint(equalTo: chip.leadingAnchor, constant: 7),
                        chipLbl.trailingAnchor.constraint(equalTo: chip.trailingAnchor, constant: -7),
                        chipLbl.topAnchor.constraint(equalTo: chip.topAnchor, constant: 3),
                        chipLbl.bottomAnchor.constraint(equalTo: chip.bottomAnchor, constant: -3),
                    ])
                    chipsRow.addArrangedSubview(chip)
                }
                chipsRow.layoutSubtreeIfNeeded()
                let fit = chipsRow.fittingSize
                chipsRow.frame = NSRect(x: 0, y: 0, width: max(1, fit.width), height: 26)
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
            } else {
                confirmBox.isHidden = true
            }
        }

        let anyHeaderVisible = !titleRow.isHidden || !questionLabel.isHidden || !searchBox.isHidden
            || !chipsScroll.isHidden || !confirmBox.isHidden
        topDivider.isHidden = !anyHeaderVisible
        headerStack.edgeInsets = !anyHeaderVisible
            ? NSEdgeInsets()
            : (newIsCaret ? NSEdgeInsets(top: 8, left: 10, bottom: 7, right: 10) : NSEdgeInsets(top: 12, left: 16, bottom: 10, right: 16))
        let newRowInsetX: CGFloat = !newIsCaret
            ? 16
            : (anyHeaderVisible ? 10 : TspOptionMenuStyle.rowInsetX)
        let rowInsetChanged = (newRowInsetX != rowInsetX)
        rowInsetX = newRowInsetX

        // 4. Footer actions (rebuild only when changed)
        let actionDefs = node.props["actions"]?.arrayValue ?? []
        let actionsSig = "\(actionDefs)|\(sans)"
        if actionsSig != lastActionsSignature {
            lastActionsSignature = actionsSig
            footerBar.arrangedSubviews.forEach {
                footerBar.removeArrangedSubview($0)
                $0.removeFromSuperview()
            }
            let showFooter = !actionDefs.isEmpty
            if showFooter != showingFooter {
                rebuildRootLayout(showFooter: showFooter)
            }
            if showFooter {
                let leadingActs = actionDefs.filter { $0["end"]?.boolValue != true }
                let trailingActs = actionDefs.filter { $0["end"]?.boolValue == true }
                func makePill(_ act: TspValue) -> NSView? {
                    guard let actId = act["id"]?.stringValue,
                          let label = act["label"]?.stringValue else { return nil }
                    let isPrimary = act["primary"]?.boolValue == true
                    let keys = (act["keys"]?.arrayValue?.compactMap(\.stringValue) ?? []).joined(separator: " ")
                    let text = keys.isEmpty ? label : "\(label)  \(keys)"
                    let pill = TspInteractiveBox()
                    pill.translatesAutoresizingMaskIntoConstraints = false
                    pill.wantsLayer = true
                    pill.layer?.cornerRadius = 5
                    pill.layer?.backgroundColor = (isPrimary ? TspPalette.selectedBg : TspPalette.pillBg).cgColor
                    pill.layer?.borderWidth = 1
                    pill.layer?.borderColor = (isPrimary ? TspPalette.borderAccent : TspPalette.borderMuted).cgColor
                    pill.onFocusTerminal = { [weak self] in self?.onFocusTerminal?() }
                    pill.onClick = { [weak self] _ in
                        self?.onAction?(actId)
                    }
                    let lbl = NSTextField(labelWithString: text)
                    configureLabel(lbl)
                    lbl.font = TspPalette.bodyFont(sans: sans, size: 12)
                    lbl.textColor = isPrimary ? TspPalette.fg : TspPalette.muted
                    pill.addSubview(lbl)
                    NSLayoutConstraint.activate([
                        lbl.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 8),
                        lbl.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -8),
                        lbl.topAnchor.constraint(equalTo: pill.topAnchor, constant: 3),
                        lbl.bottomAnchor.constraint(equalTo: pill.bottomAnchor, constant: -3),
                    ])
                    return pill
                }
                for act in leadingActs {
                    if let p = makePill(act) { footerBar.addArrangedSubview(p) }
                }
                let spacer = NSView()
                spacer.translatesAutoresizingMaskIntoConstraints = false
                spacer.setContentHuggingPriority(.init(1), for: .horizontal)
                spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
                spacer.heightAnchor.constraint(equalToConstant: 0).isActive = true
                footerBar.addArrangedSubview(spacer)
                for act in trailingActs {
                    if let p = makePill(act) { footerBar.addArrangedSubview(p) }
                }
            }
        }

        // 5. Optional side preview pane (rebuild only when preview children change)
        let previewChildren = node.children.compactMap { doc.node($0) }.filter { !$0.isHidden }
        let showSidePreview = (node.props["preview"]?.stringValue == "side") && !previewChildren.isEmpty
        if showSidePreview != showingSidePreview {
            rebuildBodyLayout(showSidePreview: showSidePreview)
        }
        fitsContent = !newIsScreen && !newIsCaret && !showSidePreview
            && (node.props["size"]?.stringValue ?? "md") == "md"
        if showSidePreview {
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
                    cv.widthAnchor.constraint(equalTo: previewStack.widthAnchor, constant: -28).isActive = true
                }
            }
        } else {
            lastPreviewSignature = ""
        }

        // 6. Virtualized item list — O(1) selection-only fast path vs reloadData on list changes
        let orderProp = node.props["order"]
        let newColumns = (node.props["columns"]?.arrayValue ?? []).compactMap { $0["id"]?.stringValue }
        let newSelected = node.props["selected"]
        let stateStr = node.props["state"]?.stringValue
        let dataChanged = (itemsProp != lastItemsProp)
            || (orderProp != lastOrderProp)
            || (newColumns != lastColumnsProp)
            || (lastSans != sans)
            || snugChanged
            || rowInsetChanged

        lastSans = sans
        let oldSelected = selectedVal
        selectedVal = newSelected

        if dataChanged || (entries.isEmpty && stateStr == "loading") {
            lastItemsProp = itemsProp
            lastOrderProp = orderProp
            lastColumnsProp = newColumns
            columns = newColumns
            rebuildEntries(itemsArray: itemsArray, orderArr: orderProp?.arrayValue)

            let emptyText: String
            if stateStr == "loading" {
                emptyText = "Loading…"
            } else {
                emptyText = node.props["message"]?.stringValue ?? node.props["empty"]?.stringValue ?? "No matching items"
            }
            emptyLabel.isHidden = !entries.isEmpty
            tableScroll.isHidden = entries.isEmpty
            if entries.isEmpty {
                emptyLabel.font = TspPalette.bodyFont(sans: sans, size: 13)
                emptyLabel.textColor = TspPalette.dim
                emptyLabel.stringValue = emptyText
            }
            tableView.reloadData()
            if let newSelected, let selRow = rowByItemId[newSelected] {
                tableView.scrollRowToVisible(selRow)
            } else if !entries.isEmpty {
                tableView.scrollRowToVisible(0)
            }
            if isCaretAnchored {
                invalidateIntrinsicContentSize()
            }
        } else if oldSelected != newSelected {
            // O(1) arrow-key fast path: update ONLY the 2 visible row cells & scroll selection into view.
            if let oldSelected, let oldRow = rowByItemId[oldSelected],
               let oldCell = tableView.view(atColumn: 0, row: oldRow, makeIfNecessary: false) as? TspPickerRowCell {
                oldCell.setSelected(false)
            }
            if let newSelected, let newRow = rowByItemId[newSelected] {
                if let newCell = tableView.view(atColumn: 0, row: newRow, makeIfNecessary: false) as? TspPickerRowCell {
                    newCell.setSelected(true)
                }
                tableView.scrollRowToVisible(newRow)
            }
        }
    }

    private func rebuildEntries(itemsArray: [TspValue], orderArr: [TspValue]?) {
        var newEntries: [Entry] = []
        var newMap: [TspValue: Int] = [:]
        if let orderArr, !orderArr.isEmpty {
            var itemById: [String: TspValue] = [:]
            itemById.reserveCapacity(itemsArray.count)
            for item in itemsArray {
                if let idStr = item["id"]?.stringValue {
                    itemById[idStr] = item
                }
            }
            newEntries.reserveCapacity(orderArr.count)
            newMap.reserveCapacity(itemsArray.count)
            for entry in orderArr {
                if let idStr = entry.stringValue, let item = itemById[idStr] {
                    let idVal: TspValue = .string(idStr)
                    let detail = item["detail"]?.stringValue ?? item["desc"]?.stringValue ?? ""
                    newMap[idVal] = newEntries.count
                    newEntries.append(.item(id: idVal, item: item, hasDetail: !detail.isEmpty))
                } else if let obj = entry.objectValue, obj["group"] != nil {
                    newEntries.append(.group(label: obj["label"]?.stringValue ?? "", count: obj["count"]?.intValue))
                }
            }
        } else {
            newEntries.reserveCapacity(itemsArray.count)
            newMap.reserveCapacity(itemsArray.count)
            for (idx, item) in itemsArray.enumerated() {
                let idVal = item["id"] ?? item["value"] ?? .number(Double(idx))
                let detail = item["detail"]?.stringValue ?? item["desc"]?.stringValue ?? ""
                newMap[idVal] = newEntries.count
                newEntries.append(.item(id: idVal, item: item, hasDetail: !detail.isEmpty))
            }
        }
        // Guard against a stale `order` array whose IDs don't match newly updated `items`.
        if newEntries.isEmpty && !itemsArray.isEmpty {
            for (idx, item) in itemsArray.enumerated() {
                let idVal = item["id"] ?? item["value"] ?? .number(Double(idx))
                let detail = item["detail"]?.stringValue ?? item["desc"]?.stringValue ?? ""
                newMap[idVal] = newEntries.count
                newEntries.append(.item(id: idVal, item: item, hasDetail: !detail.isEmpty))
            }
        }
        entries = newEntries
        rowByItemId = newMap
    }

    /// The height a content-fitted sheet needs at `width` (head, rows, footer); nil for sheets that
    /// take their full size (screen, side preview, caret popups).
    func fittingHeight(forWidth width: CGFloat) -> CGFloat? {
        guard fitsContent else { return nil }
        if !questionLabel.isHidden {
            questionLabel.preferredMaxLayoutWidth = max(1, width - 32)
        }
        let anyHeaderVisible = !topDivider.isHidden
        let header = anyHeaderVisible ? headerStack.fittingSize.height + 1 : 0
        let list = entries.isEmpty ? 56 : totalRowsHeight() + 8
        let footer = showingFooter ? 1 + footerBar.fittingSize.height : 0
        return ceil(header + list + footer)
    }

    private func totalRowsHeight() -> CGFloat {
        var total: CGFloat = 0
        for entry in entries {
            switch entry {
            case .group: total += isSnug ? 22 : 26
            case let .item(_, _, hasDetail):
                total += isSnug ? 30 : (hasDetail ? 48 : 32)
            }
        }
        return total
    }

    // MARK: NSTableViewDataSource / NSTableViewDelegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        entries.count
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        guard entries.indices.contains(row) else { return isSnug ? 30 : 32 }
        switch entries[row] {
        case .group: return isSnug ? 22 : 26
        case let .item(_, _, hasDetail):
            return isSnug ? 30 : (hasDetail ? 48 : 32)
        }
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        TspPalette.withSizeBump(sizeBump) { rowView(row: row) }
    }

    private func rowView(row: Int) -> NSView? {
        guard entries.indices.contains(row) else { return nil }
        switch entries[row] {
        case let .group(label, count):
            let cell = (tableView.makeView(withIdentifier: Self.groupCellId, owner: self) as? TspPickerGroupCell)
                ?? TspPickerGroupCell(identifier: Self.groupCellId)
            cell.configure(text: count.map { "\(label) · \($0)" } ?? label, sans: sans, insetX: rowInsetX)
            return cell

        case let .item(itemId, item, _):
            let cell = (tableView.makeView(withIdentifier: Self.rowCellId, owner: self) as? TspPickerRowCell)
                ?? TspPickerRowCell(identifier: Self.rowCellId)
            let isSelected = (selectedVal == itemId) || (item["selected"]?.boolValue == true)
            cell.configure(item: item, columns: columns, sans: sans, isSelected: isSelected, snug: isSnug, insetX: rowInsetX)
            return cell
        }
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        false
    }

    @objc private func handleTableSingleClick() {
        onFocusTerminal?()
        let row = tableView.clickedRow
        guard entries.indices.contains(row) else { return }
        guard case let .item(itemId, _, _) = entries[row] else { return }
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
        guard case let .item(itemId, _, _) = entries[row] else { return }
        onActivate?(itemId)
    }
}

@MainActor
private final class TspPickerGroupCell: NSView {
    private let label = NSTextField(labelWithString: "")
    private var insetX: CGFloat = 16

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

    func configure(text: String, sans: Bool, insetX: CGFloat) {
        self.insetX = insetX
        label.font = TspPalette.bodyFont(sans: sans, size: 11.5)
        label.textColor = TspPalette.dim
        label.stringValue = text
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let textX = insetX + 8
        label.frame = NSRect(
            x: textX,
            y: 7,
            width: max(0, bounds.width - textX * 2),
            height: 16
        )
    }
}

@MainActor
private final class TspPickerRowCell: NSView {
    private let highlightBox = NSView()
    private let selectionBar = NSView()
    private let iconView = NSImageView()
    private let dotView = NSView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let factsLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")
    private var hasIcon = false
    private var hasDot = false
    private var hasFacts = false
    private var hasDetail = false
    private var isSnug = false
    private var insetX: CGFloat = 16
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

        for lbl in [titleLabel, factsLabel, detailLabel] {
            lbl.isEditable = false
            lbl.isSelectable = false
            lbl.drawsBackground = false
            lbl.isBordered = false
            lbl.lineBreakMode = .byTruncatingTail
            lbl.maximumNumberOfLines = 1
            addSubview(lbl)
        }
        factsLabel.alignment = .right
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func setSelected(_ selected: Bool) {
        highlightBox.layer?.backgroundColor = (selected ? TspPalette.selectedBg : .clear).cgColor
        selectionBar.isHidden = !selected
        if let iconName = currentIconName {
            iconView.contentTintColor = TspPalette.iconTint(forIcon: iconName, isSelected: selected)
            selectionBar.layer?.backgroundColor = (iconName == "skill" ? TspPalette.skill : TspPalette.accent).cgColor
        } else {
            selectionBar.layer?.backgroundColor = TspPalette.accent.cgColor
        }
    }

    func configure(item: TspValue, columns: [String], sans: Bool, isSelected: Bool, snug: Bool = false, insetX: CGFloat = 16) {
        isSnug = snug
        self.insetX = insetX
        currentIconName = item["icon"]?.stringValue
        setSelected(isSelected)

        if let iconName = currentIconName,
           let sym = TspPalette.symbolName(forIcon: iconName),
           let baseImg = NSImage(systemSymbolName: sym, accessibilityDescription: iconName) {
            let cfg = NSImage.SymbolConfiguration(pointSize: snug ? 12.5 : 13, weight: .regular)
            iconView.image = baseImg.withSymbolConfiguration(cfg) ?? baseImg
            iconView.contentTintColor = TspPalette.iconTint(forIcon: iconName, isSelected: isSelected)
            iconView.isHidden = false
            hasIcon = true
        } else {
            iconView.isHidden = true
            hasIcon = false
        }

        if let dotTone = item["dot"]?.stringValue, !dotTone.isEmpty {
            hasDot = true
            dotView.isHidden = false
            dotView.layer?.backgroundColor = TspPalette.color(forTone: dotTone).cgColor
        } else {
            hasDot = false
            dotView.isHidden = true
        }

        let isMono = item["mono"]?.boolValue == true
        let baseFontSize: CGFloat = snug ? 13 : 13.5
        let baseFont = isMono
            ? TspPalette.monoFont(size: snug ? 12.5 : 13)
            : TspPalette.bodyFont(sans: sans, size: baseFontSize)

        let titleAttr: NSMutableAttributedString
        if let spans = item["label"]?.arrayValue {
            titleAttr = NSMutableAttributedString(attributedString: TspTextFormatter.attributedString(forSpans: spans, sans: sans, baseSize: baseFontSize))
        } else {
            let text = item["label"]?.stringValue ?? item.stringValue ?? ""
            titleAttr = NSMutableAttributedString(attributedString: TspTextFormatter.attributedStringReplacingAttachmentGlyphs(
                text,
                attributes: [
                    .font: baseFont,
                    .foregroundColor: TspPalette.fg,
                ],
                font: baseFont
            ))
        }
        for badge in item["badges"]?.arrayValue ?? [] {
            if let bText = badge["text"]?.stringValue, !bText.isEmpty {
                titleAttr.append(NSAttributedString(string: "  \(bText)", attributes: [
                    .font: TspPalette.bodyFont(sans: sans, size: 11),
                    .foregroundColor: TspPalette.muted,
                ]))
            }
        }
        let detailText = item["detail"]?.stringValue ?? item["desc"]?.stringValue ?? ""
        if snug && !detailText.isEmpty {
            titleAttr.append(NSAttributedString(string: "  \(detailText)", attributes: [
                .font: TspPalette.bodyFont(sans: sans, size: 12),
                .foregroundColor: TspPalette.dim,
            ]))
            hasDetail = false
            detailLabel.isHidden = true
        } else if !detailText.isEmpty {
            hasDetail = true
            detailLabel.isHidden = false
            detailLabel.font = TspPalette.bodyFont(sans: sans, size: 12)
            detailLabel.textColor = TspPalette.muted
            detailLabel.stringValue = detailText
        } else {
            hasDetail = false
            detailLabel.isHidden = true
        }
        titleLabel.attributedStringValue = titleAttr

        if let factsObj = item["facts"]?.objectValue {
            let keys = columns.isEmpty ? Array(factsObj.keys.sorted()) : columns
            let pieces = keys.compactMap { factsObj[$0]?.stringValue }.filter { !$0.isEmpty }
            if !pieces.isEmpty {
                hasFacts = true
                factsLabel.isHidden = false
                factsLabel.font = TspPalette.bodyFont(sans: sans, size: 11.5)
                factsLabel.textColor = TspPalette.dim
                factsLabel.stringValue = pieces.joined(separator: "  ·  ")
            } else {
                hasFacts = false
                factsLabel.isHidden = true
            }
        } else {
            hasFacts = false
            factsLabel.isHidden = true
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        highlightBox.frame = NSRect(x: insetX, y: 1, width: max(0, w - insetX * 2), height: max(0, h - 2))
        selectionBar.frame = NSRect(x: insetX, y: 6, width: TspOptionMenuStyle.selectionBarWidth, height: max(0, h - 12))

        var leftX: CGFloat = insetX + 8
        let rightLimit: CGFloat = max(leftX, w - insetX - 8)
        let topY: CGFloat = hasDetail ? 6 : floor((h - 18) / 2)

        if hasIcon {
            iconView.frame = NSRect(x: leftX, y: topY + 1, width: TspOptionMenuStyle.iconSize, height: TspOptionMenuStyle.iconSize)
            leftX += TspOptionMenuStyle.iconSlotWidth
        }
        if hasDot {
            dotView.frame = NSRect(x: leftX, y: topY + 6, width: 6, height: 6)
            leftX += 11
        }

        var factsWidth: CGFloat = 0
        if hasFacts {
            let needed = ceil(factsLabel.attributedStringValue.size().width) + 4
            factsWidth = min(needed, max(0, (rightLimit - leftX) * 0.45))
            factsLabel.frame = NSRect(x: rightLimit - factsWidth, y: topY + 1, width: factsWidth, height: 17)
        }

        let titleRight = hasFacts ? max(leftX, rightLimit - factsWidth - 10) : rightLimit
        titleLabel.frame = NSRect(x: leftX, y: topY, width: max(0, titleRight - leftX), height: 19)

        if hasDetail {
            detailLabel.frame = NSRect(x: insetX + 10, y: 26, width: max(0, rightLimit - (insetX + 10)), height: 16)
        }
    }
}
