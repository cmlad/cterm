import AppKit
import Darwin
import Foundation
import XCTest

final class ControlServerTests: XCTestCase {
    func testControlLaunchConfigParsesArgsAndEnvWithArgPrecedence() {
        let fromArgs = ControlLaunchConfig.parse(
            arguments: ["cterm", "--control-socket", "/tmp/a.sock", "--no-activate"],
            environment: ["CTERM_CONTROL_SOCKET": "/tmp/env.sock", "CTERM_NO_ACTIVATE": "0"]
        )
        XCTAssertEqual(fromArgs.controlSocketPath, "/tmp/a.sock")
        XCTAssertTrue(fromArgs.noActivate)

        let fromEquals = ControlLaunchConfig.parse(
            arguments: ["cterm", "--control-socket=/tmp/eq.sock"],
            environment: ["CTERM_NO_ACTIVATE": "1"]
        )
        XCTAssertEqual(fromEquals.controlSocketPath, "/tmp/eq.sock")
        XCTAssertTrue(fromEquals.noActivate)

        let fromEnv = ControlLaunchConfig.parse(
            arguments: ["cterm"],
            environment: ["CTERM_CONTROL_SOCKET": "/tmp/env.sock", "CTERM_NO_ACTIVATE": "true"]
        )
        XCTAssertEqual(fromEnv.controlSocketPath, "/tmp/env.sock")
        XCTAssertTrue(fromEnv.noActivate)

        let defaults = ControlLaunchConfig.parse(arguments: ["cterm"], environment: [:])
        XCTAssertNil(defaults.controlSocketPath)
        XCTAssertFalse(defaults.noActivate)
    }

    @MainActor
    func testNdjsonRoundTripMultiRequestAndClose() async throws {
        let sockPath = "/tmp/cterm-ctrl-test-\(getpid())-\(Int.random(in: 1000...9999)).sock"
        defer { unlink(sockPath) }

        let server = ControlServer(socketPath: sockPath) { req in
            let cmd = req["cmd"] as? String ?? ""
            if cmd == "echo" {
                return ["ok": true, "val": req["val"] ?? NSNull()]
            }
            return ["ok": false, "error": "unknown \(cmd)"]
        }
        try server.start()
        defer { server.stop() }

        try await Task.detached {
            // Persistent multi-request connection + invalid JSON recovery.
            let fd = try Self.connectUnixSocket(path: sockPath)
            defer { close(fd) }

            try Self.writeLine(#"{"cmd":"echo","val":42}"#, to: fd)
            let r1 = try Self.readJSONLine(from: fd)
            XCTAssertEqual(r1["ok"] as? Bool, true)
            XCTAssertEqual(r1["val"] as? Int, 42)

            try Self.writeLine("not-json", to: fd)
            let r2 = try Self.readJSONLine(from: fd)
            XCTAssertEqual(r2["ok"] as? Bool, false)

            try Self.writeLine(#"{"cmd":"echo","val":"done","close":true}"#, to: fd)
            let r3 = try Self.readJSONLine(from: fd)
            XCTAssertEqual(r3["ok"] as? Bool, true)
            XCTAssertEqual(r3["val"] as? String, "done")

            // Single-shot half-close (matches `printf ... | nc -U`).
            let fd2 = try Self.connectUnixSocket(path: sockPath)
            defer { close(fd2) }
            try Self.writeLine(#"{"cmd":"echo","val":"halfclose"}"#, to: fd2)
            shutdown(fd2, SHUT_WR)
            let r4 = try Self.readJSONLine(from: fd2)
            XCTAssertEqual(r4["ok"] as? Bool, true)
            XCTAssertEqual(r4["val"] as? String, "halfclose")
        }.value
    }

    @MainActor
    func testViewSnapshotterProducesValidPngAndLayoutAuditCatchesOverflow() throws {
        _ = NSApplication.shared
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 120))
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor.black.cgColor

        let label = NSTextField(labelWithString: "Snapshot OK")
        label.textColor = .white
        label.frame = NSRect(x: 16, y: 40, width: 200, height: 24)
        root.addSubview(label)

        let cleanAudit = ViewLayoutAudit.audit(root)
        XCTAssertTrue(cleanAudit.isClean, "Expected clean audit, got: \(cleanAudit)")
        XCTAssertGreaterThanOrEqual(cleanAudit.visibleViews, 2)

        let tmpPng = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("cterm-snap-test-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: tmpPng) }

        let dims = try ViewSnapshotter.renderView(root, to: tmpPng, scale: 2.0)
        XCTAssertEqual(dims.width, 640)
        XCTAssertEqual(dims.height, 240)

        let data = try Data(contentsOf: tmpPng)
        // PNG magic bytes: 89 50 4E 47 0D 0A 1A 0A
        XCTAssertGreaterThan(data.count, 100)
        XCTAssertEqual(Array(data.prefix(8)), [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

        // Overflowing child must be flagged by ViewLayoutAudit.
        let badChild = NSView(frame: NSRect(x: 300, y: 10, width: 80, height: 20))
        root.addSubview(badChild)
        let dirtyAudit = ViewLayoutAudit.audit(root)
        XCTAssertFalse(dirtyAudit.isClean)
        XCTAssertFalse(dirtyAudit.horizontalOverflows.isEmpty)
    }

    @MainActor
    func testLayoutAuditCatchesVerticalScrollOverflowZeroControlAndClippedText() {
        _ = NSApplication.shared
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 200))

        // Vertical-only scroll view: horizontal overflow inside documentView MUST be caught.
        let vScroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 320, height: 200))
        vScroll.hasVerticalScroller = true
        vScroll.hasHorizontalScroller = false
        let doc = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 400))
        let wideChild = NSView(frame: NSRect(x: 20, y: 10, width: 360, height: 24))
        wideChild.identifier = NSUserInterfaceItemIdentifier("tsp:wide-child")
        doc.addSubview(wideChild)

        // Zero-sized visible NSTextView with non-empty text.
        let zeroTV = NSTextView(frame: NSRect(x: 0, y: 40, width: 0, height: 20))
        zeroTV.string = "hidden text"
        doc.addSubview(zeroTV)

        // Zero-sized visible NSImageView with an image.
        let zeroImg = NSImageView(frame: NSRect(x: 0, y: 70, width: 16, height: 0))
        zeroImg.image = NSImage(size: NSSize(width: 10, height: 10))
        doc.addSubview(zeroImg)

        // Vertically clipped wrapping label.
        let clippedLabel = NSTextField(wrappingLabelWithString: String(repeating: "Long wrapping line ", count: 20))
        clippedLabel.frame = NSRect(x: 10, y: 100, width: 140, height: 14)
        doc.addSubview(clippedLabel)

        vScroll.documentView = doc
        root.addSubview(vScroll)

        let audit = ViewLayoutAudit.audit(root)
        XCTAssertFalse(audit.isClean)
        XCTAssertFalse(audit.horizontalOverflows.isEmpty, "Should catch overflow inside vertical-only NSScrollView")
        XCTAssertFalse(audit.zeroSizeVisibleTexts.isEmpty, "Should catch zero-sized NSTextView")
        XCTAssertFalse(audit.zeroSizeVisibleControls.isEmpty, "Should catch zero-sized NSImageView")
        XCTAssertFalse(audit.clippedVisibleTexts.isEmpty, "Should catch vertically clipped wrapping NSTextField")

        // ViewTreeDumper finds tsp: identifiers cleanly.
        let found = ViewTreeDumper.findView(in: root, identifier: "wide-child")
        XCTAssertTrue(found === wideChild)
        let dump = ViewTreeDumper.dump(root, maxDepth: 6)
        XCTAssertEqual(dump["class"] as? String, "NSView")

        // Horizontal-scroller view is exempt from horizontal overflow errors.
        let hRoot = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        let hScroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        hScroll.hasHorizontalScroller = true
        let hDoc = NSView(frame: NSRect(x: 0, y: 0, width: 500, height: 100))
        let hChild = NSView(frame: NSRect(x: 0, y: 0, width: 480, height: 20))
        hDoc.addSubview(hChild)
        hScroll.documentView = hDoc
        hRoot.addSubview(hScroll)
        XCTAssertTrue(ViewLayoutAudit.audit(hRoot).horizontalOverflows.isEmpty)
    }

    /// Launches a real isolated `cterm-mux` + `cterm.app --no-activate --control-socket` pair,
    /// drives PTY input, pane splits, tab creation, TSP injection, layout audit, and PNG capture.
    func testLiveAppEndToEndControlSocketAndScreenshots() throws {
        let productsDir = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        let appBin = productsDir.appendingPathComponent("cTerm.app/Contents/MacOS/cTerm")
        let muxBin = productsDir.appendingPathComponent("cTerm.app/Contents/MacOS/cterm-mux")
        try XCTSkipUnless(
            FileManager.default.isExecutableFile(atPath: appBin.path)
                && FileManager.default.isExecutableFile(atPath: muxBin.path),
            "Built cterm.app / cterm-mux not found next to test bundle at \(productsDir.path)"
        )

        let runID = "\(getpid())-\(Int.random(in: 1000...9999))"
        let muxSock = "/tmp/cterm-e2e-mux-\(runID).sock"
        let ctrlSock = "/tmp/cterm-e2e-ctrl-\(runID).sock"
        let markerPath = "/tmp/cterm-e2e-marker-\(runID).txt"
        let keyReadyPath = "/tmp/cterm-e2e-key-ready-\(runID).txt"
        let keyLogPath = "/tmp/cterm-e2e-keys-\(runID).bin"
        let shotsDir: URL
        if let envDir = ProcessInfo.processInfo.environment["CTERM_E2E_SHOTS_DIR"], !envDir.isEmpty {
            shotsDir = URL(fileURLWithPath: envDir, isDirectory: true)
        } else {
            let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            shotsDir = repoRoot.appendingPathComponent(".build/e2e-shots", isDirectory: true)
        }
        try FileManager.default.createDirectory(at: shotsDir, withIntermediateDirectories: true)

        let muxErr = Pipe()
        let muxProc = Process()
        muxProc.executableURL = muxBin
        muxProc.arguments = ["serve", "--socket", muxSock]
        muxProc.standardOutput = FileHandle.nullDevice
        muxProc.standardError = muxErr
        try muxProc.run()

        let netStateDir = "/tmp/cterm-e2e-net-\(runID)"
        var cleanEnv = ProcessInfo.processInfo.environment
        cleanEnv.removeValue(forKey: "CTERM_MUX_SOCKET")
        cleanEnv.removeValue(forKey: "CTERM_CONTROL_SOCKET")
        cleanEnv.removeValue(forKey: "TERN_PANE_SOCKET")
        cleanEnv.removeValue(forKey: "TERN_BLOCK_ID")
        cleanEnv["CTERM_NET_STATE_DIR"] = netStateDir

        let appProc = Process()
        appProc.executableURL = appBin
        appProc.environment = cleanEnv
        appProc.arguments = ["--mux-socket", muxSock, "--control-socket", ctrlSock, "--no-activate"]
        appProc.standardOutput = FileHandle.nullDevice
        appProc.standardError = FileHandle.nullDevice

        defer {
            if FileManager.default.fileExists(atPath: ctrlSock) {
                _ = try? Self.sendControl(socketPath: ctrlSock, command: ["cmd": "action", "name": "quit"])
                usleep(250_000)
            }
            if appProc.isRunning { appProc.terminate(); appProc.waitUntilExit() }
            Self.stopIsolatedMux(socketPath: muxSock, process: muxProc)
            unlink(ctrlSock)
            unlink(markerPath)
            unlink(keyReadyPath)
            unlink(keyLogPath)
            try? FileManager.default.removeItem(atPath: netStateDir)
        }

        guard Self.waitForFile(muxSock, timeoutSeconds: 5.0) else {
            let errText = String(data: muxErr.fileHandleForReading.availableData, encoding: .utf8) ?? ""
            XCTFail("cterm-mux failed to bind \(muxSock): \(errText)")
            return
        }
        try appProc.run()
        guard Self.waitForFile(ctrlSock, timeoutSeconds: 8.0) else {
            XCTFail("cterm.app failed to bind \(ctrlSock)")
            return
        }

        // 1. Wait until mux attaches and initial pane is ready.
        let idle = try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "wait_idle", "timeout_ms": 6000])
        guard (idle["ok"] as? Bool) == true else {
            XCTFail("wait_idle failed: \(idle)")
            return
        }
        XCTAssertEqual(idle["mux_ready"] as? Bool, true)
        XCTAssertGreaterThanOrEqual(idle["window_count"] as? Int ?? 0, 1)

        // 2. Verify real PTY round-trip through cterm-mux + Ghostty text readback (`read_terminal`).
        let ptyCmd = "echo CTERM_E2E_OK | tee '\(markerPath)'\n"
        let ptyReply = try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "send_pty", "text": ptyCmd])
        XCTAssertEqual(ptyReply["ok"] as? Bool, true)
        let markerWritten = Self.waitForCondition(timeoutSeconds: 5.0) {
            (try? String(contentsOfFile: markerPath, encoding: .utf8))?.contains("CTERM_E2E_OK") == true
        }
        XCTAssertTrue(markerWritten, "Shell did not execute PTY command and write \(markerPath)")

        let terminalReadable = Self.waitForCondition(timeoutSeconds: 4.0) {
            guard let res = try? Self.sendControl(socketPath: ctrlSock, command: ["cmd": "read_terminal", "scope": "viewport"]),
                  (res["ok"] as? Bool) == true,
                  let text = res["text"] as? String else { return false }
            return text.contains("CTERM_E2E_OK")
        }
        XCTAssertTrue(terminalReadable, "read_terminal should return Ghostty viewport text containing CTERM_E2E_OK")
        let readRes = try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "read_terminal", "scope": "viewport"])
        let grid = try XCTUnwrap(readRes["grid"] as? [String: Any])
        XCTAssertGreaterThan(grid["columns"] as? Int ?? 0, 10)
        XCTAssertGreaterThan(grid["rows"] as? Int ?? 0, 5)

        // A fresh pane's PTY must take the window's geometry, not the 80x24 launch default:
        // the mirror's first resize request reaches the daemon before the pane exists.
        let sizePath = "/tmp/cterm-e2e-size-\(runID).txt"
        defer { unlink(sizePath) }
        _ = try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "send_pty", "text": "stty size > '\(sizePath)'\n"])
        XCTAssertTrue(Self.waitForCondition(timeoutSeconds: 5.0) {
            (try? String(contentsOfFile: sizePath, encoding: .utf8))?.contains(" ") == true
        })
        let ptySize = ((try? String(contentsOfFile: sizePath, encoding: .utf8)) ?? "")
            .split(separator: " ").compactMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        XCTAssertEqual(ptySize, [grid["rows"] as? Int ?? -1, grid["columns"] as? Int ?? -1])
        XCTAssertGreaterThan(grid["columns"] as? Int ?? 0, 80, "920pt window should be wider than the 80-column launch default")

        // 3. Split pane + add second tab and verify state reflects structural mutations.
        XCTAssertEqual(try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "action", "name": "split_right"])["ok"] as? Bool, true)
        XCTAssertEqual(try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "wait_idle", "timeout_ms": 4000])["ok"] as? Bool, true)
        XCTAssertEqual(try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "action", "name": "new_tab"])["ok"] as? Bool, true)
        XCTAssertEqual(try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "wait_idle", "timeout_ms": 4000])["ok"] as? Bool, true)

        let state = try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "state"])
        XCTAssertEqual(state["ok"] as? Bool, true)
        let windows = try XCTUnwrap(state["windows"] as? [[String: Any]])
        guard let firstWindow = windows.first else {
            XCTFail("Expected at least 1 window in state: \(state)")
            return
        }
        XCTAssertEqual(windows.count, 1)
        let tabs = try XCTUnwrap(firstWindow["tabs"] as? [[String: Any]])
        guard tabs.count == 2 else {
            XCTFail("Expected 2 tabs, got \(tabs.count): \(state)")
            return
        }
        XCTAssertEqual(tabs[0]["pane_count"] as? Int, 2)
        XCTAssertEqual(tabs[1]["pane_count"] as? Int, 1)

        // 4. Inject rich TSP document into active pane, audit layout, and capture screenshots.
        let tspPayloads = [
            #"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#,
            #"o;{"id":"s:e2e","mode":"inline","title":"cterm Live E2E"}"#,
            ####"f;{"sf":"s:e2e","s":1,"ops":[["add","main","s:e2e",null,{"id":"main","k":"col"}],["add","u1","main",null,{"id":"u1","k":"card","p":{"tone":"user","title":"You"},"c":[{"id":"u1/m","k":"md","p":{"text":"Verify live isolated cterm.app + cterm-mux E2E harness."}}]}],["add","a1","main",null,{"id":"a1","k":"card","p":{"title":"Assistant"},"c":[{"id":"a1/m","k":"md","p":{"text":"### Live E2E Passed\n\n- Isolated `cterm-mux` attached\n- Real PTY command executed\n- Split pane & tab mutations verified"}},{"id":"a1/c","k":"code","p":{"lang":"swift","text":"let autonomous = true"}}]}],["add","dock","s:e2e",null,{"id":"dock","k":"col"}],["add","ed","dock",null,{"id":"ed","k":"col","p":{"role":"omp.editor"},"c":[{"id":"line","k":"row","p":{"role":"omp.composer.line"},"c":[{"id":"input","k":"editor","p":{"text":"Live E2E prompt","cursor":15,"placeholder":"Ask"}}]}]}],["focus","input"]]}"####,
        ]
        let inject = try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "inject_tsp", "payloads": tspPayloads])
        XCTAssertEqual(inject["ok"] as? Bool, true)
        let tspState = try XCTUnwrap(inject["tsp"] as? [String: Any])
        XCTAssertEqual(tspState["active"] as? Bool, true)

        let audit = try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "audit", "target": "tsp"])
        XCTAssertEqual(audit["ok"] as? Bool, true)
        XCTAssertEqual(audit["clean"] as? Bool, true, "Live TSP layout audit failed: \(audit)")

        let winAudit = try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "audit", "target": "window"])
        XCTAssertEqual(winAudit["ok"] as? Bool, true)
        XCTAssertEqual(winAudit["clean"] as? Bool, true, "Live window layout audit failed: \(winAudit)")

        let treeRes = try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "view_tree", "target": "tsp", "max_depth": 10])
        XCTAssertEqual(treeRes["ok"] as? Bool, true)
        XCTAssertNotNil(treeRes["tree"])

        let scrollRes = try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "scroll", "target": "tsp", "to_top": true])
        XCTAssertEqual(scrollRes["ok"] as? Bool, true)

        let hoverRes = try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "hover", "target": "tsp", "node_id": "a1"])
        XCTAssertEqual(hoverRes["ok"] as? Bool, true)
        XCTAssertEqual(try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "hover", "clear": true])["ok"] as? Bool, true)

        // Verify search, rename_tab, and focus_next/focus_prev work without stealing focus (--no-activate).
        XCTAssertEqual(try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "action", "name": "open_search", "query": "CTERM"])["ok"] as? Bool, true)
        XCTAssertEqual(try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "action", "name": "close_search"])["ok"] as? Bool, true)
        XCTAssertEqual(try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "action", "name": "rename_tab", "title": "E2E Custom"])["ok"] as? Bool, true)
        XCTAssertEqual(try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "action", "name": "select_tab", "tab": 0])["ok"] as? Bool, true)
        XCTAssertEqual(try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "action", "name": "focus_next"])["ok"] as? Bool, true)
        XCTAssertEqual(try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "action", "name": "focus_prev"])["ok"] as? Bool, true)
        XCTAssertEqual(try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "action", "name": "select_tab", "tab": 1])["ok"] as? Bool, true)
        let afterState = try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "state"])
        let afterWin = try XCTUnwrap((afterState["windows"] as? [[String: Any]])?.first)
        XCTAssertEqual(afterWin["is_key"] as? Bool, false, "--no-activate window must not steal desktop focus")
        XCTAssertEqual(afterWin["title"] as? String, "local — E2E Custom")

        let winPng = shotsDir.appendingPathComponent("e2e-window.png").path
        let tspPng = shotsDir.appendingPathComponent("e2e-tsp.png").path
        let tabPng = shotsDir.appendingPathComponent("e2e-tabbar.png").path
        for (target, path) in [("window", winPng), ("tsp", tspPng), ("tabbar", tabPng)] {
            let shot = try Self.sendControl(socketPath: ctrlSock, command: [
                "cmd": "screenshot",
                "target": target,
                "mode": "view",
                "path": path,
            ])
            XCTAssertEqual(shot["ok"] as? Bool, true, "screenshot(\(target)) failed: \(shot)")
            XCTAssertGreaterThan(shot["width"] as? Int ?? 0, 0)
            XCTAssertGreaterThan(shot["height"] as? Int ?? 0, 0)
            XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        }

        // 5. Verify live mirror-mode `/` autocomplete sends Up/Down ANSI arrows and Tab on Return to PTY.
        let captureCmd = "stty raw -echo && touch '\(keyReadyPath)' && dd bs=1 count=7 of='\(keyLogPath)' 2>/dev/null; stty sane\n"
        XCTAssertEqual(try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "send_pty", "text": captureCmd])["ok"] as? Bool, true)
        XCTAssertTrue(Self.waitForFile(keyReadyPath, timeoutSeconds: 5.0), "PTY raw key capture did not start")

        let autocompletePayload = #"f;{"sf":"s:e2e","s":2,"ops":[["add","layer","s:e2e",null,{"id":"layer","k":"col"}],["set","input",{"text":"/mo","cursor":3}],["add","complete","layer",null,{"id":"complete","k":"overlay","p":{"role":"omp.autocomplete","anchor":{"caret":"input"}},"c":[{"id":"sel","k":"col","p":{"role":"omp.select"},"c":[{"id":"list","k":"list","p":{"selected":"list/model"},"c":[{"id":"list/skill:","k":"item","p":{"icon":"skill","label":[{"t":"skill:"}]}},{"id":"list/model","k":"item","p":{"icon":"model","label":[{"t":"model"}]}}]}]}]}]]}"#
        XCTAssertEqual(try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "inject_tsp", "payload": autocompletePayload])["ok"] as? Bool, true)
        XCTAssertEqual(try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "wait_idle", "timeout_ms": 2000])["ok"] as? Bool, true)

        XCTAssertEqual(try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "key", "key_code": 0x7D, "chars": "\u{F701}"])["ok"] as? Bool, true)
        XCTAssertEqual(try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "key", "key_code": 0x7E, "chars": "\u{F700}"])["ok"] as? Bool, true)
        XCTAssertEqual(try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "key", "key_code": 0x24, "chars": "\r", "modifiers": [], "send_key_up": true])["ok"] as? Bool, true)

        let expectedBytes = Data([0x1B, 0x5B, 0x42, 0x1B, 0x5B, 0x41, 0x09])
        let keysCaptured = Self.waitForCondition(timeoutSeconds: 5.0) {
            (try? Data(contentsOf: URL(fileURLWithPath: keyLogPath))) == expectedBytes
        }
        let actualBytes = (try? Data(contentsOf: URL(fileURLWithPath: keyLogPath))) ?? Data()
        XCTAssertTrue(
            keysCaptured,
            "Expected Down/Up/Return on `/` autocomplete to write ESC[B, ESC[A, Tab to live PTY, got \(Array(actualBytes))"
        )

        // 5b. Verify Shift+Tab in native OMP editor under Kitty keyboard protocol writes CSI 9;2u (not plain Tab).
        let shiftTabReadyPath = "/tmp/cterm-e2e-shifttab-ready-\(runID)"
        let shiftTabLogPath = "/tmp/cterm-e2e-shifttab-keys-\(runID).bin"
        defer {
            try? FileManager.default.removeItem(atPath: shiftTabReadyPath)
            try? FileManager.default.removeItem(atPath: shiftTabLogPath)
        }
        let shiftTabCaptureCmd = "printf '\\033[>7u' && stty raw -echo && touch '\(shiftTabReadyPath)' && dd bs=1 count=6 of='\(shiftTabLogPath)' 2>/dev/null; stty sane; printf '\\033[<u'\n"
        XCTAssertEqual(try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "send_pty", "text": shiftTabCaptureCmd])["ok"] as? Bool, true)
        XCTAssertTrue(Self.waitForFile(shiftTabReadyPath, timeoutSeconds: 5.0), "PTY Shift+Tab capture did not start")

        XCTAssertEqual(try Self.sendControl(socketPath: ctrlSock, command: [
            "cmd": "key",
            "key_code": 0x30,
            "chars": "\u{0019}",
            "chars_ignoring_mods": "\u{0019}",
            "modifiers": ["shift"],
        ])["ok"] as? Bool, true)

        let expectedShiftTab = Data([0x1B, 0x5B, 0x39, 0x3B, 0x32, 0x75]) // ESC [ 9 ; 2 u
        let shiftTabCaptured = Self.waitForCondition(timeoutSeconds: 5.0) {
            (try? Data(contentsOf: URL(fileURLWithPath: shiftTabLogPath))) == expectedShiftTab
        }
        let actualShiftTab = (try? Data(contentsOf: URL(fileURLWithPath: shiftTabLogPath))) ?? Data()
        XCTAssertTrue(
            shiftTabCaptured,
            "Expected Shift+Tab under Kitty keyboard protocol to write ESC[9;2u, got \(Array(actualShiftTab))"
        )

        // 6. Verify 2-tab x 2-pane native OMP UI tab switching stays fast (no view-hierarchy teardown).
        XCTAssertEqual(try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "action", "name": "split_right"])["ok"] as? Bool, true)
        XCTAssertEqual(try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "wait_idle", "timeout_ms": 4000])["ok"] as? Bool, true)
        let richTurns = (0..<20).map { i in
            #"["add","m\#(i)","main",null,{"id":"m\#(i)","k":"col","p":{"role":"omp.assistant"},"c":[{"id":"m\#(i)/t","k":"md","p":{"text":"Turn \#(i): Verified `cterm` multi-pane TSP rendering with **bold**, `inline_code`, and wrapped prose across two panes."}}]}]"#
        }.joined(separator: ",")
        let heavyTspPayloads = [
            #"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#,
            #"o;{"id":"s:heavy","mode":"inline","title":"Heavy TSP"}"#,
            #"f;{"sf":"s:heavy","s":1,"ops":[["add","main","s:heavy",null,{"id":"main","k":"col"}],\#(richTurns),["add","dock","s:heavy",null,{"id":"dock","k":"col"}],["add","ed","dock",null,{"id":"ed","k":"editor","p":{"text":"","cursor":0,"placeholder":"Ask anything..."}}],["focus","ed"]]}"#,
        ]
        // Inject heavy TSP UI into both panes of Tab 1 and both panes of Tab 0.
        XCTAssertEqual(try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "inject_tsp", "payloads": heavyTspPayloads])["ok"] as? Bool, true)
        XCTAssertEqual(try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "action", "name": "select_tab", "tab": 0])["ok"] as? Bool, true)
        XCTAssertEqual(try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "inject_tsp", "payloads": heavyTspPayloads])["ok"] as? Bool, true)
        XCTAssertEqual(try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "action", "name": "focus_next"])["ok"] as? Bool, true)
        XCTAssertEqual(try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "inject_tsp", "payloads": heavyTspPayloads])["ok"] as? Bool, true)
        // Warm switch once, then measure 10 switches back and forth between the two 2-pane TSP tabs.
        XCTAssertEqual(try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "action", "name": "select_tab", "tab": 1])["ok"] as? Bool, true)
        let switchStart = CFAbsoluteTimeGetCurrent()
        for step in 0..<10 {
            let targetTab = step % 2
            XCTAssertEqual(try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "action", "name": "select_tab", "tab": targetTab])["ok"] as? Bool, true)
        }
        let avgSwitchMs = ((CFAbsoluteTimeGetCurrent() - switchStart) / 10.0) * 1000.0
        XCTAssertLessThan(avgSwitchMs, 35.0, "2-pane TSP tab switch took \(String(format: "%.2f", avgSwitchMs))ms avg (expected < 35ms)")
    }

    /// Relaunching `cterm.app` against a live `cterm-mux` must restore each pane's saved size in a
    /// 3-pane tab with native omp UI, not let the split views redistribute the space.
    func testRelaunchRestoresSplitSizes() throws {
        let productsDir = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        let appBin = productsDir.appendingPathComponent("cTerm.app/Contents/MacOS/cTerm")
        let muxBin = productsDir.appendingPathComponent("cTerm.app/Contents/MacOS/cterm-mux")
        try XCTSkipUnless(
            FileManager.default.isExecutableFile(atPath: appBin.path)
                && FileManager.default.isExecutableFile(atPath: muxBin.path),
            "Built cterm.app / cterm-mux not found next to test bundle at \(productsDir.path)"
        )

        let runID = "\(getpid())-\(Int.random(in: 1000...9999))"
        let muxSock = "/tmp/cterm-e2e-relaunch-mux-\(runID).sock"
        let muxProc = Process()
        muxProc.executableURL = muxBin
        muxProc.arguments = ["serve", "--socket", muxSock]
        muxProc.standardOutput = FileHandle.nullDevice
        muxProc.standardError = FileHandle.nullDevice
        try muxProc.run()

        var cleanEnv = ProcessInfo.processInfo.environment
        for key in ["CTERM_MUX_SOCKET", "CTERM_CONTROL_SOCKET", "TERN_PANE_SOCKET", "TERN_BLOCK_ID"] {
            cleanEnv.removeValue(forKey: key)
        }
        let netStateDir = "/tmp/cterm-e2e-relaunch-net-\(runID)"
        var isolatedEnv = cleanEnv
        isolatedEnv["CTERM_NET_STATE_DIR"] = netStateDir
        var apps: [(Process, String)] = []
        defer {
            for (app, ctrl) in apps {
                if app.isRunning { app.terminate() }
                unlink(ctrl)
            }
            Self.stopIsolatedMux(socketPath: muxSock, process: muxProc)
            try? FileManager.default.removeItem(atPath: netStateDir)
        }
        func launchApp(_ generation: Int) throws -> String {
            let ctrlSock = "/tmp/cterm-e2e-relaunch-ctrl-\(runID)-\(generation).sock"
            let app = Process()
            app.executableURL = appBin
            app.environment = isolatedEnv
            app.arguments = ["--mux-socket", muxSock, "--control-socket", ctrlSock, "--no-activate"]
            app.standardOutput = FileHandle.nullDevice
            app.standardError = FileHandle.nullDevice
            try app.run()
            apps.append((app, ctrlSock))
            XCTAssertTrue(Self.waitForFile(ctrlSock, timeoutSeconds: 8.0), "cterm.app failed to bind \(ctrlSock)")
            let idle = try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "wait_idle", "timeout_ms": 6000])
            XCTAssertEqual(idle["mux_ready"] as? Bool, true, "mux did not attach: \(idle)")
            return ctrlSock
        }
        func paneWidths(_ ctrlSock: String) throws -> [Double] {
            let state = try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "state"])
            let window = try XCTUnwrap((state["windows"] as? [[String: Any]])?.first)
            let tab = try XCTUnwrap((window["tabs"] as? [[String: Any]])?.first)
            let panes = try XCTUnwrap(tab["panes"] as? [[String: Any]])
            return panes.compactMap { $0["frame"] as? [String: Double] }
                .sorted { ($0["x"] ?? 0) < ($1["x"] ?? 0) }
                .compactMap { $0["w"] }
        }
        let turns = (0..<20).map { i in
            #"["add","m\#(i)","main",null,{"id":"m\#(i)","k":"col","p":{"role":"omp.assistant"},"c":[{"id":"m\#(i)/t","k":"md","p":{"text":"Turn \#(i): a long native omp line with `cterm/Tsp/TspSurfaceView.swift:42` and prose that wants plenty of width to lay out on one line."}}]}]"#
        }.joined(separator: ",")
        let tspPayloads = [
            #"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#,
            #"o;{"id":"s:relaunch","mode":"inline","title":"Relaunch"}"#,
            #"f;{"sf":"s:relaunch","s":1,"ops":[["add","main","s:relaunch",null,{"id":"main","k":"col"}],\#(turns),["add","dock","s:relaunch",null,{"id":"dock","k":"col"}],["add","ed","dock",null,{"id":"ed","k":"editor","p":{"text":"","cursor":0,"placeholder":"Ask anything..."}}],["focus","ed"]]}"#,
        ]
        func injectIntoAllPanes(_ ctrlSock: String) throws {
            for _ in 0..<3 {
                XCTAssertEqual(try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "inject_tsp", "payloads": tspPayloads])["ok"] as? Bool, true)
                XCTAssertEqual(try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "action", "name": "focus_next"])["ok"] as? Bool, true)
            }
            XCTAssertEqual(try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "wait_idle", "timeout_ms": 4000])["ok"] as? Bool, true)
        }

        guard Self.waitForFile(muxSock, timeoutSeconds: 5.0) else {
            return XCTFail("cterm-mux failed to bind \(muxSock)")
        }
        let first = try launchApp(0)
        for _ in 0..<2 {
            XCTAssertEqual(try Self.sendControl(socketPath: first, command: ["cmd": "action", "name": "split_right"])["ok"] as? Bool, true)
            XCTAssertEqual(try Self.sendControl(socketPath: first, command: ["cmd": "wait_idle", "timeout_ms": 4000])["ok"] as? Bool, true)
        }
        try injectIntoAllPanes(first)
        let before = try paneWidths(first)
        XCTAssertEqual(before.count, 3)
        // Splitting the right pane again leaves 1/2, 1/4, 1/4: unequal, so a redistribution shows.
        XCTAssertGreaterThan(before[0], before[2] * 1.5, "unexpected pre-quit layout \(before)")

        _ = try Self.sendControl(socketPath: first, command: ["cmd": "action", "name": "quit"])
        XCTAssertTrue(Self.waitForCondition(timeoutSeconds: 5.0) { !apps[0].0.isRunning }, "first cterm.app did not quit")

        let second = try launchApp(1)
        // Real omp panes repaint their native UI right after reattaching.
        try injectIntoAllPanes(second)
        let after = try paneWidths(second)
        XCTAssertEqual(after.count, 3, "relaunch lost panes: \(after)")
        for (b, a) in zip(before, after) {
            XCTAssertEqual(a, b, accuracy: 3, "pane widths before quit \(before), after relaunch \(after)")
        }
    }

    /// The quick omp window: one pane that refuses new tabs and splits, History swaps its pane,
    /// Escape hides it (session kept), the toggle brings it back, and a relaunch drops it.
    func testQuickOmpWindowStaysSinglePaneAndIsNotRestored() throws {
        let productsDir = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        let appBin = productsDir.appendingPathComponent("cTerm.app/Contents/MacOS/cTerm")
        let muxBin = productsDir.appendingPathComponent("cTerm.app/Contents/MacOS/cterm-mux")
        try XCTSkipUnless(
            FileManager.default.isExecutableFile(atPath: appBin.path)
                && FileManager.default.isExecutableFile(atPath: muxBin.path),
            "Built cterm.app / cterm-mux not found next to test bundle at \(productsDir.path)"
        )

        let runID = "\(getpid())-\(Int.random(in: 1000...9999))"
        let muxSock = "/tmp/cterm-e2e-quick-mux-\(runID).sock"
        let muxProc = Process()
        muxProc.executableURL = muxBin
        muxProc.arguments = ["serve", "--socket", muxSock]
        muxProc.standardOutput = FileHandle.nullDevice
        muxProc.standardError = FileHandle.nullDevice
        try muxProc.run()

        var cleanEnv = ProcessInfo.processInfo.environment
        for key in ["CTERM_MUX_SOCKET", "CTERM_CONTROL_SOCKET", "TERN_PANE_SOCKET", "TERN_BLOCK_ID"] {
            cleanEnv.removeValue(forKey: key)
        }
        let netStateDir = "/tmp/cterm-e2e-quick-net-\(runID)"
        var isolatedEnv = cleanEnv
        isolatedEnv["CTERM_NET_STATE_DIR"] = netStateDir
        var apps: [(Process, String)] = []
        defer {
            for (app, ctrl) in apps {
                if app.isRunning { app.terminate() }
                unlink(ctrl)
            }
            Self.stopIsolatedMux(socketPath: muxSock, process: muxProc)
            try? FileManager.default.removeItem(atPath: netStateDir)
        }
        func launchApp(_ generation: Int) throws -> String {
            let ctrlSock = "/tmp/cterm-e2e-quick-ctrl-\(runID)-\(generation).sock"
            let app = Process()
            app.executableURL = appBin
            app.environment = isolatedEnv
            app.arguments = ["--mux-socket", muxSock, "--control-socket", ctrlSock, "--no-activate"]
            app.standardOutput = FileHandle.nullDevice
            app.standardError = FileHandle.nullDevice
            try app.run()
            apps.append((app, ctrlSock))
            XCTAssertTrue(Self.waitForFile(ctrlSock, timeoutSeconds: 8.0), "cterm.app failed to bind \(ctrlSock)")
            let idle = try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "wait_idle", "timeout_ms": 6000])
            XCTAssertEqual(idle["mux_ready"] as? Bool, true, "mux did not attach: \(idle)")
            return ctrlSock
        }
        func windows(_ ctrlSock: String) throws -> [[String: Any]] {
            let state = try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "state"])
            return try XCTUnwrap(state["windows"] as? [[String: Any]])
        }
        func quickWindow(_ ctrlSock: String) throws -> (index: Int, window: [String: Any])? {
            try windows(ctrlSock).first { $0["is_quick_omp"] as? Bool == true }
                .map { (try XCTUnwrap($0["index"] as? Int), $0) }
        }
        func paneIDs(_ window: [String: Any]) -> [String] {
            ((window["tabs"] as? [[String: Any]]) ?? [])
                .flatMap { ($0["panes"] as? [[String: Any]]) ?? [] }
                .compactMap { $0["pane_id"] as? String }
        }
        func act(_ ctrlSock: String, _ command: [String: Any]) throws {
            XCTAssertEqual(try Self.sendControl(socketPath: ctrlSock, command: command)["ok"] as? Bool, true, "\(command)")
            XCTAssertEqual(try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "wait_idle", "timeout_ms": 4000])["ok"] as? Bool, true)
        }

        guard Self.waitForFile(muxSock, timeoutSeconds: 5.0) else {
            return XCTFail("cterm-mux failed to bind \(muxSock)")
        }
        let first = try launchApp(0)
        try act(first, ["cmd": "action", "name": "toggle_quick_omp"])
        let created = try XCTUnwrap(try quickWindow(first), "toggle_quick_omp created no quick window")
        XCTAssertEqual(created.window["is_visible"] as? Bool, true)
        XCTAssertTrue((created.window["title"] as? String)?.hasPrefix("quick — ") == true, "quick window title: \(created.window["title"] ?? "nil")")
        let originalPanes = paneIDs(created.window)
        XCTAssertEqual(originalPanes.count, 1)

        for name in ["new_tab", "split_right", "split_down"] {
            try act(first, ["cmd": "action", "name": name, "window": created.index])
        }
        let afterMutations = try XCTUnwrap(try quickWindow(first))
        XCTAssertEqual((afterMutations.window["tabs"] as? [Any])?.count, 1)
        XCTAssertEqual(paneIDs(afterMutations.window), originalPanes)

        try act(first, ["cmd": "action", "name": "quick_omp_history", "window": created.index])
        let afterHistory = try XCTUnwrap(try quickWindow(first))
        let historyPanes = paneIDs(afterHistory.window)
        XCTAssertEqual(historyPanes.count, 1)
        XCTAssertNotEqual(historyPanes, originalPanes, "History did not start a new pane")

        try act(first, ["cmd": "key", "key_code": 0x35, "chars": "\u{1b}", "window": afterHistory.index])
        let hidden = try XCTUnwrap(try quickWindow(first), "Escape closed instead of hiding")
        XCTAssertEqual(hidden.window["is_visible"] as? Bool, false)
        XCTAssertEqual(paneIDs(hidden.window), historyPanes)

        try act(first, ["cmd": "action", "name": "toggle_quick_omp"])
        let shown = try XCTUnwrap(try quickWindow(first))
        XCTAssertEqual(shown.window["is_visible"] as? Bool, true)
        XCTAssertEqual(shown.window["mux_id"] as? String, created.window["mux_id"] as? String)

        _ = try Self.sendControl(socketPath: first, command: ["cmd": "action", "name": "quit"])
        XCTAssertTrue(Self.waitForCondition(timeoutSeconds: 5.0) { !apps[0].0.isRunning }, "first cterm.app did not quit")

        let second = try launchApp(1)
        XCTAssertTrue(
            Self.waitForCondition(timeoutSeconds: 5.0) { ((try? windows(second)) ?? []).count == 1 },
            "quick window was restored: \((try? windows(second)) ?? [])"
        )
        XCTAssertNil(try quickWindow(second))
    }

    /// A paired host opens in its own window over `cterm-net dial`. A stand-in for `cterm-net`
    /// records its arguments and runs `cterm-mux proxy` against a second isolated mux, so the test
    /// covers spawn → socketpair → mux handshake → shell without a network.
    func testPeerHostAttachesThroughCtermNet() throws {
        let productsDir = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        let appBin = productsDir.appendingPathComponent("cTerm.app/Contents/MacOS/cTerm")
        let muxBin = productsDir.appendingPathComponent("cTerm.app/Contents/MacOS/cterm-mux")
        try XCTSkipUnless(
            FileManager.default.isExecutableFile(atPath: appBin.path)
                && FileManager.default.isExecutableFile(atPath: muxBin.path),
            "Built cterm.app / cterm-mux not found next to test bundle at \(productsDir.path)"
        )

        let runID = "\(getpid())-\(Int.random(in: 1000...9999))"
        let muxSock = "/tmp/cterm-e2e-peer-mux-\(runID).sock"
        let peerSock = "/tmp/cterm-e2e-peer-remote-\(runID).sock"
        let ctrlSock = "/tmp/cterm-e2e-peer-ctrl-\(runID).sock"
        let argsPath = "/tmp/cterm-e2e-peer-args-\(runID).txt"
        let markerPath = "/tmp/cterm-e2e-peer-marker-\(runID).txt"
        let fakeNet = "/tmp/cterm-e2e-peer-net-\(runID).sh"
        try """
        #!/bin/sh
        printf '%s\\n' "$@" > '\(argsPath)'
        exec '\(muxBin.path)' proxy --socket '\(peerSock)'
        """.write(toFile: fakeNet, atomically: true, encoding: .utf8)
        chmod(fakeNet, 0o700)

        var muxes: [Process] = []
        for sock in [muxSock, peerSock] {
            let mux = Process()
            mux.executableURL = muxBin
            mux.arguments = ["serve", "--socket", sock]
            mux.standardOutput = FileHandle.nullDevice
            mux.standardError = FileHandle.nullDevice
            try mux.run()
            muxes.append(mux)
        }
        let netStateDir = "/tmp/cterm-e2e-peer-state-\(runID)"
        var env = ProcessInfo.processInfo.environment
        for key in ["CTERM_MUX_SOCKET", "CTERM_CONTROL_SOCKET", "TERN_PANE_SOCKET", "TERN_BLOCK_ID"] {
            env.removeValue(forKey: key)
        }
        env["CTERM_NET_PATH"] = fakeNet
        env["CTERM_NET_STATE_DIR"] = netStateDir
        let app = Process()
        app.executableURL = appBin
        app.environment = env
        app.arguments = ["--mux-socket", muxSock, "--control-socket", ctrlSock, "--no-activate"]
        app.standardOutput = FileHandle.nullDevice
        app.standardError = FileHandle.nullDevice
        defer {
            if app.isRunning { app.terminate(); app.waitUntilExit() }
            for (idx, mux) in muxes.enumerated() {
                Self.stopIsolatedMux(socketPath: idx == 0 ? muxSock : peerSock, process: mux)
            }
            for path in [ctrlSock, argsPath, markerPath, fakeNet] { unlink(path) }
            try? FileManager.default.removeItem(atPath: netStateDir)
        }
        guard Self.waitForFile(muxSock, timeoutSeconds: 5.0), Self.waitForFile(peerSock, timeoutSeconds: 5.0) else {
            return XCTFail("cterm-mux failed to bind its sockets")
        }
        try app.run()
        XCTAssertTrue(Self.waitForFile(ctrlSock, timeoutSeconds: 8.0), "cterm.app failed to bind \(ctrlSock)")
        let idle = try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "wait_idle", "timeout_ms": 6000])
        XCTAssertEqual(idle["mux_ready"] as? Bool, true, "local mux did not attach: \(idle)")

        let peerID = String(repeating: "ab", count: 32)
        let connect = try Self.sendControl(socketPath: ctrlSock, command: [
            "cmd": "action", "name": "connect_peer", "id": peerID, "label": "peerbox", "addrs": ["192.0.2.7:4242"],
        ])
        XCTAssertEqual(connect["ok"] as? Bool, true, "\(connect)")

        func peerWindow() -> Int? {
            guard let state = try? Self.sendControl(socketPath: ctrlSock, command: ["cmd": "state"]),
                  let windows = state["windows"] as? [[String: Any]] else { return nil }
            return windows.first { window in
                let panes = ((window["tabs"] as? [[String: Any]]) ?? []).flatMap { ($0["panes"] as? [[String: Any]]) ?? [] }
                return (window["title"] as? String)?.hasPrefix("peerbox — ") == true
                    && !panes.isEmpty && panes.allSatisfy { $0["is_mux_ready"] as? Bool == true }
            }?["index"] as? Int
        }
        XCTAssertTrue(Self.waitForCondition(timeoutSeconds: 10.0) { peerWindow() != nil }, "no ready peerbox window")
        let args = try String(contentsOfFile: argsPath, encoding: .utf8).split(separator: "\n").map(String.init)
        XCTAssertEqual(Array(args.prefix(1)), ["--state-dir"])
        XCTAssertEqual(Array(args.dropFirst(2)), ["dial", "--addr", "192.0.2.7:4242", peerID])

        let window = try XCTUnwrap(peerWindow())
        let sent = try Self.sendControl(socketPath: ctrlSock, command: [
            "cmd": "send_pty", "window": window, "text": "echo CTERM_PEER_OK > '\(markerPath)'\n",
        ])
        XCTAssertEqual(sent["ok"] as? Bool, true, "\(sent)")
        XCTAssertTrue(Self.waitForCondition(timeoutSeconds: 5.0) {
            (try? String(contentsOfFile: markerPath, encoding: .utf8))?.contains("CTERM_PEER_OK") == true
        }, "the peer window's shell did not run the command")
    }

    // MARK: - Agentic cterm CLI & Live GUI Sync E2E Tests

    private final class LockedBox<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: T
        init(_ initial: T) { self.storage = initial }
        func set(_ value: T) { lock.lock(); storage = value; lock.unlock() }
        func get() -> T { lock.lock(); defer { lock.unlock() }; return storage }
    }

    private nonisolated static func cliBaseEnvironment(
        netStateDir: String? = nil,
        netPath: String? = nil
    ) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        for key in [
            "CTERM_MUX_SOCKET",
            "CTERM_CONTROL_SOCKET",
            "CTERM_PANE_ID",
            "CTERM_PANE",
            "TERN_PANE_SOCKET",
            "TERN_PANE",
            "TERN_BLOCK_ID",
            "CTERM_NET_STATE_DIR",
            "CTERM_NET_PATH",
        ] {
            env.removeValue(forKey: key)
        }
        if let netStateDir { env["CTERM_NET_STATE_DIR"] = netStateDir }
        if let netPath { env["CTERM_NET_PATH"] = netPath }
        return env
    }

    private nonisolated static func runCLI(
        cliBin: URL,
        arguments: [String],
        environment: [String: String],
        stdinData: Data? = nil
    ) throws -> (status: Int32, stdout: String, stderr: String) {
        let proc = Process()
        proc.executableURL = cliBin
        proc.arguments = arguments
        proc.environment = environment
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        let inPipe: Pipe?
        if stdinData != nil {
            let p = Pipe()
            proc.standardInput = p
            inPipe = p
        } else {
            proc.standardInput = FileHandle.nullDevice
            inPipe = nil
        }

        try proc.run()
        if let stdinData, let inPipe {
            inPipe.fileHandleForWriting.write(stdinData)
            try inPipe.fileHandleForWriting.close()
        }

        // Drain stdout and stderr concurrently to avoid pipe deadlocks on >64 KiB outputs.
        let outBox = LockedBox(Data())
        let errBox = LockedBox(Data())
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            outBox.set(outPipe.fileHandleForReading.readDataToEndOfFile())
            group.leave()
        }
        group.enter()
        DispatchQueue.global().async {
            errBox.set(errPipe.fileHandleForReading.readDataToEndOfFile())
            group.leave()
        }
        proc.waitUntilExit()
        group.wait()
        return (
            proc.terminationStatus,
            String(decoding: outBox.get(), as: UTF8.self),
            String(decoding: errBox.get(), as: UTF8.self)
        )
    }

    /// Closes all live panes on an isolated `cterm-mux` coordinator via its control plane
    /// before terminating the coordinator, and cleans up `<socketPath>{,.lock,.state.json,.h}`.
    private static func stopIsolatedMux(socketPath: String, process: Process) {
        if process.isRunning {
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            if fd >= 0 {
                defer { close(fd) }
                var addr = sockaddr_un()
                addr.sun_family = sa_family_t(AF_UNIX)
                let pathBytes = Array(socketPath.utf8CString)
                if pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path) {
                    withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
                        ptr.withMemoryRebound(to: CChar.self, capacity: pathBytes.count) { dst in
                            for (i, b) in pathBytes.enumerated() { dst[i] = b }
                        }
                    }
                    let offset = MemoryLayout<sockaddr_un>.offset(of: \.sun_path) ?? MemoryLayout<sa_family_t>.size
                    let connected = withUnsafePointer(to: addr) { ptr in
                        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            Darwin.connect(fd, $0, socklen_t(offset + pathBytes.count))
                        }
                    }
                    if connected == 0 {
                        func sendFrame(_ msg: MuxMessage) -> Bool {
                            guard let data = try? MuxFrameEncoder.control(msg) else { return false }
                            return data.withUnsafeBytes { raw in
                                guard let base = raw.baseAddress else { return false }
                                var sent = 0
                                while sent < data.count {
                                    let n = Darwin.send(fd, base.advanced(by: sent), data.count - sent, 0)
                                    if n > 0 { sent += n }
                                    else if n < 0 && errno == EINTR { continue }
                                    else { return false }
                                }
                                return true
                            }
                        }
                        var dec = MuxFrameDecoder()
                        var buf = [UInt8](repeating: 0, count: 16 * 1024)
                        func recvUntil(_ pred: (MuxMessage) -> Bool) -> [MuxMessage] {
                            var out: [MuxMessage] = []
                            let deadline = Date().addingTimeInterval(1.5)
                            while Date() < deadline {
                                var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                                guard poll(&pfd, 1, 100) > 0 else { continue }
                                let n = Darwin.recv(fd, &buf, buf.count, 0)
                                guard n > 0 else { break }
                                guard let frames = try? dec.append(Data(bytes: buf, count: n)) else { break }
                                for f in frames where f.tag == MuxFrameTag.control.rawValue {
                                    if let msg = try? MuxFrameEncoder.decodeControl(f.payload) {
                                        out.append(msg)
                                        if pred(msg) { return out }
                                    }
                                }
                            }
                            return out
                        }
                        if sendFrame(.clientHello(major: MuxProtocolVersion.major)) {
                            _ = recvUntil { if case .serverHello = $0 { return true }; return false }
                            let attachID = UUID()
                            if sendFrame(.controlAttach(requestID: attachID)) {
                                _ = recvUntil { if case .controlOk(let id, _) = $0 { return id == attachID }; return false }
                                let listID = UUID()
                                if sendFrame(.controlList(requestID: listID)) {
                                    let msgs = recvUntil { if case .controlListResult(let id, _, _) = $0 { return id == listID }; return false }
                                    var paneIDs: [MuxPaneID] = []
                                    for m in msgs {
                                        if case .controlListResult(let id, _, let summaries) = m, id == listID {
                                            paneIDs = summaries.map { $0.paneID }
                                        }
                                    }
                                    if !paneIDs.isEmpty {
                                        let closeID = UUID()
                                        if sendFrame(.controlClose(requestID: closeID, paneIDs: paneIDs)) {
                                            _ = recvUntil {
                                                if case .controlOk(let id, _) = $0 { return id == closeID }
                                                if case .controlError(let id, _) = $0 { return id == closeID }
                                                return false
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            process.terminate()
            process.waitUntilExit()
        }
        unlink(socketPath)
        unlink(socketPath + ".lock")
        unlink(socketPath + ".state.json")
        try? FileManager.default.removeItem(atPath: socketPath + ".h")
    }

    private struct IsolatedCliDaemon {
        let appBin: URL
        let muxBin: URL
        let cliBin: URL
        let muxSock: String
        let muxProc: Process
        let runID: String

        func stop() {
            ControlServerTests.stopIsolatedMux(socketPath: muxSock, process: muxProc)
        }
    }

    private func launchIsolatedCliDaemon(tag: String) throws -> IsolatedCliDaemon {
        let productsDir = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        let appBin = productsDir.appendingPathComponent("cTerm.app/Contents/MacOS/cTerm")
        let muxBin = productsDir.appendingPathComponent("cTerm.app/Contents/MacOS/cterm-mux")
        let cliBin = productsDir.appendingPathComponent("cTerm.app/Contents/Helpers/cterm")
        try XCTSkipUnless(
            FileManager.default.isExecutableFile(atPath: appBin.path)
                && FileManager.default.isExecutableFile(atPath: muxBin.path),
            "Built cterm.app / cterm-mux not found next to test bundle at \(productsDir.path)"
        )
        XCTAssertTrue(
            FileManager.default.isExecutableFile(atPath: cliBin.path),
            "cTerm.app/Contents/Helpers/cterm must exist and be executable"
        )
        let runID = "\(getpid())-\(Int.random(in: 1000...9999))"
        let muxSock = "/tmp/cterm-cli-\(tag)-\(runID).sock"
        let muxProc = Process()
        muxProc.executableURL = muxBin
        muxProc.arguments = ["serve", "--socket", muxSock]
        muxProc.standardOutput = FileHandle.nullDevice
        muxProc.standardError = FileHandle.nullDevice
        try muxProc.run()
        guard Self.waitForFile(muxSock, timeoutSeconds: 5.0) else {
            if muxProc.isRunning { muxProc.terminate() }
            unlink(muxSock)
            XCTFail("cterm-mux failed to bind \(muxSock)")
            throw NSError(domain: "ControlServerTests", code: 1)
        }
        return IsolatedCliDaemon(
            appBin: appBin,
            muxBin: muxBin,
            cliBin: cliBin,
            muxSock: muxSock,
            muxProc: muxProc,
            runID: runID
        )
    }

    func testCliOneshotOrderedOutputStrictCwdAndAbandonedLeaseHeadless() throws {
        let d = try launchIsolatedCliDaemon(tag: "oneshot")
        defer { d.stop() }
        let cliBin = d.cliBin
        let muxSock = d.muxSock

        let env = Self.cliBaseEnvironment()

        // 1. Multi-frame (>80 KiB) ordered output + CTERM_PANE_ID export + exit code 7 + zero leaked panes.
        let script = #"i=0; while [ $i -lt 2000 ]; do printf "chunk-%04d-xxxxxxxxxxxxxxxxxxxxxxxxxxxx\n" "$i"; i=$((i+1)); done; printf "END:%s\n" "$CTERM_PANE_ID"; exit 7"#
        let bigRes = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "run", "--", "/bin/sh", "-c", script],
            environment: env
        )
        XCTAssertEqual(bigRes.status, 7, "stderr: \(bigRes.stderr)")
        XCTAssertGreaterThan(bigRes.stdout.utf8.count, 80_000)
        let actualLines = bigRes.stdout.split(separator: "\n", omittingEmptySubsequences: false)
        // 2000 chunk lines + 1 END:<uuid> line + 1 trailing empty component after final \n
        XCTAssertEqual(actualLines.count, 2002, "Expected exact 2001 lines with no drops/duplicates/reordering")
        for idx in 0..<2000 {
            let expected = String(format: "chunk-%04d-xxxxxxxxxxxxxxxxxxxxxxxxxxxx", idx)
            XCTAssertEqual(String(actualLines[idx]), expected, "Mismatch at line \(idx)")
        }
        let endLineFull = String(actualLines[2000])
        XCTAssertTrue(endLineFull.hasPrefix("END:"), "Expected END:<uuid>, got: \(endLineFull)")
        XCTAssertNotNil(UUID(uuidString: String(endLineFull.dropFirst(4))), "CTERM_PANE_ID must be a UUID, got: \(endLineFull)")
        XCTAssertEqual(actualLines[2001], "")

        // 1b. Binary --raw --json preserves exact arbitrary non-UTF-8 bytes via outputBase64.
        let binRes = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "run", "--raw", "--json", "--", "/bin/sh", "-c", #"printf '\000\377\376\200AB'"#],
            environment: env
        )
        XCTAssertEqual(binRes.status, 0, "stderr: \(binRes.stderr)")
        let binObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(binRes.stdout.utf8)) as? [String: Any])
        XCTAssertNil(binObj["output"])
        let b64 = try XCTUnwrap(binObj["outputBase64"] as? String)
        let decodedBytes = try XCTUnwrap(Data(base64Encoded: b64))
        XCTAssertEqual(Array(decodedBytes), [0x00, 0xFF, 0xFE, 0x80, 0x41, 0x42])

        let lsAfterBig = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "ls", "--json"],
            environment: env
        )
        XCTAssertEqual(lsAfterBig.status, 0, lsAfterBig.stderr)
        let panesAfterBig = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(lsAfterBig.stdout.utf8)) as? [[String: Any]]
        )
        XCTAssertEqual(panesAfterBig.count, 0, "Ephemeral one-shot pane must be cleaned up")

        // 2. Strict --cwd with login-shell -c (no macOS 'Last login:' banner) + bad --cwd error.
        let cwdRes = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "run", "--cwd", "/tmp", "-c", "pwd"],
            environment: env
        )
        XCTAssertEqual(cwdRes.status, 0, cwdRes.stderr)
        XCTAssertFalse(cwdRes.stdout.contains("Last login:"), "Login-shell -c must not emit /usr/bin/login banner")
        let trimmedPwd = cwdRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertTrue(trimmedPwd.hasSuffix("/tmp"), "Expected /tmp or /private/tmp, got: \(trimmedPwd)")

        let badCwdRes = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "run", "--cwd", "/nonexistent-cterm-dir-\(d.runID)", "--", "/bin/echo", "nope"],
            environment: env
        )
        XCTAssertNotEqual(badCwdRes.status, 0, "Nonexistent --cwd must fail non-zero")

        // 3. Killing an in-flight ephemeral `cterm run` reclaims the abandoned pane headless.
        let sleeper = Process()
        sleeper.executableURL = cliBin
        sleeper.arguments = ["--socket", muxSock, "run", "--", "/bin/sleep", "30"]
        sleeper.environment = env
        sleeper.standardInput = FileHandle.nullDevice
        sleeper.standardOutput = FileHandle.nullDevice
        sleeper.standardError = FileHandle.nullDevice
        try sleeper.run()
        defer { if sleeper.isRunning { kill(sleeper.processIdentifier, SIGKILL) } }

        let appeared = Self.waitForCondition(timeoutSeconds: 5.0) {
            guard let res = try? Self.runCLI(cliBin: cliBin, arguments: ["--socket", muxSock, "ls", "--json"], environment: env),
                  res.status == 0,
                  let arr = try? JSONSerialization.jsonObject(with: Data(res.stdout.utf8)) as? [[String: Any]] else {
                return false
            }
            return arr.count == 1
        }
        XCTAssertTrue(appeared, "In-flight ephemeral pane should appear in ls")

        kill(sleeper.processIdentifier, SIGKILL)
        sleeper.waitUntilExit()

        let reclaimed = Self.waitForCondition(timeoutSeconds: 5.0) {
            guard let res = try? Self.runCLI(cliBin: cliBin, arguments: ["--socket", muxSock, "ls", "--json"], environment: env),
                  res.status == 0,
                  let arr = try? JSONSerialization.jsonObject(with: Data(res.stdout.utf8)) as? [[String: Any]] else {
                return false
            }
            return arr.isEmpty
        }
        XCTAssertTrue(reclaimed, "Abandoned ephemeral pane must be retired headless on CLI disconnect")
    }

    func testCliTurnBasedAndLinkedIOWithEchoDisabled() throws {
        let d = try launchIsolatedCliDaemon(tag: "io")
        defer { d.stop() }
        let cliBin = d.cliBin
        let muxSock = d.muxSock

        let env = Self.cliBaseEnvironment()
        let loopScript = #"stty -echo; printf "READY\n"; while IFS= read -r l; do printf "OUT:%s\n" "$l"; [ "$l" = quit ] && break; done"#

        // Turn-based: new -> split -> wait ready -> send -> wait idle -> read -> exit -> send fails -> close.
        let newRes = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "new", "--json", "--", "/bin/sh", "-c", loopScript],
            environment: env
        )
        XCTAssertEqual(newRes.status, 0, newRes.stderr)
        let newObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(newRes.stdout.utf8)) as? [String: Any])
        let pane1 = try XCTUnwrap(newObj["paneID"] as? String)

        let splitRes = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "split", pane1, "right", "--json", "--", "/bin/sh", "-c", loopScript],
            environment: env
        )
        XCTAssertEqual(splitRes.status, 0, splitRes.stderr)
        let splitObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(splitRes.stdout.utf8)) as? [String: Any])
        let pane2 = try XCTUnwrap(splitObj["paneID"] as? String)

        // Wait until child has disabled echo and printed READY.
        XCTAssertTrue(Self.waitForCondition(timeoutSeconds: 5.0) {
            guard let r = try? Self.runCLI(cliBin: cliBin, arguments: ["--socket", muxSock, "read", pane2], environment: env),
                  r.status == 0 else { return false }
            return r.stdout.contains("READY")
        })

        let sendRes = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "send", pane2, "--enter", "alpha"],
            environment: env
        )
        XCTAssertEqual(sendRes.status, 0, sendRes.stderr)

        let waitIdleRes = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "wait", pane2, "--until", "idle=200", "--timeout", "5"],
            environment: env
        )
        XCTAssertEqual(waitIdleRes.status, 0, waitIdleRes.stderr)

        let readRes = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "read", pane2],
            environment: env
        )
        XCTAssertEqual(readRes.status, 0, readRes.stderr)
        XCTAssertTrue(readRes.stdout.contains("OUT:alpha"), "Expected OUT:alpha in screen: \(readRes.stdout)")
        let nonOutAlpha = readRes.stdout
            .components(separatedBy: .newlines)
            .contains { $0.trimmingCharacters(in: .whitespaces) == "alpha" }
        XCTAssertFalse(nonOutAlpha, "Echo was disabled; screen must not contain bare echoed 'alpha'")

        // Delayed response after pre-send silence (echo disabled) must not trigger early idle.
        let delayedScript = #"stty -echo; printf "READY\n"; while IFS= read -r l; do sleep 0.45; printf "DELAYED:%s\n" "$l"; [ "$l" = quit ] && break; done"#
        let delayedNew = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "new", "--json", "--", "/bin/sh", "-c", delayedScript],
            environment: env
        )
        XCTAssertEqual(delayedNew.status, 0, delayedNew.stderr)
        let delayedObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(delayedNew.stdout.utf8)) as? [String: Any])
        let delayedPane = try XCTUnwrap(delayedObj["paneID"] as? String)
        XCTAssertTrue(Self.waitForCondition(timeoutSeconds: 5.0) {
            guard let r = try? Self.runCLI(cliBin: cliBin, arguments: ["--socket", muxSock, "read", delayedPane], environment: env),
                  r.status == 0 else { return false }
            return r.stdout.contains("READY")
        })
        // Let the pane sit idle longer than the idle=150 threshold BEFORE sending input.
        usleep(300_000)
        let sendDelayed = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "send", delayedPane, "--enter", "gamma"],
            environment: env
        )
        XCTAssertEqual(sendDelayed.status, 0, sendDelayed.stderr)
        let waitDelayed = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "wait", delayedPane, "--until", "idle=150", "--timeout", "5"],
            environment: env
        )
        XCTAssertEqual(waitDelayed.status, 0, waitDelayed.stderr)
        let readDelayed = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "read", delayedPane],
            environment: env
        )
        XCTAssertEqual(readDelayed.status, 0, readDelayed.stderr)
        XCTAssertTrue(readDelayed.stdout.contains("DELAYED:gamma"), "wait --until idle must wait for post-send response; screen was: \(readDelayed.stdout)")
        _ = try Self.runCLI(cliBin: cliBin, arguments: ["--socket", muxSock, "close", delayedPane], environment: env)

        // Echo-enabled delayed child (normal kernel ECHO ON, 450ms delay) must not trigger
        // early idle=150 on kernel echo alone.
        let echoDelayedScript = #"IFS= read -r line; sleep 0.45; printf "ECHO_DELAYED:%s\n" "$line"; sleep 10"#
        let echoDelayedNew = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "new", "--json", "--", "/bin/sh", "-c", echoDelayedScript],
            environment: env
        )
        XCTAssertEqual(echoDelayedNew.status, 0, echoDelayedNew.stderr)
        let echoDelayedPane = try XCTUnwrap((try JSONSerialization.jsonObject(with: Data(echoDelayedNew.stdout.utf8)) as? [String: Any])?["paneID"] as? String)
        usleep(150_000)
        let sendEchoDelayed = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "send", echoDelayedPane, "--enter", "delta"],
            environment: env
        )
        XCTAssertEqual(sendEchoDelayed.status, 0, sendEchoDelayed.stderr)
        let waitEchoDelayed = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "wait", echoDelayedPane, "--until", "idle=150", "--timeout", "5"],
            environment: env
        )
        XCTAssertEqual(waitEchoDelayed.status, 0, waitEchoDelayed.stderr)
        let readEchoDelayed = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "read", echoDelayedPane],
            environment: env
        )
        XCTAssertTrue(
            readEchoDelayed.stdout.contains("ECHO_DELAYED:delta"),
            "wait --until idle must ignore kernel echo and wait for child response; screen was: \(readEchoDelayed.stdout)"
        )
        _ = try Self.runCLI(cliBin: cliBin, arguments: ["--socket", muxSock, "close", echoDelayedPane], environment: env)

        // Fast output arriving before `wait` subscribes must be caught via `send --json` outputSeq + `--since`.
        let fastScript = #"IFS= read -r line; printf "FAST_REPLY:%s\n" "$line"; sleep 10"#
        let fastNew = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "new", "--json", "--", "/bin/sh", "-c", fastScript],
            environment: env
        )
        XCTAssertEqual(fastNew.status, 0, fastNew.stderr)
        let fastPane = try XCTUnwrap((try JSONSerialization.jsonObject(with: Data(fastNew.stdout.utf8)) as? [String: Any])?["paneID"] as? String)
        usleep(150_000)
        let sendFast = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "send", fastPane, "--enter", "--json", "epsilon"],
            environment: env
        )
        XCTAssertEqual(sendFast.status, 0, sendFast.stderr)
        let sendFastObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(sendFast.stdout.utf8)) as? [String: Any])
        let sendSeq = try XCTUnwrap(sendFastObj["outputSeq"] as? NSNumber).uint64Value
        // Let child print FAST_REPLY:epsilon BEFORE `wait` even connects/subscribes.
        usleep(250_000)
        let waitSince = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "wait", fastPane, "--until", "output", "--since", "\(sendSeq)", "--timeout", "3"],
            environment: env
        )
        XCTAssertEqual(waitSince.status, 0, "wait --until output --since must catch pre-subscription output; stderr: \(waitSince.stderr)")
        _ = try Self.runCLI(cliBin: cliBin, arguments: ["--socket", muxSock, "close", fastPane], environment: env)

        // Kernel echo from another client must NOT advance daemon outputSeq or wake `wait --until output --since`.
        let echoOnlyScript = #"printf "ECHO_READY\n"; IFS= read -r line; printf "AFTER_ECHO:%s\n" "$line"; sleep 10"#
        let echoOnlyNew = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "new", "--json", "--", "/bin/sh", "-c", echoOnlyScript],
            environment: env
        )
        XCTAssertEqual(echoOnlyNew.status, 0, echoOnlyNew.stderr)
        let echoOnlyPane = try XCTUnwrap((try JSONSerialization.jsonObject(with: Data(echoOnlyNew.stdout.utf8)) as? [String: Any])?["paneID"] as? String)
        XCTAssertTrue(Self.waitForCondition(timeoutSeconds: 5.0) {
            guard let r = try? Self.runCLI(cliBin: cliBin, arguments: ["--socket", muxSock, "read", echoOnlyPane], environment: env),
                  r.status == 0 else { return false }
            return r.stdout.contains("ECHO_READY")
        })
        // Probe the exact daemon outputSeq and verify awaitingOutputAfterInput == false WITHOUT
        // sending any input, then attach `wait --until output --since` via a pass-through proxy
        // that writes a marker file when `controlSubscribeResult` is forwarded (deterministic
        // subscription readiness with awaitingOutputAfterInput == false).
        let echoNetState = "/tmp/cterm-cli-echonet-\(d.runID)"
        let echoProxy = "/tmp/cterm-cli-echoproxy-\(d.runID).py"
        let echoSubMarker = "/tmp/cterm-cli-echosub-\(d.runID).marker"
        try FileManager.default.createDirectory(atPath: echoNetState, withIntermediateDirectories: true)
        defer {
            unlink(echoProxy)
            unlink(echoSubMarker)
            try? FileManager.default.removeItem(atPath: echoNetState)
        }
        try MuxHostStore.save(
            MuxHostRegistry(
                pairedHosts: [MuxPeerHost(id: String(repeating: "ef", count: 32), name: "echobox", addrs: [], sshHost: nil)],
                recentSshHosts: []
            ),
            stateDirectory: echoNetState
        )
        let echoProxyScript = """
        #!/usr/bin/env python3
        import json, os, select, socket, struct, sys
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.connect(\(String(reflecting: muxSock)))
        in_fd = sys.stdin.fileno()
        out_fd = sys.stdout.fileno()
        s_fd = sock.fileno()
        marker = os.environ.get("SUB_MARKER_FILE", "")
        s_buf = b""
        while True:
            rlist, _, _ = select.select([in_fd, s_fd], [], [], 1.0)
            if in_fd in rlist:
                data = os.read(in_fd, 65536)
                if not data:
                    break
                sock.sendall(data)
            if s_fd in rlist:
                data = sock.recv(65536)
                if not data:
                    break
                os.write(out_fd, data)
                s_buf += data
                while len(s_buf) >= 4:
                    n = struct.unpack(">I", s_buf[:4])[0]
                    if len(s_buf) < 4 + n:
                        break
                    frame = s_buf[:4 + n]
                    s_buf = s_buf[4 + n:]
                    if marker and b"controlSubscribeResult" in frame:
                        open(marker, "w").write(frame[5:].decode("utf-8", errors="ignore"))
        """
        try echoProxyScript.write(toFile: echoProxy, atomically: true, encoding: .utf8)
        chmod(echoProxy, 0o755)
        // Obtain baseline outputSeq directly from zero-input `controlSubscribe` on muxSock
        // so `pane.awaitingOutputAfterInput` stays `false`.
        let baseSeq: UInt64 = try {
            let probeFD = socket(AF_UNIX, SOCK_STREAM, 0)
            XCTAssertGreaterThanOrEqual(probeFD, 0)
            defer { close(probeFD) }
            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let pathBytes = Array(muxSock.utf8)
            withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: pathBytes.count + 1) { dst in
                    for (idx, b) in pathBytes.enumerated() { dst[idx] = CChar(bitPattern: b) }
                    dst[pathBytes.count] = 0
                }
            }
            let connectRC = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(probeFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            XCTAssertEqual(connectRC, 0)
            func sendFrame(_ msg: MuxMessage) throws {
                let frame = try MuxFrameEncoder.control(msg)
                _ = frame.withUnsafeBytes { Darwin.send(probeFD, $0.baseAddress, frame.count, 0) }
            }
            var dec = MuxFrameDecoder()
            var buf = [UInt8](repeating: 0, count: 65536)
            func recvUntil(_ pred: (MuxMessage) -> Bool) throws -> MuxMessage {
                let deadline = Date().addingTimeInterval(3.0)
                while Date() < deadline {
                    let n = recv(probeFD, &buf, buf.count, 0)
                    if n > 0 {
                        for f in try dec.append(Data(buf.prefix(n))) where f.tag == MuxFrameTag.control.rawValue {
                            let m = try MuxFrameEncoder.decodeControl(f.payload)
                            if pred(m) { return m }
                        }
                    }
                }
                throw NSError(domain: "ControlServerTests", code: 2)
            }
            try sendFrame(.clientHello(major: MuxProtocolVersion.major))
            _ = try recvUntil { if case .serverHello = $0 { return true }; return false }
            let attachID = UUID()
            try sendFrame(.controlAttach(requestID: attachID))
            _ = try recvUntil { if case .controlOk(let id, _) = $0 { return id == attachID }; return false }
            let subID = UUID()
            let paneUUID = try XCTUnwrap(UUID(uuidString: echoOnlyPane))
            try sendFrame(.controlSubscribe(requestID: subID, paneID: MuxPaneID(rawValue: paneUUID), includeScreen: false))
            let reply = try recvUntil { if case .controlSubscribeResult(let id, _, _, _, _, _, _) = $0 { return id == subID }; return false }
            guard case .controlSubscribeResult(_, _, _, _, _, let awaiting, let seq) = reply else {
                XCTFail("Expected controlSubscribeResult"); return 0
            }
            XCTAssertFalse(awaiting, "Baseline probe must leave awaitingOutputAfterInput == false")
            XCTAssertGreaterThan(seq, 0)
            return seq
        }()

        var echoWaitEnv = Self.cliBaseEnvironment(netStateDir: echoNetState, netPath: echoProxy)
        echoWaitEnv["SUB_MARKER_FILE"] = echoSubMarker
        let echoWaitProc = Process()
        echoWaitProc.executableURL = cliBin
        echoWaitProc.arguments = ["-H", "echobox", "wait", echoOnlyPane, "--until", "output", "--since", "\(baseSeq)", "--timeout", "5"]
        echoWaitProc.environment = echoWaitEnv
        echoWaitProc.standardOutput = FileHandle.nullDevice
        echoWaitProc.standardError = FileHandle.nullDevice
        try echoWaitProc.run()
        defer { if echoWaitProc.isRunning { echoWaitProc.terminate() } }
        XCTAssertTrue(Self.waitForFile(echoSubMarker, timeoutSeconds: 4.0), "Waiter must finish subscribing before echo input")

        // Type into echo-enabled pane WITHOUT Enter from a second client: raw PTY echoes bytes,
        // but child has not produced output and daemon outputSeq must not advance.
        let echoType = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "send", echoOnlyPane, "typing_without_enter"],
            environment: env
        )
        XCTAssertEqual(echoType.status, 0, echoType.stderr)
        XCTAssertTrue(Self.waitForCondition(timeoutSeconds: 4.0) {
            guard let r = try? Self.runCLI(cliBin: cliBin, arguments: ["--socket", muxSock, "read", echoOnlyPane], environment: env),
                  r.status == 0 else { return false }
            return r.stdout.contains("typing_without_enter")
        }, "Expected kernel echo of typing_without_enter to reach PTY")
        usleep(150_000)
        XCTAssertTrue(echoWaitProc.isRunning, "Pure kernel echo must not satisfy `wait --until output --since`")

        // Now press Enter so child prints AFTER_ECHO:typing_without_enter and advances daemon outputSeq.
        let echoEnter = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "send", echoOnlyPane, "--enter"],
            environment: env
        )
        XCTAssertEqual(echoEnter.status, 0, echoEnter.stderr)
        echoWaitProc.waitUntilExit()
        XCTAssertEqual(echoWaitProc.terminationStatus, 0, "Real child output after echo must satisfy `wait --until output --since`")
        let readAfterEcho = try Self.runCLI(cliBin: cliBin, arguments: ["--socket", muxSock, "read", echoOnlyPane], environment: env)
        XCTAssertTrue(readAfterEcho.stdout.contains("AFTER_ECHO:typing_without_enter"), "screen was: \(readAfterEcho.stdout)")
        _ = try Self.runCLI(cliBin: cliBin, arguments: ["--socket", muxSock, "close", echoOnlyPane], environment: env)

        // Piped LF (`send PANE -`) with ONLCR (\n -> \r\n) and ECHOE erase (0x08 -> \b \b) on a delayed
        // echo-enabled child must not advance outputSeq or trigger early idle=150 on kernel echo.
        let lfEraseScript = #"stty erase '^H'; printf "LF_READY\n"; while IFS= read -r line; do sleep 0.45; printf "LF_REPLY:%s\n" "$line"; [ "$line" = quit ] && break; done"#
        let lfEraseNew = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "new", "--json", "--", "/bin/sh", "-c", lfEraseScript],
            environment: env
        )
        XCTAssertEqual(lfEraseNew.status, 0, lfEraseNew.stderr)
        let lfErasePane = try XCTUnwrap((try JSONSerialization.jsonObject(with: Data(lfEraseNew.stdout.utf8)) as? [String: Any])?["paneID"] as? String)
        XCTAssertTrue(Self.waitForCondition(timeoutSeconds: 5.0) {
            guard let r = try? Self.runCLI(cliBin: cliBin, arguments: ["--socket", muxSock, "read", lfErasePane], environment: env),
                  r.status == 0 else { return false }
            return r.stdout.contains("LF_READY")
        })
        let sendPipedLF = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "send", lfErasePane, "-"],
            environment: env,
            stdinData: Data("piped_lf\n".utf8)
        )
        XCTAssertEqual(sendPipedLF.status, 0, sendPipedLF.stderr)
        let waitPipedLF = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "wait", lfErasePane, "--until", "idle=150", "--timeout", "5"],
            environment: env
        )
        XCTAssertEqual(waitPipedLF.status, 0, waitPipedLF.stderr)
        let readPipedLF = try Self.runCLI(cliBin: cliBin, arguments: ["--socket", muxSock, "read", lfErasePane], environment: env)
        XCTAssertTrue(readPipedLF.stdout.contains("LF_REPLY:piped_lf"), "Piped LF echo must not trigger early idle; screen was: \(readPipedLF.stdout)")

        let sendErase = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "send", lfErasePane, "-"],
            environment: env,
            stdinData: Data("ab\u{08}c\n".utf8)
        )
        XCTAssertEqual(sendErase.status, 0, sendErase.stderr)
        let waitErase = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "wait", lfErasePane, "--until", "idle=150", "--timeout", "5"],
            environment: env
        )
        XCTAssertEqual(waitErase.status, 0, waitErase.stderr)
        let readErase = try Self.runCLI(cliBin: cliBin, arguments: ["--socket", muxSock, "read", lfErasePane], environment: env)
        XCTAssertTrue(readErase.stdout.contains("LF_REPLY:ac"), "ECHOE 0x08 erase echo must not trigger early idle; screen was: \(readErase.stdout)")

        // Empty-line canonical erase emits no echo bytes; must not desync subsequent echoed text
        // or trigger early idle=150 before the delayed child reply.
        let sendEmptyErase = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "send", lfErasePane, "-"],
            environment: env,
            stdinData: Data("\u{08}\u{08}empty_ok\n".utf8)
        )
        XCTAssertEqual(sendEmptyErase.status, 0, sendEmptyErase.stderr)
        let waitEmptyErase = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "wait", lfErasePane, "--until", "idle=150", "--timeout", "5"],
            environment: env
        )
        XCTAssertEqual(waitEmptyErase.status, 0, waitEmptyErase.stderr)
        let readEmptyErase = try Self.runCLI(cliBin: cliBin, arguments: ["--socket", muxSock, "read", lfErasePane], environment: env)
        XCTAssertTrue(readEmptyErase.stdout.contains("LF_REPLY:empty_ok"), "Empty-line erase echo must not trigger early idle; screen was: \(readEmptyErase.stdout)")
        _ = try Self.runCLI(cliBin: cliBin, arguments: ["--socket", muxSock, "close", lfErasePane], environment: env)

        let quitRes = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "send", pane2, "--enter", "quit"],
            environment: env
        )
        XCTAssertEqual(quitRes.status, 0, quitRes.stderr)
        let waitExitRes = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "wait", pane2, "--until", "exit", "--timeout", "5"],
            environment: env
        )
        XCTAssertEqual(waitExitRes.status, 0, waitExitRes.stderr)

        // Sending to exited pane and missing pane must fail non-zero.
        let sendExited = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "send", pane2, "--enter", "too_late"],
            environment: env
        )
        XCTAssertNotEqual(sendExited.status, 0, "send to exited pane must fail")

        let sendMissing = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "send", UUID().uuidString, "--enter", "missing"],
            environment: env
        )
        XCTAssertNotEqual(sendMissing.status, 0, "send to missing pane must fail")

        let closeRes = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "close", pane1, pane2],
            environment: env
        )
        XCTAssertEqual(closeRes.status, 0, closeRes.stderr)

        // Linked stdio (`new --link`): write beta\nquit\n, close stdin, verify OUT:beta and exit 0.
        let linkRes = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "new", "--link", "--", "/bin/sh", "-c", loopScript],
            environment: env,
            stdinData: Data("beta\nquit\n".utf8)
        )
        XCTAssertEqual(linkRes.status, 0, "stderr: \(linkRes.stderr)")
        XCTAssertTrue(linkRes.stdout.contains("OUT:beta"), "Expected OUT:beta in linked stdout: \(linkRes.stdout)")
    }

    func testCliLiveGuiSyncConcurrentViewerRenameAndUnifiedRetirement() throws {
        let d = try launchIsolatedCliDaemon(tag: "gui-mux")
        let cliBin = d.cliBin
        let muxSock = d.muxSock
        let ctrlSock = "/tmp/cterm-cli-gui-ctrl-\(d.runID).sock"
        let netStateDir = "/tmp/cterm-cli-gui-net-\(d.runID)"
        try FileManager.default.createDirectory(atPath: netStateDir, withIntermediateDirectories: true)

        let env = Self.cliBaseEnvironment(netStateDir: netStateDir)
        let appProc = Process()
        appProc.executableURL = d.appBin
        appProc.environment = env
        appProc.arguments = ["--mux-socket", muxSock, "--control-socket", ctrlSock, "--no-activate"]
        appProc.standardOutput = FileHandle.nullDevice
        appProc.standardError = FileHandle.nullDevice

        defer {
            if FileManager.default.fileExists(atPath: ctrlSock) {
                _ = try? Self.sendControl(socketPath: ctrlSock, command: ["cmd": "action", "name": "quit"])
                usleep(250_000)
            }
            if appProc.isRunning { appProc.terminate() }
            d.stop()
            unlink(ctrlSock)
            try? FileManager.default.removeItem(atPath: netStateDir)
        }

        try appProc.run()
        guard Self.waitForFile(ctrlSock, timeoutSeconds: 8.0) else {
            return XCTFail("cterm.app failed to bind \(ctrlSock)")
        }
        let idle = try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "wait_idle", "timeout_ms": 6000])
        XCTAssertEqual(idle["mux_ready"] as? Bool, true)

        func guiTabs() -> [[String: Any]] {
            guard let state = try? Self.sendControl(socketPath: ctrlSock, command: ["cmd": "state"]),
                  let windows = state["windows"] as? [[String: Any]],
                  let first = windows.first,
                  let tabs = first["tabs"] as? [[String: Any]] else { return [] }
            return tabs
        }
        func selectedTabIndex() -> Int? {
            guard let state = try? Self.sendControl(socketPath: ctrlSock, command: ["cmd": "state"]),
                  let windows = state["windows"] as? [[String: Any]],
                  let first = windows.first else { return nil }
            return first["selected_tab_index"] as? Int
        }

        XCTAssertEqual(guiTabs().count, 1)
        XCTAssertEqual(selectedTabIndex(), 0)

        // Open GUI search field so NSTextView is first_responder; background CLI create/rename must not steal it.
        func firstResponderName() -> String? {
            guard let state = try? Self.sendControl(socketPath: ctrlSock, command: ["cmd": "state"]),
                  let windows = state["windows"] as? [[String: Any]],
                  let first = windows.first else { return nil }
            return first["first_responder"] as? String
        }
        let openSearch = try Self.sendControl(
            socketPath: ctrlSock,
            command: ["cmd": "action", "name": "open_search", "query": "needle"]
        )
        XCTAssertEqual(openSearch["ok"] as? Bool, true)
        XCTAssertTrue(Self.waitForCondition(timeoutSeconds: 3.0) {
            firstResponderName() == "NSTextView"
        }, "Expected search field editor NSTextView as first_responder, got: \(String(describing: firstResponderName()))")

        // 1. CLI `new` (without --focus) adds tab live without stealing GUI focus or keyboard responder.
        let createdTab = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "new", "--title", "AgentTab", "--json"],
            environment: env
        )
        XCTAssertEqual(createdTab.status, 0, createdTab.stderr)
        let createdObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(createdTab.stdout.utf8)) as? [String: Any])
        let agentPaneID = try XCTUnwrap(createdObj["paneID"] as? String)
        let agentTabID = try XCTUnwrap(createdObj["tabID"] as? String)

        XCTAssertTrue(Self.waitForCondition(timeoutSeconds: 5.0) { guiTabs().count == 2 })
        XCTAssertEqual(selectedTabIndex(), 0, "Non---focus CLI tab creation must not steal focus")

        // 2. CLI `split` adds split leaf live in AgentTab.
        let splitRes = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "split", agentPaneID, "right", "--ratio", "0.37", "--json"],
            environment: env
        )
        XCTAssertEqual(splitRes.status, 0, splitRes.stderr)
        let splitObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(splitRes.stdout.utf8)) as? [String: Any])
        let splitPaneID = try XCTUnwrap(splitObj["paneID"] as? String)

        XCTAssertTrue(Self.waitForCondition(timeoutSeconds: 5.0) {
            let tabs = guiTabs()
            guard tabs.count == 2, let panes = tabs[1]["panes"] as? [[String: Any]] else { return false }
            return panes.count == 2
        })
        XCTAssertEqual(selectedTabIndex(), 0, "Non---focus CLI split must not steal focus")

        // 3. CLI `tab rename` & `focus` sync live to GUI.
        let renameRes = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "tab", "rename", agentTabID, "RenamedTab"],
            environment: env
        )
        XCTAssertEqual(renameRes.status, 0, renameRes.stderr)
        XCTAssertTrue(Self.waitForCondition(timeoutSeconds: 5.0) {
            let tabs = guiTabs()
            return tabs.count == 2 && (tabs[1]["title"] as? String) == "RenamedTab"
        })
        XCTAssertEqual(
            firstResponderName(),
            "NSTextView",
            "Background CLI new/split/rename must not steal first responder from the active tab's search field"
        )
        _ = try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "action", "name": "close_search"])

        let focusRes = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "focus", splitPaneID],
            environment: env
        )
        XCTAssertEqual(focusRes.status, 0, focusRes.stderr)
        XCTAssertTrue(Self.waitForCondition(timeoutSeconds: 5.0) {
            selectedTabIndex() == 1
        })

        // Renaming the selected split tab whose measured AppKit ratio differs slightly from the
        // daemon's requested ratio (0.37) must not remount the tab or steal search firstResponder.
        _ = try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "action", "name": "open_search"])
        XCTAssertTrue(Self.waitForCondition(timeoutSeconds: 3.0) {
            firstResponderName() == "NSTextView"
        })
        let renameSelectedSplit = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "tab", "rename", agentTabID, "SelectedSplitRenamed"],
            environment: env
        )
        XCTAssertEqual(renameSelectedSplit.status, 0, renameSelectedSplit.stderr)
        XCTAssertTrue(Self.waitForCondition(timeoutSeconds: 5.0) {
            let tabs = guiTabs()
            return tabs.count == 2 && (tabs[1]["title"] as? String) == "SelectedSplitRenamed"
        })
        XCTAssertEqual(
            firstResponderName(),
            "NSTextView",
            "Background rename of selected split tab with rounded ratio must not remount or steal first responder"
        )

        // Explicit `cterm focus` on the already-focused pane while search is open MUST restore
        // the target pane's input responder instead of leaving keystrokes in the search field.
        let explicitFocusRes = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "focus", splitPaneID],
            environment: env
        )
        XCTAssertEqual(explicitFocusRes.status, 0, explicitFocusRes.stderr)
        XCTAssertTrue(Self.waitForCondition(timeoutSeconds: 3.0) {
            firstResponderName() == "GhosttySurfaceView"
        }, "Explicit focus must restore target pane responder even when search field was open; got: \(String(describing: firstResponderName()))")
        _ = try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "action", "name": "close_search"])

        // 4. `cterm run --keep-open` stays visible in GUI after process exits.
        let keepRes = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "run", "--keep-open", "--title", "KeepTab", "--", "/bin/echo", "KEEP_ME"],
            environment: env
        )
        XCTAssertEqual(keepRes.status, 0, keepRes.stderr)
        XCTAssertTrue(keepRes.stdout.contains("KEEP_ME"))
        XCTAssertTrue(Self.waitForCondition(timeoutSeconds: 5.0) {
            guiTabs().contains { ($0["title"] as? String) == "KeepTab" }
        })
        usleep(300_000)
        XCTAssertTrue(
            guiTabs().contains { ($0["title"] as? String) == "KeepTab" },
            "--keep-open pane must remain open after exit instead of being auto-cleaned by GUI"
        )

        // 5. Concurrent same-viewer rename via GUI control socket during a CLI create is preserved.
        let concurrentCreate = DispatchGroup()
        concurrentCreate.enter()
        let createStatus = LockedBox<Int32>(-1)
        DispatchQueue.global().async {
            if let r = try? Self.runCLI(
                cliBin: cliBin,
                arguments: ["--socket", muxSock, "new", "--title", "ConcurrentTab", "--json"],
                environment: env
            ) {
                createStatus.set(r.status)
            }
            concurrentCreate.leave()
        }
        let guiRename = try Self.sendControl(
            socketPath: ctrlSock,
            command: ["cmd": "action", "name": "rename_tab", "title": "GuiPreservedTitle"]
        )
        XCTAssertEqual(guiRename["ok"] as? Bool, true)
        concurrentCreate.wait()
        XCTAssertEqual(createStatus.get(), 0)
        XCTAssertTrue(Self.waitForCondition(timeoutSeconds: 5.0) {
            let titles = guiTabs().compactMap { $0["title"] as? String }
            return titles.contains("GuiPreservedTitle") && titles.contains("ConcurrentTab")
        }, "Concurrent GUI rename and CLI tab creation must both survive")

        // 6. Unified retirement: GUI closing a pane wakes `cterm wait --until exit` promptly.
        let sleepCreate = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "new", "--focus", "--json", "--", "/bin/sleep", "30"],
            environment: env
        )
        XCTAssertEqual(sleepCreate.status, 0, sleepCreate.stderr)
        let sleepObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(sleepCreate.stdout.utf8)) as? [String: Any])
        let sleepPaneID = try XCTUnwrap(sleepObj["paneID"] as? String)
        XCTAssertTrue(Self.waitForCondition(timeoutSeconds: 5.0) {
            guiTabs().count == 5 && selectedTabIndex() == 4
        })

        let waitProc = Process()
        waitProc.executableURL = cliBin
        waitProc.arguments = ["--socket", muxSock, "wait", sleepPaneID, "--until", "exit", "--timeout", "10", "--json"]
        waitProc.environment = env
        let waitOutPipe = Pipe()
        waitProc.standardOutput = waitOutPipe
        waitProc.standardError = FileHandle.nullDevice
        let waitStart = Date()
        try waitProc.run()
        usleep(250_000)

        let closeFromGui = try Self.sendControl(
            socketPath: ctrlSock,
            command: ["cmd": "action", "name": "close_pane"]
        )
        XCTAssertEqual(closeFromGui["ok"] as? Bool, true)

        waitProc.waitUntilExit()
        let elapsed = Date().timeIntervalSince(waitStart)
        XCTAssertLessThan(elapsed, 5.0, "cterm wait must wake promptly on GUI pane close rather than timing out")
        XCTAssertEqual(waitProc.terminationStatus, 1)
        let waitJSON = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: waitOutPipe.fileHandleForReading.readDataToEndOfFile()) as? [String: Any]
        )
        XCTAssertEqual(waitJSON["reason"] as? String, "closed")
    }

    func testCliNoSshPairedPeerHost() throws {
        let d = try launchIsolatedCliDaemon(tag: "peer-mux")
        let cliBin = d.cliBin
        let netStateDir = "/tmp/cterm-cli-peer-state-\(d.runID)"
        let fakeNet = "/tmp/cterm-cli-peer-net-\(d.runID).sh"
        try FileManager.default.createDirectory(atPath: netStateDir, withIntermediateDirectories: true)
        defer {
            d.stop()
            unlink(fakeNet)
            try? FileManager.default.removeItem(atPath: netStateDir)
        }

        let selfID = String(repeating: "ab", count: 32)
        let peerID = String(repeating: "cd", count: 32)
        let logPath = (netStateDir as NSString).appendingPathComponent("swarm.log")
        try "stub\n".write(toFile: logPath, atomically: true, encoding: .utf8)
        let statusJSON = """
        {"enabled":true,"stale":false,"swarm_id":"\(selfID)","epoch":1,"self_id":"\(selfID)","self_role":"admin","self_serves":false,"members":[],"servers":[{"id":"\(peerID)","name":"peerbox","addrs":["192.0.2.9:4242"]}]}
        """
        try """
        #!/bin/sh
        while [ $# -gt 0 ]; do
          case "$1" in
            --state-dir) shift 2 ;;
            *) break ;;
          esac
        done
        if [ "$1" = "swarm" ] && [ "$2" = "status" ]; then
          printf '%s\\n' '\(statusJSON)'
          exit 0
        fi
        exec '\(d.muxBin.path)' proxy --socket '\(d.muxSock)'
        """.write(toFile: fakeNet, atomically: true, encoding: .utf8)
        chmod(fakeNet, 0o700)

        let env = Self.cliBaseEnvironment(netStateDir: netStateDir, netPath: fakeNet)

        let hostsRes = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["hosts", "--json"],
            environment: env
        )
        XCTAssertEqual(hostsRes.status, 0, hostsRes.stderr)
        let hosts = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(hostsRes.stdout.utf8)) as? [[String: Any]]
        )
        XCTAssertTrue(hosts.contains {
            ($0["name"] as? String) == "peerbox"
                && ($0["transport"] as? String) == "peer"
                && ($0["nodeID"] as? String) == peerID
        }, "Expected peerbox peer host in hosts output: \(hostsRes.stdout)")

        let runRes = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--host", "peerbox", "run", "--", "/bin/echo", "VIA_CTERM_NET"],
            environment: env
        )
        XCTAssertEqual(runRes.status, 0, "stderr: \(runRes.stderr)")
        XCTAssertEqual(runRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "VIA_CTERM_NET")
    }

    /// Stalled downstream stdout pipe must not block `run --timeout` or `link` SIGTERM,
    /// and ephemeral panes must still be cleaned up.
    func testCliStalledStdoutPipeHonorsTimeoutCleanupAndSignal() throws {
        let d = try launchIsolatedCliDaemon(tag: "stall")
        defer { d.stop() }
        let cliBin = d.cliBin
        let muxSock = d.muxSock

        let env = Self.cliBaseEnvironment()

        // 1. Stalled pipe reader on `run --timeout 1` exits with 124 promptly and cleans up pane.
        let stalledPipe1 = Pipe()
        let runProc = Process()
        runProc.executableURL = cliBin
        runProc.arguments = ["--socket", muxSock, "run", "--timeout", "1", "--", "/bin/sh", "-c", "yes xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"]
        runProc.environment = env
        runProc.standardInput = FileHandle.nullDevice
        runProc.standardOutput = stalledPipe1
        runProc.standardError = FileHandle.nullDevice
        let start1 = Date()
        try runProc.run()
        runProc.waitUntilExit()
        let elapsed1 = Date().timeIntervalSince(start1)
        try? stalledPipe1.fileHandleForReading.close()
        XCTAssertEqual(runProc.terminationStatus, 124, "Stalled stdout pipe must still honor --timeout")
        XCTAssertLessThan(elapsed1, 4.0)

        let cleaned = Self.waitForCondition(timeoutSeconds: 5.0) {
            guard let res = try? Self.runCLI(cliBin: cliBin, arguments: ["--socket", muxSock, "ls", "--json"], environment: env),
                  res.status == 0,
                  let arr = try? JSONSerialization.jsonObject(with: Data(res.stdout.utf8)) as? [[String: Any]] else {
                return false
            }
            return arr.isEmpty
        }
        XCTAssertTrue(cleaned, "Timed-out stalled run must still retire its ephemeral pane")

        // 2. Stalled pipe reader on `new --link` responds promptly to SIGTERM.
        let stalledPipe2 = Pipe()
        let linkProc = Process()
        linkProc.executableURL = cliBin
        linkProc.arguments = ["--socket", muxSock, "new", "--link", "--", "/bin/sh", "-c", "yes yyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyy"]
        linkProc.environment = env
        linkProc.standardInput = FileHandle.nullDevice
        linkProc.standardOutput = stalledPipe2
        linkProc.standardError = FileHandle.nullDevice
        try linkProc.run()
        usleep(350_000)
        let termStart = Date()
        kill(linkProc.processIdentifier, SIGTERM)
        linkProc.waitUntilExit()
        let termElapsed = Date().timeIntervalSince(termStart)
        try? stalledPipe2.fileHandleForReading.close()
        XCTAssertLessThan(termElapsed, 3.0, "Linked stream with stalled stdout must exit promptly on SIGTERM")
    }

    /// Empty PATH="" searches child cwd only (no system fallback), relative PATH resolves after chdir,
    /// and a large PATH + long command stays bounded without crashing the daemon.
    func testCliPathResolutionEmptyRelativeAndBoundedLargeLaunch() throws {
        let d = try launchIsolatedCliDaemon(tag: "path")
        let cliBin = d.cliBin
        let muxSock = d.muxSock
        let workDir = "/tmp/cterm-cli-path-dir-\(d.runID)"
        defer {
            d.stop()
            try? FileManager.default.removeItem(atPath: workDir)
        }
        let subDir = (workDir as NSString).appendingPathComponent("sub")
        try FileManager.default.createDirectory(atPath: subDir, withIntermediateDirectories: true)

        let localTool = (workDir as NSString).appendingPathComponent("localtool")
        try "#!/bin/sh\necho FROM_EMPTY_PATH\n".write(toFile: localTool, atomically: true, encoding: .utf8)
        chmod(localTool, 0o755)
        let subTool = (subDir as NSString).appendingPathComponent("subtool")
        try "#!/bin/sh\necho FROM_SUB_PATH\n".write(toFile: subTool, atomically: true, encoding: .utf8)
        chmod(subTool, 0o755)

        let env = Self.cliBaseEnvironment()

        // Empty PATH="" finds ./localtool after chdir.
        let emptyFound = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "run", "--cwd", workDir, "--env", "PATH=", "--", "localtool"],
            environment: env
        )
        XCTAssertEqual(emptyFound.status, 0, emptyFound.stderr)
        XCTAssertEqual(emptyFound.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "FROM_EMPTY_PATH")

        // Empty PATH="" does NOT fall back to /bin/echo.
        let emptyNoSystemFallback = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "run", "--cwd", workDir, "--env", "PATH=", "--", "echo", "should_not_run"],
            environment: env
        )
        XCTAssertNotEqual(emptyNoSystemFallback.status, 0, "Explicit PATH=\"\" must not search system directories")

        // Relative PATH=sub resolves after chdir.
        let relFound = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "run", "--cwd", workDir, "--env", "PATH=sub", "--", "subtool"],
            environment: env
        )
        XCTAssertEqual(relFound.status, 0, relFound.stderr)
        XCTAssertEqual(relFound.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "FROM_SUB_PATH")

        // Hard execve failure (ENOEXEC) earlier in PATH must fail immediately
        // instead of silently executing a different binary later in PATH.
        let badDir = (workDir as NSString).appendingPathComponent("bad")
        let goodDir = (workDir as NSString).appendingPathComponent("good")
        try FileManager.default.createDirectory(atPath: badDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: goodDir, withIntermediateDirectories: true)
        let badBin = (badDir as NSString).appendingPathComponent("mytool")
        try Data([0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07]).write(to: URL(fileURLWithPath: badBin))
        chmod(badBin, 0o755)
        let goodBin = (goodDir as NSString).appendingPathComponent("mytool")
        try "#!/bin/sh\necho WRONG_SECOND_BINARY\n".write(toFile: goodBin, atomically: true, encoding: .utf8)
        chmod(goodBin, 0o755)

        let hardErrRes = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "run", "--env", "PATH=\(badDir):\(goodDir)", "--", "mytool"],
            environment: env
        )
        XCTAssertNotEqual(hardErrRes.status, 0, "ENOEXEC in earlier PATH dir must fail, not fall through")
        XCTAssertFalse(hardErrRes.stdout.contains("WRONG_SECOND_BINARY"))
        XCTAssertTrue(
            hardErrRes.stderr.lowercased().contains("exec format"),
            "Expected Exec format error, got: \(hardErrRes.stderr)"
        )

        // Exceeding CTERM_MAX_PATH_COMPONENTS (1024) reports explicit E2BIG even when an earlier
        // candidate produced EACCES.
        let noExecDir = (workDir as NSString).appendingPathComponent("noexec")
        try FileManager.default.createDirectory(atPath: noExecDir, withIntermediateDirectories: true)
        let noExecTool = (noExecDir as NSString).appendingPathComponent("mytool")
        try "#!/bin/sh\necho NO_PERM\n".write(toFile: noExecTool, atomically: true, encoding: .utf8)
        chmod(noExecTool, 0o644)
        let limitPath = ([noExecDir] + (0..<1026).map { "/tmp/nonexistent-dir-\($0)" } + [goodDir]).joined(separator: ":")
        let limitRes = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "run", "--env", "PATH=\(limitPath)", "--", "mytool"],
            environment: env
        )
        XCTAssertNotEqual(limitRes.status, 0)
        XCTAssertTrue(
            limitRes.stderr.lowercased().contains("argument list too long"),
            "Exceeding PATH component limit must report E2BIG; got: \(limitRes.stderr)"
        )

        // Bounded large launch: 2000 PATH entries x long basename fails cleanly without daemon crash.
        let hugePath = (0..<2000).map { "/tmp/nonexistent-dir-\($0)" }.joined(separator: ":")
        let longCmd = String(repeating: "x", count: 800)
        let hugeRes = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "run", "--env", "PATH=\(hugePath)", "--", longCmd],
            environment: env
        )
        XCTAssertNotEqual(hugeRes.status, 0)
        let lsStillWorks = try Self.runCLI(cliBin: cliBin, arguments: ["--socket", muxSock, "ls", "--json"], environment: env)
        XCTAssertEqual(lsStillWorks.status, 0, lsStillWorks.stderr)
    }

    /// Numeric duration bounds reject overflow/non-finite inputs before spawning,
    /// and a stalled transport proxy honors --timeout and SIGTERM promptly without hanging on close/write RPCs.
    func testCliStalledTransportCancellationAndNumericDurationBounds() throws {
        let previousSigPipe = signal(SIGPIPE, SIG_IGN)
        defer { _ = signal(SIGPIPE, previousSigPipe) }
        let d = try launchIsolatedCliDaemon(tag: "stall-tr")
        let cliBin = d.cliBin
        let muxSock = d.muxSock
        let runID = d.runID
        let netState = "/tmp/cterm-cli-stall-net-\(runID)"
        let fakeNet = "/tmp/cterm-cli-stall-proxy-\(runID).py"
        defer {
            d.stop()
            unlink(fakeNet)
            try? FileManager.default.removeItem(atPath: netState)
        }
        try FileManager.default.createDirectory(atPath: netState, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        let env = Self.cliBaseEnvironment(netStateDir: netState, netPath: fakeNet)

        // 1. Numeric duration validation rejects huge/non-finite values BEFORE spawning any pane.
        for badTimeout in ["1e100", "inf", "nan", "-1", "0"] {
            let res = try Self.runCLI(
                cliBin: cliBin,
                arguments: ["--socket", muxSock, "run", "--timeout", badTimeout, "--", "/bin/echo", "nope"],
                environment: env
            )
            XCTAssertEqual(res.status, 1, "Invalid timeout \(badTimeout) must fail cleanly without crashing")
        }
        let badIdle = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "wait", "@focused", "--until", "idle=9223372036854775807"],
            environment: env
        )
        XCTAssertEqual(badIdle.status, 1, "Overflowing idle=MS must fail cleanly")
        let lsAfterBad = try Self.runCLI(cliBin: cliBin, arguments: ["--socket", muxSock, "ls", "--json"], environment: env)
        let arrAfterBad = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(lsAfterBad.stdout.utf8)) as? [[String: Any]])
        XCTAssertTrue(arrAfterBad.isEmpty, "Invalid --timeout must be rejected before creating any pane")

        // 2. Stand-in peer proxy that parses exact wire frames (4 + n bytes, where n includes the
        //    1-byte tag), writes STALL_MARKER_FILE when reaching STALL_AFTER_SERVER_FRAMES, and
        //    then freezes both directions to simulate a dead/stalled transport link.
        let proxyScript = """
        #!/usr/bin/env python3
        import os, select, socket, struct, sys, time
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.connect(\(String(reflecting: muxSock)))
        in_fd = sys.stdin.fileno()
        out_fd = sys.stdout.fileno()
        s_fd = sock.fileno()
        stall_after = int(os.environ.get("STALL_AFTER_SERVER_FRAMES", "4"))
        marker = os.environ.get("STALL_MARKER_FILE", "")
        server_frames = 0
        s_buf = b""
        stalled = False
        while True:
            if stalled:
                time.sleep(0.2)
                continue
            rlist, _, _ = select.select([in_fd, s_fd], [], [], 1.0)
            if in_fd in rlist:
                data = os.read(in_fd, 65536)
                if not data:
                    break
                sock.sendall(data)
            if s_fd in rlist:
                data = sock.recv(65536)
                if not data:
                    break
                os.write(out_fd, data)
                s_buf += data
                while len(s_buf) >= 4:
                    n = struct.unpack(">I", s_buf[:4])[0]
                    if len(s_buf) < 4 + n:
                        break
                    s_buf = s_buf[4 + n:]
                    server_frames += 1
                    if server_frames >= stall_after:
                        stalled = True
                        if marker:
                            open(marker, "w").write("stalled")
                        break
        """
        try proxyScript.write(toFile: fakeNet, atomically: true, encoding: .utf8)
        chmod(fakeNet, 0o755)
        try MuxHostStore.save(
            MuxHostRegistry(
                pairedHosts: [MuxPeerHost(id: String(repeating: "cd", count: 32), name: "stallbox", addrs: [], sshHost: nil)],
                recentSshHosts: []
            ),
            stateDirectory: netState
        )

        // 2a. `run --timeout 0.4` over stalled transport (4 frames: hello, attach, list, createResult)
        //     must actually hit the stall and exit 124 promptly (< 3s), NOT hang 30s on close RPC.
        let runMarker = "/tmp/cterm-cli-stall-2a-\(runID).marker"
        defer { unlink(runMarker) }
        var runStallEnv = env
        runStallEnv["STALL_AFTER_SERVER_FRAMES"] = "4"
        runStallEnv["STALL_MARKER_FILE"] = runMarker
        let runStart = Date()
        let runRes = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["-H", "stallbox", "run", "--timeout", "0.4", "--", "/bin/sleep", "30"],
            environment: runStallEnv
        )
        let runElapsed = Date().timeIntervalSince(runStart)
        XCTAssertTrue(FileManager.default.fileExists(atPath: runMarker), "Proxy must have entered stall after createResult")
        XCTAssertEqual(runRes.status, 124, "stderr: \(runRes.stderr)")
        XCTAssertLessThan(runElapsed, 3.0, "Stalled transport timeout must not block on 30s close RPC")

        // 2b. `attach` over stalled transport (4 frames: hello, attach, list, subscribe) receiving
        //     huge stdin must still exit immediately on SIGTERM.
        let targetNew = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "new", "--json", "--", "/bin/sleep", "30"],
            environment: env
        )
        XCTAssertEqual(targetNew.status, 0, targetNew.stderr)
        let targetPane = try XCTUnwrap((try JSONSerialization.jsonObject(with: Data(targetNew.stdout.utf8)) as? [String: Any])?["paneID"] as? String)

        let attachMarker = "/tmp/cterm-cli-stall-2b-\(runID).marker"
        defer { unlink(attachMarker) }
        var attachStallEnv = env
        attachStallEnv["STALL_AFTER_SERVER_FRAMES"] = "4"
        attachStallEnv["STALL_MARKER_FILE"] = attachMarker

        let stdinPipe = Pipe()
        let attachProc = Process()
        attachProc.executableURL = cliBin
        attachProc.arguments = ["-H", "stallbox", "attach", targetPane]
        attachProc.environment = attachStallEnv
        attachProc.standardInput = stdinPipe
        attachProc.standardOutput = FileHandle.nullDevice
        attachProc.standardError = FileHandle.nullDevice
        try attachProc.run()
        XCTAssertTrue(Self.waitForFile(attachMarker, timeoutSeconds: 4.0), "Proxy must reach 4-frame stall after subscribe")
        // Flood stdin to fill the stalled socket send buffer.
        let bigChunk = Data(repeating: 0x41, count: 65536)
        DispatchQueue.global().async {
            for _ in 0..<40 {
                try? stdinPipe.fileHandleForWriting.write(contentsOf: bigChunk)
            }
        }
        usleep(250_000)
        let termStart = Date()
        kill(attachProc.processIdentifier, SIGTERM)
        attachProc.waitUntilExit()
        let termElapsed = Date().timeIntervalSince(termStart)
        try? stdinPipe.fileHandleForWriting.close()
        XCTAssertEqual(attachProc.terminationStatus, 128 + SIGTERM, "Stalled attach must exit 128+SIGTERM")
        XCTAssertLessThan(termElapsed, 2.5, "Stalled socket write in attach must not block SIGTERM handling")

        // 2c. `run --screen` when peer forwards paneExit then withholds controlReadScreen must
        //     write its stall marker, honor SIGTERM promptly (128+SIGTERM), and retire its lease.
        let screenStallNet = "/tmp/cterm-cli-screenstall-\(runID).py"
        let screenMarker = "/tmp/cterm-cli-stall-2c-\(runID).marker"
        defer { unlink(screenStallNet); unlink(screenMarker) }
        let screenStallScript = """
        #!/usr/bin/env python3
        import os, select, socket, struct, sys, time
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.connect(\(String(reflecting: muxSock)))
        in_fd = sys.stdin.fileno()
        out_fd = sys.stdout.fileno()
        s_fd = sock.fileno()
        marker = os.environ.get("STALL_MARKER_FILE", "")
        c_buf = b""
        stalled = False
        while True:
            if stalled:
                time.sleep(0.2)
                continue
            rlist, _, _ = select.select([in_fd, s_fd], [], [], 1.0)
            if in_fd in rlist:
                data = os.read(in_fd, 65536)
                if not data:
                    break
                c_buf += data
                while len(c_buf) >= 4:
                    n = struct.unpack(">I", c_buf[:4])[0]
                    if len(c_buf) < 4 + n:
                        break
                    frame = c_buf[:4 + n]
                    c_buf = c_buf[4 + n:]
                    if b"controlReadScreen" in frame:
                        stalled = True
                        if marker:
                            open(marker, "w").write("stalled")
                        break
                    sock.sendall(frame)
            if s_fd in rlist:
                data = sock.recv(65536)
                if not data:
                    break
                os.write(out_fd, data)
        """
        try screenStallScript.write(toFile: screenStallNet, atomically: true, encoding: .utf8)
        chmod(screenStallNet, 0o755)
        var screenEnv = Self.cliBaseEnvironment(netStateDir: netState, netPath: screenStallNet)
        screenEnv["STALL_MARKER_FILE"] = screenMarker
        let screenProc = Process()
        screenProc.executableURL = cliBin
        screenProc.arguments = ["-H", "stallbox", "run", "--screen", "--", "/bin/echo", "SCREEN_HI"]
        screenProc.environment = screenEnv
        screenProc.standardOutput = FileHandle.nullDevice
        screenProc.standardError = FileHandle.nullDevice
        try screenProc.run()
        XCTAssertTrue(Self.waitForFile(screenMarker, timeoutSeconds: 4.0), "Proxy must reach controlReadScreen stall")
        let screenTermStart = Date()
        kill(screenProc.processIdentifier, SIGTERM)
        screenProc.waitUntilExit()
        let screenTermElapsed = Date().timeIntervalSince(screenTermStart)
        XCTAssertEqual(screenProc.terminationStatus, 128 + SIGTERM, "Stalled run --screen must exit 128+SIGTERM")
        XCTAssertLessThan(screenTermElapsed, 2.5, "Stalled run --screen must not hang waiting for screen RPC on SIGTERM")
        XCTAssertTrue(Self.waitForCondition(timeoutSeconds: 4.0) {
            guard let ls = try? Self.runCLI(cliBin: cliBin, arguments: ["--socket", muxSock, "ls", "--json"], environment: env),
                  let arr = (try? JSONSerialization.jsonObject(with: Data(ls.stdout.utf8))) as? [[String: Any]] else {
                return false
            }
            // Only targetPane from 2b remains; screenProc's ephemeral pane must be retired.
            return arr.count == 1 && (arr[0]["paneID"] as? String) == targetPane
        })

        // 2d. PTY-driven `Ctrl-]` detach over a paired proxy that holds client input:
        //     must wait for mux acknowledgment before exiting 0 (never dropping proxy-buffered input),
        //     and must exit non-zero if the proxy stalls input indefinitely.
        let detachPaneRes = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "new", "--json", "--", "/bin/sh", "-c", #"printf "DETACH_READY\n"; IFS= read -r line; printf "DETACH_GOT:%s\n" "$line"; sleep 10"#],
            environment: env
        )
        XCTAssertEqual(detachPaneRes.status, 0, detachPaneRes.stderr)
        let detachPane = try XCTUnwrap((try JSONSerialization.jsonObject(with: Data(detachPaneRes.stdout.utf8)) as? [String: Any])?["paneID"] as? String)
        XCTAssertTrue(Self.waitForCondition(timeoutSeconds: 4.0) {
            guard let r = try? Self.runCLI(cliBin: cliBin, arguments: ["--socket", muxSock, "read", detachPane], environment: env),
                  r.status == 0 else { return false }
            return r.stdout.contains("DETACH_READY")
        })

        let holdProxyPath = "/tmp/cterm-cli-holdproxy-\(runID).py"
        defer { unlink(holdProxyPath) }
        let holdProxyScript = """
        #!/usr/bin/env python3
        import os, select, socket, struct, sys, time
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.connect(\(String(reflecting: muxSock)))
        in_fd = sys.stdin.fileno()
        out_fd = sys.stdout.fileno()
        s_fd = sock.fileno()
        hold_sec = float(os.environ.get("HOLD_INPUT_SECONDS", "0.35"))
        ready_marker = os.environ.get("READY_MARKER_FILE", "")
        held_marker = os.environ.get("HELD_MARKER_FILE", "")
        c_buf = b""
        s_buf = b""
        server_frames = 0
        held = []
        hold_until = None
        while True:
            timeout = 0.05 if hold_until is not None else 1.0
            rlist, _, _ = select.select([in_fd, s_fd], [], [], timeout)
            now = time.monotonic()
            if hold_until is not None and hold_sec >= 0 and now >= hold_until:
                for frame in held:
                    sock.sendall(frame)
                held.clear()
                hold_until = None
            if in_fd in rlist:
                data = os.read(in_fd, 65536)
                if not data:
                    break
                c_buf += data
                while len(c_buf) >= 4:
                    n = struct.unpack(">I", c_buf[:4])[0]
                    if len(c_buf) < 4 + n:
                        break
                    frame = c_buf[:4 + n]
                    c_buf = c_buf[4 + n:]
                    tag = frame[4]
                    if tag == 2 or hold_until is not None:
                        held.append(frame)
                        if hold_until is None:
                            hold_until = time.monotonic() + (hold_sec if hold_sec >= 0 else 3600.0)
                            if held_marker:
                                open(held_marker, "w").write("held")
                    else:
                        sock.sendall(frame)
            if s_fd in rlist:
                data = sock.recv(65536)
                if not data:
                    break
                os.write(out_fd, data)
                s_buf += data
                while len(s_buf) >= 4:
                    n = struct.unpack(">I", s_buf[:4])[0]
                    if len(s_buf) < 4 + n:
                        break
                    s_buf = s_buf[4 + n:]
                    server_frames += 1
                    if server_frames == 4 and ready_marker:
                        open(ready_marker, "w").write("ready")
        """
        try holdProxyScript.write(toFile: holdProxyPath, atomically: true, encoding: .utf8)
        chmod(holdProxyPath, 0o755)

        func runPtyAttachDetach(
            paneID: String,
            holdSeconds: String,
            input: String,
            whileHeld: (() throws -> Void)? = nil
        ) throws -> (status: Int32, stderr: String, elapsed: TimeInterval) {
            let readyMarker = "/tmp/cterm-cli-detach-ready-\(runID)-\(UUID().uuidString).marker"
            let heldMarker = "/tmp/cterm-cli-detach-held-\(runID)-\(UUID().uuidString).marker"
            defer { unlink(readyMarker); unlink(heldMarker) }
            var holdEnv = Self.cliBaseEnvironment(netStateDir: netState, netPath: holdProxyPath)
            holdEnv["HOLD_INPUT_SECONDS"] = holdSeconds
            holdEnv["READY_MARKER_FILE"] = readyMarker
            if whileHeld != nil {
                holdEnv["HELD_MARKER_FILE"] = heldMarker
            }

            var masterFD: Int32 = -1
            var slaveFD: Int32 = -1
            XCTAssertEqual(openpty(&masterFD, &slaveFD, nil, nil, nil), 0)
            let masterHandle = FileHandle(fileDescriptor: masterFD, closeOnDealloc: true)
            let slaveHandle = FileHandle(fileDescriptor: slaveFD, closeOnDealloc: true)
            let errPipe = Pipe()
            let proc = Process()
            proc.executableURL = cliBin
            proc.arguments = ["-H", "stallbox", "attach", paneID]
            proc.environment = holdEnv
            proc.standardInput = slaveHandle
            proc.standardOutput = slaveHandle
            proc.standardError = errPipe
            try proc.run()
            XCTAssertTrue(Self.waitForFile(readyMarker, timeoutSeconds: 4.0), "Hold proxy must complete subscribe before sending input")
            // Wait deterministically until `cterm attach` has switched the PTY into raw mode
            // (non-canonical) so `Ctrl-]` (0x1D) is delivered immediately rather than line-buffered.
            XCTAssertTrue(Self.waitForCondition(timeoutSeconds: 4.0) {
                var t = termios()
                guard tcgetattr(slaveFD, &t) == 0 else { return false }
                return (t.c_lflag & UInt(ICANON)) == 0
            }, "attach must enter raw mode on PTY before receiving Ctrl-]")
            try? slaveHandle.close()

            let sendStart = Date()
            try masterHandle.write(contentsOf: Data(input.utf8))
            if let whileHeld {
                XCTAssertTrue(Self.waitForFile(heldMarker, timeoutSeconds: 4.0), "Hold proxy must buffer input before running whileHeld hook")
                try whileHeld()
            }
            proc.waitUntilExit()
            let elapsed = Date().timeIntervalSince(sendStart)
            try? masterHandle.close()
            let stderrText = String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            return (proc.terminationStatus, stderrText, elapsed)
        }

        // 2d-i: Proxy holds input for 0.35s before forwarding -> attach must wait for mux ack,
        //       exit 0, and deliver PROXY_HELD intact to the remote pane.
        let heldOk = try runPtyAttachDetach(paneID: detachPane, holdSeconds: "0.35", input: "PROXY_HELD\r\u{1D}")
        XCTAssertEqual(heldOk.status, 0, "stderr: \(heldOk.stderr)")
        XCTAssertGreaterThanOrEqual(heldOk.elapsed, 0.25, "Ctrl-] detach must wait for mux acknowledgment across held proxy")
        XCTAssertTrue(Self.waitForCondition(timeoutSeconds: 4.0) {
            guard let r = try? Self.runCLI(cliBin: cliBin, arguments: ["--socket", muxSock, "read", detachPane], environment: env),
                  r.status == 0 else { return false }
            return r.stdout.contains("DETACH_GOT:PROXY_HELD")
        }, "Input held in paired proxy before Ctrl-] must not be dropped")

        // 2d-ii: Proxy holds input indefinitely -> attach must NOT report clean detach (0).
        let heldFail = try runPtyAttachDetach(paneID: detachPane, holdSeconds: "-1", input: "DROPPED\r\u{1D}")
        XCTAssertEqual(heldFail.status, 1, "Unacknowledged Ctrl-] detach over stalled proxy must fail non-zero")
        XCTAssertTrue(heldFail.stderr.contains("detached before queued input could be delivered"), "stderr: \(heldFail.stderr)")
        XCTAssertLessThan(heldFail.elapsed, 4.0)

        // 2d-iii: Pane closes while proxy holds `text + Ctrl-]` -> mux drops input and rejects sync,
        //         so attach must treat delivery as unconfirmed and exit non-zero (1).
        let closePaneRes = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "new", "--json", "--", "/bin/sleep", "30"],
            environment: env
        )
        XCTAssertEqual(closePaneRes.status, 0, closePaneRes.stderr)
        let closePane = try XCTUnwrap((try JSONSerialization.jsonObject(with: Data(closePaneRes.stdout.utf8)) as? [String: Any])?["paneID"] as? String)
        let heldClosed = try runPtyAttachDetach(
            paneID: closePane,
            holdSeconds: "0.5",
            input: "LOST_ON_CLOSE\r\u{1D}"
        ) {
            let closeRes = try Self.runCLI(
                cliBin: cliBin,
                arguments: ["--socket", muxSock, "close", closePane],
                environment: env
            )
            XCTAssertEqual(closeRes.status, 0, closeRes.stderr)
        }
        XCTAssertEqual(heldClosed.status, 1, "Ctrl-] detach after pane closed before held input arrived must exit non-zero; stderr: \(heldClosed.stderr)")
    }

    /// `attach --close-on-eof` must handle both acknowledged close and daemon-rejected close
    /// (e.g., legacy GUI viewer lacking workspaceSync) without hanging.
    func testCliAttachCloseOnEofAcknowledgedAndRejected() throws {
        let d = try launchIsolatedCliDaemon(tag: "eof")
        defer { d.stop() }
        let cliBin = d.cliBin
        let muxSock = d.muxSock

        let env = Self.cliBaseEnvironment()

        // 0. Ephemeral `cterm run` pane must report `keepOpen == false` in `cterm ls --json`.
        let ephProc = Process()
        ephProc.executableURL = cliBin
        ephProc.arguments = ["--socket", muxSock, "run", "--", "/bin/sleep", "10"]
        ephProc.environment = env
        ephProc.standardOutput = FileHandle.nullDevice
        ephProc.standardError = FileHandle.nullDevice
        try ephProc.run()
        defer {
            if ephProc.isRunning { ephProc.terminate() }
        }
        var sawEphemeralKeepOpenFalse = false
        let ephDeadline = Date().addingTimeInterval(4.0)
        while Date() < ephDeadline {
            let ls = try Self.runCLI(cliBin: cliBin, arguments: ["--socket", muxSock, "ls", "--json"], environment: env)
            if let arr = (try? JSONSerialization.jsonObject(with: Data(ls.stdout.utf8))) as? [[String: Any]],
               let first = arr.first {
                XCTAssertEqual(first["keepOpen"] as? Bool, false, "Ephemeral run pane must not expose keepOpen: true")
                sawEphemeralKeepOpenFalse = true
                break
            }
            usleep(50_000)
        }
        XCTAssertTrue(sawEphemeralKeepOpenFalse, "Expected to observe running ephemeral pane in cterm ls")
        ephProc.terminate()
        ephProc.waitUntilExit()
        XCTAssertTrue(Self.waitForCondition(timeoutSeconds: 4.0) {
            guard let ls = try? Self.runCLI(cliBin: cliBin, arguments: ["--socket", muxSock, "ls", "--json"], environment: env),
                  let arr = (try? JSONSerialization.jsonObject(with: Data(ls.stdout.utf8))) as? [[String: Any]] else {
                return false
            }
            return arr.isEmpty
        })

        // 1. Acknowledged close on EOF (headless) + SIGINT exit code 130 (128+SIGINT).
        let created1 = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "new", "--json", "--", "/bin/sleep", "30"],
            environment: env
        )
        XCTAssertEqual(created1.status, 0, created1.stderr)
        let pane1 = try XCTUnwrap((try JSONSerialization.jsonObject(with: Data(created1.stdout.utf8)) as? [String: Any])?["paneID"] as? String)

        let sigPipe = Pipe()
        let sigAttach = Process()
        sigAttach.executableURL = cliBin
        sigAttach.arguments = ["--socket", muxSock, "attach", pane1]
        sigAttach.environment = env
        sigAttach.standardInput = sigPipe
        sigAttach.standardOutput = FileHandle.nullDevice
        sigAttach.standardError = FileHandle.nullDevice
        try sigAttach.run()
        usleep(200_000)
        kill(sigAttach.processIdentifier, SIGINT)
        sigAttach.waitUntilExit()
        try? sigPipe.fileHandleForWriting.close()
        XCTAssertEqual(sigAttach.terminationStatus, 128 + SIGINT, "Interrupted attach must return 128+SIGINT")

        let attachOk = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "attach", pane1, "--close-on-eof"],
            environment: env,
            stdinData: Data()
        )
        XCTAssertEqual(attachOk.status, 0, "stderr: \(attachOk.stderr)")
        let lsAfterOk = try Self.runCLI(cliBin: cliBin, arguments: ["--socket", muxSock, "ls", "--json"], environment: env)
        let arrAfterOk = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(lsAfterOk.stdout.utf8)) as? [[String: Any]])
        XCTAssertTrue(arrAfterOk.isEmpty, "Acknowledged --close-on-eof must close the pane")

        // 2. Rejected close on EOF (legacy GUI viewer without workspaceSync capability attached).
        let created2 = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "new", "--json", "--", "/bin/sleep", "30"],
            environment: env
        )
        XCTAssertEqual(created2.status, 0, created2.stderr)
        let pane2 = try XCTUnwrap((try JSONSerialization.jsonObject(with: Data(created2.stdout.utf8)) as? [String: Any])?["paneID"] as? String)

        let legacyFD = try Self.connectUnixSocket(path: muxSock)
        defer { close(legacyFD) }
        func sendRaw(_ msg: MuxMessage) throws {
            let data = try MuxFrameEncoder.control(msg)
            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var offset = 0
                while offset < raw.count {
                    let n = Darwin.send(legacyFD, base.advanced(by: offset), raw.count - offset, 0)
                    XCTAssertGreaterThan(n, 0)
                    offset += n
                }
            }
        }
        try sendRaw(.clientHello(major: MuxProtocolVersion.major, capabilities: nil))
        usleep(100_000)
        try sendRaw(.attach(kind: .newOrReplace, token: UUID()))
        usleep(150_000)

        let rejectStart = Date()
        let attachRejected = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--socket", muxSock, "attach", pane2, "--close-on-eof"],
            environment: env,
            stdinData: Data()
        )
        let rejectElapsed = Date().timeIntervalSince(rejectStart)
        XCTAssertLessThan(rejectElapsed, 5.0, "Rejected --close-on-eof must not hang")
        XCTAssertNotEqual(attachRejected.status, 0, "Rejected --close-on-eof must exit non-zero")
        XCTAssertTrue(
            attachRejected.stderr.lowercased().contains("workspace sync"),
            "Expected viewerUnsupported error on stderr, got: \(attachRejected.stderr)"
        )
    }

    /// Real no-SSH integration test using the actual `cterm-net` binary (iroh/QUIC) when present.
    func testCliRealCtermNetNoSshIntegration() throws {
        let productsDir = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        let appBin = productsDir.appendingPathComponent("cTerm.app/Contents/MacOS/cTerm")
        let muxBin = productsDir.appendingPathComponent("cTerm.app/Contents/MacOS/cterm-mux")
        let cliBin = productsDir.appendingPathComponent("cTerm.app/Contents/Helpers/cterm")
        let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let netCandidates = [
            productsDir.appendingPathComponent("cTerm.app/Contents/MacOS/cterm-net").path,
            repoRoot.appendingPathComponent(".build/net/cterm-net-macos").path,
            "/Applications/cTerm.app/Contents/MacOS/cterm-net",
        ]
        guard let netPath = netCandidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw XCTSkip("cterm-net binary not built/installed on this machine")
        }
        let relayBinCandidates = [
            repoRoot.appendingPathComponent("ctermNet/target/debug/cterm-net").path,
            repoRoot.appendingPathComponent("ctermNet/target/release/cterm-net").path,
        ]
        guard let relayBinPath = relayBinCandidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw XCTSkip("relay-enabled cterm-net binary not built in ctermNet/target")
        }
        try XCTSkipUnless(
            FileManager.default.isExecutableFile(atPath: appBin.path)
                && FileManager.default.isExecutableFile(atPath: muxBin.path),
            "Built cterm.app / cterm-mux not found next to test bundle"
        )
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: cliBin.path))

        let runID = "\(getpid())-\(Int.random(in: 1000...9999))"
        let remoteSock = "/tmp/cterm-real-net-mux-\(runID).sock"
        let relayDir = "/tmp/cterm-real-net-relay-\(runID)"
        let serverState = "/tmp/cterm-real-net-srv-\(runID)"
        let clientState = "/tmp/cterm-real-net-cli-\(runID)"
        let genesisPath = "/tmp/cterm-real-net-genesis-\(runID).log"
        for dir in [relayDir, serverState, clientState] {
            try FileManager.default.createDirectory(
                atPath: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }

        // Start a real local swarm relay on an ephemeral port pair (p, p+1).
        let relayPort = Int.random(in: 42000...55000)
        let caRes = try Self.runCLI(
            cliBin: URL(fileURLWithPath: relayBinPath),
            arguments: ["relay", "ca", "--ip", "127.0.0.1", "--dir", relayDir],
            environment: Self.cliBaseEnvironment()
        )
        XCTAssertEqual(caRes.status, 0, caRes.stderr)
        let relayCA = caRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let relayURL = "https://127.0.0.1:\(relayPort)"

        for st in [clientState, serverState] {
            let r = try Self.runCLI(
                cliBin: URL(fileURLWithPath: netPath),
                arguments: ["--state-dir", st, "use-relay", relayURL, relayCA],
                environment: Self.cliBaseEnvironment()
            )
            XCTAssertEqual(r.status, 0, r.stderr)
        }

        // Initialize genesis on client (founder Admin), install on relay and client.
        let initRes = try Self.runCLI(
            cliBin: URL(fileURLWithPath: netPath),
            arguments: ["--state-dir", clientState, "swarm", "init", "--label", "testclient", "--out", genesisPath],
            environment: Self.cliBaseEnvironment()
        )
        XCTAssertEqual(initRes.status, 0, initRes.stderr)

        let relayInit = try Self.runCLI(
            cliBin: URL(fileURLWithPath: relayBinPath),
            arguments: ["relay", "init-swarm", "--dir", relayDir, "--in", genesisPath],
            environment: Self.cliBaseEnvironment()
        )
        XCTAssertEqual(relayInit.status, 0, relayInit.stderr)

        let clientInstall = try Self.runCLI(
            cliBin: URL(fileURLWithPath: netPath),
            arguments: ["--state-dir", clientState, "swarm", "install-log", "--in", genesisPath],
            environment: Self.cliBaseEnvironment()
        )
        XCTAssertEqual(clientInstall.status, 0, clientInstall.stderr)

        let relayProc = Process()
        relayProc.executableURL = URL(fileURLWithPath: relayBinPath)
        relayProc.arguments = ["relay", "serve", "--ip", "127.0.0.1", "--port", "\(relayPort)", "--dir", relayDir]
        relayProc.standardOutput = FileHandle.nullDevice
        let relayErrPipe = Pipe()
        relayProc.standardError = relayErrPipe

        let remoteMux = Process()
        remoteMux.executableURL = muxBin
        remoteMux.arguments = ["serve", "--socket", remoteSock]
        remoteMux.standardOutput = FileHandle.nullDevice
        remoteMux.standardError = FileHandle.nullDevice

        let netServe = Process()
        netServe.executableURL = URL(fileURLWithPath: netPath)
        netServe.arguments = ["--state-dir", serverState, "serve", "--mux", muxBin.path]
        var serveEnv = Self.cliBaseEnvironment()
        serveEnv["CTERM_MUX_SOCKET"] = remoteSock
        netServe.environment = serveEnv
        netServe.standardOutput = FileHandle.nullDevice
        let serveErrPipe = Pipe()
        netServe.standardError = serveErrPipe

        defer {
            if netServe.isRunning { netServe.terminate() }
            Self.stopIsolatedMux(socketPath: remoteSock, process: remoteMux)
            if relayProc.isRunning { relayProc.terminate() }
            unlink(genesisPath)
            try? FileManager.default.removeItem(atPath: relayDir)
            try? FileManager.default.removeItem(atPath: serverState)
            try? FileManager.default.removeItem(atPath: clientState)
        }

        try relayProc.run()
        let relayReady = LockedBox(false)
        DispatchQueue.global().async {
            while true {
                let data = relayErrPipe.fileHandleForReading.availableData
                if data.isEmpty { break }
                if String(decoding: data, as: UTF8.self).contains("control ") {
                    relayReady.set(true)
                    break
                }
            }
        }
        XCTAssertTrue(Self.waitForCondition(timeoutSeconds: 8.0) { relayReady.get() }, "relay did not become ready")

        // Admit server as `realbox` via swarm add-linux and install committed swarm.log on server.
        let serverIDRes = try Self.runCLI(
            cliBin: URL(fileURLWithPath: netPath),
            arguments: ["--state-dir", serverState, "id"],
            environment: Self.cliBaseEnvironment()
        )
        XCTAssertEqual(serverIDRes.status, 0, serverIDRes.stderr)
        let serverID = serverIDRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)

        let addRes = try Self.runCLI(
            cliBin: URL(fileURLWithPath: netPath),
            arguments: ["--state-dir", clientState, "swarm", "add-linux", "--id", serverID, "--label", "realbox"],
            environment: Self.cliBaseEnvironment()
        )
        XCTAssertEqual(addRes.status, 0, addRes.stderr)

        let committedLog = (clientState as NSString).appendingPathComponent("swarm.log")
        let srvInstall = try Self.runCLI(
            cliBin: URL(fileURLWithPath: netPath),
            arguments: ["--state-dir", serverState, "swarm", "install-log", "--in", committedLog, "--expect-self", serverID],
            environment: Self.cliBaseEnvironment()
        )
        XCTAssertEqual(srvInstall.status, 0, srvInstall.stderr)

        try remoteMux.run()
        guard Self.waitForFile(remoteSock, timeoutSeconds: 5.0) else {
            return XCTFail("remote cterm-mux failed to bind \(remoteSock)")
        }
        try netServe.run()
        let serveReady = LockedBox(false)
        DispatchQueue.global().async {
            while true {
                let data = serveErrPipe.fileHandleForReading.availableData
                if data.isEmpty { break }
                if String(decoding: data, as: UTF8.self).contains("serving ") {
                    serveReady.set(true)
                    break
                }
            }
        }
        XCTAssertTrue(Self.waitForCondition(timeoutSeconds: 8.0) { serveReady.get() }, "cterm-net serve did not become ready")

        let cliEnv = Self.cliBaseEnvironment(netStateDir: clientState, netPath: netPath)
        let runRes = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--host", "realbox", "run", "--", "/bin/echo", "VIA_REAL_CTERM_NET"],
            environment: cliEnv
        )
        XCTAssertEqual(runRes.status, 0, "stderr: \(runRes.stderr)")
        XCTAssertEqual(runRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "VIA_REAL_CTERM_NET")
    }

    func testRemoteAccessOfflineLeaveRequiresExplicitForget() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let net = root.appendingPathComponent("ctermNet/target/debug/cterm-net")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: net.path), "Build debug cterm-net first")
        let daemon = try launchIsolatedCliDaemon(tag: "leave")
        defer { daemon.stop() }
        let dir = URL(fileURLWithPath: "/tmp/cterm-mesh-leave-\(daemon.runID)")
        let state = dir.appendingPathComponent("node").path
        let sock = dir.appendingPathComponent("control.sock").path
        let log = dir.appendingPathComponent("genesis").path
        let env = Self.cliBaseEnvironment(netStateDir: state, netPath: net.path)
        let app = Process()
        defer {
            if app.isRunning { app.terminate(); app.waitUntilExit() }
            try? FileManager.default.removeItem(at: dir)
        }
        func helper(_ args: [String]) throws -> String {
            let result = try Self.runCLI(cliBin: net, arguments: ["--state-dir", state] + args, environment: env)
            XCTAssertEqual(result.status, 0, result.stderr)
            return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let ca = try helper(["relay", "ca", "--ip", "127.0.0.1", "--dir", dir.appendingPathComponent("relay").path])
        _ = try helper(["use-relay", "https://127.0.0.1:40000", ca])
        _ = try helper(["swarm", "init", "--label", "test Mac", "--out", log])
        _ = try helper(["swarm", "install-log", "--in", log])
        let oldID = try helper(["id"])
        app.executableURL = daemon.appBin
        app.arguments = ["--mux-socket", daemon.muxSock, "--control-socket", sock, "--no-activate"]
        app.environment = env
        try app.run()
        XCTAssertTrue(Self.waitForFile(sock, timeoutSeconds: 8))
        func remote(_ op: String) throws -> [String: Any] {
            try Self.sendControl(socketPath: sock, command: ["cmd": "remote_access", "op": op])
        }
        let refused = try remote("leave_mesh")
        XCTAssertEqual(refused["ok"] as? Bool, false)
        XCTAssertEqual(try remote("status")["swarm_enabled"] as? Bool, true)
        XCTAssertEqual(try helper(["id"]), oldID)
        if let shots = env["CTERM_E2E_SHOTS_DIR"] {
            try FileManager.default.createDirectory(atPath: shots, withIntermediateDirectories: true)
            let capture = try Self.sendControl(socketPath: sock, command: [
                "cmd": "screenshot", "target": "remote_access", "path": "\(shots)/mesh-leave.png",
            ])
            XCTAssertEqual(capture["ok"] as? Bool, true, "\(capture)")
        }
        let forgot = try remote("forget_mesh")
        XCTAssertEqual(forgot["ok"] as? Bool, true, "\(forgot)")
        XCTAssertEqual(try remote("status")["swarm_enabled"] as? Bool, false)
        XCTAssertNotEqual(try helper(["id"]), oldID)
    }

    func testConfigureMeshMembersLayout() throws {
        let daemon = try launchIsolatedCliDaemon(tag: "mesh-layout")
        defer { daemon.stop() }
        let dir = URL(fileURLWithPath: "/tmp/cterm-mesh-layout-\(daemon.runID)")
        let state = dir.appendingPathComponent("node").path
        let sock = dir.appendingPathComponent("control.sock").path
        let fakeNet = dir.appendingPathComponent("fake-net.sh").path
        try FileManager.default.createDirectory(
            atPath: state,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: dir) }

        let selfID = "988713ce95c166dd" + String(repeating: "0", count: 48)
        let devboxID = "19141a984e933ec0" + String(repeating: "1", count: 48)
        let phoneID = "56bf0bd99a2aac96" + String(repeating: "2", count: 48)
        let mac2ID = "6ce22b75a88d92d0" + String(repeating: "3", count: 48)
        try "stub\n".write(
            toFile: (state as NSString).appendingPathComponent("swarm.log"),
            atomically: true,
            encoding: .utf8
        )
        let statusObj: [String: Any] = [
            "enabled": true,
            "stale": false,
            "swarm_id": selfID,
            "epoch": 10,
            "self_id": selfID,
            "self_role": "admin",
            "self_serves": true,
            "members": [
                ["id": devboxID, "label": "devbox", "role": "member", "serves": true, "addrs": [] as [String]],
                ["id": phoneID, "label": "iPhone", "role": "admin", "serves": false, "addrs": [] as [String]],
                ["id": mac2ID, "label": "cMBP M2", "role": "admin", "serves": true, "addrs": [] as [String]],
                ["id": selfID, "label": "cMBP Work", "role": "admin", "serves": true, "addrs": [] as [String]],
            ],
            "servers": [],
        ]
        try JSONSerialization.data(withJSONObject: statusObj).write(
            to: URL(fileURLWithPath: (state as NSString).appendingPathComponent("status.json")),
            options: .atomic
        )
        let script = """
        #!/bin/sh
        STATE=""
        while [ $# -gt 0 ]; do
          case "$1" in
            --state-dir) STATE="$2"; shift 2 ;;
            *) break ;;
          esac
        done
        if [ "$1" = "id" ]; then
          echo "\(selfID)"
          exit 0
        fi
        if [ "$1" = "swarm" ] && [ "$2" = "status" ]; then
          cat "$STATE/status.json"
          exit 0
        fi
        if [ "$1" = "swarm" ] && [ "$2" = "watch" ]; then
          cat "$STATE/status.json"
          printf '\\n'
          sleep 60
          exit 0
        fi
        exit 0
        """
        try script.write(toFile: fakeNet, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeNet)

        let env = Self.cliBaseEnvironment(netStateDir: state, netPath: fakeNet)
        let app = Process()
        defer { if app.isRunning { app.terminate(); app.waitUntilExit() } }
        app.executableURL = daemon.appBin
        app.arguments = ["--mux-socket", daemon.muxSock, "--control-socket", sock, "--no-activate"]
        app.environment = env
        try app.run()
        XCTAssertTrue(Self.waitForFile(sock, timeoutSeconds: 8))

        let status = try Self.sendControl(socketPath: sock, command: ["cmd": "remote_access", "op": "status"])
        XCTAssertEqual(status["ok"] as? Bool, true, "\(status)")
        XCTAssertEqual(status["swarm_enabled"] as? Bool, true, "\(status)")

        let audit = try Self.sendControl(socketPath: sock, command: ["cmd": "audit", "target": "remote_access"])
        XCTAssertEqual(audit["ok"] as? Bool, true, "\(audit)")
        XCTAssertEqual(audit["clean"] as? Bool, true, "\(audit)")

        if let shots = env["CTERM_E2E_SHOTS_DIR"] {
            try FileManager.default.createDirectory(atPath: shots, withIntermediateDirectories: true)
            let capture = try Self.sendControl(socketPath: sock, command: [
                "cmd": "screenshot", "target": "remote_access", "path": "\(shots)/mesh-members.png",
            ])
            XCTAssertEqual(capture["ok"] as? Bool, true, "\(capture)")
        }
    }

    func testConfigureMeshUpdateButtonsOnlyWhenOutdated() throws {
        let daemon = try launchIsolatedCliDaemon(tag: "mesh-updates")
        defer { daemon.stop() }
        let dir = URL(fileURLWithPath: "/tmp/cterm-mesh-updates-\(daemon.runID)")
        let state = dir.appendingPathComponent("node").path
        let sock = dir.appendingPathComponent("control.sock").path
        let fakeNet = dir.appendingPathComponent("fake-net.sh").path
        try FileManager.default.createDirectory(
            atPath: state,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: dir) }

        let selfID = "988713ce95c166dd" + String(repeating: "0", count: 48)
        let currentBoxID = "19141a984e933ec0" + String(repeating: "1", count: 48)
        let outdatedBoxID = "29141a984e933ec0" + String(repeating: "2", count: 48)
        let legacyBoxID = "39141a984e933ec0" + String(repeating: "3", count: 48)
        let offlineBoxID = "49141a984e933ec0" + String(repeating: "4", count: 48)
        try "stub\n".write(
            toFile: (state as NSString).appendingPathComponent("swarm.log"),
            atomically: true,
            encoding: .utf8
        )
        let currentVer = "cterm-net 0.1.0 abc1234"
        let oldVer = "cterm-net 0.1.0 old0000"

        func writeStatus(relayVersion: String) throws {
            let statusObj: [String: Any] = [
                "enabled": true,
                "stale": false,
                "swarm_id": selfID,
                "epoch": 10,
                "self_id": selfID,
                "self_role": "admin",
                "self_serves": true,
                "relay_version": relayVersion,
                "members": [
                    ["id": currentBoxID, "label": "box-current", "role": "member", "serves": true, "addrs": [] as [String]],
                    ["id": outdatedBoxID, "label": "box-outdated", "role": "member", "serves": true, "addrs": [] as [String]],
                    ["id": legacyBoxID, "label": "box-legacy", "role": "member", "serves": true, "addrs": [] as [String]],
                    ["id": offlineBoxID, "label": "box-offline", "role": "member", "serves": true, "addrs": [] as [String]],
                    ["id": selfID, "label": "cMBP Work", "role": "admin", "serves": true, "addrs": [] as [String]],
                ],
                "servers": [],
            ]
            try JSONSerialization.data(withJSONObject: statusObj).write(
                to: URL(fileURLWithPath: (state as NSString).appendingPathComponent("status.json")),
                options: .atomic
            )
        }
        try writeStatus(relayVersion: currentVer)

        let script = """
        #!/bin/sh
        STATE=""
        while [ $# -gt 0 ]; do
          case "$1" in
            --state-dir) STATE="$2"; shift 2 ;;
            *) break ;;
          esac
        done
        if [ "$1" = "version" ]; then
          echo "\(currentVer)"
          exit 0
        fi
        if [ "$1" = "id" ]; then
          echo "\(selfID)"
          exit 0
        fi
        if [ "$1" = "swarm" ] && [ "$2" = "status" ]; then
          cat "$STATE/status.json"
          exit 0
        fi
        if [ "$1" = "swarm" ] && [ "$2" = "watch" ]; then
          cat "$STATE/status.json"
          printf '\\n'
          sleep 60
          exit 0
        fi
        if [ "$1" = "peer-info" ]; then
          case "$2" in
            \(currentBoxID))
              printf '{"os":"linux","arch":"x86_64","net_version":"\(currentVer)","mux_version":null,"can_upgrade":true}\\n'
              exit 0
              ;;
            \(outdatedBoxID))
              printf '{"os":"linux","arch":"x86_64","net_version":"\(oldVer)","mux_version":null,"can_upgrade":true}\\n'
              exit 0
              ;;
            \(legacyBoxID))
              echo "cterm-net: peer doesn't support any known protocol (ALPN)" >&2
              exit 1
              ;;
            \(offlineBoxID))
              echo "cterm-net: timed out dialing peer" >&2
              exit 3
              ;;
          esac
        fi
        exit 0
        """
        try script.write(toFile: fakeNet, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeNet)

        let env = Self.cliBaseEnvironment(netStateDir: state, netPath: fakeNet)
        let app = Process()
        defer { if app.isRunning { app.terminate(); app.waitUntilExit() } }
        app.executableURL = daemon.appBin
        app.arguments = ["--mux-socket", daemon.muxSock, "--control-socket", sock, "--no-activate"]
        app.environment = env
        try app.run()
        XCTAssertTrue(Self.waitForFile(sock, timeoutSeconds: 8))

        func visibleUpdateButtons() throws -> [(id: String?, title: String)] {
            let res = try Self.sendControl(socketPath: sock, command: [
                "cmd": "view_tree", "target": "remote_access", "max_depth": 12,
            ])
            XCTAssertEqual(res["ok"] as? Bool, true, "\(res)")
            var found: [(String?, String)] = []
            func walk(_ node: [String: Any]) {
                if node["hidden"] as? Bool == true { return }
                let cls = node["class"] as? String ?? ""
                let text = node["text"] as? String ?? ""
                if cls.contains("NSButton"), text == "Update" || text == "Net Daemon" {
                    found.append((node["id"] as? String, text))
                }
                for child in (node["children"] as? [[String: Any]] ?? []) {
                    walk(child)
                }
            }
            if let tree = res["tree"] as? [String: Any] { walk(tree) }
            return found
        }

        // 1. Relay up to date: only box-outdated and box-legacy show Update; relay, box-current, box-offline do not.
        let probe1 = try Self.sendControl(socketPath: sock, command: [
            "cmd": "remote_access", "op": "status", "probe_updates": true,
        ])
        XCTAssertEqual(probe1["ok"] as? Bool, true, "\(probe1)")
        let buttons1 = try visibleUpdateButtons()
        let ids1 = Set(buttons1.compactMap(\.id))
        XCTAssertEqual(buttons1.count, 2, "Expected only outdated + legacy member Update buttons, got: \(buttons1)")
        XCTAssertTrue(ids1.contains(outdatedBoxID))
        XCTAssertTrue(ids1.contains(legacyBoxID))
        XCTAssertFalse(ids1.contains(currentBoxID))
        XCTAssertFalse(ids1.contains(offlineBoxID))

        // 2. Relay outdated (old version): relay Update button now appears alongside outdated + legacy members.
        try writeStatus(relayVersion: oldVer)
        let probe2 = try Self.sendControl(socketPath: sock, command: [
            "cmd": "remote_access", "op": "status", "probe_updates": true,
        ])
        XCTAssertEqual(probe2["ok"] as? Bool, true, "\(probe2)")
        let buttons2 = try visibleUpdateButtons()
        XCTAssertEqual(buttons2.count, 3, "Expected relay + outdated + legacy Update buttons, got: \(buttons2)")

        // 3. Relay running legacy build (empty relay_version): relay Update button still appears.
        try writeStatus(relayVersion: "")
        let probe3 = try Self.sendControl(socketPath: sock, command: [
            "cmd": "remote_access", "op": "status", "probe_updates": true,
        ])
        XCTAssertEqual(probe3["ok"] as? Bool, true, "\(probe3)")
        let buttons3 = try visibleUpdateButtons()
        XCTAssertEqual(buttons3.count, 3, "Expected legacy relay + outdated + legacy member Update buttons, got: \(buttons3)")
    }

    func testConfigureMeshMuxBehindIndicator() throws {
        let daemon = try launchIsolatedCliDaemon(tag: "mesh-mux-behind")
        defer { daemon.stop() }
        let dir = URL(fileURLWithPath: "/tmp/cterm-mesh-mux-behind-\(daemon.runID)")
        let state = dir.appendingPathComponent("node").path
        let sock = dir.appendingPathComponent("control.sock").path
        let fakeNet = dir.appendingPathComponent("fake-net.sh").path
        try FileManager.default.createDirectory(
            atPath: state,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: dir) }

        let selfID = "988713ce95c166dd" + String(repeating: "0", count: 48)
        let currentBoxID = "19141a984e933ec0" + String(repeating: "1", count: 48)
        let muxBehindBoxID = "29141a984e933ec0" + String(repeating: "2", count: 48)
        let bothBehindBoxID = "39141a984e933ec0" + String(repeating: "3", count: 48)
        let macBehindID = "49141a984e933ec0" + String(repeating: "4", count: 48)
        let offlineBoxID = "59141a984e933ec0" + String(repeating: "5", count: 48)
        try "stub\n".write(
            toFile: (state as NSString).appendingPathComponent("swarm.log"),
            atomically: true,
            encoding: .utf8
        )
        let currentNetVer = "cterm-net 1.10"
        let oldNetVer = "cterm-net 1.1"
        let currentMuxVer = MuxProtocolVersion.daemonBuildTag
        let oldMuxVer = "cterm-mux 1.0"

        let statusObj: [String: Any] = [
            "enabled": true,
            "stale": false,
            "swarm_id": selfID,
            "epoch": 12,
            "self_id": selfID,
            "self_role": "admin",
            "self_serves": true,
            "relay_version": currentNetVer,
            "members": [
                ["id": currentBoxID, "label": "box-current", "role": "member", "serves": true, "addrs": [] as [String]],
                ["id": muxBehindBoxID, "label": "box-mux-behind", "role": "member", "serves": true, "addrs": [] as [String]],
                ["id": bothBehindBoxID, "label": "box-both-behind", "role": "member", "serves": true, "addrs": [] as [String]],
                ["id": macBehindID, "label": "Studio Mac", "role": "admin", "serves": true, "addrs": [] as [String]],
                ["id": offlineBoxID, "label": "box-offline", "role": "member", "serves": true, "addrs": [] as [String]],
                ["id": selfID, "label": "cMBP Work", "role": "admin", "serves": true, "addrs": [] as [String]],
            ],
            "servers": [],
        ]
        try JSONSerialization.data(withJSONObject: statusObj).write(
            to: URL(fileURLWithPath: (state as NSString).appendingPathComponent("status.json")),
            options: .atomic
        )

        let script = """
        #!/bin/sh
        STATE=""
        while [ $# -gt 0 ]; do
          case "$1" in
            --state-dir) STATE="$2"; shift 2 ;;
            *) break ;;
          esac
        done
        if [ "$1" = "version" ]; then
          echo "\(currentNetVer)"
          exit 0
        fi
        if [ "$1" = "id" ]; then
          echo "\(selfID)"
          exit 0
        fi
        if [ "$1" = "swarm" ] && [ "$2" = "status" ]; then
          cat "$STATE/status.json"
          exit 0
        fi
        if [ "$1" = "swarm" ] && [ "$2" = "watch" ]; then
          cat "$STATE/status.json"
          printf '\\n'
          sleep 60
          exit 0
        fi
        if [ "$1" = "peer-info" ]; then
          case "$2" in
            \(currentBoxID))
              printf '{"os":"linux","arch":"x86_64","net_version":"\(currentNetVer)","mux_version":"\(currentMuxVer)","can_upgrade":true}\\n'
              exit 0
              ;;
            \(muxBehindBoxID))
              printf '{"os":"linux","arch":"x86_64","net_version":"\(currentNetVer)","mux_version":"\(oldMuxVer)","can_upgrade":true}\\n'
              exit 0
              ;;
            \(bothBehindBoxID))
              printf '{"os":"linux","arch":"x86_64","net_version":"\(oldNetVer)","mux_version":"\(oldMuxVer)","can_upgrade":true}\\n'
              exit 0
              ;;
            \(macBehindID))
              printf '{"os":"macos","arch":"arm64","net_version":"\(oldNetVer)","mux_version":"\(oldMuxVer)","can_upgrade":false}\\n'
              exit 0
              ;;
            \(offlineBoxID))
              echo "cterm-net: timed out dialing peer" >&2
              exit 3
              ;;
          esac
        fi
        exit 0
        """
        try script.write(toFile: fakeNet, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeNet)

        let env = Self.cliBaseEnvironment(netStateDir: state, netPath: fakeNet)
        let app = Process()
        defer { if app.isRunning { app.terminate(); app.waitUntilExit() } }
        app.executableURL = daemon.appBin
        app.arguments = ["--mux-socket", daemon.muxSock, "--control-socket", sock, "--no-activate"]
        app.environment = env
        try app.run()
        XCTAssertTrue(Self.waitForFile(sock, timeoutSeconds: 8))

        let probe = try Self.sendControl(socketPath: sock, command: [
            "cmd": "remote_access", "op": "status", "probe_updates": true,
        ])
        XCTAssertEqual(probe["ok"] as? Bool, true, "\(probe)")

        let treeRes = try Self.sendControl(socketPath: sock, command: [
            "cmd": "view_tree", "target": "remote_access", "max_depth": 12,
        ])
        XCTAssertEqual(treeRes["ok"] as? Bool, true, "\(treeRes)")

        var muxBadgeIDs: Set<String> = []
        var updateButtonIDs: Set<String> = []
        func walk(_ node: [String: Any]) {
            if node["hidden"] as? Bool == true { return }
            let id = node["id"] as? String ?? ""
            let cls = node["class"] as? String ?? ""
            let text = node["text"] as? String ?? ""
            if id.hasPrefix("mux-behind:") {
                muxBadgeIDs.insert(String(id.dropFirst("mux-behind:".count)))
            }
            if cls.contains("NSButton"), text == "Net Daemon", !id.isEmpty {
                updateButtonIDs.insert(id)
            }
            for child in (node["children"] as? [[String: Any]] ?? []) {
                walk(child)
            }
        }
        if let tree = treeRes["tree"] as? [String: Any] { walk(tree) }

        XCTAssertEqual(muxBadgeIDs, [muxBehindBoxID, bothBehindBoxID, macBehindID], "Unexpected mux-behind badges: \(muxBadgeIDs)")
        XCTAssertEqual(updateButtonIDs, [bothBehindBoxID], "Only Linux peer with outdated cterm-net should show Update button, got: \(updateButtonIDs)")

        let audit = try Self.sendControl(socketPath: sock, command: ["cmd": "audit", "target": "remote_access"])
        XCTAssertEqual(audit["ok"] as? Bool, true, "\(audit)")
        XCTAssertEqual(audit["clean"] as? Bool, true, "\(audit)")

        if let shots = env["CTERM_E2E_SHOTS_DIR"] {
            try FileManager.default.createDirectory(atPath: shots, withIntermediateDirectories: true)
            let capture = try Self.sendControl(socketPath: sock, command: [
                "cmd": "screenshot", "target": "remote_access", "path": "\(shots)/mesh-mux-behind.png",
            ])
            XCTAssertEqual(capture["ok"] as? Bool, true, "\(capture)")
        }
    }

    /// Verifies that an open Connect to Server panel on a non-hosting Mac updates live in place
    /// when swarm peers are added and removed, while keeping SSH hosts visible.
    func testConnectToServerLiveSwarmRosterUpdate() throws {
        let productsDir = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        let appBin = productsDir.appendingPathComponent("cTerm.app/Contents/MacOS/cTerm")
        let muxBin = productsDir.appendingPathComponent("cTerm.app/Contents/MacOS/cterm-mux")
        try XCTSkipUnless(
            FileManager.default.isExecutableFile(atPath: appBin.path)
                && FileManager.default.isExecutableFile(atPath: muxBin.path),
            "Built cterm.app / cterm-mux not found next to test bundle"
        )

        let runID = "\(getpid())-\(Int.random(in: 1000...9999))"
        let muxSock = "/tmp/cterm-swarm-panel-mux-\(runID).sock"
        let ctrlSock = "/tmp/cterm-swarm-panel-ctrl-\(runID).sock"
        let stateDir = "/tmp/cterm-swarm-panel-state-\(runID)"
        let fakeNet = "/tmp/cterm-swarm-fake-net-\(runID).sh"
        try FileManager.default.createDirectory(
            atPath: stateDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let logPath = (stateDir as NSString).appendingPathComponent("swarm.log")
        let rosterPath = (stateDir as NSString).appendingPathComponent("roster.json")
        try "stub\n".write(toFile: logPath, atomically: true, encoding: .utf8)

        let selfID = String(repeating: "a", count: 64)
        let alphaID = String(repeating: "b", count: 64)
        let betaID = String(repeating: "c", count: 64)
        let gpu2ID = String(repeating: "d", count: 64)
        let gpu10ID = String(repeating: "e", count: 64)

        func writeRoster(epoch: Int, servers: [(String, String)]) throws {
            let serverObjs = servers.map { ["id": $0.0, "name": $0.1, "addrs": [] as [String]] as [String: Any] }
            let obj: [String: Any] = [
                "enabled": true,
                "stale": false,
                "swarm_id": selfID,
                "epoch": epoch,
                "self_id": selfID,
                "self_role": "admin",
                "self_serves": false,
                "members": [],
                "servers": serverObjs,
            ]
            let data = try JSONSerialization.data(withJSONObject: obj)
            try data.write(to: URL(fileURLWithPath: rosterPath), options: .atomic)
        }

        try writeRoster(epoch: 1, servers: [(alphaID, "alpha-box")])
        try MuxHostStore.save(
            MuxHostRegistry(pairedHosts: [], recentSshHosts: ["ssh-devbox"]),
            stateDirectory: stateDir
        )

        let script = """
        #!/bin/sh
        STATE=""
        while [ $# -gt 0 ]; do
          case "$1" in
            --state-dir) STATE="$2"; shift 2 ;;
            *) break ;;
          esac
        done
        if [ "$1" = "id" ]; then
          echo "\(selfID)"
          exit 0
        fi
        if [ "$1" = "swarm" ] && [ "$2" = "status" ]; then
          cat "$STATE/roster.json"
          exit 0
        fi
        if [ "$1" = "swarm" ] && [ "$2" = "watch" ]; then
          LAST=""
          while true; do
            CUR=$(cat "$STATE/roster.json" 2>/dev/null)
            if [ -n "$CUR" ] && [ "$CUR" != "$LAST" ]; then
              printf '%s\\n' "$CUR"
              LAST="$CUR"
            fi
            sleep 0.1
          done
        fi
        exit 0
        """
        try script.write(toFile: fakeNet, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeNet)

        let muxProc = Process()
        muxProc.executableURL = muxBin
        muxProc.arguments = ["serve", "--socket", muxSock]
        muxProc.standardOutput = FileHandle.nullDevice
        muxProc.standardError = FileHandle.nullDevice
        try muxProc.run()

        var cleanEnv = ProcessInfo.processInfo.environment
        cleanEnv.removeValue(forKey: "CTERM_MUX_SOCKET")
        cleanEnv.removeValue(forKey: "CTERM_CONTROL_SOCKET")
        cleanEnv.removeValue(forKey: "TERN_PANE_SOCKET")
        cleanEnv.removeValue(forKey: "TERN_BLOCK_ID")
        cleanEnv["CTERM_NET_STATE_DIR"] = stateDir
        cleanEnv["CTERM_NET_PATH"] = fakeNet

        let appProc = Process()
        appProc.executableURL = appBin
        appProc.arguments = ["--mux-socket", muxSock, "--control-socket", ctrlSock, "--no-activate"]
        appProc.environment = cleanEnv
        appProc.standardOutput = FileHandle.nullDevice
        appProc.standardError = FileHandle.nullDevice

        defer {
            if appProc.isRunning { appProc.terminate(); appProc.waitUntilExit() }
            Self.stopIsolatedMux(socketPath: muxSock, process: muxProc)
            unlink(ctrlSock)
            try? FileManager.default.removeItem(atPath: stateDir)
            try? FileManager.default.removeItem(atPath: fakeNet)
        }

        XCTAssertTrue(Self.waitForFile(muxSock, timeoutSeconds: 5.0))
        try appProc.run()
        XCTAssertTrue(Self.waitForFile(ctrlSock, timeoutSeconds: 10.0))

        let opened = try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "connect_panel", "op": "open"])
        XCTAssertEqual(opened["ok"] as? Bool, true)

        func waitForPeers(_ expected: [String]) -> Bool {
            Self.waitForCondition(timeoutSeconds: 5.0) {
                guard let st = try? Self.sendControl(socketPath: ctrlSock, command: ["cmd": "connect_panel", "op": "state"]),
                      let peers = st["peers"] as? [String],
                      let sshHosts = st["ssh_hosts"] as? [String] else {
                    return false
                }
                return peers == expected && sshHosts.contains("ssh-devbox")
            }
        }

        XCTAssertTrue(waitForPeers(["alpha-box"]), "Connect panel should show initial swarm peer and SSH host")

        // Live add of unsorted peers at epoch 2; panel should sort alphabetically (case-insensitive, natural numeric).
        try writeRoster(epoch: 2, servers: [
            (gpu10ID, "gpu-10"),
            (betaID, "Beta-box"),
            (gpu2ID, "gpu-2"),
            (alphaID, "alpha-box"),
        ])
        XCTAssertTrue(
            waitForPeers(["alpha-box", "Beta-box", "gpu-2", "gpu-10"]),
            "Connect panel should update live and sort peers alphabetically"
        )

        let multiState = try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "connect_panel", "op": "state"])
        XCTAssertEqual(
            multiState["items"] as? [String],
            ["alpha-box", "Beta-box", "gpu-2", "gpu-10", "ssh-devbox"]
        )
        XCTAssertEqual(multiState["selected"] as? String, "alpha-box")
        XCTAssertEqual(multiState["search_focused"] as? Bool, true)

        let filtered = try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "connect_panel", "op": "search", "query": "gpu"])
        XCTAssertEqual(filtered["items"] as? [String], ["gpu-2", "gpu-10"])
        XCTAssertEqual(filtered["selected"] as? String, "gpu-2")

        let movedDown = try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "connect_panel", "op": "search_key", "key": "down"])
        XCTAssertEqual(movedDown["ok"] as? Bool, true)
        XCTAssertEqual(movedDown["selected"] as? String, "gpu-10")

        // Escape clears non-empty query back to full list and selects top row.
        let escaped = try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "connect_panel", "op": "search_key", "key": "escape"])
        XCTAssertEqual(escaped["ok"] as? Bool, true)
        XCTAssertEqual(escaped["search_query"] as? String, "")
        XCTAssertEqual(
            escaped["items"] as? [String],
            ["alpha-box", "Beta-box", "gpu-2", "gpu-10", "ssh-devbox"]
        )
        XCTAssertEqual(escaped["selected"] as? String, "alpha-box")

        let audit = try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "audit", "target": "connect_panel"])
        XCTAssertEqual(audit["ok"] as? Bool, true)
        XCTAssertEqual(audit["clean"] as? Bool, true, "Connect panel layout audit failed: \(audit)")

        // Chrome invariant: Connect to Server list card must remain at least 10 rows tall (300pt).
        let treeRes = try Self.sendControl(socketPath: ctrlSock, command: [
            "cmd": "view_tree",
            "target": "connect_panel",
            "max_depth": 8,
        ])
        XCTAssertEqual(treeRes["ok"] as? Bool, true)
        func findScrollHeight(_ node: [String: Any]) -> Double? {
            if (node["class"] as? String) == "NSScrollView",
               let frame = node["frame"] as? [String: Any],
               let h = frame["h"] as? Double {
                return h
            }
            for child in (node["children"] as? [[String: Any]]) ?? [] {
                if let h = findScrollHeight(child) { return h }
            }
            return nil
        }
        let treeRoot = try XCTUnwrap(treeRes["tree"] as? [String: Any])
        let listHeight = try XCTUnwrap(findScrollHeight(treeRoot), "NSScrollView missing from connect_panel view tree")
        XCTAssertGreaterThanOrEqual(listHeight, 300.0, "Connect panel list should show at least 10 rows (>=300pt), got \(listHeight)")

        let shotDir: URL
        if let envDir = ProcessInfo.processInfo.environment["CTERM_E2E_SHOTS_DIR"], !envDir.isEmpty {
            shotDir = URL(fileURLWithPath: envDir, isDirectory: true)
        } else {
            let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            shotDir = repoRoot.appendingPathComponent(".build/e2e-shots", isDirectory: true)
        }
        try FileManager.default.createDirectory(at: shotDir, withIntermediateDirectories: true)
        let shotPath = shotDir.appendingPathComponent("e2e-connect-panel.png").path
        let shot = try Self.sendControl(socketPath: ctrlSock, command: [
            "cmd": "screenshot",
            "target": "connect_panel",
            "path": shotPath,
        ])
        XCTAssertEqual(shot["ok"] as? Bool, true)

        // Verify NSSearchField sits above the NSScrollView in the panel layout.
        func findFrame(_ node: [String: Any], className: String) -> (y: Double, h: Double)? {
            if (node["class"] as? String) == className,
               let frame = node["frame"] as? [String: Any],
               let y = frame["y"] as? Double,
               let h = frame["h"] as? Double {
                return (y, h)
            }
            for child in (node["children"] as? [[String: Any]]) ?? [] {
                if let found = findFrame(child, className: className) { return found }
            }
            return nil
        }
        let searchFrame = try XCTUnwrap(findFrame(treeRoot, className: "NSSearchField"), "NSSearchField missing from connect_panel view tree")
        let scrollFrame = try XCTUnwrap(findFrame(treeRoot, className: "NSScrollView"), "NSScrollView missing from connect_panel view tree")
        // `view_tree` reports top-down (y=0 at top) coordinates; search field sits above the list card.
        XCTAssertLessThan(searchFrame.y + searchFrame.h, scrollFrame.y + 1, "NSSearchField must sit above the server list")

        // Live removal of beta-box at epoch 3 (kick).
        try writeRoster(epoch: 3, servers: [(alphaID, "alpha-box")])
        XCTAssertTrue(waitForPeers(["alpha-box"]), "Connect panel should update live when a peer is kicked")

        // Search subsequence + Enter activates top match.
        let subseq = try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "connect_panel", "op": "search", "query": "sdev"])
        XCTAssertEqual(subseq["items"] as? [String], ["ssh-devbox"])
        XCTAssertEqual(subseq["selected"] as? String, "ssh-devbox")
        let entered = try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "connect_panel", "op": "search_key", "key": "enter"])
        XCTAssertEqual(entered["ok"] as? Bool, true)
        XCTAssertEqual(entered["last_activated"] as? String, "ssh-devbox")

        let closed = try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "connect_panel", "op": "close"])
        XCTAssertEqual(closed["ok"] as? Bool, true)
    }

    /// Verifies that when `swarm.enabled` is set with corrupt/unavailable `swarm.log`, `cterm hosts`
    /// and bare SSH resolution preserve local and SSH hosts without falling back to `hosts.json`,
    /// while `peer:` fails closed.
    func testCliHostResolverSwarmFailClosedPreservesSsh() throws {
        let productsDir = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        let cliBin = productsDir.appendingPathComponent("cTerm.app/Contents/Helpers/cterm")
        let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let netCandidates = [
            productsDir.appendingPathComponent("cTerm.app/Contents/MacOS/cterm-net").path,
            repoRoot.appendingPathComponent(".build/net/cterm-net-macos").path,
            "/Applications/cTerm.app/Contents/MacOS/cterm-net",
        ]
        guard let netPath = netCandidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw XCTSkip("cterm-net binary not built/installed on this machine")
        }
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: cliBin.path), "Built cterm CLI not found")

        let runID = "\(getpid())-\(Int.random(in: 1000...9999))"
        let stateDir = "/tmp/cterm-cli-swarm-failclosed-\(runID)"
        try FileManager.default.createDirectory(
            atPath: stateDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(atPath: stateDir) }

        let logPath = (stateDir as NSString).appendingPathComponent("swarm.log")
        try "corrupt-swarm-log\n".write(toFile: logPath, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: logPath)

        // Legacy paired host must NOT leak into swarm mode; recent SSH host MUST remain visible.
        let legacyID = String(repeating: "d", count: 64)
        try MuxHostStore.save(
            MuxHostRegistry(
                pairedHosts: [MuxPeerHost(id: legacyID, name: "legacy-only", addrs: [], sshHost: nil)],
                recentSshHosts: ["known-ssh-host"]
            ),
            stateDirectory: stateDir
        )

        let cliEnv = Self.cliBaseEnvironment(netStateDir: stateDir, netPath: netPath)

        let hostsRes = try Self.runCLI(cliBin: cliBin, arguments: ["hosts", "--json"], environment: cliEnv)
        XCTAssertEqual(hostsRes.status, 0, "cterm hosts should still succeed for local/SSH: \(hostsRes.stderr)")
        let hostsArr = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(hostsRes.stdout.utf8)) as? [[String: Any]]
        )
        let names = hostsArr.compactMap { $0["name"] as? String }
        XCTAssertTrue(names.contains("local"))
        XCTAssertTrue(names.contains("known-ssh-host"))
        XCTAssertFalse(names.contains("legacy-only"), "must not fall back to hosts.json when swarm.enabled exists")

        let peerRes = try Self.runCLI(
            cliBin: cliBin,
            arguments: ["--host", "peer:legacy-only", "run", "--", "/bin/echo", "nope"],
            environment: cliEnv
        )
        XCTAssertNotEqual(peerRes.status, 0, "peer: must fail closed when swarm state is corrupt")
        XCTAssertTrue(peerRes.stderr.contains("Swarm roster unavailable"), "stderr: \(peerRes.stderr)")
    }

    func testDisplacedWindowShowsMessageWithoutTabsAndReattaches() throws {
        let productsDir = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        let appBin = productsDir.appendingPathComponent("cTerm.app/Contents/MacOS/cTerm")
        let muxBin = productsDir.appendingPathComponent("cTerm.app/Contents/MacOS/cterm-mux")
        try XCTSkipUnless(
            FileManager.default.isExecutableFile(atPath: appBin.path)
                && FileManager.default.isExecutableFile(atPath: muxBin.path),
            "Built cterm.app / cterm-mux not found next to test bundle at \(productsDir.path)"
        )

        let runID = "\(getpid())-\(Int.random(in: 1000...9999))"
        let muxSock = "/tmp/cterm-e2e-displaced-mux-\(runID).sock"
        let ctrlSock = "/tmp/cterm-e2e-displaced-ctrl-\(runID).sock"
        let netStateDir = "/tmp/cterm-e2e-displaced-net-\(runID)"
        let shotsDir: URL
        if let envDir = ProcessInfo.processInfo.environment["CTERM_E2E_SHOTS_DIR"], !envDir.isEmpty {
            shotsDir = URL(fileURLWithPath: envDir, isDirectory: true)
        } else {
            let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            shotsDir = repoRoot.appendingPathComponent(".build/e2e-shots", isDirectory: true)
        }
        try FileManager.default.createDirectory(at: shotsDir, withIntermediateDirectories: true)

        let muxProc = Process()
        muxProc.executableURL = muxBin
        muxProc.arguments = ["serve", "--socket", muxSock]
        muxProc.standardOutput = FileHandle.nullDevice
        muxProc.standardError = FileHandle.nullDevice
        try muxProc.run()

        var cleanEnv = ProcessInfo.processInfo.environment
        cleanEnv.removeValue(forKey: "CTERM_MUX_SOCKET")
        cleanEnv.removeValue(forKey: "CTERM_CONTROL_SOCKET")
        cleanEnv.removeValue(forKey: "TERN_PANE_SOCKET")
        cleanEnv.removeValue(forKey: "TERN_BLOCK_ID")
        cleanEnv["CTERM_NET_STATE_DIR"] = netStateDir

        let appProc = Process()
        appProc.executableURL = appBin
        appProc.environment = cleanEnv
        appProc.arguments = ["--mux-socket", muxSock, "--control-socket", ctrlSock, "--no-activate"]
        appProc.standardOutput = FileHandle.nullDevice
        appProc.standardError = FileHandle.nullDevice

        var displacerFD: Int32 = -1
        defer {
            if displacerFD >= 0 { close(displacerFD) }
            if FileManager.default.fileExists(atPath: ctrlSock) {
                _ = try? Self.sendControl(socketPath: ctrlSock, command: ["cmd": "action", "name": "quit"])
                usleep(250_000)
            }
            if appProc.isRunning { appProc.terminate(); appProc.waitUntilExit() }
            Self.stopIsolatedMux(socketPath: muxSock, process: muxProc)
            unlink(ctrlSock)
            try? FileManager.default.removeItem(atPath: netStateDir)
        }

        XCTAssertTrue(Self.waitForFile(muxSock, timeoutSeconds: 5.0))
        try appProc.run()
        XCTAssertTrue(Self.waitForFile(ctrlSock, timeoutSeconds: 5.0))

        // Wait for initial attach with 1 window and 1 tab.
        XCTAssertTrue(Self.waitForCondition(timeoutSeconds: 5.0) {
            guard let state = try? Self.sendControl(socketPath: ctrlSock, command: ["cmd": "state"]),
                  state["mux_ready"] as? Bool == true,
                  let windows = state["windows"] as? [[String: Any]],
                  windows.count == 1,
                  let tabs = windows[0]["tabs"] as? [[String: Any]],
                  tabs.count == 1 else { return false }
            return true
        })

        // Connect a second GUI viewer to displace the running app.
        displacerFD = try Self.connectUnixSocket(path: muxSock)
        let hello = try MuxFrameEncoder.control(.clientHello(
            major: MuxProtocolVersion.major,
            capabilities: [MuxCapability.workspaceSync]
        ))
        let attach = try MuxFrameEncoder.control(.attach(kind: .newOrReplace, token: UUID()))
        for frame in [hello, attach] {
            try frame.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var offset = 0
                while offset < raw.count {
                    let n = Darwin.write(displacerFD, base.advanced(by: offset), raw.count - offset)
                    XCTAssertGreaterThan(n, 0)
                    offset += n
                }
            }
        }

        // App must stay responsive (no modal alert), clear tabs, and show the displaced view.
        XCTAssertTrue(Self.waitForCondition(timeoutSeconds: 5.0) {
            guard let state = try? Self.sendControl(socketPath: ctrlSock, command: ["cmd": "state"]),
                  state["mux_ready"] as? Bool == false,
                  let windows = state["windows"] as? [[String: Any]],
                  windows.count == 1,
                  let tabs = windows[0]["tabs"] as? [[String: Any]],
                  tabs.isEmpty else { return false }
            return true
        })

        let audit = try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "audit", "target": "window"])
        XCTAssertEqual(audit["ok"] as? Bool, true)
        XCTAssertEqual(audit["clean"] as? Bool, true, "Displaced window audit failed: \(audit)")

        let shotPath = shotsDir.appendingPathComponent("e2e-displaced.png").path
        let shot = try Self.sendControl(socketPath: ctrlSock, command: [
            "cmd": "screenshot",
            "target": "window",
            "mode": "view",
            "path": shotPath,
        ])
        XCTAssertEqual(shot["ok"] as? Bool, true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: shotPath))

        // Click the "Reattach" button and verify the session reattaches with its tab restored.
        let click = try Self.sendControl(socketPath: ctrlSock, command: [
            "cmd": "click",
            "target": "window",
            "node_id": "displaced.reattach",
        ])
        XCTAssertEqual(click["ok"] as? Bool, true, "Failed to click Reattach button: \(click)")

        XCTAssertTrue(Self.waitForCondition(timeoutSeconds: 5.0) {
            guard let state = try? Self.sendControl(socketPath: ctrlSock, command: ["cmd": "state"]),
                  state["mux_ready"] as? Bool == true,
                  let windows = state["windows"] as? [[String: Any]],
                  windows.count == 1,
                  let tabs = windows[0]["tabs"] as? [[String: Any]],
                  tabs.count == 1 else { return false }
            return true
        })
    }

    private nonisolated static func waitForFile(_ path: String, timeoutSeconds: TimeInterval) -> Bool {
        waitForCondition(timeoutSeconds: timeoutSeconds) {
            FileManager.default.fileExists(atPath: path)
        }
    }

    func testOmpForkSocketSplitsPaneEndToEnd() throws {
        let productsDir = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        let appBin = productsDir.appendingPathComponent("cTerm.app/Contents/MacOS/cTerm")
        let muxBin = productsDir.appendingPathComponent("cTerm.app/Contents/MacOS/cterm-mux")
        try XCTSkipUnless(
            FileManager.default.isExecutableFile(atPath: appBin.path)
                && FileManager.default.isExecutableFile(atPath: muxBin.path),
            "Built cterm.app / cterm-mux not found next to test bundle at \(productsDir.path)"
        )

        let runID = "\(getpid())-\(Int.random(in: 1000...9999))"
        let muxSock = "/tmp/cterm-e2e-fork-mux-\(runID).sock"
        let ctrlSock = "/tmp/cterm-e2e-fork-ctrl-\(runID).sock"
        let envDumpPath = "/tmp/cterm-e2e-fork-env-\(runID).txt"
        let netStateDir = "/tmp/cterm-e2e-fork-net-\(runID)"

        let muxProc = Process()
        muxProc.executableURL = muxBin
        muxProc.arguments = ["serve", "--socket", muxSock]
        muxProc.standardOutput = FileHandle.nullDevice
        muxProc.standardError = FileHandle.nullDevice
        try muxProc.run()

        var cleanEnv = ProcessInfo.processInfo.environment
        cleanEnv.removeValue(forKey: "CTERM_MUX_SOCKET")
        cleanEnv.removeValue(forKey: "CTERM_CONTROL_SOCKET")
        cleanEnv.removeValue(forKey: "TERN_PANE_SOCKET")
        cleanEnv.removeValue(forKey: "TERN_PANE")
        cleanEnv.removeValue(forKey: "TERN_BLOCK_ID")
        cleanEnv["CTERM_NET_STATE_DIR"] = netStateDir

        let appProc = Process()
        appProc.executableURL = appBin
        appProc.environment = cleanEnv
        appProc.arguments = ["--mux-socket", muxSock, "--control-socket", ctrlSock, "--no-activate"]
        appProc.standardOutput = FileHandle.nullDevice
        appProc.standardError = FileHandle.nullDevice

        defer {
            if FileManager.default.fileExists(atPath: ctrlSock) {
                _ = try? Self.sendControl(socketPath: ctrlSock, command: ["cmd": "action", "name": "quit"])
                usleep(250_000)
            }
            if appProc.isRunning { appProc.terminate(); appProc.waitUntilExit() }
            Self.stopIsolatedMux(socketPath: muxSock, process: muxProc)
            unlink(ctrlSock)
            unlink(envDumpPath)
            try? FileManager.default.removeItem(atPath: netStateDir)
        }

        XCTAssertTrue(Self.waitForFile(muxSock, timeoutSeconds: 5.0))
        try appProc.run()
        XCTAssertTrue(Self.waitForFile(ctrlSock, timeoutSeconds: 5.0))

        XCTAssertTrue(Self.waitForCondition(timeoutSeconds: 5.0) {
            guard let state = try? Self.sendControl(socketPath: ctrlSock, command: ["cmd": "state"]),
                  state["mux_ready"] as? Bool == true,
                  let windows = state["windows"] as? [[String: Any]],
                  windows.count == 1,
                  let tabs = windows[0]["tabs"] as? [[String: Any]],
                  tabs.count == 1 else { return false }
            return true
        })

        // Dump the pane's TERN_* env vars to a file and emit omp's OSC 1337 SetUserVar.
        let fakeSession = "/tmp/fake-omp-session-\(runID).jsonl"
        let encodedSession = Data(fakeSession.utf8).base64EncodedString()
        let cmd = "printf 'TERM_PROGRAM=%s\\nTERN_PANE_SOCKET=%s\\nTERN_PANE=%s\\n' \"$TERM_PROGRAM\" \"$TERN_PANE_SOCKET\" \"$TERN_PANE\" > '\(envDumpPath)'; printf '\\033]1337;SetUserVar=omp_session_file=\(encodedSession)\\007'\n"
        _ = try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "send_pty", "text": cmd])

        XCTAssertTrue(Self.waitForCondition(timeoutSeconds: 5.0) {
            guard let text = try? String(contentsOfFile: envDumpPath, encoding: .utf8) else { return false }
            return text.contains("TERN_PANE=")
        })

        let envText = try String(contentsOfFile: envDumpPath, encoding: .utf8)
        var vars: [String: String] = [:]
        for line in envText.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1)
            if parts.count == 2 { vars[String(parts[0])] = String(parts[1]) }
        }
        XCTAssertEqual(vars["TERM_PROGRAM"], "tern")
        let forkSock = try XCTUnwrap(vars["TERN_PANE_SOCKET"])
        XCTAssertFalse(forkSock.isEmpty)
        let paneNumber = try XCTUnwrap(vars["TERN_PANE"].flatMap(Int.init))

        // Give the GUI a brief moment to process the OSC 1337 SetUserVar frame.
        _ = try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "wait_idle", "timeout_ms": 2000])

        // Connect to TERN_PANE_SOCKET and run omp's hello + fork handshake.
        let fd = try Self.connectUnixSocket(path: forkSock)
        defer { close(fd) }

        func sendForkFrame(_ obj: [String: Any]) throws {
            let data = OmpForkWire.encodeFrame(obj)
            try data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var offset = 0
                while offset < data.count {
                    let n = Darwin.send(fd, base.advanced(by: offset), data.count - offset, 0)
                    XCTAssertGreaterThan(n, 0)
                    offset += n
                }
            }
        }
        func readForkFrame() throws -> [String: Any] {
            func readExact(_ count: Int) throws -> Data {
                var out = Data(count: count)
                var offset = 0
                while offset < count {
                    let n = out.withUnsafeMutableBytes { raw in
                        Darwin.recv(fd, raw.baseAddress!.advanced(by: offset), count - offset, 0)
                    }
                    XCTAssertGreaterThan(n, 0)
                    offset += n
                }
                return out
            }
            let header = try readExact(4)
            let len = UInt32(header[0]) | (UInt32(header[1]) << 8) | (UInt32(header[2]) << 16) | (UInt32(header[3]) << 24)
            let payload = try readExact(Int(len))
            return try XCTUnwrap(JSONSerialization.jsonObject(with: payload, options: []) as? [String: Any])
        }

        try sendForkFrame(["hello": [:]])
        let welcome = try readForkFrame()
        XCTAssertEqual((welcome["welcome"] as? [String: Any])?["ops"] as? [String], ["fork"])

        try sendForkFrame(["id": 1, "fork": ["block": paneNumber]])
        let forkReply = try readForkFrame()
        XCTAssertEqual(forkReply["id"] as? Int, 1)
        let forkBody = try XCTUnwrap(forkReply["fork"] as? [String: Any])
        let okBody = try XCTUnwrap(forkBody["ok"] as? [String: Any], "Expected ok reply, got: \(forkBody)")
        XCTAssertNotNil(okBody["block"] as? Int)

        // Verify the tab now has 2 panes.
        XCTAssertTrue(Self.waitForCondition(timeoutSeconds: 5.0) {
            guard let state = try? Self.sendControl(socketPath: ctrlSock, command: ["cmd": "state"]),
                  let windows = state["windows"] as? [[String: Any]],
                  let tabs = windows.first?["tabs"] as? [[String: Any]],
                  let panes = tabs.first?["panes"] as? [[String: Any]] else { return false }
            return panes.count == 2
        })
    }

    private nonisolated static func waitForCondition(timeoutSeconds: TimeInterval, predicate: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if predicate() { return true }
            usleep(50_000)
        }
        return predicate()
    }

    private nonisolated static func sendControl(
        socketPath: String,
        command: [String: Any]
    ) throws -> [String: Any] {
        var req = command
        req["close"] = true
        let jsonData = try JSONSerialization.data(withJSONObject: req, options: [])
        let line = String(decoding: jsonData, as: UTF8.self)
        let fd = try connectUnixSocket(path: socketPath)
        defer { close(fd) }
        try writeLine(line, to: fd)
        return try readJSONLine(from: fd)
    }

    // MARK: - Blocking Unix socket helpers

    private nonisolated static func connectUnixSocket(path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        var tv = timeval(tv_sec: 10, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8CString)
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: bytes.count) { dst in
                for (i, b) in bytes.enumerated() { dst[i] = b }
            }
        }
        let len = socklen_t(MemoryLayout<sa_family_t>.size + bytes.count)
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, len)
            }
        }
        if rc != 0 {
            let err = errno
            close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
        return fd
    }

    private nonisolated static func writeLine(_ line: String, to fd: Int32) throws {
        var bytes = Data(line.utf8)
        bytes.append(0x0A)
        try bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if n <= 0 { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
                offset += n
            }
        }
    }

    func testCliRunStdinForwardingAndOutOfBandSend() throws {
        let productsDir = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        let muxBin = productsDir.appendingPathComponent("cTerm.app/Contents/MacOS/cterm-mux")
        let cliBin = productsDir.appendingPathComponent("cTerm.app/Contents/Helpers/cterm")
        try XCTSkipUnless(
            FileManager.default.isExecutableFile(atPath: muxBin.path)
                && FileManager.default.isExecutableFile(atPath: cliBin.path),
            "Built cterm-mux / cterm CLI not found next to test bundle at \(productsDir.path)"
        )

        let runID = "\(getpid())-\(Int.random(in: 1000...9999))"
        let muxSock = "/tmp/cterm-cli-stdin-\(runID).sock"

        var cleanEnv = ProcessInfo.processInfo.environment
        cleanEnv.removeValue(forKey: "CTERM_MUX_SOCKET")
        cleanEnv.removeValue(forKey: "CTERM_CONTROL_SOCKET")
        cleanEnv.removeValue(forKey: "CTERM_PANE_ID")
        cleanEnv.removeValue(forKey: "TERN_PANE_SOCKET")
        cleanEnv.removeValue(forKey: "TERN_BLOCK_ID")

        let muxProc = Process()
        muxProc.executableURL = muxBin
        muxProc.environment = cleanEnv
        muxProc.arguments = ["serve", "--socket", muxSock]
        muxProc.standardOutput = FileHandle.nullDevice
        muxProc.standardError = FileHandle.nullDevice
        try muxProc.run()
        defer {
            Self.stopIsolatedMux(socketPath: muxSock, process: muxProc)
        }

        let socketDeadline = Date().addingTimeInterval(5)
        while !FileManager.default.fileExists(atPath: muxSock) && Date() < socketDeadline {
            usleep(20_000)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: muxSock), "cterm-mux socket did not appear")

        func runCli(_ args: [String], stdinData: Data? = nil) throws -> (status: Int32, stdout: String, stderr: String) {
            let proc = Process()
            proc.executableURL = cliBin
            proc.environment = cleanEnv
            proc.arguments = ["--socket", muxSock] + args
            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe
            let inPipe = Pipe()
            if stdinData != nil {
                proc.standardInput = inPipe
            } else {
                proc.standardInput = FileHandle.nullDevice
            }
            try proc.run()
            if let stdinData {
                inPipe.fileHandleForWriting.write(stdinData)
                inPipe.fileHandleForWriting.closeFile()
            }
            let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            return (
                proc.terminationStatus,
                String(decoding: outData, as: UTF8.self),
                String(decoding: errData, as: UTF8.self)
            )
        }

        // 1. Immediate EOF (/dev/null stdin) succeeds without hanging.
        let eofResult = try runCli(["run", "--timeout", "10", "--", "/bin/echo", "ok"])
        XCTAssertEqual(eofResult.status, 0, "stderr: \(eofResult.stderr)")
        XCTAssertTrue(eofResult.stdout.contains("ok"), "stdout: \(eofResult.stdout)")

        // 2. Piped stdin is forwarded to the pane's PTY.
        let pipedResult = try runCli(
            ["run", "--timeout", "10", "--", "/bin/sh", "-c", "read ans; echo got:$ans"],
            stdinData: Data("y\n".utf8)
        )
        XCTAssertEqual(pipedResult.status, 0, "stderr: \(pipedResult.stderr)")
        XCTAssertTrue(pipedResult.stdout.contains("got:y"), "stdout: \(pipedResult.stdout)")

        // 3. Out-of-band `cterm send` unblocks a live ephemeral `cterm run` pane.
        let promptProc = Process()
        promptProc.executableURL = cliBin
        promptProc.environment = cleanEnv
        promptProc.arguments = [
            "--socket", muxSock,
            "run", "--title", "prompt-test", "--timeout", "15",
            "--", "/bin/sh", "-c", "printf 'Proceed? [y/n] '; read ans; echo ans:$ans"
        ]
        let promptOut = Pipe()
        let promptErr = Pipe()
        promptProc.standardInput = FileHandle.nullDevice
        promptProc.standardOutput = promptOut
        promptProc.standardError = promptErr
        try promptProc.run()
        defer {
            if promptProc.isRunning { promptProc.terminate() }
        }

        var streamed = Data()
        let readFD = promptOut.fileHandleForReading.fileDescriptor
        let origFlags = fcntl(readFD, F_GETFL)
        _ = fcntl(readFD, F_SETFL, origFlags | O_NONBLOCK)
        let promptDeadline = Date().addingTimeInterval(5)
        var buf = [UInt8](repeating: 0, count: 1024)
        while Date() < promptDeadline {
            let n = read(readFD, &buf, buf.count)
            if n > 0 {
                streamed.append(contentsOf: buf.prefix(n))
                if String(decoding: streamed, as: UTF8.self).contains("Proceed? [y/n]") {
                    break
                }
            } else {
                usleep(20_000)
            }
        }
        _ = fcntl(readFD, F_SETFL, origFlags)
        XCTAssertTrue(
            String(decoding: streamed, as: UTF8.self).contains("Proceed? [y/n]"),
            "Did not observe prompt in streamed stdout: \(String(decoding: streamed, as: UTF8.self))"
        )

        let sendResult = try runCli(["send", "prompt-test", "--enter", "y"])
        XCTAssertEqual(sendResult.status, 0, "cterm send failed: \(sendResult.stderr)")

        let restOut = promptOut.fileHandleForReading.readDataToEndOfFile()
        let errOut = promptErr.fileHandleForReading.readDataToEndOfFile()
        streamed.append(restOut)
        promptProc.waitUntilExit()

        XCTAssertEqual(promptProc.terminationStatus, 0, "stderr: \(String(decoding: errOut, as: UTF8.self))")
        XCTAssertTrue(
            String(decoding: streamed, as: UTF8.self).contains("ans:y"),
            "stdout: \(String(decoding: streamed, as: UTF8.self))"
        )

        // Ephemeral pane should be cleaned up on exit.
        let lsResult = try runCli(["ls"])
        XCTAssertEqual(lsResult.status, 0)
        XCTAssertFalse(lsResult.stdout.contains("prompt-test"), "ephemeral pane remained: \(lsResult.stdout)")
    }

    func testNoActivateDictationShortcutGuard() throws {
        let productsDir = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        let appBin = productsDir.appendingPathComponent("cTerm.app/Contents/MacOS/cTerm")
        let muxBin = productsDir.appendingPathComponent("cTerm.app/Contents/MacOS/cterm-mux")
        try XCTSkipUnless(
            FileManager.default.isExecutableFile(atPath: appBin.path)
                && FileManager.default.isExecutableFile(atPath: muxBin.path),
            "Built cterm.app / cterm-mux not found next to test bundle at \(productsDir.path)"
        )

        let runID = "\(getpid())-\(Int.random(in: 1000...9999))"
        let muxSock = "/tmp/cterm-stt-guard-mux-\(runID).sock"
        let ctrlSock = "/tmp/cterm-stt-guard-ctrl-\(runID).sock"
        let netStateDir = "/tmp/cterm-stt-guard-net-\(runID)"

        let muxProc = Process()
        muxProc.executableURL = muxBin
        muxProc.arguments = ["serve", "--socket", muxSock]
        muxProc.standardOutput = FileHandle.nullDevice
        muxProc.standardError = FileHandle.nullDevice
        try muxProc.run()

        var cleanEnv = ProcessInfo.processInfo.environment
        cleanEnv.removeValue(forKey: "CTERM_MUX_SOCKET")
        cleanEnv.removeValue(forKey: "CTERM_CONTROL_SOCKET")
        cleanEnv.removeValue(forKey: "TERN_PANE_SOCKET")
        cleanEnv.removeValue(forKey: "TERN_BLOCK_ID")
        cleanEnv["CTERM_NET_STATE_DIR"] = netStateDir

        let appProc = Process()
        appProc.executableURL = appBin
        appProc.environment = cleanEnv
        appProc.arguments = ["--mux-socket", muxSock, "--control-socket", ctrlSock, "--no-activate"]
        appProc.standardOutput = FileHandle.nullDevice
        appProc.standardError = FileHandle.nullDevice

        defer {
            if FileManager.default.fileExists(atPath: ctrlSock) {
                _ = try? Self.sendControl(socketPath: ctrlSock, command: ["cmd": "action", "name": "quit"])
                usleep(250_000)
            }
            if appProc.isRunning { appProc.terminate(); appProc.waitUntilExit() }
            Self.stopIsolatedMux(socketPath: muxSock, process: muxProc)
            unlink(ctrlSock)
            try? FileManager.default.removeItem(atPath: netStateDir)
        }

        XCTAssertTrue(Self.waitForFile(muxSock, timeoutSeconds: 5.0))
        try appProc.run()
        XCTAssertTrue(Self.waitForFile(ctrlSock, timeoutSeconds: 8.0))

        let idle = try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "wait_idle", "timeout_ms": 6000])
        XCTAssertEqual(idle["ok"] as? Bool, true)

        // 1. Raw pane shortcut path: send ⌘⇧. and confirm hardware guard blocks HUD/TCC activation.
        let keyRes = try Self.sendControl(socketPath: ctrlSock, command: [
            "cmd": "key",
            "key_code": 0x2F,
            "chars": ".",
            "modifiers": ["command", "shift"],
            "send_key_up": true,
        ])
        XCTAssertEqual(keyRes["ok"] as? Bool, true)

        let paneTree = try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "view_tree", "target": "pane", "max_depth": 8])
        XCTAssertEqual(paneTree["ok"] as? Bool, true)
        let paneTreeJson = String(data: try JSONSerialization.data(withJSONObject: paneTree), encoding: .utf8) ?? ""
        XCTAssertFalse(paneTreeJson.contains("Downloading") || paneTreeJson.contains("Starting…"), "Raw dictation must not start under --no-activate")

        // 2. TSP composer mic button click path: inject composer, click tsp:cterm.dictation.mic, verify no active recording pill appears.
        let tspPayloads = [
            #"q;{"q":"hello","v":[1],"app":"omp","features":["edit","hold"]}"#,
            #"o;{"id":"s:guard","mode":"inline","title":"omp","font":"sans"}"#,
            #"f;{"sf":"s:guard","s":1,"ops":[["add","main","s:guard",null,{"id":"main","k":"col"}],["add","dock","s:guard",null,{"id":"dock","k":"col","c":[{"id":"ed","k":"col","p":{"role":"omp.editor"},"c":[{"id":"line","k":"row","p":{"role":"omp.composer.line"},"c":[{"id":"input","k":"editor","p":{"text":"","cursor":0,"hold":["space"]}}]},{"id":"bar","k":"row","p":{"role":"omp.composer.bar"},"c":[{"id":"model","k":"row","p":{"role":"omp.composer.model"},"c":[{"id":"model/n","k":"text","p":{"text":"Gemini 4 Neon"}}]}]}]}]}],["focus","input"]]}"#,
        ]
        let inject = try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "inject_tsp", "payloads": tspPayloads])
        XCTAssertEqual(inject["ok"] as? Bool, true)
        _ = try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "wait_idle", "timeout_ms": 3000])

        let clickRes = try Self.sendControl(socketPath: ctrlSock, command: [
            "cmd": "click",
            "target": "tsp",
            "node_id": "cterm.dictation.mic",
        ])
        XCTAssertEqual(clickRes["ok"] as? Bool, true, "Clicking native mic button must hit mounted tsp:cterm.dictation.mic: \(clickRes)")

        let tspTree = try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "view_tree", "target": "tsp", "max_depth": 12])
        XCTAssertEqual(tspTree["ok"] as? Bool, true)
        let tspTreeJson = String(data: try JSONSerialization.data(withJSONObject: tspTree), encoding: .utf8) ?? ""
        XCTAssertTrue(tspTreeJson.contains("tsp:cterm.dictation.mic"), "Native mic button must be mounted")
        XCTAssertFalse(tspTreeJson.contains("tsp:cterm.dictation.recording"), "Dictation must not enter recording under --no-activate")

        let ping = try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "ping"])
        XCTAssertEqual(ping["ok"] as? Bool, true)

        let audit = try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "audit", "target": "window"])
        XCTAssertEqual(audit["ok"] as? Bool, true)
        XCTAssertEqual(audit["clean"] as? Bool, true, "Window layout audit failed after dictation guard checks: \(audit)")
    }

    func testLazyTspTailBootstrapAndScrollToTopLoadsOlderHistory() throws {
        let productsDir = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        let muxBin = productsDir.appendingPathComponent("cterm-mux-products/cterm-mux").path
        let appBin = productsDir.appendingPathComponent("cTerm.app/Contents/MacOS/cTerm").path
        guard FileManager.default.isExecutableFile(atPath: muxBin),
              FileManager.default.isExecutableFile(atPath: appBin) else {
            throw XCTSkip("Run under the `cterm` scheme to build cterm-mux and cTerm.app")
        }

        let workDir = URL(fileURLWithPath: "/tmp/cterm-lazy-e2e-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        let muxSock = workDir.appendingPathComponent("mux.sock").path
        let ctrlSock = workDir.appendingPathComponent("ctrl.sock").path
        let dumpInitial = workDir.appendingPathComponent("dump-initial.json").path
        let dumpAfterScroll = workDir.appendingPathComponent("dump-after.json").path

        var cleanEnv = ProcessInfo.processInfo.environment
        for key in ["CTERM_MUX_SOCKET", "CTERM_CONTROL_SOCKET", "TERN_PANE_SOCKET", "TERN_BLOCK_ID", "OMP_SESSION_ID"] {
            cleanEnv.removeValue(forKey: key)
        }

        let mux = Process()
        mux.executableURL = URL(fileURLWithPath: muxBin)
        mux.arguments = ["serve", "--socket", muxSock]
        mux.environment = cleanEnv
        mux.standardOutput = FileHandle.nullDevice
        mux.standardError = FileHandle.nullDevice
        try mux.run()
        defer {
            Self.stopIsolatedMux(socketPath: muxSock, process: mux)
            try? FileManager.default.removeItem(at: workDir)
        }
        XCTAssertTrue(Self.waitForFile(muxSock, timeoutSeconds: 5.0), "cterm-mux failed to bind socket")

        let app = Process()
        app.executableURL = URL(fileURLWithPath: appBin)
        app.arguments = ["--mux-socket", muxSock, "--control-socket", ctrlSock, "--no-activate"]
        app.environment = cleanEnv
        app.standardOutput = FileHandle.nullDevice
        app.standardError = FileHandle.nullDevice
        try app.run()
        defer {
            if app.isRunning { app.terminate(); app.waitUntilExit() }
        }
        XCTAssertTrue(Self.waitForFile(ctrlSock, timeoutSeconds: 10.0), "cTerm.app failed to bind control socket")
        _ = try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "wait_idle", "timeout_ms": 5000])

        // Emit a 30-turn chat surface (~600 KiB > 256 KiB soft budget) from the pane's PTY.
        let readyFile = workDir.appendingPathComponent("ready.txt").path
        let scriptPath = workDir.appendingPathComponent("emit.py").path
        let py = """
        import os, sys, termios, tty, json, time
        fd = sys.stdin.fileno()
        old = termios.tcgetattr(fd)
        tty.setraw(fd)
        def send_tsp(s):
            os.write(1, ("\\x1b_tsp;" + s + "\\x1b\\\\").encode("utf-8"))
        try:
            send_tsp('q;{"q":"hello","v":[1],"features":["blobs","dock","settle","scroll"]}')
            send_tsp('o;{"id":"chat","mode":"inline","chat":true,"listen":true}')
            send_tsp('f;{"sf":"chat","s":1,"ops":[["add","main","chat",null,{"id":"main","k":"col"}]]}')
            pad = "A" * 20000
            for i in range(30):
                ops = [
                    ["add", f"turn-{i}", "main", None, {"id": f"turn-{i}", "k": "text", "p": {"text": f"Turn {i} " + pad}}],
                    ["settle", f"turn-{i}"]
                ]
                send_tsp("f;" + json.dumps({"sf":"chat","s":i+2,"ops":ops}, separators=(",",":")))
            with open(\(String(reflecting: readyFile)), "w") as f:
                f.write("OK")
            time.sleep(30)
        finally:
            termios.tcsetattr(fd, termios.TCSADRAIN, old)
        """
        try py.write(toFile: scriptPath, atomically: true, encoding: .utf8)
        let sendRes = try Self.sendControl(socketPath: ctrlSock, command: [
            "cmd": "send_pty",
            "text": "python3 \(scriptPath)\n",
        ])
        XCTAssertEqual(sendRes["ok"] as? Bool, true)

        let deadline = Date().addingTimeInterval(8.0)
        while !FileManager.default.fileExists(atPath: readyFile) && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: readyFile))
        // Wait past the ~100 ms replay debounce for the tail-only snapshot to arrive and render.
        Thread.sleep(forTimeInterval: 0.5)
        _ = try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "wait_idle", "timeout_ms": 5000])

        let dump1 = try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "dump_tsp", "path": dumpInitial])
        XCTAssertEqual(dump1["ok"] as? Bool, true)
        let initialPayloads = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: dumpInitial))) as? [String]).joined(separator: "\n")
        XCTAssertTrue(initialPayloads.contains("\"turn-29\""), "Tail snapshot must include newest turn")
        XCTAssertFalse(initialPayloads.contains("\"turn-0\""), "Tail snapshot must NOT include oldest turn-0 initially")

        // Scroll to the top to trigger loading older history.
        for _ in 0..<5 {
            _ = try Self.sendControl(socketPath: ctrlSock, command: [
                "cmd": "scroll",
                "target": "tsp",
                "to_top": true,
            ])
            Thread.sleep(forTimeInterval: 0.25)
            _ = try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "wait_idle", "timeout_ms": 3000])
        }

        let dump2 = try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "dump_tsp", "path": dumpAfterScroll])
        XCTAssertEqual(dump2["ok"] as? Bool, true)
        let afterPayloads = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: dumpAfterScroll))) as? [String]).joined(separator: "\n")
        XCTAssertTrue(afterPayloads.contains("\"turn-0\""), "Scrolling to top must load older turns down to turn-0")
        XCTAssertTrue(afterPayloads.contains("\"turn-29\""), "Newest turn must remain present")
    }

    func testAgentsTrayAndWorkTapeShortcutsEndToEnd() throws {
        let productsDir = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        let muxBin = productsDir.appendingPathComponent("cterm-mux-products/cterm-mux").path
        let appBin = productsDir.appendingPathComponent("cTerm.app/Contents/MacOS/cTerm").path
        guard FileManager.default.isExecutableFile(atPath: muxBin),
              FileManager.default.isExecutableFile(atPath: appBin) else {
            throw XCTSkip("Run under the `cterm` scheme to build cterm-mux and cTerm.app")
        }

        let workDir = URL(fileURLWithPath: "/tmp/cterm-tray-e2e-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        let muxSock = workDir.appendingPathComponent("mux.sock").path
        let ctrlSock = workDir.appendingPathComponent("ctrl.sock").path
        let logFile = workDir.appendingPathComponent("events.log").path
        let readyFile = workDir.appendingPathComponent("ready.txt").path
        let scriptPath = workDir.appendingPathComponent("omp_stub.py").path

        var cleanEnv = ProcessInfo.processInfo.environment
        for key in ["CTERM_MUX_SOCKET", "CTERM_CONTROL_SOCKET", "TERN_PANE_SOCKET", "TERN_BLOCK_ID", "OMP_SESSION_ID"] {
            cleanEnv.removeValue(forKey: key)
        }

        let mux = Process()
        mux.executableURL = URL(fileURLWithPath: muxBin)
        mux.arguments = ["serve", "--socket", muxSock]
        mux.environment = cleanEnv
        mux.standardOutput = FileHandle.nullDevice
        mux.standardError = FileHandle.nullDevice
        try mux.run()
        defer {
            Self.stopIsolatedMux(socketPath: muxSock, process: mux)
            try? FileManager.default.removeItem(at: workDir)
        }
        XCTAssertTrue(Self.waitForFile(muxSock, timeoutSeconds: 5.0), "cterm-mux failed to bind socket")

        let app = Process()
        app.executableURL = URL(fileURLWithPath: appBin)
        app.arguments = ["--mux-socket", muxSock, "--control-socket", ctrlSock, "--no-activate"]
        app.environment = cleanEnv
        app.standardOutput = FileHandle.nullDevice
        app.standardError = FileHandle.nullDevice
        try app.run()
        defer {
            if app.isRunning { app.terminate(); app.waitUntilExit() }
        }
        XCTAssertTrue(Self.waitForFile(ctrlSock, timeoutSeconds: 10.0), "cTerm.app failed to bind control socket")
        _ = try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "wait_idle", "timeout_ms": 5000])

        let py = """
        import os, sys, select, termios, tty, json, time
        fd = sys.stdin.fileno()
        old = termios.tcgetattr(fd)
        tty.setraw(fd)
        seq = 1
        focus_n = 0
        ed_text = ""
        hub_open = False
        tape_open = False
        def send_tsp(s):
            os.write(1, ("\\x1b_tsp;" + s + "\\x1b\\\\").encode("utf-8"))
        def log(line):
            with open(\(String(reflecting: logFile)), "a") as f:
                f.write(line + "\\n")
        def next_seq():
            global seq
            seq += 1
            return seq
        try:
            send_tsp('q;{"q":"hello","v":[1],"app":"omp","features":["edit","dock","tray"]}')
            send_tsp('o;{"id":"s:1","mode":"inline","title":"omp","listen":true}')
            init_ops = [
                ["add","main","s:1",None,{"id":"main","k":"col"}],
                ["add","dock","s:1",None,{"id":"dock","k":"col"}],
                ["add","layer","s:1",None,{"id":"layer","k":"col"}],
                ["add","tray","dock",None,{"id":"tray","k":"col","p":{"role":"omp.tray","hub":True,"batch":True,"focus":0},"c":[
                    {"id":"c1","k":"col","p":{"role":"omp.tray.card","item":"agent","ref":"a1","status":"running"},"c":[
                        {"id":"c1.h","k":"row","p":{"role":"omp.tray.head"},"c":[{"id":"c1.n","k":"text","p":{"role":"omp.tray.name","text":"Worker1"}}]}
                    ]}
                ]}],
                ["add","ed","dock",None,{"id":"ed","k":"col","p":{"role":"omp.editor"},"c":[
                    {"id":"input","k":"editor","p":{"text":"","cursor":0,"placeholder":"Ask"}}
                ]}],
                ["focus","input"]
            ]
            send_tsp("f;" + json.dumps({"sf":"s:1","s":1,"ops":init_ops}, separators=(",",":")))
            with open(\(String(reflecting: readyFile)), "w") as f:
                f.write("OK")
            buf = b""
            end = time.time() + 20.0
            while time.time() < end:
                r, _, _ = select.select([fd], [], [], 0.05)
                if not r:
                    continue
                chunk = os.read(fd, 4096)
                if not chunk:
                    break
                buf += chunk
                while buf:
                    if buf.startswith(b"\\x1b_tsp;"):
                        st = buf.find(b"\\x1b\\\\", 6)
                        if st == -1:
                            break
                        payload = buf[6:st].decode("utf-8", "replace")
                        buf = buf[st+2:]
                        log("TSP:" + payload)
                        if payload.startswith("e;"):
                            ev = json.loads(payload[2:])
                            if ev.get("ev") == "edit":
                                fr, to, txt = ev.get("from", 0), ev.get("to", 0), ev.get("text", "")
                                ed_text = ed_text[:fr] + txt + ed_text[to:]
                                send_tsp("f;" + json.dumps({"sf":"s:1","s":next_seq(),"ops":[["set","input",{"text":ed_text,"cursor":len(ed_text)}]]}, separators=(",",":")))
                            elif ev.get("ev") == "action":
                                act, val = ev.get("act"), ev.get("value")
                                if act == "fleet.tape" and val == "on" and not tape_open:
                                    tape_open = True
                                    ov = {"id":"ov_tape","k":"overlay","p":{"role":"omp.overlay.tape","size":"full","modal":True},"c":[
                                        {"id":"tape","k":"col","p":{"role":"omp.tape","start":1000,"now":9000,"follow":True},"c":[
                                            {"id":"l1","k":"row","p":{"role":"omp.tape.lane","ref":"a1","name":"Worker1","kind":"agent","status":"running"},"c":[
                                                {"id":"sp1","k":"row","p":{"role":"omp.tape.span","t0":1000,"state":"run","label":"build"}}
                                            ]}
                                        ]}
                                    ]}
                                    send_tsp("f;" + json.dumps({"sf":"s:1","s":next_seq(),"ops":[["add","ov_tape","layer",None,ov]]}, separators=(",",":")))
                                elif act == "fleet.tape" and val == "off" and ev.get("id") == "tape" and tape_open:
                                    tape_open = False
                                    send_tsp("f;" + json.dumps({"sf":"s:1","s":next_seq(),"ops":[["del","ov_tape"]]}, separators=(",",":")))
                        continue
                    if buf.startswith(b"\\x1ba"):
                        buf = buf[2:]
                        log("PTY:ALT_A")
                        focus_n += 1
                        send_tsp("f;" + json.dumps({"sf":"s:1","s":next_seq(),"ops":[["set","tray",{"focus":focus_n}]]}, separators=(",",":")))
                        continue
                    if buf[0:1] == b"\\x13":
                        buf = buf[1:]
                        log("PTY:CTRL_S")
                        if not hub_open:
                            hub_open = True
                            pk = {"id":"pk_hub","k":"picker","p":{"title":"Agent Hub","modal":True},"c":[]}
                            send_tsp("f;" + json.dumps({"sf":"s:1","s":next_seq(),"ops":[["add","pk_hub","layer",None,pk]]}, separators=(",",":")))
                        continue
                    if buf[0:1] == b"\\x1b":
                        # Could be incomplete ESC_tsp or ESC a; wait briefly if just single ESC at end
                        if len(buf) == 1:
                            r2, _, _ = select.select([fd], [], [], 0.03)
                            if r2:
                                continue
                        buf = buf[1:]
                        log("PTY:ESC")
                        if hub_open:
                            hub_open = False
                            send_tsp("f;" + json.dumps({"sf":"s:1","s":next_seq(),"ops":[["del","pk_hub"]]}, separators=(",",":")))
                        continue
                    buf = buf[1:]
        finally:
            termios.tcsetattr(fd, termios.TCSADRAIN, old)
        """
        try py.write(toFile: scriptPath, atomically: true, encoding: .utf8)
        let launchRes = try Self.sendControl(socketPath: ctrlSock, command: [
            "cmd": "send_pty",
            "text": "python3 \(scriptPath)\n",
        ])
        XCTAssertEqual(launchRes["ok"] as? Bool, true)
        XCTAssertTrue(Self.waitForFile(readyFile, timeoutSeconds: 8.0), "omp stub failed to start")
        Thread.sleep(forTimeInterval: 0.4)
        _ = try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "wait_idle", "timeout_ms": 3000])

        func readLog() -> String {
            (try? String(contentsOfFile: logFile, encoding: .utf8)) ?? ""
        }
        func currentTspState() throws -> [String: Any] {
            let st = try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "state"])
            let windows = st["windows"] as? [[String: Any]]
            let tabs = windows?.first?["tabs"] as? [[String: Any]]
            let panes = tabs?.first?["panes"] as? [[String: Any]]
            return try XCTUnwrap(panes?.first?["tsp"] as? [String: Any], "missing tsp state in \(st)")
        }
        func waitUntil(_ desc: String, timeout: TimeInterval = 4.0, _ predicate: () throws -> Bool) throws {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if try predicate() { return }
                Thread.sleep(forTimeInterval: 0.05)
            }
            XCTFail("Timed out waiting for: \(desc). Log:\n\(readLog())")
        }
        func findFrameInTree(_ node: [String: Any], matchingText text: String) -> [String: Double]? {
            if let t = node["text"] as? String, t == text, let raw = node["frame"] as? [String: Any] {
                var out: [String: Double] = [:]
                for (k, v) in raw {
                    if let n = v as? NSNumber { out[k] = n.doubleValue }
                }
                return out
            }
            if let children = node["children"] as? [[String: Any]] {
                for child in children {
                    if let hit = findFrameInTree(child, matchingText: text) { return hit }
                }
            }
            return nil
        }
        func treeContainsClass(_ node: [String: Any], name: String) -> Bool {
            if let cls = node["class"] as? String, cls.contains(name) { return true }
            if let children = node["children"] as? [[String: Any]] {
                return children.contains { treeContainsClass($0, name: name) }
            }
            return false
        }

        // 1. Native editor is active and hello reply from real cterm-mux advertises `"tray"`.
        try waitUntil("native editor mounted and hello advertises tray") {
            let tsp = try currentTspState()
            return (tsp["using_native_editor"] as? Bool) == true && readLog().contains(#""tray""#)
        }

        // 2. Composer-focused Alt+A sends ESC a to PTY without inserting `å`.
        _ = try Self.sendControl(socketPath: ctrlSock, command: [
            "cmd": "key", "chars": "å", "chars_ignoring_mods": "a", "modifiers": ["option"], "key_code": 0,
        ])
        try waitUntil("composer Alt+A reaches PTY") { readLog().contains("PTY:ALT_A") }
        let tspAfterAltA = try currentTspState()
        XCTAssertEqual(tspAfterAltA["using_native_editor"] as? Bool, true)
        XCTAssertEqual(tspAfterAltA["native_editor_text"] as? String, "", "Alt+A must not insert å into composer")

        // 3. Composer-focused Ctrl+S reaches PTY (0x13) and opens modal Hub picker (Ghostty takes responder).
        _ = try Self.sendControl(socketPath: ctrlSock, command: [
            "cmd": "key", "chars": "\u{13}", "chars_ignoring_mods": "s", "modifiers": ["control"], "key_code": 1,
        ])
        try waitUntil("Ctrl+S opens TspPickerView modal") {
            guard readLog().contains("PTY:CTRL_S") else { return false }
            let tree = try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "view_tree", "target": "tsp", "max_depth": 12])
            return (tree["tree"] as? [String: Any]).map { treeContainsClass($0, name: "TspPickerView") } ?? false
        }

        // 4. Ghostty-focused Alt+A (while modal Hub is open) also sends ESC a to PTY.
        _ = try Self.sendControl(socketPath: ctrlSock, command: [
            "cmd": "key", "chars": "å", "chars_ignoring_mods": "a", "modifiers": ["option"], "key_code": 0,
        ])
        try waitUntil("Ghostty-focused Alt+A reaches PTY") {
            (readLog().components(separatedBy: "PTY:ALT_A").count - 1) >= 2
        }

        // 5. Esc closes Hub and restores composer typing (`x`).
        _ = try Self.sendControl(socketPath: ctrlSock, command: [
            "cmd": "key", "chars": "\u{1B}", "chars_ignoring_mods": "\u{1B}", "modifiers": [], "key_code": 53,
        ])
        try waitUntil("Hub dismissed") {
            let tree = try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "view_tree", "target": "tsp", "max_depth": 12])
            return !((tree["tree"] as? [String: Any]).map { treeContainsClass($0, name: "TspPickerView") } ?? true)
        }
        _ = try Self.sendControl(socketPath: ctrlSock, command: [
            "cmd": "key", "chars": "x", "chars_ignoring_mods": "x", "modifiers": [], "key_code": 7,
        ])
        try waitUntil("composer receives x after Hub dismissal") {
            let tsp = try currentTspState()
            return (tsp["using_native_editor"] as? Bool) == true && (tsp["native_editor_text"] as? String) == "x"
        }

        // 6. Click the real "Work Tape" button -> stub receives `fleet.tape=on` and mounts `omp.overlay.tape` ->
        //    audit passes clean -> Ghostty-responder Esc emits `fleet.tape=off` -> stub removes overlay ->
        //    typing `y` enters composer (`xy`).
        let treeBeforeTape = try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "view_tree", "target": "tsp", "max_depth": 16])
        let rootNode = try XCTUnwrap(treeBeforeTape["tree"] as? [String: Any])
        let tapeBtnFrame = try XCTUnwrap(findFrameInTree(rootNode, matchingText: "Work Tape"), "Work Tape button not found in view tree")
        let clickX = (tapeBtnFrame["x"] ?? 0) + (tapeBtnFrame["w"] ?? 0) / 2
        let clickY = (tapeBtnFrame["y"] ?? 0) + (tapeBtnFrame["h"] ?? 0) / 2
        _ = try Self.sendControl(socketPath: ctrlSock, command: [
            "cmd": "click", "target": "tsp", "x": clickX, "y": clickY, "origin": "top_left",
        ])
        try waitUntil("Work Tape button emits fleet.tape=on and mounts TspTapeView") {
            guard readLog().contains(#""act":"fleet.tape""#) && readLog().contains(#""value":"on""#) else { return false }
            let tree = try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "view_tree", "target": "tsp", "max_depth": 12])
            return (tree["tree"] as? [String: Any]).map { treeContainsClass($0, name: "TspTapeView") } ?? false
        }
        let tapeAudit = try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "audit", "target": "tsp"])
        XCTAssertEqual(tapeAudit["clean"] as? Bool, true, "Work Tape audit must be clean: \(tapeAudit)")

        _ = try Self.sendControl(socketPath: ctrlSock, command: [
            "cmd": "key", "chars": "\u{1B}", "chars_ignoring_mods": "\u{1B}", "modifiers": [], "key_code": 53,
        ])
        try waitUntil("Ghostty-responder Esc emits fleet.tape=off and dismisses TspTapeView") {
            guard readLog().contains(#""value":"off""#) else { return false }
            let tree = try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "view_tree", "target": "tsp", "max_depth": 12])
            return !((tree["tree"] as? [String: Any]).map { treeContainsClass($0, name: "TspTapeView") } ?? true)
        }
        _ = try Self.sendControl(socketPath: ctrlSock, command: [
            "cmd": "key", "chars": "y", "chars_ignoring_mods": "y", "modifiers": [], "key_code": 16,
        ])
        try waitUntil("composer receives y after Work Tape dismissal") {
            let tsp = try currentTspState()
            return (tsp["using_native_editor"] as? Bool) == true && (tsp["native_editor_text"] as? String) == "xy"
        }
    }

    /// The session model switch, full stack (`cterm-mux` PTY + `cterm.app` + control socket) on omp
    /// 19.7.1's real composer: the model chip (clicked at its center, the gap that used to be dead)
    /// and Alt+P reach omp's PTY, the effort menu opens above its chip and sends the level picked,
    /// and omp's model picker — with its `chart` preview — is drawn instead of rejected.
    func testLiveModelSwitchControlsReachThePty() throws {
        let productsDir = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        let appBin = productsDir.appendingPathComponent("cTerm.app/Contents/MacOS/cTerm")
        let muxBin = productsDir.appendingPathComponent("cTerm.app/Contents/MacOS/cterm-mux")
        try XCTSkipUnless(
            FileManager.default.isExecutableFile(atPath: appBin.path)
                && FileManager.default.isExecutableFile(atPath: muxBin.path),
            "Built cterm.app / cterm-mux not found next to test bundle at \(productsDir.path)"
        )
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures")
        func fixture(_ name: String) throws -> String {
            let value = try JSONSerialization.jsonObject(with: Data(contentsOf: fixtures.appendingPathComponent(name)))
            return String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
        }

        let runID = "\(getpid())-\(Int.random(in: 1000...9999))"
        let muxSock = "/tmp/cterm-e2e-model-mux-\(runID).sock"
        let ctrlSock = "/tmp/cterm-e2e-model-ctrl-\(runID).sock"
        let readyPath = "/tmp/cterm-e2e-model-ready-\(runID)"
        let goPath = "/tmp/cterm-e2e-model-go-\(runID)"
        let inputLog = "/tmp/cterm-e2e-model-input-\(runID).bin"
        let composerPath = "/tmp/cterm-e2e-model-composer-\(runID).apc"
        let pickerPath = "/tmp/cterm-e2e-model-picker-\(runID).apc"
        let scriptPath = "/tmp/cterm-e2e-model-omp-\(runID).sh"
        let muxProc = Process()
        muxProc.executableURL = muxBin
        muxProc.arguments = ["serve", "--socket", muxSock]
        muxProc.standardOutput = FileHandle.nullDevice
        muxProc.standardError = FileHandle.nullDevice
        try muxProc.run()
        var cleanEnv = ProcessInfo.processInfo.environment
        for key in ["CTERM_MUX_SOCKET", "CTERM_CONTROL_SOCKET", "TERN_PANE_SOCKET", "TERN_BLOCK_ID"] {
            cleanEnv.removeValue(forKey: key)
        }
        let appProc = Process()
        appProc.executableURL = appBin
        appProc.environment = cleanEnv
        appProc.arguments = ["--mux-socket", muxSock, "--control-socket", ctrlSock, "--no-activate"]
        appProc.standardOutput = FileHandle.nullDevice
        appProc.standardError = FileHandle.nullDevice
        defer {
            if appProc.isRunning { appProc.terminate() }
            if muxProc.isRunning { muxProc.terminate() }
            for path in [muxSock, ctrlSock, readyPath, goPath, inputLog, composerPath, pickerPath, scriptPath] { unlink(path) }
        }
        guard Self.waitForFile(muxSock, timeoutSeconds: 5.0) else { return XCTFail("cterm-mux failed to bind \(muxSock)") }
        try appProc.run()
        guard Self.waitForFile(ctrlSock, timeoutSeconds: 8.0) else { return XCTFail("cterm.app failed to bind \(ctrlSock)") }
        XCTAssertEqual(try Self.sendControl(socketPath: ctrlSock, command: ["cmd": "wait_idle", "timeout_ms": 6000])["mux_ready"] as? Bool, true)

        func control(_ command: [String: Any]) throws -> [String: Any] {
            let reply = try Self.sendControl(socketPath: ctrlSock, command: command)
            XCTAssertEqual(reply["ok"] as? Bool, true, "\(command) → \(reply)")
            return reply
        }
        func ptyInput() -> String {
            String(decoding: (try? Data(contentsOf: URL(fileURLWithPath: inputLog))) ?? Data(), as: UTF8.self)
        }
        func waitForInput(_ needle: String, _ what: String) {
            XCTAssertTrue(
                Self.waitForCondition(timeoutSeconds: 5.0) { ptyInput().contains(needle) },
                "\(what): omp's PTY never got \(needle.debugDescription); got \(ptyInput().debugDescription)"
            )
        }
        func tree() throws -> [String: Any] {
            try XCTUnwrap(try control(["cmd": "view_tree", "target": "tsp", "max_depth": 80])["tree"] as? [String: Any])
        }
        func nodes(_ root: [String: Any], _ match: ([String: Any]) -> Bool) -> [[String: Any]] {
            let kids = (root["children"] as? [[String: Any]]) ?? []
            return (match(root) ? [root] : []) + kids.flatMap { nodes($0, match) }
        }
        func frame(_ node: [String: Any]) throws -> NSRect {
            let f = try XCTUnwrap(node["frame"] as? [String: Any])
            func n(_ k: String) throws -> CGFloat { CGFloat(try XCTUnwrap(f[k] as? NSNumber).doubleValue) }
            return NSRect(x: try n("x"), y: try n("y"), width: try n("w"), height: try n("h"))
        }

        // The pane plays omp over the real PTY (mux authority → app mirror → back): it prints omp's
        // frames as APCs and logs everything cterm writes back in `inputLog`. The model picker frame
        // follows once the test creates `goPath`, as omp answers `status.model` / Alt+P.
        func apc(_ payloads: [String]) -> Data {
            Data(payloads.map { "\u{1B}_tsp;\($0)\u{1B}\\" }.joined().utf8)
        }
        let composer = try fixture("omp-19.7.1-composer.json")
        try apc([
            #"q;{"q":"hello","v":[1],"app":"omp","features":["edit","undo","send"],"ver":"19.7.1"}"#,
            #"o;{"id":"s:1","mode":"inline","title":"omp","role":"omp.session","chat":true}"#,
            #"f;{"sf":"s:1","s":1,"ops":[["add","main","s:1",null,{"id":"main","k":"col"}],["add","dock","s:1",null,{"id":"dock","k":"col"}],["add","dock/composer","dock",null,{"id":"dock/composer","k":"col","c":[\#(composer)]}],["add","layer","s:1",null,{"id":"layer","k":"col"}],["focus","dock/composer/composer/line/input"]]}"#,
        ]).write(to: URL(fileURLWithPath: composerPath))
        try apc([
            #"f;{"sf":"s:1","s":2,"ops":[["add","layer/0","layer",null,\#(try fixture("omp-19.7.1-model-picker.json"))]]}"#,
        ]).write(to: URL(fileURLWithPath: pickerPath))
        // The capturing `cat` stays in the foreground: a background job of `sh` reads /dev/null.
        try """
        stty raw -echo
        (cat '\(composerPath)'; touch '\(readyPath)'
         while [ ! -e '\(goPath)' ]; do sleep 0.05; done
         cat '\(pickerPath)') &
        cat > '\(inputLog)'
        """.write(toFile: scriptPath, atomically: true, encoding: .utf8)
        _ = try control(["cmd": "send_pty", "text": "sh '\(scriptPath)'\n"])
        XCTAssertTrue(Self.waitForFile(readyPath, timeoutSeconds: 5.0), "fake omp did not start")
        waitForInput(#""ev":"ack""#, "omp's composer frame")
        let modelId = "dock/composer/composer/bar/model"
        XCTAssertTrue(
            Self.waitForCondition(timeoutSeconds: 5.0) {
                guard let root = try? tree() else { return false }
                return !nodes(root) { $0["id"] as? String == "tsp:\(modelId)" }.isEmpty
            },
            "model chip never appeared in app TSP view tree"
        )

        // 1. Model chip: `click-node` aims at the chip's center, between the name and the effort.
        _ = try control(["cmd": "click", "target": "tsp", "node_id": modelId])
        waitForInput(#""act":"status.model""#, "model chip click")

        // 2. Alt+P from the composer: the meta sequence, not `π`.
        _ = try control(["cmd": "key", "chars": "π", "chars_ignoring_mods": "p", "key_code": 0x23, "modifiers": ["option"]])
        waitForInput("\u{1B}p", "Alt+P")
        XCTAssertFalse(ptyInput().contains("π"), "Alt+P must not type π")

        // 3. Effort chip: the menu opens inside the pane, right above the chip; a click picks a level.
        let effortId = "dock/composer/composer/bar/model/effort"
        _ = try control(["cmd": "click", "target": "tsp", "node_id": effortId])
        _ = try control(["cmd": "wait_idle", "timeout_ms": 2000])
        let opened = try tree()
        let pane = try frame(opened)
        let chip = try frame(try XCTUnwrap(nodes(opened) { $0["id"] as? String == "tsp:\(effortId)" }.first, "effort chip"))
        let menuNode = try XCTUnwrap(nodes(opened) { $0["class"] as? String == "TspOptionMenuPopover" }.first, "effort menu did not open")
        let menu = try frame(menuNode)
        XCTAssertTrue(pane.contains(menu), "effort menu \(menu) must sit inside the pane \(pane)")
        XCTAssertLessThanOrEqual(menu.maxY, chip.minY, "effort menu \(menu) opens above its chip \(chip)")
        XCTAssertLessThan(chip.minY - menu.maxY, 20, "effort menu stays next to its chip")
        let high = try frame(try XCTUnwrap(nodes(menuNode) { $0["text"] as? String == "high" }.first, "no `high` row"))
        _ = try control(["cmd": "click", "target": "tsp", "x": high.midX, "y": high.midY])
        waitForInput(#""act":"thinking.set""#, "effort pick")
        waitForInput(#""value":"high""#, "effort pick")
        _ = try control(["cmd": "wait_idle", "timeout_ms": 2000])
        XCTAssertTrue(nodes(try tree()) { $0["class"] as? String == "TspOptionMenuPopover" }.isEmpty, "picking closes the menu")

        // 4. omp's answer to the model chip / Alt+P: its model picker, `chart` preview and all.
        FileManager.default.createFile(atPath: goPath, contents: nil)
        waitForInput(#""s":2"#, "omp's model picker frame acknowledged")
        _ = try control(["cmd": "wait_idle", "timeout_ms": 3000])
        let withPicker = try tree()
        let picker = try XCTUnwrap(nodes(withPicker) { $0["class"] as? String == "TspPickerView" }.first, "model picker not drawn")
        XCTAssertGreaterThan(try frame(picker).height, 100)
        XCTAssertFalse(nodes(picker) { $0["text"] as? String == "Gemini 4 Neon" }.isEmpty, "model rows not drawn")
        XCTAssertFalse(ptyInput().contains(#""ev":"error""#), "cterm rejected omp's frame: \(ptyInput().debugDescription)")
    }

    private nonisolated static func readJSONLine(from fd: Int32) throws -> [String: Any] {
        var buf = Data()
        var ch: UInt8 = 0
        while true {
            let n = Darwin.read(fd, &ch, 1)
            if n == 1 {
                if ch == 0x0A { break }
                buf.append(ch)
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        }
        let obj = try JSONSerialization.jsonObject(with: buf, options: [])
        return try XCTUnwrap(obj as? [String: Any])
    }
}
