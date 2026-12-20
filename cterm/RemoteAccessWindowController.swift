import AppKit
import CoreImage.CIFilterBuiltins

/// File › Remote Access…: the relay, letting paired devices into this Mac, pairing a device with
/// a QR code, the device list, and letting devices reach a Linux host.
@MainActor
final class RemoteAccessWindowController: NSWindowController, NSWindowDelegate {
    private static var shared: RemoteAccessWindowController?

    static func show() {
        let controller = shared ?? RemoteAccessWindowController()
        shared = controller
        controller.refresh()
        controller.window?.center()
        controller.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// The window's content, laid out but never shown, for `screenshot`/`audit` target
    /// `remote_access` (isolated instances must not put windows on screen). `pairingCode` shows
    /// the pairing panel with that code.
    static func contentForInspection(pairingCode: String? = nil) -> NSView {
        let controller = shared ?? RemoteAccessWindowController()
        shared = controller
        controller.refresh()
        if let pairingCode { controller.showCode(pairingCode) }
        let view = controller.window!.contentView!
        view.layoutSubtreeIfNeeded()
        return view
    }

    private let access = RemoteAccess.shared
    private let relayLabel = NSTextField(wrappingLabelWithString: "")
    private let relayHostField = NSTextField()
    private let relayIPField = NSTextField()
    private let relayButton = NSButton(title: "Set Up Relay", target: nil, action: nil)
    private let hostingCheckbox = NSButton(checkboxWithTitle: "Allow paired devices to connect to this Mac", target: nil, action: nil)
    private let pairButton = NSButton(title: "Pair a Device…", target: nil, action: nil)
    private let qrView = NSImageView()
    private var pairingCode: String?
    private let copyButton = NSButton(title: "Copy Code", target: nil, action: nil)
    private let devicesStack = NSStackView()
    private let linuxHostField = NSTextField()
    private let linuxButton = NSButton(title: "Let Devices Reach Host", target: nil, action: nil)
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private var pairingTask: Task<Void, Never>?

    private init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 540, height: 600),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "Remote Access"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        buildContent(in: window)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func buildContent(in window: NSWindow) {
        relayHostField.placeholderString = "SSH host of the relay box"
        relayIPField.placeholderString = "Public IP (optional)"
        relayIPField.toolTip = "Left blank, cTerm uses the address `ssh` connects to."
        relayButton.target = self
        relayButton.action = #selector(setUpRelay)
        hostingCheckbox.target = self
        hostingCheckbox.action = #selector(toggleHosting)
        pairButton.target = self
        pairButton.action = #selector(pairDevice)
        copyButton.target = self
        copyButton.action = #selector(copyCode)
        linuxHostField.placeholderString = "SSH host"
        linuxButton.target = self
        linuxButton.action = #selector(enableLinuxHost)
        qrView.imageScaling = .scaleProportionallyUpOrDown
        qrView.widthAnchor.constraint(equalToConstant: 260).isActive = true
        qrView.heightAnchor.constraint(equalToConstant: 260).isActive = true
        devicesStack.orientation = .vertical
        devicesStack.alignment = .leading
        devicesStack.spacing = 4
        statusLabel.textColor = .secondaryLabelColor

        let relayRow = NSStackView(views: [relayHostField, relayIPField, relayButton])
        relayRow.spacing = 8
        relayHostField.widthAnchor.constraint(equalToConstant: 170).isActive = true
        relayIPField.widthAnchor.constraint(equalToConstant: 170).isActive = true
        let pairRow = NSStackView(views: [pairButton, copyButton])
        pairRow.spacing = 8
        let linuxRow = NSStackView(views: [linuxHostField, linuxButton])
        linuxRow.spacing = 8
        linuxHostField.widthAnchor.constraint(equalToConstant: 200).isActive = true

        let stack = NSStackView(views: [
            Self.heading("Relay"),
            Self.note("A Linux box all your devices can reach. It forwards encrypted traffic when two devices cannot connect directly, and lets in only devices you paired. Uses TCP and UDP \(RemoteAccess.relayPort)."),
            relayLabel,
            relayRow,
            Self.heading("This Mac"),
            hostingCheckbox,
            pairRow,
            qrView,
            Self.note("Paired devices:"),
            devicesStack,
            Self.heading("Linux Host"),
            Self.note("Makes a Linux host you already reach over SSH a paired host of this Mac, reachable through the relay. Needs a relay."),
            linuxRow,
            statusLabel,
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        for view in [relayLabel, statusLabel] {
            view.widthAnchor.constraint(equalToConstant: 500).isActive = true
        }
        window.contentView = stack
    }

    private static func heading(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .boldSystemFont(ofSize: NSFont.systemFontSize + 1)
        return label
    }

    private static func note(_ text: String) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.textColor = .secondaryLabelColor
        label.widthAnchor.constraint(equalToConstant: 500).isActive = true
        return label
    }

    private func refresh() {
        relayLabel.stringValue = access.relayURL.map { "Relay: \($0)" + (access.relayAdminHost.map { " (on \($0))" } ?? "") }
            ?? "No relay yet: devices can only connect on the same network."
        if relayHostField.stringValue.isEmpty { relayHostField.stringValue = access.relayAdminHost ?? "" }
        hostingCheckbox.state = access.hostingEnabled ? .on : .off
        pairButton.isEnabled = access.hostingEnabled
        showCode(nil)
        refreshDevices()
    }

    private func refreshDevices() {
        Task {
            let devices = (try? await access.devices()) ?? []
            for view in devicesStack.arrangedSubviews { view.removeFromSuperview() }
            if devices.isEmpty {
                devicesStack.addArrangedSubview(Self.note("None"))
            }
            for device in devices {
                let label = NSTextField(labelWithString: "\(device.label)  (\(device.id.prefix(12))…)")
                let revoke = NSButton(title: "Revoke", target: self, action: #selector(revokeDevice(_:)))
                revoke.identifier = NSUserInterfaceItemIdentifier(device.id)
                revoke.controlSize = .small
                let row = NSStackView(views: [label, revoke])
                row.spacing = 8
                devicesStack.addArrangedSubview(row)
            }
            fitWindow()
        }
    }

    private func showCode(_ code: String?) {
        qrView.isHidden = code == nil
        copyButton.isHidden = code == nil
        pairingCode = code
        qrView.image = code.flatMap(Self.qrImage)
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
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 6, y: 6)) else { return nil }
        let rep = NSCIImageRep(ciImage: output)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }

    private func run(_ button: NSButton, _ work: @escaping () async throws -> String?) {
        button.isEnabled = false
        Task {
            do {
                statusLabel.stringValue = try await work() ?? ""
            } catch {
                statusLabel.stringValue = error.localizedDescription
            }
            button.isEnabled = true
            refresh()
        }
    }

    @objc private func setUpRelay() {
        let host = relayHostField.stringValue
        let ip = relayIPField.stringValue
        run(relayButton) { [access, statusLabel] in
            let warning = try await access.setUpRelay(sshHost: host, ip: ip) { statusLabel.stringValue = $0 }
            return warning ?? "Relay ready. Pair devices from this window; they reach this Mac anywhere."
        }
    }

    @objc private func toggleHosting() {
        let enabled = hostingCheckbox.state == .on
        run(hostingCheckbox) { [access] in
            try await access.setHostingEnabled(enabled)
            guard enabled else { return "Paired devices can no longer connect to this Mac." }
            return await Task.detached { RemoteAccess.firewallWarning() }.value
                ?? (access.relayURL == nil ? "Devices on the same network can connect. Set up a relay to reach this Mac from anywhere." : "Paired devices can connect to this Mac.")
        }
    }

    @objc private func pairDevice() {
        pairingTask?.cancel()
        pairButton.isEnabled = false
        statusLabel.stringValue = "Scan or paste the code on the other device (same network). It works once, for 10 minutes."
        pairingTask = Task {
            do {
                let device = try await access.pairDevice { code in self.showCode(code) }
                showCode(nil)
                if let device {
                    statusLabel.stringValue = "Paired \(device.label)."
                        + (device.relayError.map { " It can connect on this network only: adding it to the relay failed (\($0))." } ?? "")
                } else {
                    statusLabel.stringValue = "The pairing code expired."
                }
            } catch {
                showCode(nil)
                statusLabel.stringValue = error.localizedDescription
            }
            pairButton.isEnabled = access.hostingEnabled
            refreshDevices()
        }
    }

    @objc private func copyCode() {
        NSPasteboard.general.clearContents()
        guard let pairingCode else { return }
        NSPasteboard.general.setString(pairingCode, forType: .string)
    }

    @objc private func revokeDevice(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue else { return }
        run(sender) { [access] in
            try await access.revoke(id)
            return "Revoked."
        }
    }

    @objc private func enableLinuxHost() {
        let host = linuxHostField.stringValue
        run(linuxButton) { [access, statusLabel] in
            let peer = try await access.enableLinuxHost(sshHost: host) { statusLabel.stringValue = $0 }
            return "\(peer.name) is ready. Open it with File › Connect to Server."
        }
    }

    func windowWillClose(_ notification: Notification) {
        access.cancelPairing()
        pairingTask?.cancel()
        showCode(nil)
    }
}
