import AppKit
import XCTest

/// Test-bundle principal class (`NSPrincipalClass`). Keeps the unhosted xctest process off the
/// user's desktop while agents run tests: the process can never activate (no Dock icon, never takes
/// keyboard focus), and a test that leaves a window on a real screen fails, so a leak is caught
/// instead of covering the user's work and catching their clicks.
@objc(CtermTestDesktopGuard)
final class TestDesktopGuard: NSObject, XCTestObservation {
    override init() {
        super.init()
        XCTestObservationCenter.shared.addTestObserver(self)
    }

    func testBundleWillStart(_ testBundle: Bundle) {
        MainActor.assumeIsolated {
            _ = NSApplication.shared.setActivationPolicy(.prohibited)
        }
    }

    func testCaseWillStart(_ testCase: XCTestCase) {
        testCase.addTeardownBlock { @MainActor in
            let screens = NSScreen.screens.map(\.frame)
            let leaked = NSApp.windows.filter { window in
                window.isVisible && screens.contains { $0.intersects(window.frame) }
            }
            guard !leaked.isEmpty else { return }
            let names = leaked.map { "\(type(of: $0)) \($0.frame)" }.joined(separator: ", ")
            leaked.forEach { $0.orderOut(nil) }
            XCTFail("Test left windows on screen; keep test windows unordered or offscreen: \(names)")
        }
    }
}
