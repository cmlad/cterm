import SwiftUI

enum TspIosPalette {
    static let canvasBg = Color(red: 0.08, green: 0.09, blue: 0.11)
    static let cardBg = Color(red: 0.12, green: 0.13, blue: 0.16)
    static let userCardBg = Color(red: 0.14, green: 0.17, blue: 0.24)
    static let codeBg = Color(red: 0.06, green: 0.07, blue: 0.09)
    static let editorBg = Color(red: 0.11, green: 0.12, blue: 0.15)
    static let overlayBg = Color(red: 0.13, green: 0.14, blue: 0.18)
    static let border = Color.white.opacity(0.12)
    static let fg = Color(red: 0.91, green: 0.93, blue: 0.96)
    static let muted = Color(red: 0.60, green: 0.64, blue: 0.72)
    static let accent = Color(red: 0.36, green: 0.68, blue: 0.98)
    static let success = Color(red: 0.36, green: 0.80, blue: 0.54)
    static let warning = Color(red: 0.94, green: 0.73, blue: 0.32)
    static let error = Color(red: 0.94, green: 0.42, blue: 0.44)
    static let pending = Color(red: 0.68, green: 0.56, blue: 0.96)

    static func color(forTone tone: String?) -> Color {
        switch tone?.lowercased() {
        case "muted", "dim", "subtle": muted
        case "accent", "info", "primary": accent
        case "ok", "success", "good", "added": success
        case "warn", "warning": warning
        case "err", "error", "danger", "removed": error
        case "pending", "running", "active": pending
        default: fg
        }
    }
}
