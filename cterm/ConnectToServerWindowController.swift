import AppKit

/// Recent-host quick pick in the Connect panel: focusable without Full Keyboard Access,
/// arrow keys move between hosts, focus mirrors the host into the text field, and ⌘<shortcut>
/// connects directly.
@MainActor
final class RecentHostButton: NSButton {
    let host: String
    var onFocus: ((String) -> Void)?
    var onPress: ((String) -> Void)?

    init(host: String, shortcut: Int?) {
        self.host = host
        super.init(frame: .zero)
        setButtonType(.momentaryPushIn)
        bezelStyle = .rounded
        title = shortcut.map { "⌘\($0)   \(host)" } ?? host
        alignment = .left
        lineBreakMode = .byTruncatingMiddle
        if let shortcut {
            keyEquivalent = "\(shortcut)"
            keyEquivalentModifierMask = .command
        }
        toolTip = host
        target = self
        action = #selector(press)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var acceptsFirstResponder: Bool { isEnabled }
    override var canBecomeKeyView: Bool { isEnabled }

    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        scrollToVisible(bounds)
        onFocus?(host)
        return true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self,
           event.type == .keyDown,
           event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
           event.keyCode == 36 || event.keyCode == 76 {
            press()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 124, 125: window?.selectNextKeyView(self)
        case 123, 126: window?.selectPreviousKeyView(self)
        default: super.keyDown(with: event)
        }
    }

    @objc private func press() { onPress?(host) }
}

/// Live-updating `File › Connect to Server…` panel: shows Local, all serving swarm peers
/// (`⌘1–⌘9`, updating in place on `RemoteAccess.swarmDidChangeNotification`), recent SSH hosts,
/// `~/.ssh/config` combo box, and "Join Swarm…".
@MainActor
final class ConnectToServerWindowController: NSWindowController, NSWindowDelegate {
    private static let panelWidth: CGFloat = 380

    private let access = RemoteAccess.shared
    private let recentHostsProvider: () -> [String]
    private let onConnectPeer: (MuxPeerHost) -> Void
    private let onConnectSsh: (String) -> Void
    private let onOpenLocal: () -> Void
    private let onJoinSwarm: () -> Void

    private static let maxPeersScrollHeight: CGFloat = 260

    private let peersHeading = NSTextField(labelWithString: "Mesh Servers")
    private let peersScrollView = NSScrollView()
    private var peersScrollHeightConstraint: NSLayoutConstraint?
    private let peersStack = NSStackView()
    private let peersStatusLabel = NSTextField(wrappingLabelWithString: "")
    private let sshHeading = NSTextField(labelWithString: "SSH & Local")
    private let sshStack = NSStackView()
    private let combo = NSComboBox()
    private let connectButton = NSButton(title: "Connect", target: nil, action: nil)
    private let localButton = NSButton(title: "Local", target: nil, action: nil)
    private let joinSwarmButton = NSButton(title: "Join Mesh…", target: nil, action: nil)
    private let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)

    private var swarmObserver: NSObjectProtocol?
    private var isJoiningSwarm = false
    private(set) var renderedPeerTitles: [String] = []
    private(set) var renderedSshTitles: [String] = []

    init(
        recentHosts: @escaping () -> [String],
        onConnectPeer: @escaping (MuxPeerHost) -> Void,
        onConnectSsh: @escaping (String) -> Void,
        onOpenLocal: @escaping () -> Void,
        onJoinSwarm: @escaping () -> Void
    ) {
        self.recentHostsProvider = recentHosts
        self.onConnectPeer = onConnectPeer
        self.onConnectSsh = onConnectSsh
        self.onOpenLocal = onOpenLocal
        self.onJoinSwarm = onJoinSwarm

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.panelWidth + 40, height: 340),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        panel.title = "Connect to Server"
        panel.isReleasedWhenClosed = false
        super.init(window: panel)
        panel.delegate = self
        buildContent(in: panel)

        swarmObserver = NotificationCenter.default.addObserver(
            forName: RemoteAccess.swarmDidChangeNotification,
            object: access,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.reloadPeers()
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func buildContent(in window: NSWindow) {
        peersHeading.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        sshHeading.font = .boldSystemFont(ofSize: NSFont.systemFontSize)

        peersStack.orientation = .vertical
        peersStack.alignment = .leading
        peersStack.spacing = 6
        peersStack.translatesAutoresizingMaskIntoConstraints = false

        peersScrollView.drawsBackground = false
        peersScrollView.borderType = .noBorder
        peersScrollView.hasVerticalScroller = true
        peersScrollView.hasHorizontalScroller = false
        peersScrollView.autohidesScrollers = true
        peersScrollView.documentView = peersStack
        peersScrollView.widthAnchor.constraint(equalToConstant: Self.panelWidth).isActive = true
        let scrollHeight = peersScrollView.heightAnchor.constraint(equalToConstant: 0)
        scrollHeight.isActive = true
        peersScrollHeightConstraint = scrollHeight

        peersStatusLabel.textColor = .secondaryLabelColor
        peersStatusLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        peersStatusLabel.widthAnchor.constraint(equalToConstant: Self.panelWidth).isActive = true

        sshStack.orientation = .vertical
        sshStack.alignment = .leading
        sshStack.spacing = 6

        combo.isEditable = true
        combo.completes = true
        combo.usesDataSource = false
        combo.placeholderString = "user@hostname"
        combo.numberOfVisibleItems = 12
        combo.widthAnchor.constraint(equalToConstant: Self.panelWidth).isActive = true

        connectButton.target = self
        connectButton.action = #selector(connectSshClicked)
        connectButton.keyEquivalent = "\r"

        localButton.target = self
        localButton.action = #selector(localClicked)

        joinSwarmButton.target = self
        joinSwarmButton.action = #selector(joinSwarmClicked)

        cancelButton.target = self
        cancelButton.action = #selector(cancelClicked)
        cancelButton.keyEquivalent = "\u{1b}"

        let footer = NSStackView(views: [localButton, joinSwarmButton, NSView(), cancelButton, connectButton])
        footer.spacing = 8
        footer.widthAnchor.constraint(equalToConstant: Self.panelWidth).isActive = true

        let root = NSStackView(views: [
            peersHeading,
            peersScrollView,
            peersStatusLabel,
            sshHeading,
            sshStack,
            combo,
            footer,
        ])
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 10
        root.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 18, right: 20)
        window.contentView = root
    }

    func present() {
        reloadSsh()
        reloadPeers()
        window?.center()
        showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        focusFirstServerOrCombo()
        Task { await access.refreshSwarmStatus(refresh: true) }
    }

    /// Opens the panel offscreen (unordered) for `--no-activate` E2E tests without disturbing the desktop.
    func openForTesting() {
        reloadSsh()
        reloadPeers()
        window?.contentView?.layoutSubtreeIfNeeded()
        focusFirstServerOrCombo()
        Task { await access.refreshSwarmStatus(refresh: true) }
    }

    private func focusFirstServerOrCombo() {
        window?.recalculateKeyViewLoop()
        if let firstPeer = peersStack.arrangedSubviews.first as? RecentHostButton {
            window?.makeFirstResponder(firstPeer)
        } else if let firstSsh = sshStack.arrangedSubviews.first as? RecentHostButton {
            window?.makeFirstResponder(firstSsh)
        } else {
            window?.makeFirstResponder(combo)
        }
    }

    func currentStateForTesting() -> [String: Any] {
        [
            "peers": renderedPeerTitles,
            "ssh_hosts": renderedSshTitles,
            "combo_value": combo.stringValue,
            "status": peersStatusLabel.stringValue,
        ]
    }

    func closeForTesting() {
        window?.orderOut(nil)
    }

    func setJoiningSwarm(_ joining: Bool) {
        isJoiningSwarm = joining
        reloadPeers()
    }

    private func reloadSsh() {
        for view in sshStack.arrangedSubviews { view.removeFromSuperview() }
        let recent = recentHostsProvider()
        let aliases = SshConfigParser.hostAliases()
        let allHosts = recent + aliases.filter { !recent.contains($0) }
        combo.removeAllItems()
        combo.addItems(withObjectValues: allHosts)
        if combo.stringValue.isEmpty, let first = recent.first {
            combo.stringValue = first
        }
        renderedSshTitles = []
        for host in recent.prefix(9) {
            let button = RecentHostButton(host: host, shortcut: nil)
            button.widthAnchor.constraint(equalToConstant: Self.panelWidth).isActive = true
            button.onFocus = { [weak combo] h in combo?.stringValue = h }
            button.onPress = { [weak self] h in
                self?.window?.close()
                self?.onConnectSsh(h)
            }
            sshStack.addArrangedSubview(button)
            renderedSshTitles.append(host)
        }
        sshStack.isHidden = renderedSshTitles.isEmpty
        fitWindow()
        window?.recalculateKeyViewLoop()
    }

    static func sortedPeers(_ peers: [MuxPeerHost]) -> [MuxPeerHost] {
        peers.sorted { lhs, rhs in
            let cmp = lhs.name.localizedStandardCompare(rhs.name)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return lhs.id < rhs.id
        }
    }

    func reloadPeers() {
        let focusedPeerButton = window?.firstResponder as? RecentHostButton
        let wasPeerFocused = focusedPeerButton?.isDescendant(of: peersStack) == true
        let previouslyFocusedPeerName = wasPeerFocused ? focusedPeerButton?.host : nil

        for view in peersStack.arrangedSubviews { view.removeFromSuperview() }
        let peers = Self.sortedPeers(access.pairedHosts)
        renderedPeerTitles = []
        for (index, peer) in peers.enumerated() {
            let shortcut = index < 9 ? index + 1 : nil
            let button = RecentHostButton(host: peer.name, shortcut: shortcut)
            button.title = shortcut.map { "⌘\($0)   ⇄   \(peer.name)" } ?? "⇄   \(peer.name)"
            button.toolTip = "Mesh host \(peer.name) (\(peer.id.prefix(12))…)"
            button.widthAnchor.constraint(equalToConstant: Self.panelWidth).isActive = true
            button.onPress = { [weak self] _ in
                self?.window?.close()
                self?.onConnectPeer(peer)
            }
            peersStack.addArrangedSubview(button)
            renderedPeerTitles.append(peer.name)
        }
        peersStack.layoutSubtreeIfNeeded()
        let contentHeight = peersStack.fittingSize.height
        peersStack.frame = NSRect(x: 0, y: 0, width: Self.panelWidth, height: contentHeight)
        peersScrollView.isHidden = peers.isEmpty
        peersScrollHeightConstraint?.constant = peers.isEmpty ? 0 : min(contentHeight, Self.maxPeersScrollHeight)
        if isJoiningSwarm {
            peersStatusLabel.stringValue = "Joining mesh… Waiting for approval on the inviting Mac."
            peersStatusLabel.isHidden = false
            joinSwarmButton.isHidden = false
            joinSwarmButton.isEnabled = false
        } else if access.isSwarmEnabled {
            if let err = access.lastSwarmError, peers.isEmpty {
                peersStatusLabel.stringValue = err
                peersStatusLabel.isHidden = false
            } else if peers.isEmpty {
                peersStatusLabel.stringValue = "No other hosting servers in the mesh yet."
                peersStatusLabel.isHidden = false
            } else {
                peersStatusLabel.stringValue = ""
                peersStatusLabel.isHidden = true
            }
            joinSwarmButton.isHidden = true
            joinSwarmButton.isEnabled = true
        } else {
            peersStatusLabel.stringValue = ""
            peersStatusLabel.isHidden = true
            joinSwarmButton.isHidden = false
            joinSwarmButton.isEnabled = true
        }
        fitWindow()
        window?.recalculateKeyViewLoop()
        if wasPeerFocused {
            let match = peersStack.arrangedSubviews
                .compactMap { $0 as? RecentHostButton }
                .first { $0.host == previouslyFocusedPeerName }
            if let target = match ?? (peersStack.arrangedSubviews.first as? RecentHostButton) {
                window?.makeFirstResponder(target)
            } else {
                focusFirstServerOrCombo()
            }
        }
    }

    private func fitWindow() {
        guard let window, let content = window.contentView else { return }
        content.layoutSubtreeIfNeeded()
        window.setContentSize(content.fittingSize)
    }

    @objc private func connectSshClicked() {
        let host = combo.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else { return }
        window?.close()
        onConnectSsh(host)
    }

    @objc private func localClicked() {
        window?.close()
        onOpenLocal()
    }

    @objc private func joinSwarmClicked() {
        window?.close()
        onJoinSwarm()
    }

    @objc private func cancelClicked() {
        window?.close()
    }
}
