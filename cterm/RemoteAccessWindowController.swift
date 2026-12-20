import AppKit
import CoreImage.CIFilterBuiltins

/// File › Remote Access…, three steps: set up the relay, let paired devices reach this Mac
/// through it (pairing, device list), and let them reach Linux servers this Mac reaches over SSH.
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

    private static let width: CGFloat = 500

    private let access = RemoteAccess.shared
    private let relayHostField = NSTextField()
    private let relayButton = NSButton(title: "Set Up", target: nil, action: nil)
    private let relayStatus = RemoteAccessWindowController.status()
    private let hostingCheckbox = NSButton(checkboxWithTitle: "Allow access to this Mac", target: nil, action: nil)
    private let pairButton = NSButton(title: "Pair a Device…", target: nil, action: nil)
    private let copyButton = NSButton(title: "Copy Code", target: nil, action: nil)
    private let qrView = NSImageView()
    private var pairingCode: String?
    private let macStatus = RemoteAccessWindowController.status()
    private let devicesHeading = RemoteAccessWindowController.note("Paired devices")
    private let devicesStack = NSStackView()
    private let linuxHostField = NSTextField()
    private let linuxButton = NSButton(title: "Set Up", target: nil, action: nil)
    private let linuxStatus = RemoteAccessWindowController.status()
    private var pairingTask: Task<Void, Never>?

    private init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: Self.width + 40, height: 500),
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
        relayHostField.placeholderString = "SSH host, e.g. devbox-cterm-relay"
        relayButton.target = self
        relayButton.action = #selector(setUpRelay)
        hostingCheckbox.target = self
        hostingCheckbox.action = #selector(toggleHosting)
        pairButton.target = self
        pairButton.action = #selector(pairDevice)
        copyButton.target = self
        copyButton.action = #selector(copyCode)
        linuxHostField.placeholderString = "SSH host, e.g. devbox"
        linuxButton.target = self
        linuxButton.action = #selector(setUpLinuxServer)
        qrView.imageScaling = .scaleProportionallyUpOrDown
        qrView.widthAnchor.constraint(equalToConstant: 260).isActive = true
        qrView.heightAnchor.constraint(equalToConstant: 260).isActive = true
        devicesStack.orientation = .vertical
        devicesStack.alignment = .leading
        devicesStack.spacing = 4

        let stack = Self.column(spacing: 24, [
            Self.column(spacing: 10, [
                Self.heading("Setup a Linux Relay"),
                Self.note("A Linux server all your devices can reach. Devices connect through it when they cannot connect directly. Needs TCP and UDP \(RemoteAccess.relayPort) open."),
                Self.row(relayHostField, relayButton),
                relayStatus,
            ]),
            Self.column(spacing: 10, [
                Self.heading("Setup Access from Relay to this Mac"),
                Self.note("Paired devices get this Mac and every Linux server below, from one code."),
                hostingCheckbox,
                Self.row(pairButton, copyButton),
                qrView,
                macStatus,
                devicesHeading,
                devicesStack,
            ]),
            Self.column(spacing: 10, [
                Self.heading("Setup Access from Relay to Linux servers"),
                Self.note("For a Linux server you reach over SSH: installs cterm-net there once. After that, devices reach it through the relay, without SSH."),
                Self.row(linuxHostField, linuxButton),
                linuxStatus,
            ]),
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
        label.widthAnchor.constraint(equalToConstant: width).isActive = true
        return label
    }

    /// A section's status line: hidden while empty.
    private static func status() -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: "")
        label.widthAnchor.constraint(equalToConstant: width).isActive = true
        label.isHidden = true
        return label
    }

    private static func row(_ field: NSView, _ button: NSView) -> NSStackView {
        if field is NSTextField { field.widthAnchor.constraint(equalToConstant: 300).isActive = true }
        let row = NSStackView(views: [field, button])
        row.spacing = 8
        return row
    }

    private func setStatus(_ label: NSTextField, _ text: String) {
        label.stringValue = text
        label.isHidden = text.isEmpty
        fitWindow()
    }

    private func refresh() {
        if relayHostField.stringValue.isEmpty { relayHostField.stringValue = access.relayAdminHost ?? "" }
        setStatus(relayStatus, access.relayURL.map { "Relay: \($0)" } ?? "No relay yet: devices can connect only on the same network.")
        hostingCheckbox.state = access.hostingEnabled ? .on : .off
        pairButton.isEnabled = access.hostingEnabled
        let servers = access.linuxServers.map(\.name)
        setStatus(linuxStatus, servers.isEmpty ? "" : "Set up: \(servers.joined(separator: ", ")).")
        showCode(nil)
        refreshDevices()
    }

    private func refreshDevices() {
        Task {
            let devices = (try? await access.devices()) ?? []
            for view in devicesStack.arrangedSubviews { view.removeFromSuperview() }
            for device in devices {
                let label = NSTextField(labelWithString: "\(device.label)  (\(device.id.prefix(12))…)")
                let revoke = NSButton(title: "Revoke", target: self, action: #selector(revokeDevice(_:)))
                revoke.identifier = NSUserInterfaceItemIdentifier(device.id)
                revoke.controlSize = .small
                let row = NSStackView(views: [label, revoke])
                row.spacing = 8
                devicesStack.addArrangedSubview(row)
            }
            devicesHeading.isHidden = devices.isEmpty
            devicesStack.isHidden = devices.isEmpty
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

    /// Runs `work` with `button` disabled; progress and the result go to the section's `status`.
    private func run(_ button: NSButton, status: NSTextField, _ work: @escaping @MainActor (@escaping (String) -> Void) async throws -> String) {
        button.isEnabled = false
        Task {
            let result: String
            do {
                result = try await work { self.setStatus(status, $0) }
            } catch {
                result = error.localizedDescription
            }
            button.isEnabled = true
            refresh()
            setStatus(status, result)
        }
    }

    @objc private func setUpRelay() {
        let host = relayHostField.stringValue
        run(relayButton, status: relayStatus) { [access] progress in
            let warning = try await access.setUpRelay(sshHost: host, ip: "", onStatus: progress)
            return warning ?? "Relay ready: \(access.relayURL ?? host)."
        }
    }

    @objc private func toggleHosting() {
        let enabled = hostingCheckbox.state == .on
        run(hostingCheckbox, status: macStatus) { [access] _ in
            try await access.setHostingEnabled(enabled)
            guard enabled else { return "Devices can no longer reach this Mac." }
            return await Task.detached { RemoteAccess.firewallWarning() }.value
                ?? (access.relayURL == nil
                    ? "Devices on this network can reach this Mac. Set up a relay to reach it from anywhere."
                    : "On. Pair a device to let it in.")
        }
    }

    @objc private func pairDevice() {
        pairingTask?.cancel()
        pairButton.isEnabled = false
        setStatus(macStatus, "Scan or paste the code on the other device, on this network. It works once, for 10 minutes.")
        pairingTask = Task {
            do {
                let device = try await access.pairDevice { code in self.showCode(code) }
                showCode(nil)
                if let device {
                    let servers = access.linuxServers.map(\.name)
                    setStatus(macStatus, "Paired \(device.label)."
                        + (servers.isEmpty ? "" : " It can also reach \(servers.joined(separator: ", ")).")
                        + (device.problems.isEmpty ? "" : " But " + device.problems.joined(separator: "; ") + "."))
                } else {
                    setStatus(macStatus, "The pairing code expired.")
                }
            } catch {
                showCode(nil)
                setStatus(macStatus, error.localizedDescription)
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
        run(sender, status: macStatus) { [access] _ in
            try await access.revoke(id)
            return "Revoked."
        }
    }

    @objc private func setUpLinuxServer() {
        let host = linuxHostField.stringValue
        run(linuxButton, status: linuxStatus) { [access] progress in
            let peer = try await access.enableLinuxHost(sshHost: host, onStatus: progress)
            return "\(peer.name) is ready. Open it with File › Connect to Server."
        }
    }

    func windowWillClose(_ notification: Notification) {
        access.cancelPairing()
        pairingTask?.cancel()
        showCode(nil)
    }
}
