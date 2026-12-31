import AppKit

/// A selectable server entry in `ConnectToServerWindowController`.
enum ServerInstance: Equatable {
    case peer(MuxPeerHost)
    case ssh(String)

    var title: String {
        switch self {
        case .peer(let peer): return peer.name
        case .ssh(let host): return host
        }
    }

    var identity: String {
        switch self {
        case .peer(let peer): return "peer:\(peer.id)"
        case .ssh(let host): return "ssh:\(host)"
        }
    }

    var symbolName: String {
        switch self {
        case .peer: return "point.3.connected.trianglepath.dotted"
        case .ssh: return "terminal"
        }
    }

    var methodDescription: String {
        switch self {
        case .peer: return "Mesh"
        case .ssh: return "SSH"
        }
    }

    var toolTip: String {
        switch self {
        case .peer(let peer): return "Mesh host \(peer.name) (\(peer.id.prefix(12))…)"
        case .ssh(let host): return "SSH host \(host)"
        }
    }
}

/// Rounded grouped-card container matching macOS System Settings list cards.
@MainActor
private final class ServerListCardView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.borderWidth = 1
        layer?.masksToBounds = true
        updateLayerColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateLayerColors()
    }

    private func updateLayerColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.05).cgColor
            layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.12).cgColor
        }
    }
}

/// Table row displaying connection method icon, optional `⌘1–⌘9` shortcut, instance name,
/// and a subtle inset hairline separator.
@MainActor
private final class ServerInstanceCellView: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("ServerInstanceCell")

    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let shortcutLabel = NSTextField(labelWithString: "")
    private let divider = NSView()
    private var showsDivider = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = Self.identifier

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.imageScaling = .scaleProportionallyDown
        iconView.setContentHuggingPriority(.required, for: .horizontal)
        iconView.setContentCompressionResistancePriority(.required, for: .horizontal)

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = .systemFont(ofSize: NSFont.systemFontSize)
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        shortcutLabel.translatesAutoresizingMaskIntoConstraints = false
        shortcutLabel.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        shortcutLabel.alignment = .left
        shortcutLabel.setContentHuggingPriority(.required, for: .horizontal)
        shortcutLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        divider.translatesAutoresizingMaskIntoConstraints = false
        divider.wantsLayer = true

        addSubview(iconView)
        addSubview(shortcutLabel)
        addSubview(titleLabel)
        addSubview(divider)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 16),
            iconView.heightAnchor.constraint(equalToConstant: 16),

            shortcutLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 8),
            shortcutLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            shortcutLabel.widthAnchor.constraint(equalToConstant: 24),

            titleLabel.leadingAnchor.constraint(equalTo: shortcutLabel.trailingAnchor, constant: 6),
            titleLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),

            divider.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            divider.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            divider.bottomAnchor.constraint(equalTo: bottomAnchor),
            divider.heightAnchor.constraint(equalToConstant: 1),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(item: ServerInstance, shortcut: Int?, showsDivider: Bool) {
        self.showsDivider = showsDivider
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
        iconView.image = NSImage(
            systemSymbolName: item.symbolName,
            accessibilityDescription: item.methodDescription
        )?.withSymbolConfiguration(config)
        titleLabel.stringValue = item.title
        if let shortcut {
            shortcutLabel.stringValue = "⌘\(shortcut)"
            shortcutLabel.isHidden = false
        } else {
            shortcutLabel.stringValue = ""
            shortcutLabel.isHidden = true
        }
        toolTip = item.toolTip
        applyColors()
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { applyColors() }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    private func applyColors() {
        let isRowSelected = (superview as? NSTableRowView)?.isSelected == true
        if backgroundStyle == .emphasized {
            iconView.contentTintColor = .alternateSelectedControlTextColor
            titleLabel.textColor = .alternateSelectedControlTextColor
            shortcutLabel.textColor = .alternateSelectedControlTextColor.withAlphaComponent(0.85)
            divider.isHidden = true
        } else {
            iconView.contentTintColor = .secondaryLabelColor
            titleLabel.textColor = .labelColor
            shortcutLabel.textColor = .secondaryLabelColor
            divider.isHidden = !showsDivider || isRowSelected
            effectiveAppearance.performAsCurrentDrawingAppearance {
                divider.layer?.backgroundColor = NSColor.separatorColor.withAlphaComponent(0.12).cgColor
            }
        }
    }
}

/// Table view that forwards Return/Enter to activate the selected server.
@MainActor
private final class ServerListTableView: NSTableView {
    var onActivateSelected: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        if event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
           event.keyCode == 36 || event.keyCode == 76 {
            onActivateSelected?()
            return
        }
        super.keyDown(with: event)
    }
}

/// Panel that handles `⌘1–⌘9` quick-connect shortcuts regardless of focused control.
@MainActor
private final class ConnectServerPanel: NSPanel {
    var onShortcutDigit: ((Int) -> Bool)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown,
           event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command,
           let chars = event.charactersIgnoringModifiers,
           chars.count == 1,
           let digit = Int(chars),
           (1...9).contains(digit),
           onShortcutDigit?(digit) == true {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// Live-updating `File › Connect to Server…` panel: shows all serving mesh peers and recent SSH
/// hosts in a unified selectable list (`⌘1–⌘9`), an SSH host dropdown + Add button,
/// and Cancel / Connect actions.
@MainActor
final class ConnectToServerWindowController: NSWindowController,
    NSWindowDelegate,
    NSTableViewDataSource,
    NSTableViewDelegate,
    NSComboBoxDelegate,
    NSSearchFieldDelegate
{
    private static let panelWidth: CGFloat = 400
    private static let rowHeight: CGFloat = 30
    private static let minListHeight: CGFloat = 300
    private static let maxListHeight: CGFloat = 330

    private let access = RemoteAccess.shared
    private let recentHostsProvider: () -> [String]
    private let onAddSshHost: (String) -> Void
    private let onConnectPeer: (MuxPeerHost) -> Void
    private let onConnectSsh: (String) -> Void

    let searchField = NSSearchField()
    private let listCard = ServerListCardView()
    private let listScrollView = NSScrollView()
    private var listScrollHeightConstraint: NSLayoutConstraint?
    private let tableView = ServerListTableView()
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let combo = NSComboBox()
    private let addButton = NSButton(title: "Add", target: nil, action: nil)
    private let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
    private let connectButton = NSButton(title: "Connect", target: nil, action: nil)

    private var swarmObserver: NSObjectProtocol?
    private var isReloadingTable = false
    private var userSelectedIdentity: String?
    private var activeQuery = ""
    private var allItems: [ServerInstance] = []
    private var lastActivatedTitle: String?
    private(set) var items: [ServerInstance] = []
    private(set) var renderedPeerTitles: [String] = []
    private(set) var renderedSshTitles: [String] = []

    init(
        recentHosts: @escaping () -> [String],
        onAddSshHost: @escaping (String) -> Void = { _ in },
        onConnectPeer: @escaping (MuxPeerHost) -> Void,
        onConnectSsh: @escaping (String) -> Void
    ) {
        self.recentHostsProvider = recentHosts
        self.onAddSshHost = onAddSshHost
        self.onConnectPeer = onConnectPeer
        self.onConnectSsh = onConnectSsh

        let panel = ConnectServerPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.panelWidth + 40, height: 300),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        panel.title = "Connect to Server"
        panel.isReleasedWhenClosed = false
        super.init(window: panel)
        panel.delegate = self
        panel.onShortcutDigit = { [weak self] digit in
            self?.activateShortcut(digit) ?? false
        }
        buildContent(in: panel)

        swarmObserver = NotificationCenter.default.addObserver(
            forName: RemoteAccess.swarmDidChangeNotification,
            object: access,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.reloadInstances()
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func buildContent(in window: NSWindow) {
        searchField.placeholderString = "Search servers…"
        searchField.sendsSearchStringImmediately = true
        searchField.sendsWholeSearchString = false
        searchField.delegate = self
        searchField.target = self
        searchField.action = #selector(searchFieldAction)
        searchField.widthAnchor.constraint(equalToConstant: Self.panelWidth).isActive = true

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("server"))
        column.width = Self.panelWidth
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.style = .plain
        tableView.backgroundColor = .clear
        tableView.rowHeight = Self.rowHeight
        tableView.intercellSpacing = .zero
        tableView.usesAlternatingRowBackgroundColors = false
        tableView.allowsMultipleSelection = false
        tableView.allowsEmptySelection = false
        tableView.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(tableDoubleClicked)
        tableView.onActivateSelected = { [weak self] in
            self?.connectSelectedRow()
        }

        listScrollView.translatesAutoresizingMaskIntoConstraints = false
        listScrollView.drawsBackground = false
        listScrollView.borderType = .noBorder
        listScrollView.hasVerticalScroller = true
        listScrollView.hasHorizontalScroller = false
        listScrollView.autohidesScrollers = true
        listScrollView.documentView = tableView

        listCard.translatesAutoresizingMaskIntoConstraints = false
        listCard.addSubview(listScrollView)
        let scrollHeight = listCard.heightAnchor.constraint(equalToConstant: Self.minListHeight)
        listScrollHeightConstraint = scrollHeight
        NSLayoutConstraint.activate([
            listCard.widthAnchor.constraint(equalToConstant: Self.panelWidth),
            scrollHeight,
            listScrollView.leadingAnchor.constraint(equalTo: listCard.leadingAnchor),
            listScrollView.trailingAnchor.constraint(equalTo: listCard.trailingAnchor),
            listScrollView.topAnchor.constraint(equalTo: listCard.topAnchor),
            listScrollView.bottomAnchor.constraint(equalTo: listCard.bottomAnchor),
        ])

        statusLabel.textColor = .secondaryLabelColor
        statusLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        statusLabel.widthAnchor.constraint(equalToConstant: Self.panelWidth).isActive = true
        statusLabel.isHidden = true

        combo.isEditable = true
        combo.completes = true
        combo.usesDataSource = false
        combo.placeholderString = "user@hostname"
        combo.numberOfVisibleItems = 12
        combo.delegate = self
        combo.setContentHuggingPriority(.defaultLow, for: .horizontal)
        combo.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        addButton.target = self
        addButton.action = #selector(addSshClicked)
        addButton.setContentHuggingPriority(.required, for: .horizontal)
        addButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        let addRow = NSStackView(views: [combo, addButton])
        addRow.orientation = .horizontal
        addRow.alignment = .centerY
        addRow.spacing = 8
        addRow.widthAnchor.constraint(equalToConstant: Self.panelWidth).isActive = true

        cancelButton.target = self
        cancelButton.action = #selector(cancelClicked)
        cancelButton.keyEquivalent = "\u{1b}"

        connectButton.target = self
        connectButton.action = #selector(connectClicked)
        connectButton.keyEquivalent = "\r"

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let footer = NSStackView(views: [cancelButton, spacer, connectButton])
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.spacing = 8
        footer.widthAnchor.constraint(equalToConstant: Self.panelWidth).isActive = true

        let root = NSStackView(views: [
            searchField,
            listCard,
            statusLabel,
            addRow,
            footer,
        ])
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 10
        root.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)
        window.contentView = root
    }

    func present() {
        userSelectedIdentity = nil
        searchField.stringValue = ""
        activeQuery = ""
        reloadComboItems()
        reloadInstances(preferredIdentity: nil)
        window?.center()
        showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        focusSearchField()
        Task { await access.refreshSwarmStatus(refresh: true) }
    }

    /// Opens the panel offscreen (unordered) for `--no-activate` E2E tests without disturbing the desktop.
    func openForTesting() {
        userSelectedIdentity = nil
        lastActivatedTitle = nil
        searchField.stringValue = ""
        activeQuery = ""
        reloadComboItems()
        reloadInstances(preferredIdentity: nil)
        window?.contentView?.layoutSubtreeIfNeeded()
        focusSearchField()
        Task { await access.refreshSwarmStatus(refresh: true) }
    }

    private func focusSearchField() {
        window?.recalculateKeyViewLoop()
        window?.makeFirstResponder(searchField)
    }

    func currentStateForTesting() -> [String: Any] {
        let selectedRow = tableView.selectedRow
        let selectedTitle = (selectedRow >= 0 && selectedRow < items.count) ? items[selectedRow].title : ""
        return [
            "peers": renderedPeerTitles,
            "ssh_hosts": renderedSshTitles,
            "items": items.map(\.title),
            "selected": selectedTitle,
            "search_query": searchField.stringValue,
            "search_focused": isSearchFocused,
            "last_activated": lastActivatedTitle ?? "",
            "combo_value": combo.stringValue,
            "status": statusLabel.stringValue,
        ]
    }

    func closeForTesting() {
        window?.orderOut(nil)
    }

    static func sortedPeers(_ peers: [MuxPeerHost]) -> [MuxPeerHost] {
        peers.sorted { lhs, rhs in
            let cmp = lhs.name.localizedStandardCompare(rhs.name)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return lhs.id < rhs.id
        }
    }

    static func filterItems(_ all: [ServerInstance], query: String) -> [ServerInstance] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return all }
        let needle = trimmed.lowercased()

        var prefixMatches: [ServerInstance] = []
        var substringMatches: [ServerInstance] = []
        var subsequenceMatches: [ServerInstance] = []

        for item in all {
            let haystack = item.title.lowercased()
            if haystack.hasPrefix(needle) {
                prefixMatches.append(item)
            } else if haystack.contains(needle) {
                substringMatches.append(item)
            } else if isSubsequence(needle, of: haystack) {
                subsequenceMatches.append(item)
            }
        }
        return prefixMatches + substringMatches + subsequenceMatches
    }

    private static func isSubsequence(_ needle: String, of haystack: String) -> Bool {
        var idx = needle.startIndex
        for ch in haystack {
            if ch == needle[idx] {
                idx = needle.index(after: idx)
                if idx == needle.endIndex { return true }
            }
        }
        return false
    }

    private func reloadComboItems() {
        let recent = recentHostsProvider()
        let aliases = SshConfigParser.hostAliases()
        let allHosts = recent + aliases.filter { !recent.contains($0) }
        combo.removeAllItems()
        combo.addItems(withObjectValues: allHosts)
    }

    func reloadInstances(preferredIdentity: String? = nil) {
        let desiredIdentity = preferredIdentity ?? userSelectedIdentity

        let peers = Self.sortedPeers(access.pairedHosts)
        let sshHosts = Array(recentHostsProvider().prefix(9))
        renderedPeerTitles = peers.map(\.name)
        renderedSshTitles = sshHosts

        var nextItems: [ServerInstance] = []
        nextItems.reserveCapacity(peers.count + sshHosts.count)
        nextItems.append(contentsOf: peers.map { .peer($0) })
        nextItems.append(contentsOf: sshHosts.map { .ssh($0) })
        allItems = nextItems

        if access.isSwarmEnabled, let err = access.lastSwarmError, peers.isEmpty {
            statusLabel.stringValue = err
            statusLabel.isHidden = false
        } else {
            statusLabel.stringValue = ""
            statusLabel.isHidden = true
        }

        applyFilter(preferredIdentity: desiredIdentity, resetSelectionToTop: false, resizeWindow: true)
    }

    private func applyFilter(
        preferredIdentity: String? = nil,
        resetSelectionToTop: Bool,
        resizeWindow: Bool = false
    ) {
        let query = searchField.stringValue
        activeQuery = query
        items = Self.filterItems(allItems, query: query)

        if resetSelectionToTop {
            userSelectedIdentity = nil
        }

        isReloadingTable = true
        tableView.reloadData()
        if !items.isEmpty {
            let targetRow: Int
            if resetSelectionToTop {
                targetRow = 0
            } else {
                let desired = preferredIdentity ?? userSelectedIdentity
                targetRow = desired.flatMap { id in items.firstIndex { $0.identity == id } } ?? 0
            }
            tableView.selectRowIndexes(IndexSet(integer: targetRow), byExtendingSelection: false)
            tableView.scrollRowToVisible(targetRow)
        }
        isReloadingTable = false

        if resizeWindow {
            let naturalHeight = CGFloat(allItems.count) * Self.rowHeight
            listScrollHeightConstraint?.constant = min(max(naturalHeight, Self.minListHeight), Self.maxListHeight)
        }

        updateButtons()
        if resizeWindow {
            fitWindow()
            tableView.sizeLastColumnToFit()
            window?.recalculateKeyViewLoop()
        }
    }

    func setSearchQueryForTesting(_ query: String) {
        searchField.stringValue = query
        applyFilter(resetSelectionToTop: true)
    }

    func sendSearchCommandForTesting(_ command: String) -> Bool {
        let selector: Selector
        switch command {
        case "enter": selector = #selector(NSResponder.insertNewline(_:))
        case "down": selector = #selector(NSResponder.moveDown(_:))
        case "up": selector = #selector(NSResponder.moveUp(_:))
        case "escape": selector = #selector(NSResponder.cancelOperation(_:))
        default: return false
        }
        let editor = (window?.fieldEditor(false, for: searchField) as? NSTextView) ?? NSTextView()
        return control(searchField, textView: editor, doCommandBy: selector)
    }

    private func updateButtons() {
        let comboHost = combo.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        addButton.isEnabled = !comboHost.isEmpty
        connectButton.isEnabled = tableView.selectedRow >= 0 || !comboHost.isEmpty
    }

    private func fitWindow() {
        guard let window, let content = window.contentView else { return }
        content.layoutSubtreeIfNeeded()
        window.setContentSize(content.fittingSize)
    }

    private func activateItem(_ item: ServerInstance) {
        lastActivatedTitle = item.title
        window?.close()
        switch item {
        case .peer(let peer): onConnectPeer(peer)
        case .ssh(let host): onConnectSsh(host)
        }
    }

    private func activateShortcut(_ digit: Int) -> Bool {
        let index = digit - 1
        guard index >= 0, index < items.count else { return false }
        activateItem(items[index])
        return true
    }

    private func connectSelectedRow() {
        let row = tableView.selectedRow
        guard row >= 0, row < items.count else { return }
        activateItem(items[row])
    }

    private var isSearchFocused: Bool {
        guard let responder = window?.firstResponder else { return false }
        if responder === searchField { return true }
        if let textView = responder as? NSTextView, textView.delegate as AnyObject === searchField {
            return true
        }
        return false
    }

    private var isComboFocused: Bool {
        guard let responder = window?.firstResponder else { return false }
        if responder === combo { return true }
        if let textView = responder as? NSTextView, textView.delegate as AnyObject === combo {
            return true
        }
        return false
    }

    private func moveSelection(by delta: Int) {
        guard !items.isEmpty else { return }
        let current = tableView.selectedRow
        let next: Int
        if current < 0 {
            next = delta >= 0 ? 0 : items.count - 1
        } else {
            next = max(0, min(items.count - 1, current + delta))
        }
        tableView.selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false)
        tableView.scrollRowToVisible(next)
    }

    // MARK: - NSTableViewDataSource / NSTableViewDelegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        items.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row >= 0, row < items.count else { return nil }
        let cell = (tableView.makeView(withIdentifier: ServerInstanceCellView.identifier, owner: self) as? ServerInstanceCellView)
            ?? ServerInstanceCellView()
        let shortcut = row < 9 ? row + 1 : nil
        cell.configure(item: items[row], shortcut: shortcut, showsDivider: row < items.count - 1)
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        if !isReloadingTable {
            let row = tableView.selectedRow
            userSelectedIdentity = (row >= 0 && row < items.count) ? items[row].identity : nil
        }
        updateButtons()
    }

    // MARK: - NSComboBoxDelegate / NSSearchFieldDelegate

    func controlTextDidChange(_ obj: Notification) {
        if obj.object as AnyObject? === searchField {
            applyFilter(resetSelectionToTop: true)
        } else {
            updateButtons()
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard control === searchField else { return false }
        switch commandSelector {
        case #selector(NSResponder.insertNewline(_:)),
             #selector(NSResponder.insertLineBreak(_:)):
            connectSelectedRow()
            return true
        case #selector(NSResponder.moveDown(_:)):
            moveSelection(by: 1)
            return true
        case #selector(NSResponder.moveUp(_:)):
            moveSelection(by: -1)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            if !searchField.stringValue.isEmpty {
                searchField.stringValue = ""
                applyFilter(resetSelectionToTop: true)
            } else {
                cancelClicked()
            }
            return true
        default:
            return false
        }
    }

    func comboBoxSelectionDidChange(_ notification: Notification) {
        let idx = combo.indexOfSelectedItem
        if idx >= 0, let value = combo.itemObjectValue(at: idx) as? String {
            combo.stringValue = value
        }
        updateButtons()
    }

    // MARK: - Actions

    @objc private func searchFieldAction() {
        if searchField.stringValue != activeQuery {
            applyFilter(resetSelectionToTop: true)
        }
    }

    @objc private func tableDoubleClicked() {
        let row = tableView.clickedRow
        guard row >= 0, row < items.count else { return }
        activateItem(items[row])
    }

    @objc private func addSshClicked() {
        let host = combo.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else { return }
        let addedIdentity = ServerInstance.ssh(host).identity
        userSelectedIdentity = addedIdentity
        searchField.stringValue = ""
        activeQuery = ""
        onAddSshHost(host)
        combo.stringValue = ""
        reloadComboItems()
        reloadInstances(preferredIdentity: addedIdentity)
        window?.makeFirstResponder(tableView)
    }

    @objc private func connectClicked() {
        let comboHost = combo.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if isComboFocused, !comboHost.isEmpty {
            window?.close()
            onConnectSsh(comboHost)
            return
        }
        let row = tableView.selectedRow
        if row >= 0, row < items.count {
            activateItem(items[row])
            return
        }
        if !comboHost.isEmpty {
            window?.close()
            onConnectSsh(comboHost)
        }
    }

    @objc private func cancelClicked() {
        window?.close()
    }
}
