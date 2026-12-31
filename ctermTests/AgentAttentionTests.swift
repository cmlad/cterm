import AppKit
import XCTest

final class AgentAttentionTests: XCTestCase {
    @MainActor
    func testOsc7501ParsingHierarchicalUrgencyAndMetadataDedup() throws {
        let tracker = AgentAttentionTracker()

        // 1. Root starts working -> no alert.
        let t1 = try XCTUnwrap(tracker.handleOsc7501(
            Data("state=working:app=omp".utf8),
            fallbackTitle: "omp ~/src"
        ))
        XCTAssertEqual(t1.state, .working)
        XCTAssertTrue(t1.entered)
        XCTAssertNil(t1.alert)

        // 2. Subagent becomes blocked -> immediately surfaces as waiting (highest urgency) with decoded title/msg.
        let titleB64 = Data("Approval needed".utf8).base64EncodedString()
        let msgB64 = Data("Allow bash command?".utf8).base64EncodedString()
        let t2 = try XCTUnwrap(tracker.handleOsc7501(
            Data("state=blocked:id=sub/1:kind=permission:title=\(titleB64):msg=\(msgB64)".utf8),
            fallbackTitle: "omp ~/src"
        ))
        XCTAssertEqual(t2.state, .waiting)
        XCTAssertTrue(t2.entered)
        XCTAssertEqual(t2.alert?.state, .waiting)
        XCTAssertEqual(t2.alert?.title, "Approval needed")
        XCTAssertEqual(t2.alert?.body, "Allow bash command?")
        XCTAssertEqual(t2.alert?.blocker, .permission)
        tracker.recordUnreadAlert(try XCTUnwrap(t2.alert))

        // 3. Metadata-only update in same (id, state) does NOT re-trigger OS alert (`entered == false`),
        //    but updates the unread alert text in place.
        let msg2B64 = Data("Updated tool command".utf8).base64EncodedString()
        let t3 = try XCTUnwrap(tracker.handleOsc7501(
            Data("state=blocked:id=sub/1:kind=permission:title=\(titleB64):msg=\(msg2B64)".utf8),
            fallbackTitle: "omp ~/src"
        ))
        XCTAssertEqual(t3.state, .waiting)
        XCTAssertFalse(t3.entered)
        XCTAssertNil(t3.alert)
        XCTAssertEqual(tracker.unreadAlert?.body, "Updated tool command")

        // 4. Clearing subagent drops back to root `working` and clears alert.
        let t4 = try XCTUnwrap(tracker.handleOsc7501(
            Data("state=clear:id=sub".utf8),
            fallbackTitle: "omp ~/src"
        ))
        XCTAssertEqual(t4.state, .working)
        XCTAssertTrue(t4.alertCleared)
        XCTAssertNil(tracker.unreadAlert)

        // 5. Root finishes -> `finished` alert fires ("Done").
        let t5 = try XCTUnwrap(tracker.handleOsc7501(
            Data("state=done:app=omp".utf8),
            fallbackTitle: "omp ~/src"
        ))
        XCTAssertEqual(t5.state, .finished)
        XCTAssertTrue(t5.entered)
        XCTAssertEqual(t5.alert?.state, .finished)
        XCTAssertEqual(t5.alert?.body, "Done")
    }

    @MainActor
    func testOsc94AndDesktopNotificationFallbacksDeduplicateAgainstOsc7501() throws {
        let tracker = AgentAttentionTracker()

        // Before any OSC 7501, OSC 9;4 pause -> waiting alert, error -> failed alert.
        let p1 = try XCTUnwrap(tracker.handleProgressReport(.pause(50), fallbackTitle: "cargo ~/src"))
        XCTAssertEqual(p1.state, .waiting)
        XCTAssertEqual(p1.alert?.state, .waiting)

        let p2 = try XCTUnwrap(tracker.handleProgressReport(.error(nil), fallbackTitle: "cargo ~/src"))
        XCTAssertEqual(p2.state, .failed)
        XCTAssertEqual(p2.alert?.state, .failed)

        // OSC 9/99/777 notice before OSC 7501 -> waiting alert; cleared immediately on user input.
        let n1 = try XCTUnwrap(tracker.handleDesktopNotification(
            title: "Claude Code",
            body: "Approve edit?",
            fallbackTitle: "claude ~/src"
        ))
        XCTAssertEqual(n1.state, .waiting)
        XCTAssertEqual(n1.alert?.title, "Claude Code")
        XCTAssertEqual(n1.alert?.body, "Approve edit?")
        tracker.recordUnreadAlert(try XCTUnwrap(n1.alert))
        XCTAssertTrue(tracker.handleUserInput())
        XCTAssertFalse(tracker.noticeWaiting)
        XCTAssertNil(tracker.unreadAlert)

        // Once OSC 7501 reports, OSC 9;4 and OSC 9/99/777 are ignored until next prompt/reset.
        _ = tracker.handleOsc7501(Data("state=working:app=omp".utf8), fallbackTitle: "omp ~/src")
        XCTAssertNil(tracker.handleProgressReport(.error(nil), fallbackTitle: "omp ~/src"))
        XCTAssertNil(tracker.handleDesktopNotification(title: "omp", body: "dup", fallbackTitle: "omp ~/src"))

        // OSC 133;A prompt start re-enables fallbacks while preserving `finished` / `failed`.
        _ = tracker.handleOsc7501(Data("state=done:app=omp".utf8), fallbackTitle: "omp ~/src")
        _ = tracker.handlePromptStartOrProcessExit(resetOsc7501Flag: true)
        XCTAssertFalse(tracker.hasOsc7501Reported)
        XCTAssertEqual(tracker.currentState, .finished)
        XCTAssertNotNil(tracker.handleDesktopNotification(title: "Codex", body: "Ready", fallbackTitle: "codex"))
    }

    @MainActor
    func testTspPromptEnrichmentAndTabBarDotConfiguration() throws {
        _ = NSApplication.shared
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp"}"#.utf8))
        session.handleApcPayload(Data(##"f;{"sf":"s:1","s":1,"ops":[["add","layer","s:1",null,{"id":"layer","k":"col"}],["add","ov","layer",null,{"id":"ov","k":"overlay","p":{"role":"omp.overlay.permission","title":"Run shell command"},"c":[{"id":"ov/t","k":"text","p":{"text":"git status"}}]}]]}"##.utf8))

        let hint = try XCTUnwrap(AgentAttentionTracker.extractTspPromptHint(from: session.activeSurface?.document))
        XCTAssertEqual(hint.title, "Run shell command")
        XCTAssertEqual(hint.body, "git status")

        let tracker = AgentAttentionTracker()
        let transition = try XCTUnwrap(tracker.handleOsc7501(
            Data("state=blocked:kind=permission".utf8),
            tspPromptHint: hint,
            fallbackTitle: "omp ~/src"
        ))
        XCTAssertEqual(transition.alert?.title, "omp ~/src — Run shell command")
        XCTAssertEqual(transition.alert?.body, "git status")

        // Verify TabBarView renders items with attention badges cleanly without crashing.
        let tabBar = TabBarView(frame: NSRect(x: 0, y: 0, width: 600, height: 28))
        tabBar.update(
            items: [
                TabBarView.Item(title: "omp ~/src", isSelected: true, isMaximized: false, attention: nil),
                TabBarView.Item(title: "claude ~/app", isSelected: false, isMaximized: false, attention: .waiting),
                TabBarView.Item(title: "codex ~/api", isSelected: false, isMaximized: false, attention: .finished),
            ],
            availableWidth: 600
        )
        XCTAssertEqual(tabBar.subviews.count, 8) // 3 tabs + server label + route/update icons + dimmingView + dropIndicator
    }

    func testStrippingPrivateUseGlyphsForSystemChrome() {
        // Leading BMP and Plane-15 Nerd Font status icons (e.g. omp window titles / notifications).
        XCTAssertEqual(
            TspPalette.strippingPrivateUseGlyphs("\u{F110} LIVE: Check Ableton Live edition requirements"),
            "LIVE: Check Ableton Live edition requirements"
        )
        XCTAssertEqual(
            TspPalette.strippingPrivateUseGlyphs("\u{F067A} ROAD: Spawn subagents to work on roadmap"),
            "ROAD: Spawn subagents to work on roadmap"
        )
        // Inline PUA icons collapse extra spaces without gluing words together.
        XCTAssertEqual(
            TspPalette.strippingPrivateUseGlyphs("omp \u{F0EB} \u{F00C} feature"),
            "omp feature"
        )
        // Variation selectors attached to PUA are stripped; standard emoji variation selectors stay intact.
        XCTAssertEqual(
            TspPalette.strippingPrivateUseGlyphs("\u{26A0}\u{FE0F} \u{F110}\u{FE0F} Warning"),
            "\u{26A0}\u{FE0F} Warning"
        )
        // Multiline notification bodies preserve newlines and clean per-line spaces around stripped icons.
        XCTAssertEqual(
            TspPalette.strippingPrivateUseGlyphs("\u{F00C} Task 1 \u{F00D}\n\u{F110} Task 2"),
            "Task 1\nTask 2"
        )
        // PUA-only strings reduce to empty; plain strings pass through unchanged.
        XCTAssertEqual(TspPalette.strippingPrivateUseGlyphs("\u{F110}\u{F067A}"), "")
        XCTAssertEqual(TspPalette.strippingPrivateUseGlyphs("Plain title"), "Plain title")
    }
}
