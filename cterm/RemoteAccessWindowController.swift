import AppKit
import CoreImage.CIFilterBuiltins

/// File › Remote Access…: swarm relay setup / migration, immediate join QR/URL when hosting,
/// explicit join confirmation, live Swarm Members with Kick, and adding Linux servers.
@MainActor
final class RemoteAccessWindowController: NSWindowController, NSWindowDelegate {
    private static var shared: RemoteAccessWindowController?

    static func show() {
        let controller = shared ?? RemoteAccessWindowController()
        shared = controller
        controller.isWindowOpen = true
        controller.refresh(startOfferIfHosting: true)
        controller.window?.center()
        controller.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Side-effect-free content inspection for `screenshot`/`audit` target `remote_access`
    /// (isolated instances must not put windows on screen or start background offers).
    static func contentForInspection(pairingCode: String? = nil) -> NSView {
        let controller = shared ?? RemoteAccessWindowController()
        shared = controller
        controller.refresh(startOfferIfHosting: false)
        if let pairingCode { controller.showCode(pairingCode) }
        let view = controller.window!.contentView!
        view.layoutSubtreeIfNeeded()
        return view
    }

    private static let width: CGFloat = 520

    private let access = RemoteAccess.shared

    // Migration / Mode banner
    private let migrationSection = NSStackView()
    private let migrationHeading = RemoteAccessWindowController.heading("Swarm Migration")
    private let migrationNote = RemoteAccessWindowController.note("")
    private let migrationPrimaryButton = NSButton(title: "Migrate to Swarm…", target: nil, action: nil)
    private let migrationSecondaryButton = NSButton(title: "Migrate with SSH hosts…", target: nil, action: nil)
    private let secondarySshBox = NSStackView()
    private let secondaryRelayField = NSTextField()
    private let secondaryLinuxField = NSTextField()
    private let secondaryRunMigrateButton = NSButton(title: "Run Migration", target: nil, action: nil)
    private let migrationStatus = RemoteAccessWindowController.status()

    // Relay setup
    private let relayHostField = NSTextField()
    private let relayButton = NSButton(title: "Set Up", target: nil, action: nil)
    private var relaySetupRow: NSStackView?
    private let relayStatus = RemoteAccessWindowController.status()

    // Hosting + immediate join QR/URL + Swarm Members
    private let hostingCheckbox = NSButton(checkboxWithTitle: "Allow access to this Mac", target: nil, action: nil)
    private let joinUrlField = NSTextField(labelWithString: "")
    private let copyButton = NSButton(title: "Copy URL", target: nil, action: nil)
    private let newCodeButton = NSButton(title: "New Join Code", target: nil, action: nil)
    private let joinSwarmButton = NSButton(title: "Join Existing Swarm…", target: nil, action: nil)
    private let qrView = NSImageView()
    private var pairingCode: String?
    private let macStatus = RemoteAccessWindowController.status()
    private let membersHeading = RemoteAccessWindowController.note("Swarm Members")
    private let membersStack = NSStackView()

    // Linux server setup
    private let linuxHostField = NSTextField()
    private let linuxButton = NSButton(title: "Add Server", target: nil, action: nil)
    private let linuxStatus = RemoteAccessWindowController.status()

    private var pairingTask: Task<Void, Never>?
    private var offerGeneration: UInt64 = 0
    private var isWindowOpen = false
    private var lastOfferDeniedLabel: String?
    private var swarmObserver: NSObjectProtocol?

    private init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: Self.width + 40, height: 560),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "Remote Access"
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
        migrationPrimaryButton.target = self
        migrationPrimaryButton.action = #selector(migrationPrimaryAction)
        migrationSecondaryButton.target = self
        migrationSecondaryButton.action = #selector(toggleSecondarySshMigration)
        secondaryRelayField.placeholderString = "Relay SSH host, e.g. devbox-cterm-relay"
        secondaryLinuxField.placeholderString = "Optional Linux SSH hosts (comma-separated)"
        secondaryRunMigrateButton.target = self
        secondaryRunMigrateButton.action = #selector(runSecondaryMigration)

        secondarySshBox.orientation = .vertical
        secondarySshBox.alignment = .leading
        secondarySshBox.spacing = 6
        secondaryRelayField.widthAnchor.constraint(equalToConstant: 340).isActive = true
        secondaryLinuxField.widthAnchor.constraint(equalToConstant: 340).isActive = true
        secondarySshBox.addArrangedSubview(secondaryRelayField)
        secondarySshBox.addArrangedSubview(secondaryLinuxField)
        secondarySshBox.addArrangedSubview(secondaryRunMigrateButton)
        secondarySshBox.isHidden = true

        let migrationButtons = NSStackView(views: [migrationPrimaryButton, migrationSecondaryButton])
        migrationButtons.spacing = 8
        migrationSection.orientation = .vertical
        migrationSection.alignment = .leading
        migrationSection.spacing = 8
        migrationSection.addArrangedSubview(migrationHeading)
        migrationSection.addArrangedSubview(migrationNote)
        migrationSection.addArrangedSubview(migrationButtons)
        migrationSection.addArrangedSubview(secondarySshBox)
        migrationSection.addArrangedSubview(migrationStatus)

        relayHostField.placeholderString = "SSH host, e.g. devbox-cterm-relay"
        relayButton.target = self
        relayButton.action = #selector(setUpRelay)

        hostingCheckbox.target = self
        hostingCheckbox.action = #selector(toggleHosting)
        copyButton.target = self
        copyButton.action = #selector(copyCode)
        newCodeButton.target = self
        newCodeButton.action = #selector(generateNewJoinCode)
        joinSwarmButton.target = self
        joinSwarmButton.action = #selector(promptJoinSwarm)

        joinUrlField.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        joinUrlField.lineBreakMode = .byTruncatingMiddle
        joinUrlField.isSelectable = true
        joinUrlField.widthAnchor.constraint(equalToConstant: Self.width).isActive = true
        joinUrlField.isHidden = true

        qrView.imageScaling = .scaleProportionallyUpOrDown
        qrView.widthAnchor.constraint(equalToConstant: 240).isActive = true
        qrView.heightAnchor.constraint(equalToConstant: 240).isActive = true

        membersStack.orientation = .vertical
        membersStack.alignment = .leading
        membersStack.spacing = 4

        linuxHostField.placeholderString = "SSH host, e.g. devbox"
        linuxButton.target = self
        linuxButton.action = #selector(setUpLinuxServer)

        let codeButtons = NSStackView(views: [copyButton, newCodeButton, joinSwarmButton])
        codeButtons.spacing = 8

        let stack = Self.column(spacing: 20, [
            migrationSection,
            {
                let row = Self.row(relayHostField, relayButton)
                relaySetupRow = row
                return Self.column(spacing: 8, [
                    Self.heading("Swarm Relay"),
                    Self.note("A Linux server all swarm nodes reach. Needs TCP/UDP \(RemoteAccess.relayPort) and TCP \(RemoteAccess.relayControlPort) open."),
                    row,
                    relayStatus,
                ])
            }(),
            Self.column(spacing: 8, [
                Self.heading("This Mac & Join Code"),
                Self.note("When hosting is on, a single-use join QR code and URL appear immediately. Joining requires explicit confirmation on this Mac."),
                hostingCheckbox,
                codeButtons,
                joinUrlField,
                qrView,
                macStatus,
                membersHeading,
                membersStack,
            ]),
            Self.column(spacing: 8, [
                Self.heading("Add a Linux Server to the Swarm"),
                Self.note("Installs cterm-net over SSH, admits the server to the swarm, and starts serving. Every Mac in the swarm sees it immediately."),
                Self.row(linuxHostField, linuxButton),
                linuxStatus,
            ]),
        ])
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        window.contentView = stack
        showCode(nil)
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
        label.widthAnchor.constraint(equalToConstant: width).isActive = true
        return label
    }

    private static func status() -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: "")
        label.widthAnchor.constraint(equalToConstant: width).isActive = true
        label.isHidden = true
        return label
    }

    private static func row(_ field: NSView, _ button: NSView) -> NSStackView {
        if field is NSTextField { field.widthAnchor.constraint(equalToConstant: 320).isActive = true }
        let row = NSStackView(views: [field, button])
        row.spacing = 8
        return row
    }

    private func setStatus(_ label: NSTextField, _ text: String) {
        label.stringValue = text
        label.isHidden = text.isEmpty
        fitWindow()
    }

    private func refresh(startOfferIfHosting: Bool) {
        if relayHostField.stringValue.isEmpty { relayHostField.stringValue = access.relayAdminHost ?? "" }
        setStatus(relayStatus, access.relayURL.map { "Relay: \($0)" } ?? "No relay configured yet.")
        hostingCheckbox.state = access.hostingEnabled ? .on : .off

        let mode = access.migrationMode
        switch mode {
        case .migrationInProgress:
            migrationSection.isHidden = false
            migrationHeading.stringValue = "Resume Swarm Migration"
            migrationNote.stringValue = "A previous swarm migration did not finish. Click Resume to complete cutover using the exact same staged genesis."
            migrationPrimaryButton.title = "Resume Swarm Migration"
            migrationSecondaryButton.isHidden = true
            secondarySshBox.isHidden = true
        case .provisioningMac:
            migrationSection.isHidden = false
            migrationHeading.stringValue = "Migrate to Swarm"
            migrationNote.stringValue = "Upgrade your relay and Linux servers to swarm mode. Running cterm-mux sessions survive; open TCP \(RemoteAccess.relayControlPort) alongside TCP/UDP \(RemoteAccess.relayPort)."
            migrationPrimaryButton.title = "Migrate to Swarm…"
            migrationSecondaryButton.isHidden = true
            secondarySshBox.isHidden = true
        case .secondaryMac:
            migrationSection.isHidden = false
            migrationHeading.stringValue = "Join Existing Swarm"
            migrationNote.stringValue = "This Mac was paired with a legacy host. Join the migrated swarm using the QR/URL shown on a hosting Mac, or run migration with SSH hosts if this Mac manages the relay."
            migrationPrimaryButton.title = "Join Existing Swarm…"
            migrationSecondaryButton.isHidden = false
        case .swarmActive, .fresh:
            migrationSection.isHidden = true
            secondarySshBox.isHidden = true
        }

        let disableFreshRelaySetup = (mode == .swarmActive || mode == .migrationInProgress || mode == .provisioningMac)
        relaySetupRow?.isHidden = disableFreshRelaySetup
        relayHostField.isEnabled = !disableFreshRelaySetup
        relayButton.isEnabled = !disableFreshRelaySetup
        joinSwarmButton.isHidden = (mode == .swarmActive)
        newCodeButton.isHidden = !(mode == .swarmActive && access.hostingEnabled && pairingCode == nil)

        refreshMembersOnly()

        if startOfferIfHosting {
            if mode == .swarmActive {
                Task {
                    await access.refreshSwarmStatus(refresh: true)
                    if let warning = await access.reconcileOutstandingApprovedJoins() {
                        setStatus(macStatus, warning)
                    }
                }
                if access.hostingEnabled && pairingCode == nil && pairingTask == nil {
                    startLiveOffer()
                }
            }
        }
    }

    /// Updates ONLY the Swarm Members list and error text — never clears an active QR code or re-mints an offer.
    private func refreshMembersOnly() {
        for view in membersStack.arrangedSubviews { view.removeFromSuperview() }
        if access.isSwarmEnabled {
            if let err = access.lastSwarmError, access.latestSwarmStatus == nil {
                setStatus(macStatus, err)
            }
            let status = access.latestSwarmStatus
            let selfID = status?.self_id
            let members = status?.members ?? []
            for member in members {
                let isSelf = (member.id == selfID)
                let roleTag = member.role == "admin" ? "Mac" : "Linux"
                let serveTag = member.serves ? "hosting" : "client"
                let selfTag = isSelf ? " (this Mac)" : ""
                let label = NSTextField(labelWithString: "\(member.label)\(selfTag)  •  \(roleTag), \(serveTag)  (\(member.id.prefix(12))…)")
                var views: [NSView] = [label]
                if !isSelf {
                    let kick = NSButton(title: "Kick", target: self, action: #selector(kickMember(_:)))
                    kick.identifier = NSUserInterfaceItemIdentifier(member.id)
                    kick.toolTip = member.label
                    kick.controlSize = .small
                    views.append(kick)
                }
                let row = NSStackView(views: views)
                row.spacing = 8
                membersStack.addArrangedSubview(row)
            }
            membersHeading.stringValue = status.map { "Swarm Members (epoch \($0.epoch ?? 0))" } ?? "Swarm Members"
            membersHeading.isHidden = members.isEmpty
            membersStack.isHidden = members.isEmpty
            fitWindow()
            return
        }

        // Legacy pre-migration view
        Task {
            let devices = (try? await access.devices()) ?? []
            for view in membersStack.arrangedSubviews { view.removeFromSuperview() }
            for device in devices {
                let label = NSTextField(labelWithString: "\(device.label)  (\(device.id.prefix(12))…)")
                membersStack.addArrangedSubview(label)
            }
            membersHeading.stringValue = "Legacy Paired Devices"
            membersHeading.isHidden = devices.isEmpty
            membersStack.isHidden = devices.isEmpty
            fitWindow()
        }
    }

    private func showCode(_ code: String?) {
        pairingCode = code
        qrView.isHidden = (code == nil)
        copyButton.isHidden = (code == nil)
        joinUrlField.isHidden = (code == nil)
        joinUrlField.stringValue = code ?? ""
        qrView.image = code.flatMap(Self.qrImage)
        newCodeButton.isHidden = !(access.migrationMode == .swarmActive && access.hostingEnabled && code == nil)
        fitWindow()
    }

    private func fitWindow() {
        guard let window, let content = window.contentView else { return }
        content.layoutSubtreeIfNeeded()
        window.setContentSize(content.fittingSize)
    }

    private static func qrImage(_ text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 5, y: 5)) else { return nil }
        let rep = NSCIImageRep(ciImage: output)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }

    private func startLiveOffer() {
        guard isWindowOpen else { return }
        pairingTask?.cancel()
        offerGeneration &+= 1
        let gen = offerGeneration
        lastOfferDeniedLabel = nil
        pairingTask = Task { [weak self] in
            guard let self, self.offerGeneration == gen, self.isWindowOpen, !Task.isCancelled else { return }
            do {
                let joined = try await self.access.startJoinOffer(
                    onCode: { [weak self] code in
                        guard let self else { return }
                        guard self.isWindowOpen else {
                            self.access.cancelPairing()
                            return
                        }
                        guard self.offerGeneration == gen else { return }
                        self.showCode(code)
                        self.setStatus(self.macStatus, "Scan or paste this URL on another Mac on the same network. Single-use, valid for 10 minutes.")
                    },
                    onPending: { [weak self] pending in
                        guard let self, self.offerGeneration == gen, self.isWindowOpen else { return }
                        self.confirmPendingJoin(pending)
                    }
                )
                guard self.offerGeneration == gen else { return }
                self.showCode(nil)
                if let joined {
                    self.access.clearOutstandingApprovedJoin(id: joined.id)
                    self.setStatus(self.macStatus, "Admitted \(joined.label) (\(RemoteAccess.fingerprint(joined.id))) to the swarm. Click New Join Code to add another Mac.")
                } else if let deniedLabel = self.lastOfferDeniedLabel {
                    self.setStatus(self.macStatus, "Denied join request from \(deniedLabel) and invalidated the join code.")
                } else if let warning = await self.access.reconcileOutstandingApprovedJoins() {
                    self.setStatus(self.macStatus, warning)
                } else {
                    self.setStatus(self.macStatus, "Join code ended or expired. Click New Join Code to create another.")
                }
            } catch {
                guard self.offerGeneration == gen else { return }
                self.showCode(nil)
                self.setStatus(self.macStatus, error.localizedDescription)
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
        alert.messageText = "Allow “\(pending.label)” to Join Swarm?"
        alert.informativeText = """
        Device Fingerprint: \(fp)
        Role: Admin (Mac)
        Hosting: \(pending.serves ? "Yes" : "No")

        Verify this fingerprint matches the joining Mac’s screen. Approving grants Admin authority to admit or kick members and reciprocal terminal access to all hosting swarm members. Denying immediately invalidates this join code.
        """
        // Default to Deny so accidental Return never admits an unverified device.
        alert.addButton(withTitle: "Deny")
        alert.addButton(withTitle: "Allow")
        let response = alert.runModal()
        let approve = (response == .alertSecondButtonReturn)
        if approve {
            access.recordApprovedJoin(pending)
        } else {
            lastOfferDeniedLabel = pending.label
        }
        Task {
            do {
                try await access.decideJoinOffer(secret: pending.secret, id: pending.id, approve: approve)
                if !approve {
                    showCode(nil)
                    setStatus(macStatus, "Denied join request from \(pending.label) and invalidated the join code.")
                }
            } catch {
                setStatus(macStatus, error.localizedDescription)
            }
        }
    }

    private func run(
        _ button: NSButton,
        status: NSTextField,
        startOfferAfter: Bool = false,
        _ work: @escaping @MainActor (@escaping (String) -> Void) async throws -> String
    ) {
        button.isEnabled = false
        Task {
            let result: String
            do {
                result = try await work { self.setStatus(status, $0) }
            } catch {
                result = error.localizedDescription
            }
            button.isEnabled = true
            refresh(startOfferIfHosting: startOfferAfter && isWindowOpen)
            setStatus(status, result)
        }
    }

    @objc private func setUpRelay() {
        let host = relayHostField.stringValue
        run(relayButton, status: relayStatus, startOfferAfter: true) { [access] progress in
            let warning = try await access.setUpRelay(sshHost: host, ip: "", onStatus: progress)
            return warning ?? "Relay and swarm ready: \(access.relayURL ?? host)."
        }
    }

    @objc private func toggleHosting() {
        let enabled = hostingCheckbox.state == .on
        if !enabled {
            pairingTask?.cancel()
            pairingTask = nil
            showCode(nil)
        }
        run(hostingCheckbox, status: macStatus, startOfferAfter: enabled) { [access] _ in
            try await access.setHostingEnabled(enabled)
            guard enabled else { return "Hosting disabled. Other nodes can no longer connect to this Mac." }
            return await Task.detached { RemoteAccess.firewallWarning() }.value
                ?? "Hosting enabled. Join QR and URL are ready."
        }
    }

    @objc private func copyCode() {
        guard let pairingCode else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(pairingCode, forType: .string)
    }

    @objc private func generateNewJoinCode() {
        guard access.migrationMode == .swarmActive, access.hostingEnabled else { return }
        startLiveOffer()
    }

    /// Single shared two-step join prompt used by File › Remote Access… and File › Connect to Server….
    /// Shows this Mac's own fingerprint, verifies the inviter's fingerprint from the v=2 URL,
    /// defaults to Cancel, and requires an explicit unchecked-by-default opt-in to host.
    /// Strictly parses a v=2 join URL, rejecting duplicate `v`, `id`, `name`, or `s` parameters.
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
        var secret: String?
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
            case "s":
                if secret != nil { return nil }
                secret = item.value
            default:
                break
            }
        }
        guard version == "2",
              let id = inviterID, id.count == 64, id.allSatisfy(\.isHexDigit),
              let sec = secret, !sec.isEmpty else {
            return nil
        }
        return (id, (inviterName?.isEmpty == false ? inviterName! : "Hosting Mac"))
    }

    static func promptJoinSwarmRequest() async -> (code: String, expectedInviterID: String, serves: Bool)? {
        let localID = (try? await RemoteAccess.shared.nodeID()) ?? ""
        let localFP = localID.isEmpty ? "(unavailable)" : RemoteAccess.fingerprint(localID)

        let step1 = NSAlert()
        step1.messageText = "Join Existing Swarm"
        step1.informativeText = """
        This Mac’s Fingerprint: \(localFP)

        Open File › Remote Access… on a hosting Mac in the swarm and paste its join URL below. Compare this Mac’s fingerprint on the inviting Mac when prompted.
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
        step2.messageText = "Confirm Swarm Invitation"
        step2.informativeText = """
        Inviter: \(preview.inviterName)
        Inviter Fingerprint: \(inviterFP)
        This Mac’s Fingerprint: \(localFP)

        Joining grants this Mac Admin authority to admit or kick members and grants reciprocal terminal access to any swarm members that enable hosting.
        """
        // Default to Cancel so accidental Return does not join an unverified swarm.
        step2.addButton(withTitle: "Cancel")
        step2.addButton(withTitle: "Join")
        let hostToggle = NSButton(checkboxWithTitle: "Allow other swarm members to connect to this Mac", target: nil, action: nil)
        hostToggle.state = .off
        hostToggle.sizeToFit()
        step2.accessoryView = hostToggle
        guard step2.runModal() == .alertSecondButtonReturn else { return nil }
        return (code, preview.inviterID, hostToggle.state == .on)
    }

    @objc private func promptJoinSwarm() {
        Task { @MainActor in
            guard let req = await Self.promptJoinSwarmRequest() else { return }
            run(joinSwarmButton, status: macStatus) { [access] _ in
                let status = try await access.joinSwarm(
                    code: req.code,
                    expectedInviterID: req.expectedInviterID,
                    serves: req.serves
                )
                return "Joined swarm (epoch \(status.epoch ?? 0)). Open File › Connect to Server… to see all servers."
            }
        }
    }

    @objc private func kickMember(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue else { return }
        let name = sender.toolTip ?? String(id.prefix(12))
        let alert = NSAlert()
        alert.messageText = "Kick “\(name)” from the Swarm?"
        alert.informativeText = "This permanently revokes \(name)’s cterm-net identity (\(id.prefix(16))…) across every node in the swarm—even if it is currently offline—so no future cterm-net connections can be made to or from it. It does not undo commands previously run via shell access."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Kick")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        run(sender, status: macStatus) { [access] _ in
            _ = try await access.kickMember(id: id)
            return "Kicked \(name) from the swarm."
        }
    }

    @objc private func setUpLinuxServer() {
        let host = linuxHostField.stringValue
        run(linuxButton, status: linuxStatus) { [access] progress in
            var confirmed: ConfirmedHostIDChange?
            while true {
                do {
                    let peer = try await access.enableLinuxHost(
                        sshHost: host,
                        confirmedChange: confirmed,
                        onStatus: progress
                    )
                    return "\(peer.name) joined the swarm. Open File › Connect to Server… on any Mac."
                } catch let changed as MigrationChangedHostIDError {
                    let activeNote = changed.previousIDActive == true
                        ? "\n\nNote: The previous identity is still active in Swarm Members. Kick it below if it should no longer have access."
                        : ""
                    let confirm = NSAlert()
                    confirm.messageText = "Host Identity Changed for “\(changed.sshHost)”"
                    confirm.informativeText = """
                    Previous fingerprint: \(RemoteAccess.fingerprint(changed.oldID))
                    Current fingerprint: \(RemoteAccess.fingerprint(changed.newID))\(activeNote)

                    Only confirm if you intentionally rebuilt or replaced \(changed.sshHost).
                    """
                    confirm.alertStyle = .warning
                    confirm.addButton(withTitle: "Cancel")
                    confirm.addButton(withTitle: "Confirm Replacement")
                    guard confirm.runModal() == .alertSecondButtonReturn else {
                        throw RemoteAccessError("Cancelled adding \(changed.sshHost) because its identity changed.")
                    }
                    confirmed = ConfirmedHostIDChange(
                        sshHost: changed.sshHost,
                        previousID: changed.oldID,
                        replacementID: changed.newID
                    )
                }
            }
        }
    }

    @objc private func migrationPrimaryAction() {
        switch access.migrationMode {
        case .secondaryMac:
            promptJoinSwarm()
        case .migrationInProgress:
            guard let staged = access.stagedMigrationState else { return }
            let stagedHosts = staged.linuxTargets.map(\.sshHost)
            let knownHosts = access.linuxServers.compactMap(\.sshHost)
            guard confirmMigrationInventory(
                relayHost: staged.relayAdminHost,
                selectedLinuxHosts: stagedHosts,
                knownLinuxHosts: knownHosts
            ) else {
                return
            }
            runMigrationWithHostIDConfirmation(
                button: migrationPrimaryButton,
                relayHost: staged.relayAdminHost,
                linuxHosts: stagedHosts
            )
        case .provisioningMac:
            let knownHosts = access.linuxServers.compactMap(\.sshHost)
            guard confirmMigrationInventory(
                relayHost: access.relayAdminHost ?? "(from saved config)",
                selectedLinuxHosts: knownHosts,
                knownLinuxHosts: knownHosts
            ) else {
                return
            }
            // Pass the exact reviewed [String] inventory so migration cannot silently drift.
            runMigrationWithHostIDConfirmation(
                button: migrationPrimaryButton,
                relayHost: access.relayAdminHost,
                linuxHosts: knownHosts
            )
        case .swarmActive, .fresh:
            break
        }
    }

    private func confirmMigrationInventory(
        relayHost: String,
        selectedLinuxHosts: [String],
        knownLinuxHosts: [String]
    ) -> Bool {
        let selectedSet = Set(selectedLinuxHosts)
        let omitted = knownLinuxHosts.filter { !selectedSet.contains($0) }
        let linuxSummary = selectedLinuxHosts.isEmpty
            ? "None (warning: any existing Linux servers will remain on legacy authorized_devices)"
            : selectedLinuxHosts.joined(separator: ", ")
        let omittedWarning = omitted.isEmpty
            ? ""
            : "\n• Omitted known Linux servers (will remain on legacy authorized_devices): \(omitted.joined(separator: ", "))"

        let alert = NSAlert()
        alert.messageText = "Review Migration Inventory"
        alert.informativeText = """
        Relay SSH host: \(relayHost)
        Linux servers to migrate: \(linuxSummary)\(omittedWarning)

        • Running cterm-mux terminal sessions survive untouched; active cterm-net connections briefly reconnect.
        • TCP \(RemoteAccess.relayControlPort) must be reachable on the relay alongside TCP/UDP \(RemoteAccess.relayPort).
        • Unmigrated secondary Macs will lose access at cutover until they complete a one-time join using the QR/URL shown here.
        """
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Migrate")
        return alert.runModal() == .alertSecondButtonReturn
    }

    private func runMigrationWithHostIDConfirmation(
        button: NSButton,
        relayHost: String?,
        linuxHosts: [String]?,
        confirmed: Set<ConfirmedHostIDChange> = []
    ) {
        run(button, status: migrationStatus, startOfferAfter: true) { [access] progress in
            var confirmedChanges = confirmed
            while true {
                do {
                    let status = try await access.migrateToSwarm(
                        relayHost: relayHost,
                        linuxSshHosts: linuxHosts,
                        confirmedChanges: confirmedChanges,
                        onStatus: progress
                    )
                    return "Migration complete (epoch \(status.epoch ?? 1)). Secondary Macs can now join using the QR/URL below."
                } catch let changed as MigrationChangedHostIDError {
                    let confirm = NSAlert()
                    confirm.messageText = "Host Identity Changed for “\(changed.sshHost)”"
                    confirm.informativeText = """
                    Previously saved fingerprint: \(RemoteAccess.fingerprint(changed.oldID))
                    Current host fingerprint: \(RemoteAccess.fingerprint(changed.newID))

                    Only confirm if you intentionally rebuilt or replaced \(changed.sshHost).
                    """
                    confirm.alertStyle = .warning
                    confirm.addButton(withTitle: "Cancel")
                    confirm.addButton(withTitle: "Confirm Replacement")
                    guard confirm.runModal() == .alertSecondButtonReturn else {
                        throw RemoteAccessError("Migration cancelled because \(changed.sshHost)’s identity changed.")
                    }
                    confirmedChanges.insert(ConfirmedHostIDChange(
                        sshHost: changed.sshHost,
                        previousID: changed.oldID,
                        replacementID: changed.newID
                    ))
                }
            }
        }
    }

    @objc private func toggleSecondarySshMigration() {
        secondarySshBox.isHidden.toggle()
        fitWindow()
    }

    @objc private func runSecondaryMigration() {
        let relayHost = secondaryRelayField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let linuxHosts = secondaryLinuxField.stringValue
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let knownHosts = access.linuxServers.compactMap(\.sshHost)
        guard confirmMigrationInventory(relayHost: relayHost, selectedLinuxHosts: linuxHosts, knownLinuxHosts: knownHosts) else {
            return
        }
        runMigrationWithHostIDConfirmation(button: secondaryRunMigrateButton, relayHost: relayHost, linuxHosts: linuxHosts)
    }

    func windowWillClose(_ notification: Notification) {
        isWindowOpen = false
        offerGeneration &+= 1
        pairingTask?.cancel()
        pairingTask = nil
        access.cancelPairing()
        showCode(nil)
        if !access.outstandingApprovedJoins.isEmpty {
            Task { [access] in
                _ = await access.reconcileOutstandingApprovedJoins()
            }
        }
    }
}
