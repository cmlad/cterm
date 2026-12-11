import AppKit
import Carbon
import OSLog

/// Balances the process-global Carbon secure-event-input API across terminal panes.
@MainActor
final class SecureInput {
    static let shared = SecureInput()

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.cmlad.cterm",
        category: "SecureInput"
    )

    private var scoped: [ObjectIdentifier: Bool] = [:]
    private(set) var enabled = false

    private var desired: Bool { scoped.contains { $0.value } }

    private init() {
        let center = NotificationCenter.default
        center.addObserver(
            self,
            selector: #selector(applicationDidBecomeActive),
            name: NSApplication.didBecomeActiveNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(applicationDidResignActive),
            name: NSApplication.didResignActiveNotification,
            object: nil
        )
    }

    isolated deinit {
        NotificationCenter.default.removeObserver(self)
        if enabled {
            let status = DisableSecureEventInput()
            if status != noErr {
                Self.logger.warning("secure input disable during teardown failed: \(status)")
            }
        }
    }

    func setScoped(_ object: ObjectIdentifier, focused: Bool) {
        scoped[object] = focused
        apply()
    }

    func removeScoped(_ object: ObjectIdentifier) {
        scoped.removeValue(forKey: object)
        apply()
    }

    func apply() {
        guard NSApp.isActive, enabled != desired else { return }
        let status = enabled ? DisableSecureEventInput() : EnableSecureEventInput()
        guard status == noErr else {
            Self.logger.warning("secure input state change failed: \(status)")
            return
        }
        enabled = desired
    }

    @objc private func applicationDidBecomeActive() {
        apply()
    }

    @objc private func applicationDidResignActive() {
        guard enabled else { return }
        let status = DisableSecureEventInput()
        guard status == noErr else {
            Self.logger.warning("secure input disable on deactivation failed: \(status)")
            return
        }
        enabled = false
    }
}
