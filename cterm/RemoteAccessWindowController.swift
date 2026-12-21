import AppKit
import CoreImage.CIFilterBuiltins

/// File › Remote Access…: swarm relay setup, immediate join QR/URL when hosting,
/// explicit fingerprint confirmation, live Swarm Members with Kick, and adding Linux servers.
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
    private weak var activeButton: NSButton?
    private var swarmObserver: NSObjectProtocol?

    private init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: Self.width + 40, height: 520),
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

        let relayRow = Self.row(relayHostField, relayButton)
        relaySetupRow = relayRow

        let stack = Self.column(spacing: 20, [
            Self.column(spacing: 8, [
                Self.heading("Swarm Relay"),
                Self.note("A Linux server all swarm nodes reach. Needs TCP/UDP \(RemoteAccess.relayPort) and TCP \(RemoteAccess.relayControlPort) open."),
                relayRow,
                relayStatus,
            ]),
            Self.column(spacing: 8, [
                Self.heading("This Mac & Join Code"),
                Self.note("When hosting is on, a single-use join QR code and URL appear immediately. Joining requires explicit fingerprint confirmation on this Mac."),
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

    private func updateEnrollmentControls() {
        if relayHostField.stringValue.isEmpty { relayHostField.stringValue = access.relayAdminHost ?? "" }
        setStatus(relayStatus, access.relayURL.map { "Relay: \($0)" } ?? "No relay configured yet.")
        let enrolled = access.isSwarmEnabled
        hostingCheckbox.state = access.hostingEnabled ? .on : .off
        hostingCheckbox.isEnabled = enrolled && activeButton !== hostingCheckbox
        relaySetupRow?.isHidden = enrolled
        relayHostField.isEnabled = !enrolled && activeButton !== relayButton
        relayButton.isEnabled = !enrolled && activeButton !== relayButton
        joinSwarmButton.isHidden = enrolled
        newCodeButton.isHidden = !(enrolled && access.hostingEnabled && pairingCode == nil)
        linuxHostField.isEnabled = enrolled && activeButton !== linuxButton
        linuxButton.isEnabled = enrolled && activeButton !== linuxButton
    }

    private func refresh(startOfferIfHosting: Bool) {
        refreshMembersOnly()

        if startOfferIfHosting && access.isSwarmEnabled {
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

    private func refreshMembersOnly() {
        updateEnrollmentControls()
        for view in membersStack.arrangedSubviews { view.removeFromSuperview() }
        guard access.isSwarmEnabled else {
            membersHeading.isHidden = true
            membersStack.isHidden = true
            fitWindow()
            return
        }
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
            let label = NSTextField(labelWithString: "\(member.label)\(selfTag)  •  \(roleTag), \(serveTag)  (\(RemoteAccess.fingerprint(member.id)))")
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
    }

    private func showCode(_ code: String?) {
        pairingCode = code
        qrView.isHidden = (code == nil)
        copyButton.isHidden = (code == nil)
        joinUrlField.isHidden = (code == nil)
        joinUrlField.stringValue = code ?? ""
        qrView.image = code.flatMap(Self.qrImage)
        newCodeButton.isHidden = !(access.isSwarmEnabled && access.hostingEnabled && code == nil)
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
        guard access.isSwarmEnabled, access.hostingEnabled else { return }
        startLiveOffer()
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
            run(joinSwarmButton, status: macStatus, startOfferAfter: req.serves) { [access] progress in
                progress("Joining swarm… Waiting for approval on the inviting Mac.")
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
        alert.informativeText = "This permanently revokes \(name)’s cterm-net identity (\(RemoteAccess.fingerprint(id))) across every node in the swarm—even if it is currently offline—so no future cterm-net connections can be made to or from it. It does not undo commands previously run via shell access."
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
            let peer = try await access.enableLinuxHost(sshHost: host, onStatus: progress)
            return "\(peer.name) joined the swarm. Open File › Connect to Server… on any Mac."
        }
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
