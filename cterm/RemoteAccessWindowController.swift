import AppKit

/// File › Configure Mesh…: Mesh relay setup/update/removal, one-click Copy Join URL with
/// fingerprint confirmation, live Members list with net Update and Remove, hosting toggle,
/// and direct Linux server setup over SSH.
@MainActor
final class RemoteAccessWindowController: NSWindowController, NSWindowDelegate {
    private static var shared: RemoteAccessWindowController?

    static func show() {
        let controller = shared ?? RemoteAccessWindowController()
        shared = controller
        controller.isWindowOpen = true
        controller.updatedMemberIDs.removeAll()
        controller.outdatedMemberIDs.removeAll()
        controller.outdatedMuxVersions.removeAll()
        controller.probedMemberIDs.removeAll()
        controller.relayUpdated = false
        controller.refresh(refreshRemoteStatus: true)
        controller.window?.center()
        controller.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    static func contentForInspection(pairingCode: String? = nil) -> NSView {
        let controller = shared ?? RemoteAccessWindowController()
        shared = controller
        controller.refresh(refreshRemoteStatus: false)
        if let pairingCode {
            controller.pairingCode = pairingCode
            controller.setStatus(controller.joinStatus, "Join URL copied. Waiting for joining device…")
        }
        let view = controller.window!.contentView!
        view.layoutSubtreeIfNeeded()
        return view
    }

    static func refreshUpdatesForInspection() async {
        let controller = shared ?? RemoteAccessWindowController()
        shared = controller
        controller.updatedMemberIDs.removeAll()
        controller.outdatedMemberIDs.removeAll()
        controller.outdatedMuxVersions.removeAll()
        controller.probedMemberIDs.removeAll()
        controller.relayUpdated = false
        _ = await controller.access.ensureBundledNetVersion(forceRefresh: true)
        await controller.access.refreshSwarmStatus(refresh: true)
        await controller.probeMemberUpdatesAsync(forceAll: true)
        controller.refreshMembersOnly(probeNewMembers: false)
    }

    private static let width: CGFloat = 440

    private let access = RemoteAccess.shared

    // Mesh section — unconfigured
    private let meshSetupNote = RemoteAccessWindowController.note(
        "Set up a Linux relay server (TCP/UDP \(RemoteAccess.relayPort), TCP \(RemoteAccess.relayControlPort)) or join an existing mesh."
    )
    private let relayHostField = NSTextField()
    private let relayButton = NSButton(title: "Initialize Mesh Relay", target: nil, action: nil)
    private var relaySetupRow: NSStackView!
    private let joinExistingNote = NSTextField(labelWithString: "Already have a mesh?")
    private let joinMeshButton = NSButton(title: "Join Existing Mesh…", target: nil, action: nil)
    private var joinExistingRow: NSStackView!
    private let meshSetupStatus = RemoteAccessWindowController.status()

    private let refreshButton = NSButton(title: "Refresh", target: nil, action: nil)

    // Mesh section — configured
    private let relayCard = CardContainerView()
    private let relayDot = NSView()
    private let relayAddressLabel = NSTextField(labelWithString: "")
    private let updateRelayButton = NSButton(title: "Update", target: nil, action: nil)
    private let relayUpdatedLabel = NSTextField(labelWithString: "Updated")
    private let removeRelayButton = NSButton(title: "Leave…", target: nil, action: nil)

    private var joinActionRow: NSStackView!
    private let copyJoinButton = NSButton(title: "Copy Join URL", target: nil, action: nil)
    private let joinStatus = RemoteAccessWindowController.status()

    private var membersHeaderRow: NSStackView!
    private let membersHeading = NSTextField(labelWithString: "Members")
    private let membersEpochLabel = NSTextField(labelWithString: "")
    private let membersCard = CardContainerView()
    private let membersStack = NSStackView()
    private let membersStatus = RemoteAccessWindowController.status()

    // Hosting toggle
    private let hostingCheckbox = NSButton(
        checkboxWithTitle: "Allow other members to connect to this Mac",
        target: nil,
        action: nil
    )
    private let hostingStatus = RemoteAccessWindowController.status()

    // Linux host setup
    private let linuxHeading = RemoteAccessWindowController.heading("Add Linux Host to Mesh")
    private let linuxNote = RemoteAccessWindowController.note(
        "Installs cterm-mux and cterm-net over SSH, admits the host, and starts serving."
    )
    private let linuxHostField = NSTextField()
    private let linuxButton = NSButton(title: "Add Host", target: nil, action: nil)
    private let linuxStatus = RemoteAccessWindowController.status()

    private var pairingCode: String?
    private var pairingTask: Task<Void, Never>?
    private var offerGeneration: UInt64 = 0
    private var isWindowOpen = false
    private var lastOfferDeniedLabel: String?
    private enum StatusTone {
        case neutral
        case success
        case error
    }

    private var swarmObserver: NSObjectProtocol?
    private weak var activeButton: NSButton?
    private var updatingMemberIDs: Set<String> = []
    private var removingMemberIDs: Set<String> = []
    private var coloringMemberIDs: Set<String> = []
    private var updatedMemberIDs: Set<String> = []
    private var outdatedMemberIDs: Set<String> = []
    private var outdatedMuxVersions: [String: String] = [:]
    private var probedMemberIDs: Set<String> = []
    private var versionProbeGeneration: UInt64 = 0
    private var versionProbeTasks: [UUID: Task<Void, Never>] = [:]
    private var relayUpdated = false

    private init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: Self.width + 40, height: 480),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "Configure Mesh"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        buildContent(in: window)
        swarmObserver = NotificationCenter.default.addObserver(
            forName: RemoteAccess.swarmDidChangeNotification,
            object: access,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshMembersOnly()
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func buildContent(in window: NSWindow) {
        // Unconfigured relay controls
        relayHostField.placeholderString = "SSH host, e.g. devbox-cterm-relay"
        relayButton.target = self
        relayButton.action = #selector(setUpRelay)
        relayButton.bezelStyle = .rounded
        relayButton.keyEquivalent = ""

        joinExistingNote.textColor = .secondaryLabelColor
        joinExistingNote.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        joinMeshButton.target = self
        joinMeshButton.action = #selector(promptJoinMesh)

        relaySetupRow = Self.fieldButtonRow(relayHostField, relayButton, totalWidth: Self.width)
        joinExistingRow = Self.spacedRow(leading: joinExistingNote, trailing: joinMeshButton, totalWidth: Self.width)

        // Configured relay card
        relayDot.wantsLayer = true
        relayDot.layer?.backgroundColor = NSColor.systemGreen.cgColor
        relayDot.layer?.cornerRadius = 4
        relayDot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            relayDot.widthAnchor.constraint(equalToConstant: 8),
            relayDot.heightAnchor.constraint(equalToConstant: 8),
        ])

        let relayTag = NSTextField(labelWithString: "Relay")
        relayTag.textColor = .secondaryLabelColor
        relayTag.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        relayTag.setContentHuggingPriority(.required, for: .horizontal)

        relayAddressLabel.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        relayAddressLabel.lineBreakMode = .byTruncatingMiddle
        relayAddressLabel.isSelectable = true
        relayAddressLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        updateRelayButton.target = self
        updateRelayButton.action = #selector(updateRelay)
        updateRelayButton.controlSize = .small
        updateRelayButton.toolTip = "Update cterm-net on relay over SSH"
        updateRelayButton.setContentHuggingPriority(.required, for: .horizontal)

        relayUpdatedLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
        relayUpdatedLabel.textColor = .systemGreen
        relayUpdatedLabel.setContentHuggingPriority(.required, for: .horizontal)
        relayUpdatedLabel.isHidden = true

        removeRelayButton.target = self
        removeRelayButton.action = #selector(confirmRemoveRelay)
        removeRelayButton.controlSize = .small
        removeRelayButton.setContentHuggingPriority(.required, for: .horizontal)

        let relayCardRow = NSStackView(views: [relayDot, relayTag, relayAddressLabel, NSView(), updateRelayButton, relayUpdatedLabel, removeRelayButton])
        relayCardRow.orientation = .horizontal
        relayCardRow.alignment = .centerY
        relayCardRow.spacing = 8
        relayCardRow.edgeInsets = NSEdgeInsets(top: 8, left: 10, bottom: 8, right: 10)
        relayCard.setContent(relayCardRow, width: Self.width)

        // Copy Join URL row
        copyJoinButton.target = self
        copyJoinButton.action = #selector(copyJoinURL)
        joinActionRow = NSStackView(views: [copyJoinButton])
        joinActionRow.orientation = .horizontal
        joinActionRow.alignment = .centerY
        joinActionRow.spacing = 8

        // Members header & card
        membersHeading.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
        membersHeading.textColor = .secondaryLabelColor
        membersEpochLabel.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize - 1, weight: .regular)
        membersEpochLabel.textColor = .tertiaryLabelColor
        membersHeaderRow = Self.spacedRow(leading: membersHeading, trailing: membersEpochLabel, totalWidth: Self.width)

        membersStack.orientation = .vertical
        membersStack.alignment = .leading
        membersStack.spacing = 0
        membersStack.setHuggingPriority(.required, for: .vertical)
        membersCard.setContent(membersStack, width: Self.width)

        // Hosting checkbox
        hostingCheckbox.target = self
        hostingCheckbox.action = #selector(toggleHosting)

        // Linux server setup
        linuxHostField.placeholderString = "SSH host, e.g. devbox"
        linuxButton.target = self
        linuxButton.action = #selector(setUpLinuxServer)
        let linuxRow = Self.fieldButtonRow(linuxHostField, linuxButton, totalWidth: Self.width)

        refreshButton.target = self
        refreshButton.action = #selector(refreshClicked)
        refreshButton.controlSize = .small
        let meshHeaderRow = Self.spacedRow(leading: Self.heading("Mesh"), trailing: refreshButton, totalWidth: Self.width)

        let meshSection = Self.column(spacing: 10, [
            meshHeaderRow,
            meshSetupNote,
            relaySetupRow,
            joinExistingRow,
            relayCard,
            meshSetupStatus,
            joinActionRow,
            joinStatus,
            membersHeaderRow,
            membersCard,
            membersStatus,
        ])

        let hostingSection = Self.column(spacing: 6, [
            hostingCheckbox,
            hostingStatus,
        ])

        let linuxSection = Self.column(spacing: 8, [
            linuxHeading,
            linuxNote,
            linuxRow,
            linuxStatus,
        ])

        let stack = Self.column(spacing: 16, [
            meshSection,
            Self.separator(width: Self.width),
            hostingSection,
            Self.separator(width: Self.width),
            linuxSection,
        ])
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        window.contentView = stack
    }

    private static func column(spacing: CGFloat, _ views: [NSView]) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = spacing
        return stack
    }

    private static func heading(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .boldSystemFont(ofSize: NSFont.systemFontSize + 1)
        return label
    }

    private static func note(_ text: String) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.textColor = .secondaryLabelColor
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        label.widthAnchor.constraint(equalToConstant: width).isActive = true
        return label
    }

    private static func status() -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: "")
        label.textColor = .secondaryLabelColor
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        label.preferredMaxLayoutWidth = width
        label.setContentHuggingPriority(.required, for: .vertical)
        label.widthAnchor.constraint(equalToConstant: width).isActive = true
        label.isHidden = true
        return label
    }

    private static func separator(width: CGFloat) -> NSBox {
        let box = NSBox()
        box.boxType = .separator
        box.translatesAutoresizingMaskIntoConstraints = false
        box.widthAnchor.constraint(equalToConstant: width).isActive = true
        return box
    }

    private static func fieldButtonRow(_ field: NSTextField, _ button: NSButton, totalWidth: CGFloat) -> NSStackView {
        button.setContentHuggingPriority(.required, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let row = NSStackView(views: [field, button])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false
        row.widthAnchor.constraint(equalToConstant: totalWidth).isActive = true
        return row
    }

    private static func spacedRow(leading: NSView, trailing: NSView, totalWidth: CGFloat) -> NSStackView {
        leading.setContentHuggingPriority(.required, for: .horizontal)
        trailing.setContentHuggingPriority(.required, for: .horizontal)
        let row = NSStackView(views: [leading, NSView(), trailing])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false
        row.widthAnchor.constraint(equalToConstant: totalWidth).isActive = true
        return row
    }

    private func setStatus(_ label: NSTextField, _ text: String, tone: StatusTone = .neutral) {
        switch tone {
        case .neutral: label.textColor = .secondaryLabelColor
        case .success: label.textColor = .systemGreen
        case .error: label.textColor = .systemRed
        }
        label.stringValue = text
        label.isHidden = text.isEmpty
        label.invalidateIntrinsicContentSize()
        fitWindow()
    }

    private func updateEnrollmentControls() {
        if relayHostField.stringValue.isEmpty { relayHostField.stringValue = access.relayAdminHost ?? "" }
        let enrolled = access.isSwarmEnabled
        let relayURL = access.relayURL
        let hasRelayOrMesh = enrolled || relayURL != nil

        // Unconfigured controls
        meshSetupNote.isHidden = hasRelayOrMesh
        relaySetupRow.isHidden = hasRelayOrMesh
        joinExistingRow.isHidden = hasRelayOrMesh
        relayHostField.isEnabled = !hasRelayOrMesh && activeButton !== relayButton
        relayButton.isEnabled = !hasRelayOrMesh && activeButton !== relayButton
        joinMeshButton.isEnabled = !hasRelayOrMesh && activeButton !== joinMeshButton

        // Configured relay card
        relayCard.isHidden = !hasRelayOrMesh
        relayAddressLabel.stringValue = relayURL ?? "Configured"
        let isUpdatingRelay = (activeButton === updateRelayButton)
        updateRelayButton.isHidden = relayUpdated || (!access.isRelayOutdated && !isUpdatingRelay)
        updateRelayButton.isEnabled = !isUpdatingRelay
        relayUpdatedLabel.isHidden = !relayUpdated
        removeRelayButton.title = enrolled ? "Leave…" : "Forget…"
        removeRelayButton.isEnabled = activeButton !== removeRelayButton

        // Copy Join URL row — available to any enrolled admin Mac (viewer or hosting)
        joinActionRow.isHidden = !enrolled
        copyJoinButton.isEnabled = enrolled && activeButton !== copyJoinButton
        refreshButton.isEnabled = activeButton !== refreshButton
        if !enrolled {
            joinStatus.stringValue = ""
            joinStatus.isHidden = true
            membersStatus.stringValue = ""
            membersStatus.isHidden = true
        }

        // Hosting checkbox — never clobber user's click while toggle is in flight
        if activeButton !== hostingCheckbox {
            hostingCheckbox.state = access.hostingEnabled ? .on : .off
        }
        hostingCheckbox.isEnabled = enrolled && activeButton !== hostingCheckbox

        // Linux server controls
        linuxHeading.textColor = enrolled ? .labelColor : .tertiaryLabelColor
        linuxNote.textColor = enrolled ? .secondaryLabelColor : .tertiaryLabelColor
        linuxHostField.isEnabled = enrolled && activeButton !== linuxButton
        linuxButton.isEnabled = enrolled && activeButton !== linuxButton
    }

    private func refresh(refreshRemoteStatus: Bool) {
        let willRefreshRemote = refreshRemoteStatus && access.isSwarmEnabled
        refreshMembersOnly(probeNewMembers: !willRefreshRemote)

        if willRefreshRemote {
            Task { @MainActor [weak self] in
                guard let self else { return }
                _ = await self.access.ensureBundledNetVersion(forceRefresh: true)
                await self.access.refreshSwarmStatus(refresh: true)
                self.probeMemberUpdates(forceAll: true)
                if let warning = await self.access.reconcileJoin() {
                    self.setStatus(self.joinStatus, warning)
                }
            }
        }
    }

    private func membersToProbe(forceAll: Bool) -> [(id: String, isLinux: Bool)] {
        guard access.isSwarmEnabled else { return [] }
        let status = access.latestSwarmStatus
        let selfID = status?.self_id
        let hostingMembers = (status?.members ?? [])
            .filter { $0.id != selfID && $0.serves }
        let hostingSet = Set(hostingMembers.map(\.id))
        let linuxSet = Set(hostingMembers.filter { $0.role != "admin" }.map(\.id))
        outdatedMemberIDs.formIntersection(linuxSet)
        outdatedMuxVersions = outdatedMuxVersions.filter { hostingSet.contains($0.key) }
        probedMemberIDs.formIntersection(hostingSet)

        if forceAll {
            for task in versionProbeTasks.values { task.cancel() }
            versionProbeTasks.removeAll()
            versionProbeGeneration &+= 1
            probedMemberIDs.removeAll()
        }
        let toProbe = hostingMembers
            .filter { !probedMemberIDs.contains($0.id) }
            .map { (id: $0.id, isLinux: $0.role != "admin") }
        guard !toProbe.isEmpty else { return [] }
        probedMemberIDs.formUnion(toProbe.map(\.id))
        return toProbe
    }

    private func probeMemberUpdates(forceAll: Bool) {
        let toProbe = membersToProbe(forceAll: forceAll)
        guard !toProbe.isEmpty else { return }

        let gen = versionProbeGeneration
        let token = UUID()
        let task = Task<Void, Never> { @MainActor [weak self] in
            guard let self else { return }
            defer { self.versionProbeTasks.removeValue(forKey: token) }
            await self.runMemberUpdateProbes(toProbe, generation: gen)
        }
        versionProbeTasks[token] = task
    }

    private func probeMemberUpdatesAsync(forceAll: Bool) async {
        let toProbe = membersToProbe(forceAll: forceAll)
        guard !toProbe.isEmpty else { return }
        await runMemberUpdateProbes(toProbe, generation: versionProbeGeneration)
    }

    private func runMemberUpdateProbes(_ toProbe: [(id: String, isLinux: Bool)], generation gen: UInt64) async {
        let access = self.access
        let bundled = await access.ensureBundledNetVersion(forceRefresh: true)
        guard self.versionProbeGeneration == gen, !Task.isCancelled else { return }
        let isLinuxByID = Dictionary(uniqueKeysWithValues: toProbe.map { ($0.id, $0.isLinux) })
        await access.fetchPeerInfoBatch(peerIDs: toProbe.map(\.id)) { [weak self] id, result in
            guard let self, self.versionProbeGeneration == gen, !Task.isCancelled else { return }
            let isLinux = isLinuxByID[id] ?? false
            let netNeedsUpdate: Bool
            let outdatedMux: String?
            switch result {
            case let .success(info):
                netNeedsUpdate = isLinux
                    && info.can_upgrade
                    && (bundled.map { !$0.isEmpty && MuxPeerAdmin.isNetBuildOutdated(info.net_version, comparedTo: $0) } ?? false)
                outdatedMux = if let muxVer = info.mux_version, MuxProtocolVersion.isBuildOutdated(muxVer) {
                    muxVer
                } else {
                    nil
                }
            case let .failure(error):
                netNeedsUpdate = isLinux && RemoteAccess.isAdminUnsupportedError(error)
                outdatedMux = nil
            }
            var changed = false
            if netNeedsUpdate {
                changed = self.outdatedMemberIDs.insert(id).inserted || changed
            } else {
                changed = (self.outdatedMemberIDs.remove(id) != nil) || changed
            }
            if self.outdatedMuxVersions[id] != outdatedMux {
                self.outdatedMuxVersions[id] = outdatedMux
                changed = true
            }
            if changed {
                self.refreshMembersOnly(probeNewMembers: false)
            }
        }
    }

    private func outdatedMuxBuild(for member: SwarmMember, isSelf: Bool) -> String? {
        if let appDelegate = NSApp.delegate as? AppDelegate {
            if isSelf {
                if let local = appDelegate.localSession, local.serverOutdated {
                    return local.muxClient.serverBuild ?? ""
                }
            } else if let session = appDelegate.allSessions.first(where: { $0.muxClient.peerHost?.id == member.id }),
                      session.serverOutdated {
                return session.muxClient.serverBuild ?? ""
            }
        }
        return outdatedMuxVersions[member.id]
    }

    private func refreshMembersOnly(probeNewMembers: Bool = true) {
        updateEnrollmentControls()
        for view in membersStack.arrangedSubviews { view.removeFromSuperview() }
        guard access.isSwarmEnabled else {
            membersHeaderRow.isHidden = true
            membersCard.isHidden = true
            fitWindow()
            return
        }
        if let err = access.lastSwarmError, access.latestSwarmStatus == nil {
            setStatus(joinStatus, err)
        }
        let status = access.latestSwarmStatus
        let selfID = status?.self_id
        let members = (status?.members ?? []).sorted {
            let cmp = $0.label.localizedCaseInsensitiveCompare($1.label)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return $0.id < $1.id
        }

        for (index, member) in members.enumerated() {
            if index > 0 {
                membersStack.addArrangedSubview(HairlineDividerView(width: Self.width))
            }
            let isSelf = (member.id == selfID)
            let roleTag: String
            if member.role == "admin" {
                roleTag = "Mac"
            } else if member.serves {
                roleTag = "Linux"
            } else {
                roleTag = "Device"
            }
            let serveTag = member.serves ? "hosting" : "client"

            let nameLabel = NSTextField(labelWithString: member.label)
            nameLabel.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
            nameLabel.lineBreakMode = .byTruncatingTail
            nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

            var titleViews: [NSView] = [nameLabel]
            if member.serves {
                let effectiveTint = member.color.map(TabBarPalette.normalizedTint)
                    ?? TabBarPalette.tint(forHost: member.label)
                let swatch = MemberColorSwatchButton(tint: effectiveTint)
                swatch.identifier = NSUserInterfaceItemIdentifier(member.id)
                swatch.target = self
                swatch.action = #selector(pickMemberColor(_:))
                swatch.isEnabled = !coloringMemberIDs.contains(member.id) && !removingMemberIDs.contains(member.id)
                swatch.toolTip = "Tab bar color for \(member.label) — click to change"
                swatch.translatesAutoresizingMaskIntoConstraints = false
                NSLayoutConstraint.activate([
                    swatch.widthAnchor.constraint(equalToConstant: MemberColorSwatchButton.size),
                    swatch.heightAnchor.constraint(equalToConstant: MemberColorSwatchButton.size),
                ])
                titleViews.append(swatch)
            }
            if isSelf {
                let selfLabel = NSTextField(labelWithString: "(this Mac)")
                selfLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
                selfLabel.textColor = .secondaryLabelColor
                selfLabel.setContentHuggingPriority(.required, for: .horizontal)
                titleViews.append(selfLabel)
            }
            if let muxBuild = outdatedMuxBuild(for: member, isSelf: isSelf) {
                let runningDesc = muxBuild.isEmpty ? "an older cterm-mux" : muxBuild
                let tip = isSelf
                    ? "This Mac is running \(runningDesc) (this cTerm ships \(MuxProtocolVersion.daemonBuildTag)). Use File › Update Mux Daemon… to update; that ends local sessions."
                    : "\(member.label) is running \(runningDesc) (this cTerm ships \(MuxProtocolVersion.daemonBuildTag)). Use File › Update Mux Daemon on \(member.label); that ends its sessions."
                let badge = MuxBehindBadgeView(toolTip: tip)
                badge.identifier = NSUserInterfaceItemIdentifier("mux-behind:\(member.id)")
                titleViews.append(badge)
            }
            let titleRow = NSStackView(views: titleViews)
            titleRow.orientation = .horizontal
            titleRow.alignment = .centerY
            titleRow.spacing = 6

            let metaLabel = NSTextField(
                labelWithString: "\(roleTag) · \(serveTag) · \(RemoteAccess.fingerprint(member.id))"
            )
            metaLabel.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize - 1, weight: .regular)
            metaLabel.textColor = .secondaryLabelColor
            metaLabel.lineBreakMode = .byTruncatingTail
            metaLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

            let leftCol = Self.column(spacing: 2, [titleRow, metaLabel])
            leftCol.translatesAutoresizingMaskIntoConstraints = false
            leftCol.setHuggingPriority(.required, for: .vertical)

            let row = NSView()
            row.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(leftCol)

            var constraints: [NSLayoutConstraint] = [
                row.widthAnchor.constraint(equalToConstant: Self.width),
                leftCol.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 12),
                leftCol.topAnchor.constraint(equalTo: row.topAnchor, constant: 10),
                leftCol.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -10),
            ]
            if !isSelf {
                let isUpdating = updatingMemberIDs.contains(member.id)
                let isRemoving = removingMemberIDs.contains(member.id)
                let isBusy = isUpdating || isRemoving
                var actionButtons: [NSView] = []
                if member.role != "admin" && member.serves {
                    if updatedMemberIDs.contains(member.id) && !isUpdating {
                        let label = NSTextField(labelWithString: "Updated")
                        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
                        label.textColor = .systemGreen
                        label.setContentHuggingPriority(.required, for: .horizontal)
                        actionButtons.append(label)
                    } else if isUpdating || outdatedMemberIDs.contains(member.id) {
                        let update = NSButton(title: isUpdating ? "Updating…" : "Net Daemon", target: self, action: #selector(updateMemberNet(_:)))
                        update.identifier = NSUserInterfaceItemIdentifier(member.id)
                        update.toolTip = "Update cterm-net on \(member.label)"
                        update.controlSize = .small
                        if !isUpdating {
                            update.image = NSImage(
                                systemSymbolName: "arrow.up.circle",
                                accessibilityDescription: "Update Net Daemon"
                            )?.withSymbolConfiguration(.init(pointSize: 10.5, weight: .regular))
                            update.imagePosition = .imageLeading
                        }
                        update.isEnabled = !isBusy
                        update.setContentHuggingPriority(.required, for: .horizontal)
                        actionButtons.append(update)
                    }
                }
                let remove = NSButton(title: isRemoving ? "Removing…" : "Remove", target: self, action: #selector(removeMember(_:)))
                remove.identifier = NSUserInterfaceItemIdentifier(member.id)
                remove.toolTip = member.label
                remove.controlSize = .small
                remove.isEnabled = !isBusy
                remove.setContentHuggingPriority(.required, for: .horizontal)
                actionButtons.append(remove)

                let actionsRow = NSStackView(views: actionButtons)
                actionsRow.orientation = .horizontal
                actionsRow.alignment = .centerY
                actionsRow.spacing = 6
                actionsRow.translatesAutoresizingMaskIntoConstraints = false
                actionsRow.setContentHuggingPriority(.required, for: .horizontal)
                row.addSubview(actionsRow)
                constraints.append(contentsOf: [
                    actionsRow.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -12),
                    actionsRow.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                    leftCol.trailingAnchor.constraint(lessThanOrEqualTo: actionsRow.leadingAnchor, constant: -8),
                ])
            } else {
                constraints.append(
                    leftCol.trailingAnchor.constraint(lessThanOrEqualTo: row.trailingAnchor, constant: -12)
                )
            }
            NSLayoutConstraint.activate(constraints)
            membersStack.addArrangedSubview(row)
        }

        membersEpochLabel.stringValue = status.map { "epoch \($0.epoch ?? 0)" } ?? ""
        membersHeaderRow.isHidden = members.isEmpty
        membersCard.isHidden = members.isEmpty
        fitWindow()
        if isWindowOpen && probeNewMembers {
            probeMemberUpdates(forceAll: false)
        }
    }

    private func fitWindow() {
        guard let window, let content = window.contentView else { return }
        content.layoutSubtreeIfNeeded()
        window.setContentSize(content.fittingSize)
    }

    private func startLiveOfferAndCopy() {
        guard isWindowOpen else { return }
        pairingTask?.cancel()
        offerGeneration &+= 1
        let gen = offerGeneration
        lastOfferDeniedLabel = nil
        pairingCode = nil
        activeButton = copyJoinButton
        copyJoinButton.isEnabled = false
        setStatus(joinStatus, "Generating join URL…")

        pairingTask = Task { [weak self] in
            guard let self, self.offerGeneration == gen, self.isWindowOpen, !Task.isCancelled else { return }
            do {
                let joined = try await self.access.startJoinOffer(
                    onCode: { [weak self] code in
                        guard let self else { return }
                        guard self.isWindowOpen else {
                            if let secret = Self.parseSecret(code) {
                                Task { @MainActor in try? await self.access.cancelPairing(secret: secret) }
                            }
                            return
                        }
                        guard self.offerGeneration == gen else { return }
                        self.pairingCode = code
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(code, forType: .string)
                        if self.activeButton === self.copyJoinButton { self.activeButton = nil }
                        self.copyJoinButton.isEnabled = self.access.isSwarmEnabled
                        self.setStatus(self.joinStatus, "Join URL copied. Waiting for joining device… (single-use, 10 min)")
                    },
                    onPending: { [weak self] pending in
                        guard let self, self.offerGeneration == gen, self.isWindowOpen else { return }
                        self.confirmPendingJoin(pending)
                    }
                )
                guard self.offerGeneration == gen else { return }
                self.pairingCode = nil
                if self.activeButton === self.copyJoinButton { self.activeButton = nil }
                self.copyJoinButton.isEnabled = self.access.isSwarmEnabled
                if let joined {
                    self.setStatus(self.joinStatus, "Admitted \(joined.label) (\(RemoteAccess.fingerprint(joined.id))) to the mesh.")
                } else if let deniedLabel = self.lastOfferDeniedLabel {
                    self.setStatus(self.joinStatus, "Denied join request from \(deniedLabel) and invalidated the join URL.")
                } else if let warning = await self.access.reconcileJoin() {
                    self.setStatus(self.joinStatus, warning)
                } else {
                    self.setStatus(self.joinStatus, "Join URL expired. Click Copy Join URL to create another.")
                }
            } catch {
                guard self.offerGeneration == gen else { return }
                self.pairingCode = nil
                if self.activeButton === self.copyJoinButton { self.activeButton = nil }
                self.copyJoinButton.isEnabled = self.access.isSwarmEnabled
                self.setStatus(self.joinStatus, error.localizedDescription)
            }
            if self.offerGeneration == gen {
                self.pairingTask = nil
                self.refreshMembersOnly()
            }
        }
    }

    private func confirmPendingJoin(_ pending: PendingJoin) {
        let fp = RemoteAccess.fingerprint(pending.id)
        let alert = NSAlert()
        alert.messageText = "Allow “\(pending.label)” to Join Mesh?"
        alert.informativeText = """
        Device Fingerprint: \(fp)
        Role: Admin (Mac)
        Hosting: \(pending.serves ? "Yes" : "No")

        Verify this fingerprint on the joining device. Allow grants admin rights and terminal access to every hosting member. Closing this window cannot undo a submitted approval. Deny invalidates this URL.
        """
        alert.addButton(withTitle: "Deny")
        alert.addButton(withTitle: "Allow")
        let response = alert.runModal()
        let approve = (response == .alertSecondButtonReturn)
        if !approve { lastOfferDeniedLabel = pending.label }
        Task {
            do {
                try await access.decideJoinOffer(secret: pending.secret, id: pending.id, approve: approve)
                if !approve {
                    pairingCode = nil
                    setStatus(joinStatus, "Denied join request from \(pending.label) and invalidated the join URL.")
                }
            } catch {
                setStatus(joinStatus, error.localizedDescription)
            }
        }
    }

    private func run(
        _ button: NSButton,
        status: NSTextField,
        _ work: @escaping @MainActor (@escaping @MainActor (String) -> Void) async throws -> String
    ) {
        activeButton = button
        button.isEnabled = false
        Task {
            let result: String
            do {
                result = try await work { self.setStatus(status, $0) }
            } catch {
                result = error.localizedDescription
            }
            if activeButton === button { activeButton = nil }
            button.isEnabled = true
            refresh(refreshRemoteStatus: false)
            setStatus(status, result)
        }
    }

    @objc private func setUpRelay() {
        let host = relayHostField.stringValue
        run(relayButton, status: meshSetupStatus) { [access] progress in
            let warning = try await access.setUpRelay(sshHost: host, ip: "", onStatus: progress)
            return warning ?? ""
        }
    }

    @objc private func updateRelay() {
        let savedHost = access.relayAdminHost?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let host: String
        if savedHost.isEmpty {
            let alert = NSAlert()
            alert.messageText = "Update Mesh Relay"
            alert.informativeText = "Enter the SSH host running cterm-relay so cTerm can update cterm-net and restart the relay service."
            alert.addButton(withTitle: "Update")
            alert.addButton(withTitle: "Cancel")
            let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
            field.placeholderString = "SSH host, e.g. devbox-cterm-relay"
            alert.accessoryView = field
            alert.window.initialFirstResponder = field
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            let entered = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !entered.isEmpty else { return }
            host = entered
        } else {
            host = savedHost
        }

        relayUpdated = false
        activeButton = updateRelayButton
        updateRelayButton.isEnabled = false
        updateRelayButton.title = "Updating…"
        setStatus(meshSetupStatus, "Updating relay on \(host)…", tone: .neutral)
        Task { [weak self] in
            guard let self else { return }
            do {
                let message = try await self.access.upgradeAndRestartRelay(sshHost: host) { [weak self] msg in
                    guard let self else { return }
                    self.setStatus(self.meshSetupStatus, msg, tone: .neutral)
                }
                if self.activeButton === self.updateRelayButton { self.activeButton = nil }
                self.updateRelayButton.isEnabled = true
                self.updateRelayButton.title = "Update"
                self.relayUpdated = true
                await self.access.refreshSwarmStatus(refresh: true)
                self.refresh(refreshRemoteStatus: false)
                self.setStatus(self.meshSetupStatus, message, tone: .success)
            } catch {
                if self.activeButton === self.updateRelayButton { self.activeButton = nil }
                self.updateRelayButton.isEnabled = true
                self.updateRelayButton.title = "Update"
                self.refresh(refreshRemoteStatus: false)
                self.setStatus(self.meshSetupStatus, error.localizedDescription, tone: .error)
            }
        }
    }

    @objc private func confirmRemoveRelay() {
        let alert = NSAlert()
        let enrolled = access.isSwarmEnabled
        alert.messageText = enrolled ? "Leave Mesh and Revoke This Mac?" : "Forget Relay?"
        alert.informativeText = enrolled
            ? "Stops hosting, revokes this Mac’s identity on the relay, then clears local mesh data. Another admin must remain. If the relay cannot confirm removal, this Mac keeps its identity for retry."
            : "Clears local relay settings and replaces this Mac’s device identity."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: enrolled ? "Leave and Revoke" : "Forget")
        if enrolled { alert.addButton(withTitle: "Forget Locally…") }
        let response = alert.runModal()
        guard response == .alertSecondButtonReturn || response == .alertThirdButtonReturn else { return }
        let forgetOnly = !enrolled || response == .alertThirdButtonReturn
        if enrolled && forgetOnly {
            let warning = NSAlert()
            warning.alertStyle = .warning
            warning.messageText = "Forget Without Revoking?"
            warning.informativeText = "This stops hosting and replaces the local key, but copies of the old key still grant access. Ask another admin to remove this Mac. If this is the last admin you could lose control of the mesh."
            warning.addButton(withTitle: "Cancel")
            warning.addButton(withTitle: "Forget Without Revoking")
            guard warning.runModal() == .alertSecondButtonReturn else { return }
        }

        offerGeneration &+= 1
        pairingTask?.cancel()
        pairingTask = nil
        pairingCode = nil
        run(removeRelayButton, status: meshSetupStatus) { [access] _ in
            try await access.removeRelayAndLeaveMesh(forgetOnly: forgetOnly)
            return enrolled && forgetOnly ? "Forgot local settings only. The old identity was not revoked." : ""
        }
    }

    @objc private func refreshClicked() {
        updatedMemberIDs.removeAll()
        outdatedMemberIDs.removeAll()
        outdatedMuxVersions.removeAll()
        probedMemberIDs.removeAll()
        relayUpdated = false
        run(refreshButton, status: hostingStatus) { [access] _ in
            if access.isSwarmEnabled {
                _ = await access.ensureBundledNetVersion(forceRefresh: true)
                await access.refreshSwarmStatus(refresh: true)
                self.probeMemberUpdates(forceAll: true)
                if let warning = await access.reconcileJoin() {
                    self.setStatus(self.joinStatus, warning)
                }
            }
            return ""
        }
    }

    @objc private func copyJoinURL() {
        guard access.isSwarmEnabled else { return }
        if let code = pairingCode, pairingTask != nil {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(code, forType: .string)
            setStatus(joinStatus, "Join URL copied. Waiting for joining device… (single-use, 10 min)")
            return
        }
        startLiveOfferAndCopy()
    }

    @objc private func toggleHosting() {
        let enabled = hostingCheckbox.state == .on
        if !enabled {
            pairingTask?.cancel()
            pairingTask = nil
            pairingCode = nil
        }
        setStatus(hostingStatus, enabled ? "Starting remote access…" : "Stopping remote access…")
        run(hostingCheckbox, status: hostingStatus) { [access] _ in
            try await access.setHostingEnabled(enabled)
            return ""
        }
    }

    private static func parseSecret(_ code: String) -> String? {
        guard let comps = URLComponents(string: code),
              comps.scheme == "cterm",
              comps.host == "pair",
              let items = comps.queryItems else {
            return nil
        }
        var secret: String?
        for item in items where item.name == "s" {
            if secret != nil { return nil }
            secret = item.value
        }
        guard let sec = secret, !sec.isEmpty else { return nil }
        return sec
    }

    private static func parseJoinPreview(_ code: String) -> (inviterID: String, inviterName: String)? {
        guard let comps = URLComponents(string: code),
              comps.scheme == "cterm",
              comps.host == "pair",
              let items = comps.queryItems else {
            return nil
        }
        var version: String?
        var inviterID: String?
        var inviterName: String?
        for item in items {
            switch item.name {
            case "v":
                if version != nil { return nil }
                version = item.value
            case "id":
                if inviterID != nil { return nil }
                inviterID = item.value
            case "name":
                if inviterName != nil { return nil }
                inviterName = item.value
            default:
                break
            }
        }
        guard version == "2",
              let id = inviterID, id.count == 64, id.allSatisfy(\.isHexDigit),
              parseSecret(code) != nil else {
            return nil
        }
        return (id, (inviterName?.isEmpty == false ? inviterName! : "Hosting Mac"))
    }

    static func promptJoinSwarmRequest() async -> (code: String, expectedInviterID: String, serves: Bool)? {
        let localID = (try? await RemoteAccess.shared.nodeID()) ?? ""
        let localFP = localID.isEmpty ? "(unavailable)" : RemoteAccess.fingerprint(localID)

        let step1 = NSAlert()
        step1.messageText = "Join Existing Mesh"
        step1.informativeText = """
        This Mac’s Fingerprint: \(localFP)

        Open File › Configure Mesh… on a hosting Mac in the mesh, click Copy Join URL, and paste it below. Compare this Mac’s fingerprint on the inviting Mac when prompted.
        """
        step1.addButton(withTitle: "Continue")
        step1.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 360, height: 24))
        field.placeholderString = "cterm://pair?v=2&…"
        step1.accessoryView = field
        step1.window.initialFirstResponder = field
        guard step1.runModal() == .alertFirstButtonReturn else { return nil }

        let code = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let preview = parseJoinPreview(code) else {
            let invalid = NSAlert()
            invalid.messageText = "Invalid Join URL"
            invalid.informativeText = "Expected a valid v=2 cterm://pair?… join URL without duplicate parameters."
            invalid.runModal()
            return nil
        }
        let inviterFP = RemoteAccess.fingerprint(preview.inviterID)

        let step2 = NSAlert()
        step2.messageText = "Confirm Mesh Invitation"
        step2.informativeText = """
        Inviter: \(preview.inviterName)
        Inviter Fingerprint: \(inviterFP)
        This Mac’s Fingerprint: \(localFP)

        Joining grants this Mac Admin authority to admit or remove members and grants reciprocal terminal access to any mesh members that enable hosting.
        """
        step2.addButton(withTitle: "Cancel")
        step2.addButton(withTitle: "Join")
        let hostToggle = NSButton(checkboxWithTitle: "Allow other members to connect to this Mac", target: nil, action: nil)
        hostToggle.state = .off
        hostToggle.sizeToFit()
        step2.accessoryView = hostToggle
        guard step2.runModal() == .alertSecondButtonReturn else { return nil }
        return (code, preview.inviterID, hostToggle.state == .on)
    }

    @objc private func promptJoinMesh() {
        Task { @MainActor in
            guard let req = await Self.promptJoinSwarmRequest() else { return }
            setStatus(meshSetupStatus, "Joining mesh… Waiting for approval on the inviting Mac.")
            run(joinMeshButton, status: meshSetupStatus) { [access] _ in
                let status = try await access.joinSwarm(
                    code: req.code,
                    expectedInviterID: req.expectedInviterID,
                    serves: req.serves
                )
                return "Joined mesh (epoch \(status.epoch ?? 0)). Open File › Connect to Host… to see all hosts."
            }
        }
    }

    @objc private func updateMemberNet(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue else { return }
        let member = access.latestSwarmStatus?.members?.first(where: { $0.id == id })
        let name = member?.label ?? String(id.prefix(12))
        let peer = MuxPeerHost(
            id: id,
            name: name,
            addrs: member?.addrs ?? [],
            sshHost: access.savedSshHost(for: id)
        )
        updatedMemberIDs.remove(id)
        updatingMemberIDs.insert(id)
        refreshMembersOnly()
        setStatus(membersStatus, "Updating cterm-net on \(name)…", tone: .neutral)
        Task { [weak self] in
            guard let self else { return }
            do {
                let message = try await self.access.upgradeAndRestartPeerNet(peer)
                self.updatingMemberIDs.remove(id)
                self.outdatedMemberIDs.remove(id)
                self.updatedMemberIDs.insert(id)
                self.refreshMembersOnly()
                self.setStatus(self.membersStatus, message, tone: .success)
            } catch {
                self.updatingMemberIDs.remove(id)
                self.refreshMembersOnly()
                self.setStatus(self.membersStatus, error.localizedDescription, tone: .error)
            }
        }
    }

    @objc private func pickMemberColor(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue,
              let member = access.latestSwarmStatus?.members?.first(where: { $0.id == id }) else { return }
        let menu = Self.makeMemberColorMenu(for: member) { [weak self] tint in
            self?.applyMemberColor(id: member.id, name: member.label, color: tint)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
    }

    static func makeMemberColorMenu(
        for member: SwarmMember,
        onPick: @escaping (Int?) -> Void
    ) -> NSMenu {
        let effectiveTint = member.color.map(TabBarPalette.normalizedTint)
            ?? TabBarPalette.tint(forHost: member.label)
        let menu = NSMenu(title: "Color")
        menu.autoenablesItems = false

        let header = NSMenuItem(title: "Color — \(member.label)", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        let gridItem = NSMenuItem()
        let grid = ServerColorSwatchGridView(selectedTint: effectiveTint) { [weak menu] tint in
            onPick(tint)
            menu?.cancelTracking()
        }
        gridItem.view = grid
        menu.addItem(gridItem)

        menu.addItem(.separator())

        let resetTarget = MenuActionTarget { onPick(nil) }
        let reset = NSMenuItem(
            title: "Reset to Default (Hostname)",
            action: #selector(MenuActionTarget.invoked),
            keyEquivalent: ""
        )
        reset.target = resetTarget
        reset.representedObject = resetTarget
        reset.isEnabled = member.color != nil
        menu.addItem(reset)
        return menu
    }

    private func applyMemberColor(id: String, name: String, color: Int?) {
        coloringMemberIDs.insert(id)
        refreshMembersOnly(probeNewMembers: false)
        setStatus(membersStatus, "Updating color for \(name)…", tone: .neutral)
        Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await self.access.setMemberColor(id: id, color: color)
                self.coloringMemberIDs.remove(id)
                self.refreshMembersOnly(probeNewMembers: false)
                self.setStatus(self.membersStatus, "✓ Updated color for \(name).", tone: .success)
            } catch {
                self.coloringMemberIDs.remove(id)
                self.refreshMembersOnly(probeNewMembers: false)
                self.setStatus(self.membersStatus, error.localizedDescription, tone: .error)
            }
        }
    }

    @objc private func removeMember(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue else { return }
        let name = sender.toolTip ?? String(id.prefix(12))
        let alert = NSAlert()
        alert.messageText = "Remove “\(name)” from the Mesh?"
        alert.informativeText = "This permanently revokes \(name)’s cterm-net identity (\(RemoteAccess.fingerprint(id))) across every node in the mesh—even if it is currently offline—so no future cterm-net connections can be made to or from it. It does not undo commands previously run via shell access."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Remove")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        removingMemberIDs.insert(id)
        refreshMembersOnly()
        setStatus(membersStatus, "Removing \(name)…", tone: .neutral)
        Task {
            do {
                _ = try await access.kickMember(id: id)
                removingMemberIDs.remove(id)
                refreshMembersOnly()
                setStatus(membersStatus, "✓ Removed \(name) from the mesh.", tone: .success)
            } catch {
                removingMemberIDs.remove(id)
                refreshMembersOnly()
                setStatus(membersStatus, error.localizedDescription, tone: .error)
            }
        }
    }

    @objc private func setUpLinuxServer() {
        let host = linuxHostField.stringValue
        run(linuxButton, status: linuxStatus) { [access] progress in
            let peer = try await access.enableLinuxHost(sshHost: host, onStatus: progress)
            return "\(peer.name) joined the mesh. Open File › Connect to Host… on any Mac."
        }
    }

    func windowWillClose(_ notification: Notification) {
        isWindowOpen = false
        offerGeneration &+= 1
        versionProbeGeneration &+= 1
        for task in versionProbeTasks.values { task.cancel() }
        versionProbeTasks.removeAll()
        pairingTask?.cancel()
        pairingTask = nil
        let closingSecret = pairingCode.flatMap(Self.parseSecret)
        pairingCode = nil
        access.terminatePendingOfferProcess()
        // Only run deferred relay/disk cancel when bound to the closed window's secret so a
        // delayed close before onCode cannot cancel a replacement offer from a reopened window.
        if let closingSecret {
            // Keep the durable outcome for the next visible refresh, not a hidden task.
            Task { @MainActor in
                do {
                    try await access.cancelPairing(secret: closingSecret)
                } catch {
                    setStatus(joinStatus, error.localizedDescription)
                }
            }
        }
    }
}

private final class CardContainerView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.borderWidth = 1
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
            layer?.borderColor = NSColor.separatorColor.cgColor
            layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.5).cgColor
        }
    }

    func setContent(_ content: NSView, width: CGFloat) {
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: width),
            content.leadingAnchor.constraint(equalTo: leadingAnchor),
            content.trailingAnchor.constraint(equalTo: trailingAnchor),
            content.topAnchor.constraint(equalTo: topAnchor),
            content.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
}

@MainActor
private final class MenuActionTarget: NSObject {
    private let handler: () -> Void

    init(_ handler: @escaping () -> Void) {
        self.handler = handler
    }

    @objc func invoked() {
        handler()
    }
}

private final class MuxBehindBadgeView: NSView {
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "mux")

    init(toolTip: String) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 4
        layer?.borderWidth = 0.5
        self.toolTip = toolTip

        icon.symbolConfiguration = .init(pointSize: 9.5, weight: .regular)
        icon.contentTintColor = .secondaryLabelColor
        icon.imageScaling = .scaleProportionallyDown
        icon.image = NSImage(
            systemSymbolName: "arrow.up.circle",
            accessibilityDescription: "Mux server update available"
        )
        icon.setContentHuggingPriority(.required, for: .horizontal)
        icon.setContentCompressionResistancePriority(.required, for: .horizontal)
        icon.translatesAutoresizingMaskIntoConstraints = false

        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize - 1, weight: .regular)
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byClipping
        label.setContentHuggingPriority(.required, for: .horizontal)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)

        let stack = NSStackView(views: [icon, label])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 3
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 11),
            icon.heightAnchor.constraint(equalToConstant: 11),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 5),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -5),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 1),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -1),
        ])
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
            layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.08).cgColor
            layer?.borderColor = NSColor.separatorColor.cgColor
        }
    }
}

private final class HairlineDividerView: NSView {
    init(width: CGFloat) {
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: width),
            heightAnchor.constraint(equalToConstant: 1),
        ])
        updateLayerColor()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateLayerColor()
    }

    private func updateLayerColor() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.separatorColor.cgColor
        }
    }
}
