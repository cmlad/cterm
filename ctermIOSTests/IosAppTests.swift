import Darwin
import Foundation
import SwiftUI
import UIKit
import XCTest
@testable import ctermIOS

final class IosAppTests: XCTestCase {
    @MainActor
    func testSwarmStateDecodesUnjoinedAndJoined() throws {
        let unjoinedJSON = Data(#"{"enabled":false}"#.utf8)
        let unjoined = try JSONDecoder().decode(SwarmState.self, from: unjoinedJSON)
        XCTAssertEqual(unjoined, .unjoined)

        let joinedJSON = Data(#"""
        {
          "enabled": true,
          "stale": false,
          "swarm_id": "swarm-123",
          "epoch": 7,
          "self_id": "0123456789abcdef0123456789abcdef",
          "servers": [
            {
              "id": "fedcba9876543210fedcba9876543210",
              "name": "Mac Studio",
              "addrs": ["192.168.1.10:4444"]
            }
          ]
        }
        """#.utf8)
        let joined = try JSONDecoder().decode(SwarmState.self, from: joinedJSON)
        guard case .joined(let status) = joined else {
            XCTFail("Expected joined state")
            return
        }
        XCTAssertFalse(status.stale)
        XCTAssertEqual(status.swarm_id, "swarm-123")
        XCTAssertEqual(status.epoch, 7)
        XCTAssertEqual(status.servers.count, 1)
        XCTAssertEqual(status.servers[0].name, "Mac Studio")
        XCTAssertEqual(status.servers[0].peerHost.addrs, ["192.168.1.10:4444"])
        XCTAssertEqual(CtermNetBridge.fingerprintPrefix(nodeID: status.self_id), "0123456789abcdef")
    }

    @MainActor
    func testWorkspaceMultiPaneVtCheckpointReplayWithOffScreenPane() async throws {
        let serverEnd = try SocketPairHarness()
        let host = MuxPeerHost(id: "peer-1", name: "Test Mac", addrs: [], sshHost: nil)
        let tabID = MuxTabID(rawValue: UUID())
        let windowID = MuxWindowID(rawValue: UUID())
        let paneA = MuxPaneID(rawValue: UUID())
        let paneB = MuxPaneID(rawValue: UUID())
        let manifest = MuxWorkspaceManifest(
            windows: [
                MuxWindowManifest(
                    id: windowID,
                    frame: MuxRect(x: 0, y: 0, width: 800, height: 600),
                    tabs: [
                        MuxTabManifest(
                            id: tabID,
                            customTitle: "Dev",
                            root: .split(axis: .sideBySide, firstFraction: 0.5, first: .pane(paneA), second: .pane(paneB)),
                            focusedPaneID: paneA,
                            zoomedPaneID: nil
                        ),
                    ],
                    selectedTabID: tabID
                ),
            ],
            activeWindowID: windowID
        )

        let client = MuxClient(peer: host)
        client.peerDialer = { _ in serverEnd.clientDialResult() }
        let session = IosWorkspaceSession(host: host, initialTabID: tabID, initialPaneID: paneA, client: client)
        session.connect()

        let hello = try await serverEnd.readControl()
        guard case .clientHello = hello else {
            XCTFail("Expected clientHello, got \(hello)")
            return
        }
        try serverEnd.sendControl(.serverHello(major: MuxProtocolVersion.major, instance: UUID(), build: "test", capabilities: nil))

        let attach = try await serverEnd.readControl()
        guard case .attach(let kind, _) = attach else {
            XCTFail("Expected attach, got \(attach)")
            return
        }
        XCTAssertEqual(kind, .newOrReplace)

        try serverEnd.sendControl(.attachManifest(manifest, revision: 1))

        // Bootstrap paneA (active) and paneB (off-screen) sequentially.
        let grid = MuxPaneSize(rows: 10, columns: 40, cellWidthPixels: 8, cellHeightPixels: 16, cellWidthPoints: 8, cellHeightPoints: 16)
        for (paneID, text, gen) in [(paneA, "HELLO_ACTIVE_PANE", UInt64(1)), (paneB, "HELLO_OFFSCREEN_PANE", UInt64(2))] {
            try serverEnd.sendControl(.paneBootstrapBegin(paneID: paneID, generation: gen))
            try serverEnd.sendControl(.paneReset(paneID: paneID, generation: gen))
            try serverEnd.sendControl(.paneBootstrapGrid(paneID: paneID, generation: gen, size: grid))
            try serverEnd.sendPaneBytes(tag: .paneCheckpoint, paneID: paneID, generation: gen, bytes: Data(text.utf8))
            try serverEnd.sendControl(.paneBootstrapEnd(paneID: paneID, generation: gen))

            let readyMsg = try await serverEnd.readControl()
            guard case .paneBootstrapReady(let readyPane, let readyGen) = readyMsg else {
                XCTFail("Expected paneBootstrapReady for \(paneID), got \(readyMsg)")
                return
            }
            XCTAssertEqual(readyPane, paneID)
            XCTAssertEqual(readyGen, gen)
        }

        try serverEnd.sendControl(.attachReady)
        try await waitUntil { session.isReady }

        XCTAssertTrue(session.panes[paneA]?.readViewportText().contains("HELLO_ACTIVE_PANE") == true)
        XCTAssertTrue(session.panes[paneB]?.readViewportText().contains("HELLO_OFFSCREEN_PANE") == true)

        session.detachAndClose()
    }

    @MainActor
    func testWorkspaceTspChunkReassemblyAndActiveOnlyRenderedAck() async throws {
        let serverEnd = try SocketPairHarness()
        let host = MuxPeerHost(id: "peer-2", name: "TSP Mac", addrs: [], sshHost: nil)
        let tabID = MuxTabID(rawValue: UUID())
        let windowID = MuxWindowID(rawValue: UUID())
        let paneA = MuxPaneID(rawValue: UUID())
        let paneB = MuxPaneID(rawValue: UUID())
        let manifest = MuxWorkspaceManifest(
            windows: [
                MuxWindowManifest(
                    id: windowID,
                    frame: MuxRect(x: 0, y: 0, width: 800, height: 600),
                    tabs: [
                        MuxTabManifest(
                            id: tabID,
                            customTitle: "omp",
                            root: .split(axis: .sideBySide, firstFraction: 0.5, first: .pane(paneA), second: .pane(paneB)),
                            focusedPaneID: paneA,
                            zoomedPaneID: nil
                        ),
                    ],
                    selectedTabID: tabID
                ),
            ],
            activeWindowID: windowID
        )

        let client = MuxClient(peer: host)
        client.peerDialer = { _ in serverEnd.clientDialResult() }
        let session = IosWorkspaceSession(host: host, initialTabID: tabID, initialPaneID: paneA, client: client)
        session.connect()

        _ = try await serverEnd.readControl() // clientHello
        try serverEnd.sendControl(.serverHello(major: MuxProtocolVersion.major, instance: UUID(), build: "test", capabilities: nil))
        _ = try await serverEnd.readControl() // attach
        try serverEnd.sendControl(.attachManifest(manifest, revision: 1))
        try serverEnd.sendControl(.attachReady)
        try await waitUntil { session.isReady }

        // Drain initial focus/visibility messages.
        try await serverEnd.drainMessages(count: 4)

        // Feed chunked TSP open+frame (using canonical TSP wire array ops) to both active paneA and off-screen paneB.
        let openPayload = Data(#"o;{"id":"main","mode":"screen","listen":true,"title":"omp"}"#.utf8)
        let framePayload = Data(#"f;{"sf":"main","s":1,"ops":[["add","ed","main",null,{"id":"ed","k":"editor","p":{"text":""}}]]}"#.utf8)

        for paneID in [paneA, paneB] {
            try serverEnd.sendControl(.tspApplied(MuxTspApplied(
                paneID: paneID, surfaceID: nil, incarnation: nil, producerSequence: nil,
                updateSequence: 0, offset: 0, final: true, transient: false,
                payload: Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8),
                reset: nil, removedBlobIDs: nil
            )))
            let splitAt = openPayload.count / 2
            try serverEnd.sendControl(.tspApplied(MuxTspApplied(
                paneID: paneID, surfaceID: "main", incarnation: 1, producerSequence: nil,
                updateSequence: 1, offset: 0, final: false, transient: false,
                payload: openPayload.prefix(splitAt), reset: nil, removedBlobIDs: nil
            )))
            try serverEnd.sendControl(.tspApplied(MuxTspApplied(
                paneID: paneID, surfaceID: "main", incarnation: 1, producerSequence: nil,
                updateSequence: 1, offset: splitAt, final: true, transient: false,
                payload: openPayload.dropFirst(splitAt), reset: nil, removedBlobIDs: nil
            )))
            try serverEnd.sendControl(.tspApplied(MuxTspApplied(
                paneID: paneID, surfaceID: "main", incarnation: 1, producerSequence: 1,
                updateSequence: 2, offset: 0, final: true, transient: false,
                payload: framePayload, reset: nil, removedBlobIDs: nil
            )))
        }

        try await waitUntil {
            session.panes[paneA]?.tspSession.activeSurface?.document.node("ed") != nil
                && session.panes[paneB]?.tspSession.activeSurface?.document.node("ed") != nil
        }

        // Calling didDrawFrame on off-screen paneB must NOT send MuxTspRendered.
        session.panes[paneB]?.tspSession.didDrawFrame(
            cols: 80, cellW: 8, cellH: 16, consumedTransients: false,
            presentedSurfaceID: "main", presentedIncarnation: 1, presentedSequence: 2
        )

        // Calling didDrawFrame on active paneA with presentedSequence == 1 must acknowledge 1 (not 2).
        session.panes[paneA]?.tspSession.didDrawFrame(
            cols: 80, cellW: 8, cellH: 16, consumedTransients: false,
            presentedSurfaceID: "main", presentedIncarnation: 1, presentedSequence: 1
        )
        let rendered = try await serverEnd.readControl()
        guard case .tspRendered(let ack) = rendered else {
            XCTFail("Expected tspRendered for active pane, got \(rendered)")
            return
        }
        XCTAssertEqual(ack.paneID, paneA)
        XCTAssertEqual(ack.surfaceID, "main")
        XCTAssertEqual(ack.incarnation, 1)
        XCTAssertEqual(ack.updateSequence, 1)

        // Verify rapid composer edits coalesce one-in-flight and hold CR (0x0D) until echoes land.
        let model = try XCTUnwrap(session.panes[paneA])
        let composer = TspIosComposerCoordinator(surfaceID: "main", nodeID: "ed", session: model.tspSession)
        model.registerComposer(composer)
        composer.handleLocalChange(newText: "h", cursor: 1)
        composer.handleLocalChange(newText: "hi, include the entire output", cursor: 29)
        composer.submit()

        func sendEditorEcho(_ text: String, seq: Int) throws {
            try serverEnd.sendControl(.tspApplied(MuxTspApplied(
                paneID: paneA, surfaceID: "main", incarnation: 1, producerSequence: seq,
                updateSequence: UInt64(seq + 1), offset: 0, final: true, transient: false,
                payload: Data(#"f;{"sf":"main","s":\#(seq),"ops":[["set","ed",{"text":"\#(text)"}]]}"#.utf8),
                reset: nil, removedBlobIDs: nil
            )))
        }

        // First message must be the first ev:edit ("h"), NOT CR.
        let firstEditFrame = try await serverEnd.readRawFrame()
        XCTAssertEqual(MuxFrameTag(rawValue: firstEditFrame.tag), .control)
        let firstMsg = try MuxFrameEncoder.decodeControl(firstEditFrame.payload)
        guard case .tspInteraction(let edit1) = firstMsg else {
            XCTFail("Expected first tspInteraction edit, got \(firstMsg)")
            return
        }
        XCTAssertTrue(String(decoding: edit1.payload, as: UTF8.self).contains(#""text":"h""#))

        // The mux echo must flush the rest of the draft without any SwiftUI update.
        try sendEditorEcho("h", seq: 2)
        let secondMsg = try await serverEnd.readControl()
        guard case .tspInteraction(let edit2) = secondMsg else {
            XCTFail("Expected second coalesced tspInteraction edit, got \(secondMsg)")
            return
        }
        XCTAssertTrue(String(decoding: edit2.payload, as: UTF8.self).contains(#""text":"i, include the entire output""#))

        // Only the complete echo may release the held Submit CR (0x0D) as paneInput.
        try sendEditorEcho("hi, include the entire output", seq: 3)
        let crFrame = try await serverEnd.readRawFrame()
        XCTAssertEqual(MuxFrameTag(rawValue: crFrame.tag), .paneInput)
        let (_, _, crBytes) = try MuxFrameEncoder.decodePaneBytes(crFrame.payload)
        XCTAssertEqual(crBytes, Data([0x0D]))

        session.detachAndClose()
    }

    @MainActor
    func testMuxClientResumeChangedInstanceAndDisplacedBackground() async throws {
        let host = MuxPeerHost(id: "peer-3", name: "Resume Mac", addrs: [], sshHost: nil)
        let instance1 = UUID()
        let instance2 = UUID()

        var harnesses: [SocketPairHarness] = []
        let client = MuxClient(peer: host)
        let delegate = RecordingMuxDelegate()
        client.delegate = delegate
        client.peerDialer = { _ in
            let h = try SocketPairHarness()
            harnesses.append(h)
            return h.clientDialResult()
        }

        // 1. Initial explicit connect uses .newOrReplace.
        client.connect(allowTakeover: true)
        let h1 = try XCTUnwrap(harnesses.last)
        _ = try await h1.readControl() // clientHello
        try h1.sendControl(.serverHello(major: MuxProtocolVersion.major, instance: instance1, build: "test", capabilities: nil))
        let attach1 = try await h1.readControl()
        guard case .attach(let kind1, let token1) = attach1 else {
            XCTFail("Expected attach, got \(attach1)")
            return
        }
        XCTAssertEqual(kind1, .newOrReplace)
        try h1.sendControl(.attachManifest(.empty, revision: 1))
        try h1.sendControl(.attachReady)
        try await waitUntil {
            if case .attached(instance1) = client.state { return true }
            return false
        }

        // 2. Background -> foreground with SAME instance sends .resume with same token.
        client.disconnectForBackground()
        client.resumeFromBackground()
        let h2 = try XCTUnwrap(harnesses.last)
        _ = try await h2.readControl() // clientHello
        try h2.sendControl(.serverHello(major: MuxProtocolVersion.major, instance: instance1, build: "test", capabilities: nil))
        let attach2 = try await h2.readControl()
        guard case .attach(let kind2, let token2) = attach2 else {
            XCTFail("Expected resume attach, got \(attach2)")
            return
        }
        XCTAssertEqual(kind2, .resume)
        XCTAssertEqual(token2, token1)
        try h2.sendControl(.attachManifest(.empty, revision: 1))
        try h2.sendControl(.attachReady)
        try await waitUntil {
            if case .attached(instance1) = client.state { return true }
            return false
        }

        // 3. Background -> foreground with CHANGED serverInstance transitions to .displaced (never .newOrReplace).
        client.disconnectForBackground()
        client.resumeFromBackground()
        let h3 = try XCTUnwrap(harnesses.last)
        _ = try await h3.readControl() // clientHello
        try h3.sendControl(.serverHello(major: MuxProtocolVersion.major, instance: instance2, build: "test", capabilities: nil))
        try await waitUntil { client.state == .displaced }
        XCTAssertEqual(delegate.displacedCount, 1)

        // 4. Already .displaced session stays .displaced across background -> foreground, and reattach() works.
        client.disconnectForBackground()
        XCTAssertEqual(client.state, .displaced)
        let dialCountBeforeResume = harnesses.count
        client.resumeFromBackground()
        XCTAssertEqual(client.state, .displaced)
        XCTAssertEqual(harnesses.count, dialCountBeforeResume)

        client.reattach()
        let h4 = try XCTUnwrap(harnesses.last)
        _ = try await h4.readControl() // clientHello
        try h4.sendControl(.serverHello(major: MuxProtocolVersion.major, instance: instance2, build: "test", capabilities: nil))
        let attach4 = try await h4.readControl()
        guard case .attach(let kind4, _) = attach4 else {
            XCTFail("Expected newOrReplace on reattach, got \(attach4)")
            return
        }
        XCTAssertEqual(kind4, .newOrReplace)
        client.disconnectPermanently()
    }

    @MainActor
    func testSafeAndBracketedPasteEncoding() {
        let pane = IosPaneModel(id: MuxPaneID(rawValue: UUID()))
        // Bracketed paste off by default: multiline paste requires confirmation.
        XCTAssertFalse(pane.isBracketedPasteEnabled)
        XCTAssertEqual(pane.encodePaste("rm -rf /\n", allowUnsafe: false), .requiresConfirmation)

        // When explicitly confirmed, it encodes (still never raw fallback).
        if case .encoded(let confirmed) = pane.encodePaste("echo hi\n", allowUnsafe: true) {
            XCTAssertEqual(confirmed, Data("echo hi\r".utf8))
        } else {
            XCTFail("Expected encoded output when allowUnsafe is true")
        }

        // Enable DEC mode 2004 (bracketed paste) via VT stream.
        pane.applyLiveDisplay(Data("\u{1B}[?2004h".utf8))
        XCTAssertTrue(pane.isBracketedPasteEnabled)
        if case .encoded(let bracketed) = pane.encodePaste("line1\nline2\n", allowUnsafe: false) {
            let text = String(decoding: bracketed, as: UTF8.self)
            XCTAssertTrue(text.hasPrefix("\u{1B}[200~"), "Expected bracketed paste start, got \(text.debugDescription)")
            XCTAssertTrue(text.hasSuffix("\u{1B}[201~"), "Expected bracketed paste end, got \(text.debugDescription)")
        } else {
            XCTFail("Expected bracketed paste to encode without confirmation")
        }
    }

    @MainActor
    func testComposerPreservesDraftAndSelectionAcrossDelayedAndConflictingEchoes() {
        var sentRawPty: [Data] = []
        let session = makeNativeComposerSession { sentRawPty.append($0) }
        var sentEvents: [String] = []
        session.onMirrorInteraction = { _, _, payload in
            sentEvents.append(String(decoding: payload, as: UTF8.self))
        }
        let composer = TspIosComposerCoordinator(surfaceID: "main", nodeID: "ed", session: session)
        let textView = UITextView()
        composer.textView = textView
        textView.text = "deploy"
        composer.textViewDidChange(textView)

        let draft = "deploy after running the tests"
        textView.text = draft
        textView.selectedRange = NSRange(location: 7, length: 5)
        composer.submit()
        composer.retryPendingEdit()

        // The original edit made it through despite the timeout. Its late echo, and then
        // an unexpected intermediate editor state, must not overwrite UIKit or release CR.
        composer.applyProgramText("deploy")
        XCTAssertTrue(sentEvents.last?.contains(#""text":" after running the tests""#) == true)
        composer.applyProgramText("deploy after")
        XCTAssertTrue(sentEvents.last?.contains(#""text":" running the tests""#) == true)
        XCTAssertEqual(textView.text, draft)
        XCTAssertEqual(textView.selectedRange, NSRange(location: 7, length: 5))
        XCTAssertTrue(sentRawPty.isEmpty)

        composer.applyProgramText(draft)
        XCTAssertEqual(sentRawPty, [Data([0x0D])])
    }

    @MainActor
    func testAskOptionAndPickerInteractionContracts() {
        var emittedPayloads: [String] = []
        let session = TspSession(role: .mirror) { _ in }
        session.onMirrorInteraction = { _, _, payload in
            emittedPayloads.append(String(decoding: payload, as: UTF8.self))
        }
        session.handleAppliedPayload(TspAppliedUpdate(
            payload: Data(#"o;{"id":"main","mode":"screen","listen":true,"title":"omp"}"#.utf8),
            surfaceID: "main", incarnation: 1, producerSequence: nil,
            updateSequence: 1, transient: false
        ))
        XCTAssertNotNil(session.activeSurface)
        session.handleAppliedPayload(TspAppliedUpdate(
            payload: Data(#"""
            f;{"sf":"main","s":1,"ops":[
              ["add","ask_list","main",null,{"id":"ask_list","k":"list","p":{"selected":"opt_b"}}],
              ["add","opt_a","ask_list",null,{"id":"opt_a","k":"item","p":{"role":"omp.ask.check","label":"Option A","value":"Recommended"}}],
              ["add","pick","main",null,{"id":"pick","k":"picker","p":{
                "title":"Sessions",
                "selected":"s1",
                "items":[{"id":"s1","label":"First"},{"id":"s2","label":"Second"}],
                "confirm":{"text":"Delete session?","label":"Delete","act":"delete_confirm"},
                "actions":[{"id":"new_session","label":"New","primary":true}]
              }}]
            ]}
            """#.utf8),
            surfaceID: "main", incarnation: 1, producerSequence: 1,
            updateSequence: 2, transient: false
        ))

        guard let surface = session.activeSurface,
              let optNode = surface.document.node("opt_a"),
              let pickerNode = surface.document.node("pick") else {
            XCTFail("Expected ask option and picker nodes")
            return
        }

        // Ask option must send node ID ("opt_a"), NOT display tag ("Recommended").
        TspIosInteractions.askOptionSelect(node: optNode, document: surface.document, surfaceID: "main", session: session)
        XCTAssertEqual(emittedPayloads.count, 1)
        XCTAssertTrue(emittedPayloads[0].contains(#""ev":"select""#))
        XCTAssertTrue(emittedPayloads[0].contains(#""id":"ask_list""#))
        XCTAssertTrue(emittedPayloads[0].contains(#""item":"opt_a""#))
        XCTAssertFalse(emittedPayloads[0].contains("Recommended"))

        // Picker tap on unselected item ("s2") sends select ONLY (not activate).
        TspIosInteractions.pickerTap(itemID: .string("s2"), node: pickerNode, surfaceID: "main", session: session)
        XCTAssertEqual(emittedPayloads.count, 2)
        XCTAssertTrue(emittedPayloads[1].contains(#""ev":"select""#))
        XCTAssertTrue(emittedPayloads[1].contains(#""item":"s2""#))

        // Picker confirm, footer action, and close action emit their exact action IDs.
        TspIosInteractions.pickerConfirm(node: pickerNode, surfaceID: "main", session: session)
        TspIosInteractions.pickerFooterAction(actID: "new_session", node: pickerNode, surfaceID: "main", session: session)
        TspIosInteractions.pickerClose(node: pickerNode, surfaceID: "main", session: session)

        // Picker with explicit esc-bound action uses that action id on Close.
        session.handleAppliedPayload(TspAppliedUpdate(
            payload: Data(#"""
            f;{"sf":"main","s":2,"ops":[
              ["add","pick_esc","main",null,{"id":"pick_esc","k":"picker","p":{"actions":[{"id":"dismiss_modal","label":"Dismiss","keys":["esc"]}]}}]
            ]}
            """#.utf8),
            updateSequence: 2,
            transient: false
        ))
        if let escPicker = surface.document.node("pick_esc") {
            TspIosInteractions.pickerClose(node: escPicker, surfaceID: "main", session: session)
        } else {
            XCTFail("Expected pick_esc node")
        }

        XCTAssertEqual(emittedPayloads.count, 6)
        XCTAssertTrue(emittedPayloads[2].contains(#""act":"delete_confirm""#))
        XCTAssertTrue(emittedPayloads[3].contains(#""act":"new_session""#))
        XCTAssertTrue(emittedPayloads[4].contains(#""ev":"action""#) && emittedPayloads[4].contains(#""act":"close""#))
        XCTAssertTrue(emittedPayloads[5].contains(#""ev":"action""#) && emittedPayloads[5].contains(#""act":"dismiss_modal""#))
    }

    @MainActor
    func testServerDrivenActivePaneRemovalUpdatesFocusAndVisibility() async throws {
        let serverEnd = try SocketPairHarness()
        let host = MuxPeerHost(id: "peer-4", name: "Sync Mac", addrs: [], sshHost: nil)
        let tabID = MuxTabID(rawValue: UUID())
        let windowID = MuxWindowID(rawValue: UUID())
        let paneA = MuxPaneID(rawValue: UUID())
        let paneB = MuxPaneID(rawValue: UUID())

        let initialManifest = MuxWorkspaceManifest(
            windows: [
                MuxWindowManifest(
                    id: windowID,
                    frame: MuxRect(x: 0, y: 0, width: 800, height: 600),
                    tabs: [
                        MuxTabManifest(
                            id: tabID,
                            customTitle: "Split",
                            root: .split(axis: .sideBySide, firstFraction: 0.5, first: .pane(paneA), second: .pane(paneB)),
                            focusedPaneID: paneA,
                            zoomedPaneID: nil
                        ),
                    ],
                    selectedTabID: tabID
                ),
            ],
            activeWindowID: windowID
        )

        let client = MuxClient(peer: host)
        client.peerDialer = { _ in serverEnd.clientDialResult() }
        let session = IosWorkspaceSession(host: host, initialTabID: tabID, initialPaneID: paneA, client: client)
        session.connect()

        _ = try await serverEnd.readControl() // clientHello
        try serverEnd.sendControl(.serverHello(major: MuxProtocolVersion.major, instance: UUID(), build: "test", capabilities: nil))
        _ = try await serverEnd.readControl() // attach
        try serverEnd.sendControl(.attachManifest(initialManifest, revision: 1))
        try serverEnd.sendControl(.attachReady)
        try await waitUntil { session.isReady }
        try await serverEnd.drainMessages(count: 4)

        // Server removes active paneA via workspaceSync, leaving paneB.
        let updatedManifest = MuxWorkspaceManifest(
            windows: [
                MuxWindowManifest(
                    id: windowID,
                    frame: MuxRect(x: 0, y: 0, width: 800, height: 600),
                    tabs: [
                        MuxTabManifest(
                            id: tabID,
                            customTitle: "Split",
                            root: .pane(paneB),
                            focusedPaneID: paneB,
                            zoomedPaneID: nil
                        ),
                    ],
                    selectedTabID: tabID
                ),
            ],
            activeWindowID: windowID
        )
        try serverEnd.sendControl(.workspaceSync(manifest: updatedManifest, revision: 2, requestFocus: nil))
        try await waitUntil { session.activePaneID == paneB }

        let msg1 = try await serverEnd.readControl()
        let msg2 = try await serverEnd.readControl()
        if case .paneFocus(let focusPane, let focused) = msg1 {
            XCTAssertEqual(focusPane, paneB)
            XCTAssertTrue(focused)
        } else {
            XCTFail("Expected paneFocus for replacement pane, got \(msg1)")
        }
        if case .paneVisibility(let visPane, let visible) = msg2 {
            XCTAssertEqual(visPane, paneB)
            XCTAssertTrue(visible)
        } else {
            XCTFail("Expected paneVisibility for replacement pane, got \(msg2)")
        }

        session.detachAndClose()
    }

    @MainActor
    func testControlBrowserProjectTabsTitleFallbackAndMultiWindow() {
        let win1 = MuxWindowID(rawValue: UUID())
        let win2 = MuxWindowID(rawValue: UUID())
        let tab1 = MuxTabID(rawValue: UUID())
        let tab2 = MuxTabID(rawValue: UUID())
        let tab3 = MuxTabID(rawValue: UUID())
        let p1 = MuxPaneID(rawValue: UUID())
        let p2 = MuxPaneID(rawValue: UUID())
        let p3 = MuxPaneID(rawValue: UUID())

        let manifest = MuxWorkspaceManifest(
            windows: [
                MuxWindowManifest(
                    id: win1,
                    frame: MuxRect(x: 0, y: 0, width: 800, height: 600),
                    tabs: [
                        MuxTabManifest(id: tab1, customTitle: "Custom", root: .pane(p1), focusedPaneID: p1, zoomedPaneID: nil),
                        MuxTabManifest(id: tab2, customTitle: nil, root: .pane(p2), focusedPaneID: p2, zoomedPaneID: nil),
                    ],
                    selectedTabID: tab1
                ),
                MuxWindowManifest(
                    id: win2,
                    frame: MuxRect(x: 0, y: 0, width: 800, height: 600),
                    tabs: [
                        MuxTabManifest(id: tab3, customTitle: nil, root: .pane(p3), focusedPaneID: p3, zoomedPaneID: nil),
                    ],
                    selectedTabID: tab3
                ),
            ],
            activeWindowID: win1
        )
        let panes = [
            MuxPaneSummary(paneID: p1, title: "zsh", workingDirectory: nil, executableBasename: "zsh", foregroundPID: nil, size: .initial, exitedStatus: nil, keepOpen: false, atPrompt: true, lastOutputAgeMs: 0),
            MuxPaneSummary(paneID: p2, title: "   ", workingDirectory: nil, executableBasename: "omp", foregroundPID: nil, size: .initial, exitedStatus: nil, keepOpen: false, atPrompt: true, lastOutputAgeMs: 0),
            MuxPaneSummary(paneID: p3, title: "", workingDirectory: nil, executableBasename: nil, foregroundPID: nil, size: .initial, exitedStatus: nil, keepOpen: false, atPrompt: true, lastOutputAgeMs: 0),
        ]

        let projected = MuxControlBrowser.projectTabs(manifest: manifest, panes: panes)
        XCTAssertEqual(projected.count, 3)
        XCTAssertEqual(projected[0].title, "Custom")
        XCTAssertEqual(projected[1].title, "omp")
        XCTAssertEqual(projected[2].title, "Terminal")
    }

    @MainActor
    func testTspRegionLayoutAndStyledSpanTextValue() {
        let session = TspSession(role: .mirror) { _ in }
        session.handleAppliedPayload(TspAppliedUpdate(
            payload: Data(#"o;{"id":"omp","mode":"screen","listen":true,"title":"omp"}"#.utf8),
            surfaceID: "omp", incarnation: 1, producerSequence: nil,
            updateSequence: 1, transient: false
        ))
        XCTAssertNotNil(session.activeSurface)
        session.handleAppliedPayload(TspAppliedUpdate(
            payload: Data(#"""
            f;{"sf":"omp","s":1,"ops":[
              ["add","main","omp",null,{"id":"main","k":"col","p":{}}],
              ["add","dock","omp",null,{"id":"dock","k":"col","p":{}}],
              ["add","layer","omp",null,{"id":"layer","k":"col","p":{}}],
              ["add","msg1","main",null,{"id":"msg1","k":"text","p":{"text":[{"t":"Hello ","s":""},{"t":"world","s":"b"}]}}],
              ["add","ask_ed","main",null,{"id":"ask_ed","k":"editor","p":{"text":""}}],
              ["add","composer","dock",null,{"id":"composer","k":"editor","p":{"text":""}}],
              ["add","picker1","layer",null,{"id":"picker1","k":"picker","p":{"title":"Pick"}}],
              ["add","toast1","layer",null,{"id":"toast1","k":"toast","p":{"text":"Saved"}}]
            ]}
            """#.utf8),
            surfaceID: "omp", incarnation: 1, producerSequence: 1,
            updateSequence: 2, transient: false
        ))

        guard let doc = session.activeSurface?.document else {
            XCTFail("Expected active surface document")
            return
        }
        let regions = TspIosSurfaceView.layoutRegions(in: doc)
        XCTAssertEqual(regions.scrollIDs, ["msg1", "ask_ed"])
        XCTAssertEqual(regions.dockIDs, ["composer"])
        XCTAssertEqual(regions.overlayIDs, ["picker1"])
        XCTAssertEqual(regions.toastIDs, ["toast1"])
        XCTAssertEqual(doc.node("msg1")?.props["text"]?.textValue, "Hello world")
    }

    @MainActor
    func testMuxClientFailedStateStaysFailedAcrossBackgroundAndAllowsRetry() {
        let host = MuxPeerHost(id: "peer-5", name: "Retry Mac", addrs: [], sshHost: nil)
        var dialCount = 0
        let client = MuxClient(peer: host)
        client.peerDialer = { _ in
            dialCount += 1
            throw CtermNetError.denied("device revoked")
        }

        client.connect(allowTakeover: true)
        XCTAssertEqual(dialCount, 1)
        if case .failed = client.state {
            // Expected.
        } else {
            XCTFail("Expected .failed state, got \(client.state)")
        }

        // Background -> foreground while .failed must NOT attempt resume or transition to .displaced.
        client.disconnectForBackground()
        client.resumeFromBackground()
        XCTAssertEqual(dialCount, 1)
        if case .failed = client.state {
            // Expected.
        } else {
            XCTFail("Expected .failed state to remain intact, got \(client.state)")
        }

        // Explicit disconnectForRetry + connect must allow retrying.
        client.disconnectForRetry(reason: "terminal error")
        client.connect(allowTakeover: true)
        XCTAssertEqual(dialCount, 2)
    }

    @MainActor
    func testJoinSwarmControllerPublishesCommittedJoinEvenWhenCancelledMidCommit() async {
        let committedStatus = SwarmStatus(
            stale: false,
            swarm_id: "swarm-committed",
            epoch: 2,
            self_id: "ios-self",
            servers: []
        )

        // Case 1: Join commits on disk during cancellation settlement -> single owner publishes onJoined.
        var published: [SwarmStatus] = []
        let controller = JoinSwarmController { _, _ in
            // Simulate in-flight commit that finishes even after task cancellation.
            try? await Task.sleep(for: .milliseconds(30))
            return committedStatus
        }
        controller.startJoin(code: "cterm://pair?v=2", label: "iPhone") { status in
            published.append(status)
        }
        XCTAssertTrue(controller.isJoining)
        controller.cancelJoin()
        XCTAssertTrue(controller.isCancelling)
        await controller.waitForSettlement()
        XCTAssertFalse(controller.isJoining)
        XCTAssertFalse(controller.isCancelling)
        XCTAssertNil(controller.errorMessage)
        XCTAssertEqual(published.count, 1)
        XCTAssertEqual(published.first?.swarm_id, "swarm-committed")

        // Case 2: Cancelled before commit -> no error and no join published.
        var published2: [SwarmStatus] = []
        let controller2 = JoinSwarmController { _, _ in
            throw CtermNetError.cancelled
        }
        controller2.startJoin(code: "cterm://pair?v=2", label: "iPhone") { status in
            published2.append(status)
        }
        controller2.cancelJoin()
        await controller2.waitForSettlement()
        XCTAssertFalse(controller2.isJoining)
        XCTAssertNil(controller2.errorMessage)
        XCTAssertTrue(published2.isEmpty)
    }

    @MainActor
    func testMuxClientBackgroundDuringReconnectBackoffSuppressesRedialAndResumesWithoutTakeover() async throws {
        let host = MuxPeerHost(id: "peer-backoff", name: "Backoff Mac", addrs: [], sshHost: nil)
        let instance1 = UUID()
        let client = MuxClient(peer: host)
        var dialCount = 0
        var harness1: SocketPairHarness? = try SocketPairHarness()
        let harness2 = try SocketPairHarness()
        client.peerDialer = { _ in
            dialCount += 1
            if dialCount == 1 {
                return harness1!.clientDialResult()
            } else {
                return harness2.clientDialResult()
            }
        }

        client.connect(allowTakeover: true)
        let hello1 = try await harness1!.readControl()
        guard case .clientHello = hello1 else { return XCTFail("Expected clientHello") }
        try harness1!.sendControl(.serverHello(major: MuxProtocolVersion.major, instance: instance1, build: "test", capabilities: nil))
        let attach1 = try await harness1!.readControl()
        guard case .attach(let kind1, _) = attach1 else { return XCTFail("Expected attach") }
        XCTAssertEqual(kind1, .newOrReplace)
        try harness1!.sendControl(.attachManifest(.empty, revision: 1))
        try harness1!.sendControl(.attachReady)
        try await waitUntil {
            if case .attached(instance1) = client.state { return true }
            return false
        }

        // Drop transport to trigger automatic reconnect backoff (.disconnected state with pending reconnectTask).
        harness1 = nil
        try await waitUntil {
            if case .disconnected = client.state { return true }
            return false
        }

        // Background immediately during backoff: must suspend reconnect and NOT redial in background.
        client.disconnectForBackground()
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(dialCount, 1, "Reconnect timer must not redial while backgrounded")

        // Foregrounding must start exactly one resume attempt with .resume (never takeover).
        client.resumeFromBackground()
        let hello2 = try await harness2.readControl()
        guard case .clientHello = hello2 else { return XCTFail("Expected clientHello on resume") }
        try harness2.sendControl(.serverHello(major: MuxProtocolVersion.major, instance: instance1, build: "test", capabilities: nil))
        let attach2 = try await harness2.readControl()
        guard case .attach(let kind2, _) = attach2 else { return XCTFail("Expected attach on resume") }
        XCTAssertEqual(kind2, .resume)
        XCTAssertEqual(dialCount, 2)
        client.disconnectPermanently()
    }

    @MainActor
    func testComposerUTF16EditPreservesSurrogatePairsAndCursor() {
        func applyUTF16Edit(old: String, edit: (from: Int, to: Int, text: String)) -> String {
            let oldNS = old as NSString
            let prefix = oldNS.substring(to: edit.from)
            let suffix = oldNS.substring(from: edit.to)
            return prefix + edit.text + suffix
        }

        // Shared high surrogate: 😀 (D83D DE00) -> 😁 (D83D DE01)
        let e1 = TspIosComposerCoordinator.computeUTF16Edit(old: "😀", new: "😁")
        XCTAssertEqual(e1.from, 0)
        XCTAssertEqual(e1.to, 2)
        XCTAssertEqual(e1.text, "😁")
        XCTAssertEqual(applyUTF16Edit(old: "😀", edit: e1), "😁")

        // Shared low surrogate: U+1F600 (D83D DE00) -> U+1FA00 (D83E DE00)
        let e2 = TspIosComposerCoordinator.computeUTF16Edit(old: "\u{1F600}", new: "\u{1FA00}")
        XCTAssertEqual(e2.from, 0)
        XCTAssertEqual(e2.to, 2)
        XCTAssertEqual(e2.text, "\u{1FA00}")
        XCTAssertEqual(applyUTF16Edit(old: "\u{1F600}", edit: e2), "\u{1FA00}")

        // Embedded emoji replacement preserves surrounding UTF-16 offsets
        let e3 = TspIosComposerCoordinator.computeUTF16Edit(old: "hi 😀!", new: "hi 😁!")
        XCTAssertEqual(e3.from, 3)
        XCTAssertEqual(e3.to, 5)
        XCTAssertEqual(e3.text, "😁")
        XCTAssertEqual(applyUTF16Edit(old: "hi 😀!", edit: e3), "hi 😁!")
    }

    @MainActor
    func testTspInitialPresentationWithPendingScrollAndUnanchoredReveal() throws {
        let session = TspSession(role: .mirror, writePty: { _ in })
        var acks: [(UInt64, Bool)] = []
        session.onRendered = { (_: String, _: UInt64, seq: UInt64, consumed: Bool) in
            acks.append((seq, consumed))
        }

        // Open surface and apply frame with pending scroll("top") BEFORE first presentation.
        session.handleAppliedPayload(TspAppliedUpdate(
            payload: Data(#"o;{"id":"main","mode":"screen","listen":true,"title":"omp"}"#.utf8),
            surfaceID: "main", incarnation: 1, producerSequence: nil,
            updateSequence: 1, transient: false
        ))
        session.handleAppliedPayload(TspAppliedUpdate(
            payload: Data(#"""
            f;{"sf":"main","s":1,"ops":[
              ["add","main","main",null,{"id":"main","k":"col","p":{}}],
              ["add","m1","main",null,{"id":"m1","k":"text","p":{"text":"Hello"}}],
              ["add","dock","main",null,{"id":"dock","k":"col","p":{}}],
              ["add","d1","dock",null,{"id":"d1","k":"text","p":{"text":"Docked"}}],
              ["scroll","main","top"]
            ]}
            """#.utf8),
            surfaceID: "main", incarnation: 1, producerSequence: 1,
            updateSequence: 2, transient: false
        ))

        guard let surface = session.activeSurface else {
            return XCTFail("Expected active surface")
        }
        let layout = TspIosSurfaceView.layoutRegions(in: surface.document)
        let initialTarget = TspIosSurfaceView.resolveTransientScroll(in: surface.document, layout: layout)
        XCTAssertEqual(initialTarget, .top("m1"))

        var scrolledTargets: [TspIosSurfaceView.TransientScrollTarget] = []
        let consumed1 = TspIosSurfaceView.executePresentationAndAck(
            session: session,
            surfaceID: surface.id,
            incarnation: surface.incarnation,
            sequence: surface.highestAppliedUpdateSequence,
            transientTarget: initialTarget,
            pinnedToBottom: true,
            cols: 80,
            cellW: 8,
            cellH: 17,
            performScroll: { scrolledTargets.append($0) }
        )
        XCTAssertTrue(consumed1)
        XCTAssertEqual(scrolledTargets, [.top("m1")])
        XCTAssertEqual(acks.count, 1)
        XCTAssertEqual(acks[0].0, 2)
        XCTAssertTrue(acks[0].1, "First ack must carry consumedTransients == true for initial pending scroll")
        XCTAssertNil(surface.document.pendingScroll)

        // Apply an unrelated update AFTER scroll("top") was acknowledged: must NOT replay scroll("top").
        session.handleAppliedPayload(TspAppliedUpdate(
            payload: Data(#"f;{"sf":"main","s":2,"ops":[["add","m2","main",null,{"id":"m2","k":"text","p":{"text":"Next"}}]]}"#.utf8),
            surfaceID: "main", incarnation: 1, producerSequence: 2,
            updateSequence: 3, transient: false
        ))
        let layout2 = TspIosSurfaceView.layoutRegions(in: surface.document)
        let afterUnrelated = TspIosSurfaceView.resolveTransientScroll(in: surface.document, layout: layout2)
        XCTAssertNil(afterUnrelated, "Executed scroll must not replay on subsequent unrelated updates")
        let consumedUnrelated = TspIosSurfaceView.executePresentationAndAck(
            session: session,
            surfaceID: surface.id,
            incarnation: surface.incarnation,
            sequence: surface.highestAppliedUpdateSequence,
            transientTarget: afterUnrelated,
            pinnedToBottom: false,
            cols: 80,
            cellW: 8,
            cellH: 17,
            performScroll: { scrolledTargets.append($0) }
        )
        XCTAssertFalse(consumedUnrelated)
        XCTAssertEqual(scrolledTargets, [.top("m1")], "Unrelated update must not scroll again")

        // Now apply a reveal targeting a node NOT in scrollIDs (e.g. dock child "d1"): must NOT be marked consumed.
        session.handleAppliedPayload(TspAppliedUpdate(
            payload: Data(#"f;{"sf":"main","s":3,"ops":[["reveal","d1"]]}"#.utf8),
            surfaceID: "main", incarnation: 1, producerSequence: 3,
            updateSequence: 4, transient: false
        ))
        let unanchoredTarget = TspIosSurfaceView.resolveTransientScroll(in: surface.document, layout: layout2)
        XCTAssertNil(unanchoredTarget)
        let consumed2 = TspIosSurfaceView.executePresentationAndAck(
            session: session,
            surfaceID: surface.id,
            incarnation: surface.incarnation,
            sequence: surface.highestAppliedUpdateSequence,
            transientTarget: unanchoredTarget,
            pinnedToBottom: false,
            cols: 80,
            cellW: 8,
            cellH: 17,
            performScroll: { scrolledTargets.append($0) }
        )
        XCTAssertFalse(consumed2)
        XCTAssertEqual(acks.count, 3)
        XCTAssertEqual(acks[2].0, 4)
        XCTAssertFalse(acks[2].1, "Unanchored reveal must not be acknowledged as consumed")
    }

    @MainActor
    func testTerminalGlyphPositionsAlignToFixedCellWidthGrid() {
        let cellWidth: CGFloat = 8.0
        let run1 = GhosttyTerminalUIView.glyphPositions(startCol: 0, count: 40, cellWidth: cellWidth)
        let run2 = GhosttyTerminalUIView.glyphPositions(startCol: 40, count: 40, cellWidth: cellWidth)
        XCTAssertEqual(run1.count, 40)
        XCTAssertEqual(run1[0].x, 0.0, accuracy: 0.0001)
        XCTAssertEqual(run1[39].x, 39.0 * cellWidth, accuracy: 0.0001)
        XCTAssertEqual(run2[0].x, 40.0 * cellWidth, accuracy: 0.0001)
        XCTAssertEqual(run2[39].x, 79.0 * cellWidth, accuracy: 0.0001)
    }

    @MainActor
    func testComposerSubmitAfterRetryExhaustionResyncsAndSendsCR() {
        var emittedPty: [Data] = []
        let session = makeNativeComposerSession { emittedPty.append($0) }
        var emittedEvents: [Data] = []
        session.onMirrorInteraction = { _, _, payload in
            emittedEvents.append(payload)
        }

        let coordinator = TspIosComposerCoordinator(surfaceID: "main", nodeID: "ed", session: session)
        coordinator.applyProgramText("", cursor: 0)
        coordinator.handleLocalChange(newText: "retry me", cursor: 8)
        coordinator.submit()

        // Exhaust the retry budget without a producer echo.
        for _ in 0..<7 {
            coordinator.retryPendingEdit()
        }
        let preRetryEvents = emittedEvents.count
        XCTAssertFalse(emittedPty.contains(Data([0x0D])), "CR must not be sent while producer never echoed draft")

        // Intervening SwiftUI updateUIView with unchanged producer text must NOT overwrite recoverable draft.
        coordinator.applyProgramText("", cursor: 0)

        // User taps Send again without editing text: must re-emit ev:edit and send CR once echoed.
        coordinator.submit()
        XCTAssertGreaterThan(emittedEvents.count, preRetryEvents, "Retry submit must re-emit ev:edit")
        XCTAssertFalse(emittedPty.contains(Data([0x0D])), "CR must wait for producer echo")

        coordinator.applyProgramText("retry me", cursor: 8)
        XCTAssertTrue(emittedPty.contains(Data([0x0D])), "CR must be sent once producer echoes the resynced draft")
    }

    @MainActor
    func testRealOmpAskFixtureButtonsRowsAndSelectOnlyTabs() throws {
        var emittedPayloads: [String] = []
        let session = TspSession(role: .mirror) { _ in }
        session.onMirrorInteraction = { _, _, payload in
            emittedPayloads.append(String(decoding: payload, as: UTF8.self))
        }
        session.handleAppliedPayload(TspAppliedUpdate(
            payload: Data(#"o;{"id":"s:ask","mode":"inline","title":"omp","role":"omp.session"}"#.utf8),
            surfaceID: "s:ask", incarnation: 1, producerSequence: nil,
            updateSequence: 1, transient: false
        ))
        session.handleAppliedPayload(TspAppliedUpdate(
            payload: Data(#"""
            f;{"sf":"s:ask","s":1,"ops":[
              ["add","dock","s:ask",null,{"id":"dock","k":"col"}],
              ["add","8","dock",null,{"id":"8","k":"col","p":{"role":"omp.editor.ask","gap":"md"},"c":[
                {"id":"8.head","k":"row","p":{"role":"omp.ask.head"},"c":[{"id":"8.head/tabs","k":"tabs","p":{"role":"omp.ask.questions","active":"1","actions":{"click":"select"},"items":[
                  {"id":"0","label":[{"t":"✓ ","s":"success"},{"t":"Replay buffer?"}]},
                  {"id":"1","label":[{"t":"Tests?"}]}]}}]},
                {"id":"8.actions","k":"row","p":{"role":"omp.actions"},"c":[
                  {"id":"8.actions/hide","k":"button","p":{"role":"omp.btn","text":"Hide","actions":{"click":"hide"}}},
                  {"id":"8.actions/note","k":"row","p":{"role":"omp.btn","actions":{"click":"note"}},"c":[{"id":"8.actions/note/0","k":"text","p":{"text":"Note"}}]},
                  {"id":"8.actions/cancel","k":"button","p":{"role":"omp.btn","text":"Skip","actions":{"click":"cancel"}}},
                  {"id":"8.actions/next","k":"button","p":{"role":"omp.btn","text":"Next","tone":"accent","actions":{"click":"next"}}}]}]}]
            ]}
            """#.utf8),
            surfaceID: "s:ask", incarnation: 1, producerSequence: 1,
            updateSequence: 2, transient: false
        ))

        let surface = try XCTUnwrap(session.activeSurface)
        let nextNode = try XCTUnwrap(surface.document.node("8.actions/next"))
        let cancelNode = try XCTUnwrap(surface.document.node("8.actions/cancel"))
        let noteNode = try XCTUnwrap(surface.document.node("8.actions/note"))
        let tabsNode = try XCTUnwrap(surface.document.node("8.head/tabs"))

        TspIosInteractions.triggerButton(node: nextNode, surfaceID: "s:ask", session: session)
        TspIosInteractions.triggerButton(node: cancelNode, surfaceID: "s:ask", session: session)
        TspIosInteractions.triggerButton(node: noteNode, surfaceID: "s:ask", session: session)
        TspIosInteractions.selectTab(itemID: .string("0"), node: tabsNode, surfaceID: "s:ask", session: session)

        XCTAssertEqual(emittedPayloads.count, 4, "Tabs selection must emit select only (no activate)")
        XCTAssertTrue(emittedPayloads[0].contains(#""id":"8.actions/next""#) && emittedPayloads[0].contains(#""act":"next""#))
        XCTAssertTrue(emittedPayloads[1].contains(#""id":"8.actions/cancel""#) && emittedPayloads[1].contains(#""act":"cancel""#))
        XCTAssertTrue(emittedPayloads[2].contains(#""id":"8.actions/note""#) && emittedPayloads[2].contains(#""act":"note""#))
        XCTAssertTrue(emittedPayloads[3].contains(#""ev":"select""#) && emittedPayloads[3].contains(#""id":"8.head/tabs""#) && emittedPayloads[3].contains(#""item":"0""#))
    }

    @MainActor
    func testMuxClientDeniedSocketWithReadAndWriteErrorStaysFailedWithoutRedial() async throws {
        let host = MuxPeerHost(id: "peer-denied-rw", name: "Denied Mac", addrs: [], sshHost: nil)
        let instance1 = UUID()
        let client = MuxClient(peer: host)
        var dialCount = 0
        var denialReturned = false
        var harness1: SocketPairHarness? = try SocketPairHarness()
        client.peerDialer = { _ in
            dialCount += 1
            let base = harness1!.clientDialResult()
            return MuxClient.PeerDialResult(
                socketFD: base.socketFD,
                cancel: base.cancel,
                takeError: {
                    guard !denialReturned else { return nil }
                    denialReturned = true
                    return (denied: true, message: "device revoked from swarm")
                }
            )
        }

        client.connect(allowTakeover: true)
        _ = try await harness1!.readControl()
        try harness1!.sendControl(.serverHello(major: MuxProtocolVersion.major, instance: instance1, build: "test", capabilities: nil))
        _ = try await harness1!.readControl()
        try harness1!.sendControl(.attachManifest(.empty, revision: 1))
        try harness1!.sendControl(.attachReady)
        try await waitUntil {
            if case .attached(instance1) = client.state { return true }
            return false
        }

        // Close server end AND queue outbound writes so both read EOF and write error fire for the same socket.
        harness1 = nil
        client.sendInput(Data(repeating: 0x41, count: 1024), paneID: MuxPaneID(rawValue: UUID()))
        try await waitUntil {
            if case .failed = client.state { return true }
            return false
        }

        // Wait past reconnect backoff to ensure no stale write callback triggered a reconnect.
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(dialCount, 1, "Denied socket must stay .failed and never redial")
        if case .failed(let msg) = client.state {
            XCTAssertTrue(msg.contains("revoked"))
        } else {
            XCTFail("Expected .failed state, got \(client.state)")
        }
    }

    @MainActor
    func testHostsAndTabsControllersCancelPullToRefreshAndDropStaleLoads() async {
        let initialStatus = SwarmStatus(stale: false, swarm_id: "s1", epoch: 1, self_id: "ios", servers: [])
        let updatedStatus = SwarmStatus(stale: false, swarm_id: "s1", epoch: 2, self_id: "ios", servers: [
            SwarmServer(id: "host1", name: "Studio", addrs: [])
        ])

        var statusCallbacks: [SwarmStatus] = []
        let hostsController = HostsRefreshController(
            initialStatus: initialStatus,
            onStatusUpdated: { statusCallbacks.append($0) },
            loader: {
                try? await Task.sleep(for: .milliseconds(50))
                return .joined(updatedStatus)
            }
        )
        let pullTask = Task { await hostsController.refresh() }
        try? await Task.sleep(for: .milliseconds(10))
        hostsController.cancel()
        await pullTask.value
        XCTAssertFalse(hostsController.isRefreshing)
        XCTAssertTrue(statusCallbacks.isEmpty, "Cancelled pull-to-refresh must not publish late results")

        // Overlapping TabsLoadController loads: older slow load must not overwrite newer fast load.
        let host = MuxPeerHost(id: "host1", name: "Studio", addrs: [], sshHost: nil)
        let pOld = MuxPaneID(rawValue: UUID())
        let pNew = MuxPaneID(rawValue: UUID())
        let oldTab = HostTabSummary(id: MuxTabID(rawValue: UUID()), windowID: MuxWindowID(rawValue: UUID()), title: "Old", paneIDs: [pOld], focusedPaneID: pOld)
        let newTab = HostTabSummary(id: MuxTabID(rawValue: UUID()), windowID: MuxWindowID(rawValue: UUID()), title: "New", paneIDs: [pNew], focusedPaneID: pNew)
        var callIndex = 0
        let tabsController = TabsLoadController(host: host) {
            let idx = await MainActor.run { () -> Int in
                callIndex += 1
                return callIndex
            }
            if idx == 1 {
                try? await Task.sleep(for: .milliseconds(80))
                return [oldTab]
            } else {
                try? await Task.sleep(for: .milliseconds(10))
                return [newTab]
            }
        }
        let firstLoad = Task { await tabsController.load() }
        try? await Task.sleep(for: .milliseconds(10))
        await tabsController.load()
        _ = await firstLoad.value
        XCTAssertEqual(tabsController.tabs.map { $0.title }, ["New"], "Stale overlapping load must not overwrite newer tabs")
    }

    @MainActor
    func testNonmodalCaretMentionPickerStaysInlineAndDrivesAtToAtTildeUpdate() throws {
        var emittedEvents: [String] = []
        let session = TspSession(role: .mirror) { _ in }
        session.onMirrorInteraction = { _, _, payload in
            emittedEvents.append(String(decoding: payload, as: UTF8.self))
        }
        session.handleAppliedPayload(TspAppliedUpdate(
            payload: Data(#"o;{"id":"s:1","mode":"inline","title":"omp","role":"omp.session"}"#.utf8),
            surfaceID: "s:1", incarnation: 1, producerSequence: nil,
            updateSequence: 1, transient: false
        ))
        session.handleAppliedPayload(TspAppliedUpdate(
            payload: Data(#"""
            f;{"sf":"s:1","s":1,"ops":[
              ["add","main","s:1",null,{"id":"main","k":"col"}],
              ["add","dock","s:1",null,{"id":"dock","k":"col"}],
              ["add","layer","s:1",null,{"id":"layer","k":"col"}],
              ["add","ed","dock",null,{"id":"ed","k":"editor","p":{"text":"@","cursor":1}}],
              ["add","complete","layer",null,{"id":"complete","k":"picker","p":{"role":"omp.mention-picker","modal":false,"anchor":{"caret":"ed"},"items":[{"id":"file:cterm/","label":"cterm/"}]}}]
            ]}
            """#.utf8),
            surfaceID: "s:1", incarnation: 1, producerSequence: 1,
            updateSequence: 2, transient: false
        ))

        let surface = try XCTUnwrap(session.activeSurface)
        let layout = TspIosSurfaceView.layoutRegions(in: surface.document)
        XCTAssertEqual(layout.inlineOverlayIDs, ["complete"], "Nonmodal caret picker must render inline above dock")
        XCTAssertTrue(layout.overlayIDs.isEmpty, "Nonmodal caret picker must NOT trigger a blocking modal backdrop")

        // Composer remains interactive: editing "@" -> "@~" emits ev:edit to drive producer update.
        let composer = TspIosComposerCoordinator(surfaceID: "s:1", nodeID: "ed", session: session)
        composer.applyProgramText("@", cursor: 1)
        composer.handleLocalChange(newText: "@~", cursor: 2)
        XCTAssertEqual(emittedEvents.count, 1)
        XCTAssertTrue(emittedEvents[0].contains(#""ev":"edit""#) && emittedEvents[0].contains(#""text":"~""#))
    }

    @MainActor
    func testSupersededPresentationCallbackDoesNotClearNewerSameTargetScroll() throws {
        let session = TspSession(role: .mirror, writePty: { _ in })
        var acks: [(UInt64, Bool)] = []
        session.onRendered = { (_: String, _: UInt64, seq: UInt64, consumed: Bool) in
            acks.append((seq, consumed))
        }
        session.handleAppliedPayload(TspAppliedUpdate(
            payload: Data(#"o;{"id":"main","mode":"screen","listen":true,"title":"omp"}"#.utf8),
            surfaceID: "main", incarnation: 1, producerSequence: nil,
            updateSequence: 1, transient: false
        ))
        session.handleAppliedPayload(TspAppliedUpdate(
            payload: Data(#"""
            f;{"sf":"main","s":1,"ops":[
              ["add","main","main",null,{"id":"main","k":"col","p":{}}],
              ["add","m1","main",null,{"id":"m1","k":"text","p":{"text":"Hello"}}],
              ["scroll","main","top"]
            ]}
            """#.utf8),
            surfaceID: "main", incarnation: 1, producerSequence: 1,
            updateSequence: 2, transient: false
        ))
        // Sequence 3 arrives with a newer scroll("top") BEFORE sequence 2's presentation callback runs.
        session.handleAppliedPayload(TspAppliedUpdate(
            payload: Data(#"f;{"sf":"main","s":2,"ops":[["scroll","main","top"]]}"#.utf8),
            surfaceID: "main", incarnation: 1, producerSequence: 2,
            updateSequence: 3, transient: false
        ))

        let surface = try XCTUnwrap(session.activeSurface)
        var scrolled = 0
        // Stale callback for sequence 2 must be ignored and must NOT clear sequence 3's pendingScroll.
        let staleConsumed = TspIosSurfaceView.executePresentationAndAck(
            session: session,
            surfaceID: "main",
            incarnation: surface.incarnation,
            sequence: 2,
            transientTarget: .top("m1"),
            pinnedToBottom: false,
            cols: 80,
            cellW: 8,
            cellH: 17,
            performScroll: { _ in scrolled += 1 }
        )
        XCTAssertFalse(staleConsumed)
        XCTAssertEqual(scrolled, 0)
        XCTAssertEqual(surface.document.pendingScroll?.amount, "top")
        XCTAssertTrue(acks.isEmpty)
    }

    @MainActor
    func testExitedPaneRejectsTerminalInputAndMarksReadOnly() {
        let pane = IosPaneModel(id: MuxPaneID(rawValue: UUID()))
        var sent: [Data] = []
        pane.onSendInput = { data in
            sent.append(data)
            return true
        }
        XCTAssertFalse(pane.isExited)
        XCTAssertTrue(pane.sendTerminalInput(Data("ls\r".utf8)))
        XCTAssertEqual(sent.count, 1)

        pane.applyExit(status: 0)
        XCTAssertTrue(pane.isExited)
        XCTAssertEqual(pane.exitedStatus, 0)
        XCTAssertFalse(pane.sendTerminalInput(Data("echo hi\r".utf8)))
        XCTAssertEqual(sent.count, 1, "Exited pane must not forward input")
    }

    @MainActor
    func testComposerCoalescesRepeatedSendTapsBeforeEcho() {
        var emittedPty: [Data] = []
        let session = makeNativeComposerSession { emittedPty.append($0) }
        let composer = TspIosComposerCoordinator(surfaceID: "main", nodeID: "ed", session: session)
        composer.handleLocalChange(newText: "ship it", cursor: 7)
        // Two Send taps before the producer echoes the draft must emit only ONE CR.
        composer.submit()
        composer.submit()
        XCTAssertTrue(emittedPty.isEmpty)

        composer.applyProgramText("ship it", cursor: 7)
        XCTAssertEqual(emittedPty.filter { $0 == Data([0x0D]) }.count, 1)
    }

    @MainActor
    func testTabsLoadControllerInterruptedInitialLoadDoesNotLookEmptyAndResumes() async {
        let host = MuxPeerHost(id: "host1", name: "Studio", addrs: [], sshHost: nil)
        let p1 = MuxPaneID(rawValue: UUID())
        let tab1 = HostTabSummary(id: MuxTabID(rawValue: UUID()), windowID: MuxWindowID(rawValue: UUID()), title: "Work", paneIDs: [p1], focusedPaneID: p1)
        var attempts = 0
        let controller = TabsLoadController(host: host) {
            let n = await MainActor.run { () -> Int in
                attempts += 1
                return attempts
            }
            if n == 1 {
                try? await Task.sleep(for: .milliseconds(80))
                return []
            } else {
                return [tab1]
            }
        }

        let initialTask = Task { await controller.load() }
        try? await Task.sleep(for: .milliseconds(10))
        controller.cancel()
        _ = await initialTask.value
        XCTAssertFalse(controller.hasLoadedOnce, "Cancelled initial load must not be treated as empty loaded state")

        controller.resumeIfNeeded()
        try? await waitUntil { controller.hasLoadedOnce }
        XCTAssertEqual(controller.tabs.map { $0.title }, ["Work"])
    }

    @MainActor
    func testAppCoordinatorKeepsStartupErrorDistinctFromUnjoinedAndAllowsRetry() async {
        var shouldFail = true
        let status = SwarmStatus(stale: false, swarm_id: "s1", epoch: 1, self_id: "ios", servers: [])
        let coordinator = AppCoordinator {
            let fail = await MainActor.run { shouldFail }
            if fail {
                throw CtermNetError.io("device revoked")
            }
            return .joined(status)
        }

        await coordinator.loadInitialState()
        XCTAssertNil(coordinator.swarmState, "Startup error must stay nil, not masquerade as .unjoined")
        XCTAssertEqual(coordinator.errorMessage, "device revoked")

        shouldFail = false
        await coordinator.loadInitialState()
        if case .joined(let loaded) = coordinator.swarmState {
            XCTAssertEqual(loaded.swarm_id, "s1")
        } else {
            XCTFail("Expected .joined after retry")
        }
    }

    @MainActor
    func testComposerTypingDoYouWorkAndSubmittingWithLiveTextViewAndEcho() {
        var sentRawPty: [Data] = []
        var sentInteractions: [String] = []
        let session = TspSession(role: .mirror) { data in
            sentRawPty.append(data)
        }
        session.onMirrorInteraction = { _, _, payload in
            if let s = String(data: payload, encoding: .utf8) {
                sentInteractions.append(s)
            }
        }
        session.handleAppliedPayload(TspAppliedUpdate(
            payload: Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","undo","send"]}"#.utf8),
            surfaceID: nil, incarnation: nil, producerSequence: nil, updateSequence: 1, transient: false
        ))
        session.handleAppliedPayload(TspAppliedUpdate(
            payload: Data(#"o;{"id":"s:1","mode":"inline","title":"omp","role":"omp.session","listen":true}"#.utf8),
            surfaceID: "s:1", incarnation: 1, producerSequence: nil, updateSequence: 2, transient: false
        ))
        session.handleAppliedPayload(TspAppliedUpdate(
            payload: Data(#"""
            f;{"sf":"s:1","s":1,"ops":[
              ["add","dock","s:1",null,{"id":"dock","k":"col"}],
              ["add","ed","dock",null,{"id":"ed","k":"editor","p":{"text":"","cursor":0,"placeholder":"What are we cooking?"}}]
            ]}
            """#.utf8),
            surfaceID: "s:1", incarnation: 1, producerSequence: 1, updateSequence: 3, transient: false
        ))

        let tv = UITextView()
        let coordinator = TspIosComposerCoordinator(surfaceID: "s:1", nodeID: "ed", session: session)
        coordinator.textView = tv

        // Simulate user typing "Do you work" (including uncommitted text in UITextView before tapping Send).
        tv.text = "Do you work"
        tv.selectedRange = NSRange(location: 11, length: 0)
        coordinator.submit()

        // Must have emitted ev:edit for "Do you work" and held CR until echoed.
        XCTAssertEqual(sentInteractions.count, 1)
        XCTAssertTrue(sentInteractions[0].contains(#""ev":"edit""#))
        XCTAssertTrue(sentInteractions[0].contains(#""text":"Do you work""#))
        XCTAssertTrue(sentRawPty.isEmpty, "CR must wait until omp echoes the draft")

        // Producer echoes "Do you work" via TSP frame: subtreeVersion MUST bump on dock and ed.
        let beforeDockVersion = session.activeSurface?.document.dockNode?.subtreeVersion ?? 0
        session.handleAppliedPayload(TspAppliedUpdate(
            payload: Data(#"f;{"sf":"s:1","s":2,"ops":[["set","ed",{"text":"Do you work","cursor":11}]]}"#.utf8),
            surfaceID: "s:1", incarnation: 1, producerSequence: 2, updateSequence: 4, transient: false
        ))
        let afterDockVersion = session.activeSurface?.document.dockNode?.subtreeVersion ?? 0
        XCTAssertGreaterThan(afterDockVersion, beforeDockVersion, "dock subtreeVersion must increment so SwiftUI updates TspIosComposerView")

        let echoed = session.activeSurface?.document.node("ed")?.props["text"]?.stringValue ?? ""
        coordinator.applyProgramText(echoed, cursor: 11)
        XCTAssertEqual(sentRawPty, [Data([0x0D])], "CR must fire immediately once omp echoes the draft")
    }

    @MainActor
    func testComposerFallbackWhenNativeEditUnsupported() {
        var sentRawPty: [Data] = []
        let session = TspSession(role: .mirror) { data in
            sentRawPty.append(data)
        }
        session.handleAppliedPayload(TspAppliedUpdate(
            payload: Data(#"q;{"q":"hello","v":[1],"app":"other","features":[]}"#.utf8),
            surfaceID: nil, incarnation: nil, producerSequence: nil, updateSequence: 1, transient: false
        ))
        session.handleAppliedPayload(TspAppliedUpdate(
            payload: Data(#"o;{"id":"s:1","mode":"inline","title":"other","listen":true}"#.utf8),
            surfaceID: "s:1", incarnation: 1, producerSequence: nil, updateSequence: 2, transient: false
        ))

        let tv = UITextView()
        let coordinator = TspIosComposerCoordinator(surfaceID: "s:1", nodeID: "ed", session: session)
        coordinator.textView = tv
        tv.text = "Do you work"
        tv.selectedRange = NSRange(location: 11, length: 0)
        coordinator.submit()

        XCTAssertEqual(sentRawPty, [Data("Do you work\r".utf8)])
    }

    @MainActor
    func testSharedPaletteIconsNerdSymbolsAndSyntaxHighlighting() {
        // Shared SF Symbol icon mappings used by omp.
        for icon in ["branch", "pr", "tool.bash", "skill", "lightbulb", "context.compaction", "sparkles", "gear", "read", "write"] {
            XCTAssertNotNil(TspPalette.symbolName(forIcon: icon), "Missing SF Symbol for omp icon \(icon)")
        }
        // Nerd Font PUA codepoints mapped to SF Symbols (no tofu boxes).
        for scalar: UInt32 in [0xF0EB, 0xF03E, 0xF15C, 0xF008, 0xF023, 0xF126] {
            XCTAssertNotNil(TspPalette.nerdSymbolNames[scalar], "Missing SF Symbol for PUA scalar \(String(scalar, radix: 16))")
        }
        // Nerd Font PUA dollar/subscription glyphs normalize to plain ASCII `$`.
        XCTAssertEqual(TspIosPalette.normalizeCurrencyGlyphs("\u{F067A} 1.74"), "$1.74")
        XCTAssertEqual(TspIosPalette.normalizeCurrencyGlyphs("\u{F155} 0.18"), "$0.18")
        XCTAssertEqual(TspIosPalette.normalizeCurrencyGlyphs("\u{F067A}"), "$")
        XCTAssertEqual(TspIosPalette.normalizeCurrencyGlyphs("\u{F155}"), "$")
        XCTAssertEqual(TspIosPalette.normalizeCurrencyGlyphs("$1.74"), "$1.74")

        // Shared syntax highlighter works on iOS and linkifies bare URLs in code blocks.
        let highlighted = TspIosPalette.highlightedCode("let url = \"https://example.com/a\" // www.swift.org", lang: "swift")
        XCTAssertEqual(String(highlighted.characters), "let url = \"https://example.com/a\" // www.swift.org")
        let codeLinks = highlighted.runs.compactMap { run -> (String, String)? in
            guard let url = run.link else { return nil }
            return (String(highlighted[run.range].characters), url.absoluteString)
        }
        XCTAssertEqual(codeLinks.map(\.0), ["https://example.com/a", "www.swift.org"])
        XCTAssertEqual(codeLinks.map(\.1), ["https://example.com/a", "http://www.swift.org"])

        // Bare URLs in plain text, inline code, and markdown table cells are linkified on iOS.
        let linkified = TspIosPalette.linkifiedAttributedString("see https://fal.ai/models and [https://example.org/p]")
        let textLinks = linkified.runs.compactMap { run -> String? in run.link?.absoluteString }
        XCTAssertEqual(textLinks, ["https://fal.ai/models", "https://example.org/p"])

        let inlineCodeAttr = TspTextFormatter.inlineMarkdown("run `curl https://api.fal.ai/v1` now", sans: true, size: 13, weight: .regular, color: TspPalette.fg)
        var inlineCodeLinks: [String] = []
        inlineCodeAttr.enumerateAttribute(.link, in: NSRange(location: 0, length: inlineCodeAttr.length)) { value, _, _ in
            if let s = value as? String { inlineCodeLinks.append(s) }
            else if let u = value as? URL { inlineCodeLinks.append(u.absoluteString) }
        }
        XCTAssertEqual(inlineCodeLinks, ["https://api.fal.ai/v1"])

        // Bundled Symbols Nerd Font Mono must resolve BMP & Plane-15 PUA glyphs on iOS (never LastResort).
        func resolvedPostScriptName(_ ch: String, _ font: UIFont) -> String {
            let resolved = CTFontCreateForString(font as CTFont, ch as CFString, CFRange(location: 0, length: ch.utf16.count))
            return CTFontCopyPostScriptName(resolved) as String
        }
        let body = TspPalette.unscaledBodyFont(size: 15, weight: .medium)
        let mono = TspPalette.withNerdFallback(UIFont.monospacedSystemFont(ofSize: 13, weight: .regular))
        let sys = TspPalette.withNerdFallback(UIFont.systemFont(ofSize: 17, weight: .medium))
        for (label, font) in [("body", body), ("mono", mono), ("sys", sys)] {
            for (name, glyph) in [("BMP U+F418", "\u{F418}"), ("Plane15 U+F062C", "\u{F062C}"), ("BMP U+E62B", "\u{E62B}")] {
                let ps = resolvedPostScriptName(glyph, font)
                XCTAssertFalse(ps.localizedCaseInsensitiveContains("LastResort"), "\(label) resolved \(name) to \(ps)")
                XCTAssertEqual(ps, "SymbolsNFM", "\(label) should resolve \(name) via SymbolsNFM, got \(ps)")
            }
        }

    }

    @MainActor
    func testReconnectBootstrapPreservesActiveTspSurfaceUntilAtomicCommit() throws {
        let paneID = MuxPaneID()
        let pane = IosPaneModel(id: paneID)

        // Initial bootstrap populates TSP surface with "before".
        pane.beginBootstrap(generation: 1)
        pane.applyBootstrapReset(generation: 1)
        pane.applyBootstrapGrid(generation: 1, size: .initial)
        let openPayload = Data(#"o;{"id":"s:1","mode":"inline","title":"omp","role":"omp.session","listen":true}"#.utf8)
        let beforeFrame = Data(#"f;{"sf":"s:1","s":1,"ops":[["add","m","s:1",null,{"id":"m","k":"text","p":{"text":"before"}}]]}"#.utf8)
        pane.handleTspApplied(
            MuxTspApplied(paneID: paneID, surfaceID: "s:1", incarnation: 1, producerSequence: 0, updateSequence: 1, offset: 0, final: true, transient: false, payload: openPayload, reset: true, removedBlobIDs: nil),
            payload: openPayload
        )
        pane.handleTspApplied(
            MuxTspApplied(paneID: paneID, surfaceID: "s:1", incarnation: 1, producerSequence: 1, updateSequence: 2, offset: 0, final: true, transient: false, payload: beforeFrame, reset: nil, removedBlobIDs: nil),
            payload: beforeFrame
        )
        pane.finishBootstrapTransport(generation: 1)

        XCTAssertEqual(pane.tspSession.activeSurface?.document.node("m")?.props["text"]?.stringValue, "before")
        let revBeforeReconnect = pane.tspRevision
        let termRevBeforeReconnect = pane.terminalRevision

        // Reconnect starts generation 2: surface and previous content must remain visible (never nil/blank)
        // through reset, checkpoint, and partial TSP chunks until finishBootstrapTransport commits atomically.
        pane.beginBootstrap(generation: 2)
        pane.applyBootstrapReset(generation: 2)
        pane.applyBootstrapGrid(generation: 2, size: .initial)
        pane.applyCheckpoint(generation: 2, data: Data("hello".utf8))
        pane.handleTspApplied(
            MuxTspApplied(paneID: paneID, surfaceID: "s:1", incarnation: 2, producerSequence: 0, updateSequence: 3, offset: 0, final: true, transient: false, payload: openPayload, reset: true, removedBlobIDs: nil),
            payload: openPayload
        )
        XCTAssertNotNil(pane.tspSession.activeSurface, "Active TSP surface must not drop to nil mid-bootstrap")
        XCTAssertEqual(pane.tspSession.activeSurface?.document.node("m")?.props["text"]?.stringValue, "before")
        XCTAssertEqual(pane.tspRevision, revBeforeReconnect)
        XCTAssertEqual(pane.terminalRevision, termRevBeforeReconnect)

        let afterFrame = Data(#"f;{"sf":"s:1","s":1,"ops":[["add","m","s:1",null,{"id":"m","k":"text","p":{"text":"after"}}]]}"#.utf8)
        pane.handleTspApplied(
            MuxTspApplied(paneID: paneID, surfaceID: "s:1", incarnation: 2, producerSequence: 1, updateSequence: 4, offset: 0, final: true, transient: false, payload: afterFrame, reset: nil, removedBlobIDs: nil),
            payload: afterFrame
        )
        pane.finishBootstrapTransport(generation: 2)

        XCTAssertEqual(pane.tspSession.activeSurface?.incarnation, 2)
        XCTAssertEqual(pane.tspSession.activeSurface?.document.node("m")?.props["text"]?.stringValue, "after")
        XCTAssertGreaterThan(pane.tspRevision, revBeforeReconnect)
        XCTAssertGreaterThan(pane.terminalRevision, termRevBeforeReconnect)
    }

    @MainActor
    func testLayoutRegionsFilterSpacersAndEditorGap() throws {
        let session = TspSession(role: .mirror) { _ in }
        session.handleAppliedPayload(TspAppliedUpdate(
            payload: Data(#"o;{"id":"s:1","mode":"inline","title":"omp","role":"omp.session","listen":true}"#.utf8),
            surfaceID: "s:1", incarnation: 1, producerSequence: nil, updateSequence: 1, transient: false
        ))
        session.handleAppliedPayload(TspAppliedUpdate(
            payload: Data(#"""
            f;{"sf":"s:1","s":1,"ops":[
              ["add","main","s:1",null,{"id":"main","k":"col"}],
              ["add","dock","s:1",null,{"id":"dock","k":"col"}],
              ["add","sp1","main",null,{"id":"sp1","k":"spacer"}],
              ["add","w","main",null,{"id":"w","k":"card","p":{"role":"omp.welcome"}}],
              ["add","gap","dock",null,{"id":"gap","k":"col","p":{"role":"omp.editor-gap"}}],
              ["add","ed","dock",null,{"id":"ed","k":"col","p":{"role":"omp.editor"}}]
            ]}
            """#.utf8),
            surfaceID: "s:1", incarnation: 1, producerSequence: 1, updateSequence: 2, transient: false
        ))

        let doc = try XCTUnwrap(session.activeSurface?.document)
        let layout = TspIosSurfaceView.layoutRegions(in: doc)
        XCTAssertEqual(layout.scrollIDs, ["w"])
        XCTAssertEqual(layout.dockIDs, ["ed"])
    }

    func testControlListExchangeReportsPhaseSpecificTimeoutsAndDialError() async throws {
        let host = MuxPeerHost(id: "host-1", name: "mac-studio", addrs: [])

        // 1. Timeout before serverHello -> handshake timeout
        do {
            let harness = try SocketPairHarness()
            do {
                _ = try await MuxControlBrowser.runControlListExchange(
                    host: host,
                    fd: harness.clientFD,
                    timeoutSeconds: 0.1
                )
                XCTFail("Expected handshake timeout")
            } catch {
                XCTAssertTrue(
                    error.localizedDescription.contains("Timed out waiting for host mux handshake."),
                    "Unexpected error: \(error.localizedDescription)"
                )
            }
        }

        // 2. Timeout with pending dial error -> surfaces dial error
        do {
            let harness = try SocketPairHarness()
            do {
                _ = try await MuxControlBrowser.runControlListExchange(
                    host: host,
                    fd: harness.clientFD,
                    timeoutSeconds: 0.1,
                    takeDialError: { (denied: false, message: "host-1: no answer within 20s") }
                )
                XCTFail("Expected dial error")
            } catch {
                XCTAssertTrue(
                    error.localizedDescription.contains("host-1: no answer within 20s"),
                    "Unexpected error: \(error.localizedDescription)"
                )
            }
        }

        // 3. Timeout after controlOk (awaiting controlListResult) -> tab list timeout
        do {
            let harness = try SocketPairHarness()
            let serverTask = Task {
                _ = try await harness.readControl() // clientHello
                try harness.sendControl(.serverHello(
                    major: MuxProtocolVersion.major,
                    instance: UUID(),
                    build: "test",
                    capabilities: [MuxCapability.control]
                ))
                guard case .controlAttach(let attachID) = try await harness.readControl() else {
                    XCTFail("Expected controlAttach")
                    return
                }
                try harness.sendControl(.controlOk(requestID: attachID))
                _ = try await harness.readControl() // controlList (intentionally unanswered)
            }
            defer { serverTask.cancel() }
            do {
                _ = try await MuxControlBrowser.runControlListExchange(
                    host: host,
                    fd: harness.clientFD,
                    timeoutSeconds: 0.25
                )
                XCTFail("Expected tab list timeout")
            } catch {
                XCTAssertTrue(
                    error.localizedDescription.contains("Timed out waiting for tab list."),
                    "Unexpected error: \(error.localizedDescription)"
                )
            }
        }

        // 4. attachRejected surfaces server rejection message
        do {
            let harness = try SocketPairHarness()
            let serverTask = Task {
                _ = try await harness.readControl() // clientHello
                try harness.sendControl(.attachRejected(MuxErrorPayload(
                    code: "version",
                    message: "unsupported mux protocol"
                )))
            }
            defer { serverTask.cancel() }
            do {
                _ = try await MuxControlBrowser.runControlListExchange(
                    host: host,
                    fd: harness.clientFD,
                    timeoutSeconds: 1.0
                )
                XCTFail("Expected attachRejected error")
            } catch {
                XCTAssertTrue(
                    error.localizedDescription.contains("unsupported mux protocol"),
                    "Unexpected error: \(error.localizedDescription)"
                )
            }
        }
    }

    @MainActor
    func testControlCreateTabExchangeReturnsCreatedTab() async throws {
        let harness = try SocketPairHarness()
        let host = MuxPeerHost(id: "peer-create-tab", name: "Mac Studio", addrs: [], sshHost: nil)
        let windowID = MuxWindowID(rawValue: UUID())
        let tabID = MuxTabID(rawValue: UUID())

        let serverTask = Task {
            let hello = try await harness.readControl()
            guard case .clientHello = hello else {
                XCTFail("Expected clientHello, got \(hello)")
                return
            }
            try harness.sendControl(.serverHello(
                major: MuxProtocolVersion.major,
                instance: UUID(),
                build: "test",
                capabilities: nil
            ))

            let attach = try await harness.readControl()
            guard case .controlAttach(let attachID) = attach else {
                XCTFail("Expected controlAttach, got \(attach)")
                return
            }
            try harness.sendControl(.controlOk(requestID: attachID))

            let create = try await harness.readControl()
            guard case .controlCreateTab(let reqID, let reqWindow, let reqTitle, let launch, let focus, let subscribe, let ephemeral) = create else {
                XCTFail("Expected controlCreateTab, got \(create)")
                return
            }
            XCTAssertNil(reqWindow)
            XCTAssertEqual(reqTitle, "Build")
            XCTAssertTrue(focus)
            XCTAssertFalse(subscribe)
            XCTAssertFalse(ephemeral)
            try harness.sendControl(.controlCreateResult(
                requestID: reqID,
                windowID: windowID,
                tabID: tabID,
                paneID: launch.paneID
            ))
        }

        let created = try await MuxControlBrowser.runControlCreateTabExchange(
            host: host,
            fd: harness.clientFD,
            title: "Build",
            timeoutSeconds: 2.0
        )
        try await serverTask.value

        XCTAssertEqual(created.id, tabID)
        XCTAssertEqual(created.windowID, windowID)
        XCTAssertEqual(created.title, "Build")
        XCTAssertEqual(created.paneIDs, [created.focusedPaneID])
    }

    @MainActor
    func testTabsLoadControllerCreateTabAppendsAndSurfacesErrors() async {
        let host = MuxPeerHost(id: "peer-tabs-ctrl", name: "Dev Mac", addrs: [], sshHost: nil)
        let newTab = HostTabSummary(
            id: MuxTabID(),
            windowID: MuxWindowID(),
            title: "Terminal",
            paneIDs: [MuxPaneID()],
            focusedPaneID: MuxPaneID()
        )
        let controller = TabsLoadController(
            host: host,
            loader: { [] },
            creator: { newTab }
        )

        let created = await controller.createTab()
        XCTAssertEqual(created, newTab)
        XCTAssertEqual(controller.tabs, [newTab])
        XCTAssertTrue(controller.hasLoadedOnce)
        XCTAssertFalse(controller.isCreatingTab)
        XCTAssertNil(controller.errorMessage)

        let failing = TabsLoadController(
            host: host,
            loader: { [] },
            creator: { throw MuxPeerError.dialFailed(host: host.name, detail: "viewer unsupported") }
        )
        let failed = await failing.createTab()
        XCTAssertNil(failed)
        XCTAssertFalse(failing.isCreatingTab)
        XCTAssertTrue(failing.errorMessage?.contains("viewer unsupported") == true)
    }

    @MainActor
    func testWorkspaceSessionCreateTabCommitsAndSwitchesOnResult() async throws {
        let serverEnd = try SocketPairHarness()
        let host = MuxPeerHost(id: "peer-session-tab", name: "Session Mac", addrs: [], sshHost: nil)
        let windowID = MuxWindowID(rawValue: UUID())
        let tab1 = MuxTabID(rawValue: UUID())
        let pane1 = MuxPaneID(rawValue: UUID())
        let manifest = MuxWorkspaceManifest(
            windows: [
                MuxWindowManifest(
                    id: windowID,
                    frame: MuxRect(x: 0, y: 0, width: 800, height: 600),
                    tabs: [
                        MuxTabManifest(
                            id: tab1,
                            customTitle: "First",
                            root: .pane(pane1),
                            focusedPaneID: pane1,
                            zoomedPaneID: nil
                        ),
                    ],
                    selectedTabID: tab1
                ),
            ],
            activeWindowID: windowID
        )

        let client = MuxClient(peer: host)
        client.peerDialer = { _ in serverEnd.clientDialResult() }
        let session = IosWorkspaceSession(host: host, initialTabID: tab1, initialPaneID: pane1, client: client)
        session.connect()

        _ = try await serverEnd.readControl() // clientHello
        try serverEnd.sendControl(.serverHello(major: MuxProtocolVersion.major, instance: UUID(), build: "test", capabilities: nil))
        _ = try await serverEnd.readControl() // attach
        try serverEnd.sendControl(.attachManifest(manifest, revision: 1))
        try serverEnd.sendControl(.attachReady)
        try await waitUntil { session.isReady }

        // Drain initial focus/visibility messages from attached + ready.
        try await serverEnd.drainMessages(count: 4)

        session.createTab()
        XCTAssertTrue(session.isCreatingTab)

        let commitMsg = try await serverEnd.readControl()
        guard case .structuralCommit(let commit) = commitMsg else {
            XCTFail("Expected structuralCommit, got \(commitMsg)")
            return
        }
        XCTAssertEqual(commit.launches.count, 1)
        XCTAssertEqual(commit.launches[0].inheritWorkingDirectoryFrom, pane1)
        let createdTab = try XCTUnwrap(commit.manifest.windows.first?.tabs.last)
        XCTAssertNotEqual(createdTab.id, tab1)

        try serverEnd.sendControl(.structuralResult(
            id: commit.id,
            manifest: commit.manifest,
            error: nil,
            revision: 2
        ))
        try await waitUntil { !session.isCreatingTab && session.selectedTabID == createdTab.id }

        XCTAssertEqual(session.activePaneID, commit.launches[0].paneID)
        XCTAssertNotNil(session.panes[commit.launches[0].paneID])

        session.detachAndClose()
    }

    @MainActor
    func testPaneBubbleLabelAndHostSorting() {
        XCTAssertEqual(PanePagerView.paneBubbleLabel(for: "Terminal"), "Termi")
        XCTAssertEqual(PanePagerView.paneBubbleLabel(for: "zsh"), "zsh")
        XCTAssertEqual(PanePagerView.paneBubbleLabel(for: "\u{F0EB} omp — cterm"), "omp —")
        XCTAssertEqual(PanePagerView.paneBubbleLabel(for: "   "), "Term")

        let servers = [
            SwarmServer(id: "3", name: "zeta", addrs: []),
            SwarmServer(id: "1", name: "Alpha", addrs: []),
            SwarmServer(id: "2", name: "beta", addrs: []),
        ]
        XCTAssertEqual(HostsListView.sortedServers(servers).map(\.name), ["Alpha", "beta", "zeta"])
    }

    @MainActor
    func testWorkspaceSplitClosePaneAndAdjacentTabSwitching() async throws {
        let serverEnd = try SocketPairHarness()
        let host = MuxPeerHost(id: "peer-split", name: "Test Mac", addrs: [], sshHost: nil)
        let windowID = MuxWindowID(rawValue: UUID())
        let tab1 = MuxTabID(rawValue: UUID())
        let tab2 = MuxTabID(rawValue: UUID())
        let pane1 = MuxPaneID(rawValue: UUID())
        let pane2 = MuxPaneID(rawValue: UUID())
        let manifest = MuxWorkspaceManifest(
            windows: [
                MuxWindowManifest(
                    id: windowID,
                    frame: MuxRect(x: 0, y: 0, width: 800, height: 600),
                    tabs: [
                        MuxTabManifest(id: tab1, customTitle: "One", root: .pane(pane1), focusedPaneID: pane1, zoomedPaneID: nil),
                        MuxTabManifest(id: tab2, customTitle: "Two", root: .pane(pane2), focusedPaneID: pane2, zoomedPaneID: nil),
                    ],
                    selectedTabID: tab1
                ),
            ],
            activeWindowID: windowID
        )

        let client = MuxClient(peer: host)
        client.peerDialer = { _ in serverEnd.clientDialResult() }
        let session = IosWorkspaceSession(host: host, initialTabID: tab1, initialPaneID: pane1, client: client)
        session.connect()

        _ = try await serverEnd.readControl()
        try serverEnd.sendControl(.serverHello(major: MuxProtocolVersion.major, instance: UUID(), build: "test", capabilities: nil))
        _ = try await serverEnd.readControl()
        try serverEnd.sendControl(.attachManifest(manifest, revision: 1))
        try serverEnd.sendControl(.attachReady)
        try await waitUntil { session.isReady }

        // Drain initial focus/visibility messages.
        try await serverEnd.drainMessages(count: 8)

        // Tab navigation boundaries.
        XCTAssertFalse(session.canSelectPreviousTab)
        XCTAssertTrue(session.canSelectNextTab)
        session.selectAdjacentTab(delta: 1)
        XCTAssertEqual(session.selectedTabID, tab2)
        XCTAssertEqual(session.activePaneID, pane2)
        XCTAssertTrue(session.canSelectPreviousTab)
        XCTAssertFalse(session.canSelectNextTab)

        session.selectAdjacentTab(delta: -1)
        XCTAssertEqual(session.selectedTabID, tab1)
        XCTAssertEqual(session.activePaneID, pane1)

        func nextStructuralCommit() async throws -> MuxStructuralCommit {
            for _ in 0..<24 {
                let msg = try await serverEnd.readControl()
                if case .structuralCommit(let commit) = msg {
                    return commit
                }
            }
            XCTFail("Timed out waiting for structuralCommit")
            throw CancellationError()
        }

        // Split active pane.
        session.splitActivePane()
        XCTAssertTrue(session.isMutatingStructure)
        let splitCommit = try await nextStructuralCommit()
        XCTAssertEqual(splitCommit.launches.count, 1)
        let newPaneID = splitCommit.launches[0].paneID
        XCTAssertEqual(splitCommit.manifest.windows[0].tabs[0].root.paneIDs, [pane1, newPaneID])

        try serverEnd.sendControl(.structuralResult(
            id: splitCommit.id,
            manifest: splitCommit.manifest,
            error: nil,
            revision: 2
        ))
        try await waitUntil { !session.isMutatingStructure && session.activePaneID == newPaneID }
        XCTAssertEqual(session.currentTabPaneIDs, [pane1, newPaneID])

        // Close active pane (newPaneID) -> falls back to pane1.
        session.closeActivePane()
        XCTAssertTrue(session.isMutatingStructure)
        let closeCommit = try await nextStructuralCommit()
        XCTAssertEqual(closeCommit.destroy, [newPaneID])
        XCTAssertEqual(closeCommit.manifest.windows[0].tabs[0].root.paneIDs, [pane1])

        try serverEnd.sendControl(.structuralResult(
            id: closeCommit.id,
            manifest: closeCommit.manifest,
            error: nil,
            revision: 3
        ))
        try await waitUntil { !session.isMutatingStructure && session.activePaneID == pane1 }
        XCTAssertEqual(session.currentTabPaneIDs, [pane1])

        session.detachAndClose()
    }

    @MainActor
    func testTabsListViewEmptyStateRendersHorizontalNewTabButton() async throws {
        let host = MuxPeerHost(id: "peer-empty", name: "Mac Studio", addrs: [], sshHost: nil)
        let serverEnd = try SocketPairHarness()
        let client = MuxClient(peer: host)
        client.peerDialer = { _ in serverEnd.clientDialResult() }
        let session = IosWorkspaceSession(host: host, client: client)
        session.connect()
        _ = try await serverEnd.readControl()
        try serverEnd.sendControl(.serverHello(major: MuxProtocolVersion.major, instance: UUID(), build: "test", capabilities: nil))
        _ = try await serverEnd.readControl()
        try serverEnd.sendControl(.attachManifest(.empty, revision: 1))
        try serverEnd.sendControl(.attachReady)
        try await waitUntil { session.isReady }
        XCTAssertTrue(session.allTabs.isEmpty)

        let root = NavigationStack {
            TabsListView(host: host, session: session)
        }
        .preferredColorScheme(.dark)

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let hosting = UIHostingController(rootView: root)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = hosting
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        hosting.view.setNeedsLayout()
        hosting.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        hosting.view.layoutIfNeeded()

        // ContentUnavailableView must not be hosted inside a List (which distorts its
        // borderedProminent Label button into an elongated vertical empty pill).
        var foundCollectionOrTable = false
        func scanViews(_ view: UIView) {
            if view is UICollectionView || view is UITableView {
                foundCollectionOrTable = true
            }
            for subview in view.subviews {
                scanViews(subview)
            }
        }
        scanViews(hosting.view)
        XCTAssertFalse(foundCollectionOrTable, "Empty TabsListView should render ContentUnavailableView outside List")

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(bounds: window.bounds, format: format)
        let image = renderer.image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let cgImage = try XCTUnwrap(image.cgImage)
        let width = cgImage.width
        let height = cgImage.height
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        let ctx = try XCTUnwrap(CGContext(
            data: &rgba,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        var minX = width, maxX = -1, minY = height, maxY = -1
        for y in 200..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                let r = rgba[i], g = rgba[i + 1], b = rgba[i + 2]
                if b > 180 && r < 60 && g > 80 {
                    if x < minX { minX = x }
                    if x > maxX { maxX = x }
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                }
            }
        }
        XCTAssertGreaterThan(maxX, minX, "Expected prominent blue New Tab button in empty state")
        let buttonWidth = maxX - minX + 1
        let buttonHeight = maxY - minY + 1
        XCTAssertGreaterThan(
            buttonWidth,
            buttonHeight,
            "New Tab button should be horizontal (got \(buttonWidth)x\(buttonHeight))"
        )

        var labelPixels = 0
        for y in (minY + 4)...(maxY - 4) where y >= 0 && y < height {
            for x in (minX + 4)...(maxX - 4) where x >= 0 && x < width {
                let i = (y * width + x) * 4
                if rgba[i] > 180 && rgba[i + 1] > 180 && rgba[i + 2] > 180 {
                    labelPixels += 1
                }
            }
        }
        XCTAssertGreaterThan(labelPixels, 20, "New Tab button should render visible label/icon content")
    }

    @MainActor
    func testTerminalAsciiAfterNonAsciiGlyphsDoesNotDoubleShift() throws {
        let pane = IosPaneModel(
            id: MuxPaneID(rawValue: UUID()),
            initialSize: MuxPaneSize(rows: 4, columns: 60, cellWidthPixels: 8, cellHeightPixels: 17, cellWidthPoints: 8, cellHeightPoints: 17)
        )
        // Reproduces PS1: `swarmbox 19:05:12 main ≠ ↑ + ~/` where non-ASCII `≠` and `↑` precede ASCII `+` and `~/`.
        pane.applyLiveDisplay(Data("swarmbox 19:05:12 main \u{2260} \u{2191} + ~/\r\n$ ".utf8))

        let view = GhosttyTerminalUIView(frame: CGRect(x: 0, y: 0, width: 480, height: 80))
        view.configure(pane: pane, onResize: { _ in })

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: view.bounds.size, format: format).image { ctx in
            view.draw(view.bounds)
            _ = ctx
        }
        guard let cgImage = image.cgImage, let providerData = cgImage.dataProvider?.data else {
            XCTFail("Failed to rasterize GhosttyTerminalUIView")
            return
        }
        let width = cgImage.width
        let height = cgImage.height
        let bytesPerRow = cgImage.bytesPerRow
        let ptr = CFDataGetBytePtr(providerData)!

        func litPixels(xRange: Range<Int>, yRange: Range<Int>) -> Int {
            var count = 0
            for y in yRange where y >= 0 && y < height {
                for x in xRange where x >= 0 && x < width {
                    let i = y * bytesPerRow + x * 4
                    if ptr[i] > 60 || ptr[i + 1] > 60 || ptr[i + 2] > 60 {
                        count += 1
                    }
                }
            }
            return count
        }

        // `+ ~/` sits at columns 27..30 (~x 216..248 at 8pt/col). Before the fix, CTLineDraw's textPosition
        // shifted `+ ~/` past col 50 (~x 400..480) leaving cols 27..32 empty.
        let expectedAreaLit = litPixels(xRange: 210..<260, yRange: 0..<20)
        let doubleShiftedRightEdgeLit = litPixels(xRange: 380..<475, yRange: 0..<20)
        XCTAssertGreaterThan(expectedAreaLit, 10, "Expected `+ ~/` glyphs near cols 27..31")
        XCTAssertEqual(doubleShiftedRightEdgeLit, 0, "ASCII glyphs after non-ASCII PS1 symbols must not double-shift to the right edge")
    }

    @MainActor
    func testIosMarkdownBlockParityTablesHeadingsCalloutsDirectivesSvg() {
        let md = """
        ## Phase 2: started

        | Area | Copied | State |
        |---|:---:|---:|
        | `jail/data` | 185 TiB | Finished |

        :::note
        Check `rsync --dry-run` before finishing.
        :::

        :::details Full log
        Inside fold
        :::

        ```svg
        <svg viewBox="0 0 200 100"><rect width="200" height="100" fill="var(--c1)"/></svg>
        ```

        ```mermaid
        flowchart LR
          A --> B
        ```
        """
        let blocks = TspTextFormatter.parseMarkdownBlocks(md)
        XCTAssertTrue(blocks.contains(where: {
            if case let .prose(p, _) = $0 { return p.contains("## Phase 2") }
            return false
        }), "Expected heading prose block")
        XCTAssertTrue(blocks.contains(where: {
            if case let .table(headers, alignments, rows, _) = $0 {
                return headers == ["Area", "Copied", "State"]
                    && alignments == [.left, .center, .right]
                    && rows.count == 1
            }
            return false
        }), "Expected GFM table block with alignments")
        XCTAssertTrue(blocks.contains(where: {
            if case let .callout(kind, _, body, _) = $0 {
                return kind == "note" && body.contains("rsync --dry-run")
            }
            return false
        }), "Expected :::note callout block")
        XCTAssertTrue(blocks.contains(where: {
            if case let .directive(.details(summary, body), _) = $0 {
                return summary == "Full log" && body.contains("Inside fold")
            }
            return false
        }), "Expected :::details directive block")
        XCTAssertTrue(blocks.contains(where: {
            if case let .code(lang, code, _) = $0 {
                return TspIosSvgHelper.isSvg(lang: lang, text: code)
            }
            return false
        }), "Expected SVG code block")
        XCTAssertTrue(blocks.contains(where: {
            if case let .code(lang, code, _) = $0 {
                return TspIosSvgHelper.isMermaid(lang: lang, text: code)
            }
            return false
        }), "Expected Mermaid code block")

        let resolvedSvg = TspIosSvgHelper.resolveThemeVariables(
            in: #"<svg viewBox="0 0 320 160"><rect fill="var(--c1)" stroke="currentColor"/></svg>"#
        )
        XCTAssertTrue(resolvedSvg.contains(#"xmlns="http://www.w3.org/2000/svg""#))
        XCTAssertTrue(resolvedSvg.contains("#6b9df2"))
        XCTAssertFalse(resolvedSvg.contains("var(--c1)"))
        XCTAssertFalse(resolvedSvg.contains("currentColor"))
        XCTAssertEqual(TspIosSvgHelper.parseIntrinsicSize(from: resolvedSvg), CGSize(width: 320, height: 160))

        // Verify ANSI SGR strips escape codes and produces clean text.
        let ansiAttr = TspTextFormatter.attributedString(forAnsi: "\u{1B}[32mOK\u{1B}[0m done")
        XCTAssertEqual(ansiAttr.string, "OK done")
    }

    @MainActor
    func testWorkingRowCleanupAndElapsedFormatting() throws {
        var nowMs: Double = 100_000
        let session = TspSession(role: .mirror, nowMsProvider: { nowMs }, writePty: { _ in })
        session.handleAppliedPayload(TspAppliedUpdate(
            payload: Data(#"o;{"id":"s1","mode":"inline","listen":true}"#.utf8),
            surfaceID: "s1", incarnation: 1, producerSequence: nil, updateSequence: 1, transient: false
        ))
        let frame = #"""
        f;{"sf":"s1","s":1,"ops":[
          ["add","dock","s1",null,{"id":"dock","k":"col","c":[
            {"id":"w1","k":"row","p":{"role":"omp.working"},"c":[
              {"id":"w1/s","k":"spinner","p":{"tone":"accent"}},
              {"id":"w1/a","k":"elapsed","p":{"age":65000}},
              {"id":"w1/sep","k":"text","p":{"text":"·","role":"omp.working.sep"}},
              {"id":"w1/l","k":"shimmer","p":{"spans":[{"t":"Working..."}],"role":"omp.working.label"}}
            ]}
          ]}]
        ]}
        """#
        session.handleAppliedPayload(TspAppliedUpdate(
            payload: Data(frame.utf8),
            surfaceID: "s1", incarnation: 1, producerSequence: 1, updateSequence: 2, transient: false
        ))
        let doc = try XCTUnwrap(session.activeSurface?.document)
        let wFull = try XCTUnwrap(doc.node("w1"))
        let age = try XCTUnwrap(doc.node("w1/a"))
        let lbl = try XCTUnwrap(doc.node("w1/l"))

        // 1. Working row with spinner + age + sep + label keeps all 4 and formats age.
        XCTAssertEqual(TspIosElapsedView.formattedText(for: age, nowMs: nowMs), "1m 05s")
        XCTAssertEqual(TspIosNodeView.cleanedWorkingChildren(for: wFull, in: doc).map(\.id), ["w1/s", "w1/a", "w1/sep", "w1/l"])

        // 2. When elapsed is absent, leading `·` directly after spinner must be dropped (no `⠋ · Working...`).
        wFull.children = ["w1/s", "w1/sep", "w1/l"]
        XCTAssertEqual(TspIosNodeView.cleanedWorkingChildren(for: wFull, in: doc).map(\.id), ["w1/s", "w1/l"])

        // 3. When label is empty, both `sep` and `label` are dropped.
        lbl.props["spans"] = .array([])
        wFull.children = ["w1/s", "w1/a", "w1/sep", "w1/l"]
        XCTAssertEqual(TspIosNodeView.cleanedWorkingChildren(for: wFull, in: doc).map(\.id), ["w1/s", "w1/a"])

        // 4. Stopped elapsed timer stays frozen.
        nowMs += 50_000
        let stopped = TspNode(id: "e/stop", kind: "elapsed", props: ["stopped": .number(12_300), "format": .string("clock")], parentId: nil, version: 1, nowMs: nowMs)
        XCTAssertEqual(TspIosElapsedView.formattedText(for: stopped, nowMs: nowMs + 50_000), "0:12")
    }

    @MainActor
    func testScrollBottomClampingNeverOvershootsIntoBlankViewport() {
        // Content shorter than viewport clamps to -topInset (never negative/overshot).
        XCTAssertEqual(
            TspIosSurfaceView.clampedBottomOffsetY(contentHeight: 120, boundsHeight: 500, topInset: 0, bottomInset: 0),
            0,
            accuracy: 0.001
        )
        // Content taller than viewport clamps exactly to contentHeight - boundsHeight + bottomInset.
        XCTAssertEqual(
            TspIosSurfaceView.clampedBottomOffsetY(contentHeight: 1400, boundsHeight: 500, topInset: 0, bottomInset: 10),
            910,
            accuracy: 0.001
        )
    }

    @MainActor
    func testChecklistPhaseExtraction() {
        let node = TspNode(
            id: "cl",
            kind: "checklist",
            props: [
                "phases": .array([
                    .object([
                        "title": .string("Phase 1"),
                        "items": .array([
                            .object(["label": .string("Audit"), "status": .string("done")]),
                            .object(["label": .string("Fix"), "status": .string("active"), "note": .string("In progress")]),
                        ]),
                    ]),
                ]),
            ],
            parentId: nil,
            version: 1,
            nowMs: 0
        )
        let phases = TspIosFullChecklistView.extractPhases(from: node)
        XCTAssertEqual(phases.count, 1)
        XCTAssertEqual(phases[0].title, "Phase 1")
        XCTAssertEqual(phases[0].items.count, 2)
        XCTAssertEqual(phases[0].items[0].status, "done")
        XCTAssertEqual(phases[0].items[1].note, "In progress")
    }

    @MainActor
    func testTspIosSurfaceViewRendersRichMarkdownThinkingAndWorkingWithoutBlanking() throws {
        let pane = IosPaneModel(id: MuxPaneID(rawValue: UUID()))
        let md = """
        ## Phase 2: started

        | Area | Copied | State |
        |---|---|---|
        | `jail/data` | 185 TiB | Finished |

        :::note
        All shards verified cleanly.
        :::
        """
        let mdJSON = try String(data: JSONSerialization.data(withJSONObject: md, options: [.fragmentsAllowed]), encoding: .utf8)!
        pane.handleTspApplied(
            MuxTspApplied(
                paneID: pane.id, surfaceID: "s1", incarnation: 1, producerSequence: nil,
                updateSequence: 1, offset: 0, final: true, transient: false,
                payload: Data(#"o;{"id":"s1","mode":"inline","listen":true,"title":"omp"}"#.utf8),
                reset: nil, removedBlobIDs: nil
            ),
            payload: Data(#"o;{"id":"s1","mode":"inline","listen":true,"title":"omp"}"#.utf8)
        )
        let frameStr = #"""
        f;{"sf":"s1","s":1,"ops":[
          ["add","main","s1",null,{"id":"main","k":"col","c":[
            {"id":"a1","k":"col","p":{"role":"omp.assistant"},"c":[
              {"id":"m1","k":"md","p":{"text":\#(mdJSON)}},
              {"id":"th","k":"section","p":{"role":"omp.thinking.live","collapsible":true,"collapsed":true},"c":[
                {"id":"th/h","k":"row","p":{"key":"head","gap":"sm"},"c":[
                  {"id":"th/s","k":"spinner","p":{"tone":"muted"}},
                  {"id":"th/t","k":"text","p":{"spans":[{"t":"Thinking…","s":"muted"}]}},
                  {"id":"th/e","k":"elapsed","p":{"age":14000}}
                ]},
                {"id":"th/b","k":"md","p":{"text":"Checking shard status"}}
              ]}
            ]}
          ]}],
          ["add","dock","s1",null,{"id":"dock","k":"col","c":[
            {"id":"w","k":"row","p":{"role":"omp.working","gap":"sm"},"c":[
              {"id":"w/s","k":"spinner","p":{"tone":"accent"}},
              {"id":"w/e","k":"elapsed","p":{"age":65000}},
              {"id":"w/sep","k":"text","p":{"text":"·","role":"omp.working.sep"}},
              {"id":"w/l","k":"shimmer","p":{"spans":[{"t":"Working..."}],"role":"omp.working.label"}}
            ]}
          ]}]
        ]}
        """#
        pane.handleTspApplied(
            MuxTspApplied(
                paneID: pane.id, surfaceID: "s1", incarnation: 1, producerSequence: 1,
                updateSequence: 2, offset: 0, final: true, transient: false,
                payload: Data(frameStr.utf8), reset: nil, removedBlobIDs: nil
            ),
            payload: Data(frameStr.utf8)
        )

        let host = UIHostingController(rootView: TspIosSurfaceView(
            pane: pane,
            tspRevision: pane.tspRevision,
            isActivePane: true,
            onResize: { _ in }
        ))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 700))
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.frame = window.bounds
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()

        let renderer = UIGraphicsImageRenderer(bounds: host.view.bounds)
        let snapshot = renderer.image { _ in
            host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
        }
        guard let cg = snapshot.cgImage, let data = cg.dataProvider?.data else {
            XCTFail("Failed to snapshot TspIosSurfaceView")
            return
        }
        let w = cg.width
        let h = cg.height
        let bpr = cg.bytesPerRow
        let ptr = CFDataGetBytePtr(data)!
        // Top 75% is the transcript scroll viewport above the dock; verify it rendered visible content (not blank black).
        var lit = 0
        for y in 0..<(h * 3 / 4) {
            for x in 0..<w {
                let i = y * bpr + x * 4
                if ptr[i] > 40 || ptr[i + 1] > 40 || ptr[i + 2] > 40 {
                    lit += 1
                }
            }
        }
        XCTAssertGreaterThan(lit, 500, "Transcript viewport must render visible markdown/table/callout content (not blank black)")
        window.isHidden = true
    }

    @MainActor
    func testLongConversationVirtualizesCellsAndBypassesMainOnDockKeystrokes() throws {
        let pane = IosPaneModel(id: MuxPaneID(rawValue: UUID()))
        let openPayload = Data(#"o;{"id":"s1","mode":"inline","listen":true,"title":"omp"}"#.utf8)
        pane.handleTspApplied(
            MuxTspApplied(
                paneID: pane.id, surfaceID: "s1", incarnation: 1, producerSequence: nil,
                updateSequence: 1, offset: 0, final: true, transient: false,
                payload: openPayload, reset: nil, removedBlobIDs: nil
            ),
            payload: openPayload
        )

        // Build a 200-turn conversation with headings, markdown tables, code blocks, and callouts.
        var mainChildren: [[String: Any]] = []
        mainChildren.reserveCapacity(200)
        for i in 0..<200 {
            let md = """
            ## Turn \(i)

            | Metric | Value |
            |---|---|
            | Shards | \(i * 10) |

            :::note
            Status update for turn \(i) with `path/file\(i).swift:42`.
            :::
            """
            mainChildren.append([
                "id": "turn/\(i)",
                "k": "col",
                "p": ["role": i.isMultiple(of: 2) ? "omp.user" : "omp.assistant"],
                "c": [
                    ["id": "turn/\(i)/md", "k": "md", "p": ["text": md]],
                ],
            ])
        }
        let frameObj: [String: Any] = [
            "sf": "s1",
            "s": 1,
            "ops": [
                ["add", "main", "s1", NSNull(), ["id": "main", "k": "col", "c": mainChildren]],
                ["add", "dock", "s1", NSNull(), ["id": "dock", "k": "col", "c": [
                    ["id": "ed", "k": "editor", "p": ["text": "", "placeholder": "Message omp…"]],
                ]]],
            ],
        ]
        let frameJSON = try JSONSerialization.data(withJSONObject: frameObj)
        var framePayload = Data("f;".utf8)
        framePayload.append(frameJSON)
        pane.handleTspApplied(
            MuxTspApplied(
                paneID: pane.id, surfaceID: "s1", incarnation: 1, producerSequence: 1,
                updateSequence: 2, offset: 0, final: true, transient: false,
                payload: framePayload, reset: nil, removedBlobIDs: nil
            ),
            payload: framePayload
        )

        let surface = try XCTUnwrap(pane.tspSession.activeSurface)
        let doc = surface.document
        let cache = TspIosMainRegionCache()
        let mainVersion1 = doc.mainNode?.subtreeVersion ?? 0
        let snap1 = cache.resolve(
            surfaceID: surface.id,
            mainVersion: mainVersion1,
            foldVersion: pane.tspSession.localFoldVersion,
            doc: doc,
            session: pane.tspSession
        )
        XCTAssertEqual(snap1.rows.count, 200)
        XCTAssertEqual(cache.recomputeCount, 1)
        XCTAssertFalse(TspIosSurfaceView.hasBusyIndicatorFast(in: doc))

        // Mount full surface in a 393x700 window and verify UITableView virtualization & zero UITextView in cells.
        let host = UIHostingController(rootView: TspIosSurfaceView(
            pane: pane,
            tspRevision: pane.tspRevision,
            isActivePane: true,
            onResize: { _ in }
        ))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 700))
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.frame = window.bounds
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()

        func findTableView(in view: UIView) -> TspIosTranscriptUITableView? {
            if let tv = view as? TspIosTranscriptUITableView { return tv }
            for sub in view.subviews {
                if let hit = findTableView(in: sub) { return hit }
            }
            return nil
        }
        func countDescendants<T: UIView>(ofType: T.Type, in view: UIView) -> Int {
            var total = (view is T) ? 1 : 0
            for sub in view.subviews {
                total += countDescendants(ofType: T.self, in: sub)
            }
            return total
        }

        let tableView = try XCTUnwrap(findTableView(in: host.view), "Expected native virtualized TspIosTranscriptUITableView")
        XCTAssertEqual(tableView.numberOfRows(inSection: 0), 200)
        XCTAssertGreaterThan(tableView.visibleCells.count, 0)
        XCTAssertLessThan(tableView.visibleCells.count, 25, "Only viewport cells should be mounted, not all 200 turns")
        XCTAssertEqual(countDescendants(ofType: UITextView.self, in: tableView), 0, "Transcript cells must use lightweight UILabels, not UITextViews")

        // Simulate 50 rapid keystrokes in dock `editor`: `main` subtreeVersion must NOT change and cache must stay at 1 recompute.
        let start = CFAbsoluteTimeGetCurrent()
        var typed = ""
        for k in 0..<50 {
            typed.append("a")
            let patchObj: [String: Any] = [
                "sf": "s1",
                "s": k + 2,
                "ops": [
                    ["set", "ed", ["text": typed, "cursor": typed.count]],
                ],
            ]
            let pJSON = try JSONSerialization.data(withJSONObject: patchObj)
            var pData = Data("f;".utf8)
            pData.append(pJSON)
            pane.handleTspApplied(
                MuxTspApplied(
                    paneID: pane.id, surfaceID: "s1", incarnation: 1, producerSequence: k + 2,
                    updateSequence: UInt64(k + 3), offset: 0, final: true, transient: false,
                    payload: pData, reset: nil, removedBlobIDs: nil
                ),
                payload: pData
            )
            let snap = cache.resolve(
                surfaceID: surface.id,
                mainVersion: doc.mainNode?.subtreeVersion ?? 0,
                foldVersion: pane.tspSession.localFoldVersion,
                doc: doc,
                session: pane.tspSession
            )
            XCTAssertEqual(snap.rows.count, 200)
        }
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        XCTAssertEqual(cache.recomputeCount, 1, "Dock-only keystrokes must never recompute main transcript region")
        XCTAssertLessThan(elapsed, 0.5, "50 composer keystrokes on a 200-turn convo should complete rapidly")

        window.isHidden = true
    }

    @MainActor
    func testOmpSessionTitleExtractionAndComposerPlaceholderDedup() throws {
        let pane = IosPaneModel(id: MuxPaneID(rawValue: UUID()))
        let open = Data(#"o;{"id":"s1","mode":"inline","listen":true,"title":"omp"}"#.utf8)
        pane.handleTspApplied(
            MuxTspApplied(
                paneID: pane.id, surfaceID: "s1", incarnation: 1, producerSequence: nil,
                updateSequence: 1, offset: 0, final: true, transient: false,
                payload: open, reset: nil, removedBlobIDs: nil
            ),
            payload: open
        )
        let frame = Data(#"""
        f;{"sf":"s1","s":1,"ops":[
          ["add","dock","s1",null,{"id":"dock","k":"col","c":[
            {"id":"ed","k":"editor","p":{"placeholder":"\udb81\udde0 REVIEW: Implement design review with agent swarms","text":""}}
          ]}]
        ]}
        """#.utf8)
        pane.handleTspApplied(
            MuxTspApplied(
                paneID: pane.id, surfaceID: "s1", incarnation: 1, producerSequence: 1,
                updateSequence: 2, offset: 0, final: true, transient: false,
                payload: frame, reset: nil, removedBlobIDs: nil
            ),
            payload: frame
        )
        XCTAssertEqual(pane.displayTitle, "REVIEW: Implement design review with agent swarms")

        let doc = try XCTUnwrap(pane.tspSession.activeSurface?.document)
        let editorNode = try XCTUnwrap(doc.node("ed"))
        let composer = TspIosComposerView(
            surfaceID: "s1",
            node: editorNode,
            session: pane.tspSession,
            isBusy: false,
            embedded: true
        )
        XCTAssertEqual(composer.placeholder, "Message omp…")
    }

    @MainActor
    func testHudSegLabelAndTurnMetaRowOrphanDotCleanup() throws {
        let session = TspSession(role: .mirror, nowMsProvider: { 1000 }, writePty: { _ in })
        session.handleAppliedPayload(TspAppliedUpdate(
            payload: Data(#"o;{"id":"s1","mode":"inline","listen":true}"#.utf8),
            surfaceID: "s1", incarnation: 1, producerSequence: nil, updateSequence: 1, transient: false
        ))
        let frame = Data(#"""
        f;{"sf":"s1","s":1,"ops":[
          ["add","main","s1",null,{"id":"main","k":"col","c":[
            {"id":"u_tools","k":"row","p":{"role":"omp.user.tools"},"c":[
              {"id":"u/copy","k":"icon","p":{"name":"copy","actions":{"click":"copy"}}},
              {"id":"u/edit","k":"icon","p":{"name":"edit","actions":{"click":"edit"}}},
              {"id":"u/sep","k":"text","p":{"text":"·"}},
              {"id":"u/kbd","k":"kbd","p":{"keys":"⌥R"}}
            ]},
            {"id":"a_usage","k":"row","p":{"role":"omp.turn.usage"},"c":[
              {"id":"a/copy","k":"icon","p":{"name":"copy"}},
              {"id":"a/sep1","k":"text","p":{"text":"·"}},
              {"id":"a/t","k":"text","p":{"text":"13.2s"}},
              {"id":"a/sep2","k":"text","p":{"text":"·"}},
              {"id":"a/tok","k":"text","p":{"text":"96K tok"}}
            ]}
          ]}],
          ["add","dock","s1",null,{"id":"dock","k":"col","c":[
            {"id":"seg_idle","k":"row","p":{"role":"omp.hud.seg"},"c":[
              {"id":"seg_idle/i","k":"icon","p":{"name":"users"}}
            ]},
            {"id":"seg_busy","k":"row","p":{"role":"omp.hud.seg"},"c":[
              {"id":"seg_busy/i","k":"icon","p":{"name":"users"}},
              {"id":"seg_busy/c","k":"text","p":{"text":"2"}}
            ]}
          ]}]
        ]}
        """#.utf8)
        session.handleAppliedPayload(TspAppliedUpdate(
            payload: frame, surfaceID: "s1", incarnation: 1, producerSequence: 1, updateSequence: 2, transient: false
        ))
        let doc = try XCTUnwrap(session.activeSurface?.document)

        // Trailing `·` before hidden desktop `kbd` must be dropped from user prompt tools.
        let userTools = try XCTUnwrap(doc.node("u_tools"))
        XCTAssertEqual(TspIosTurnMetaRowView.cleanedChildren(for: userTools, in: doc).map(\.id), ["u/copy", "u/edit"])

        // Separators between real items in assistant turn usage remain intact.
        let assistantUsage = try XCTUnwrap(doc.node("a_usage"))
        XCTAssertEqual(
            TspIosTurnMetaRowView.cleanedChildren(for: assistantUsage, in: doc).map(\.id),
            ["a/copy", "a/sep1", "a/t", "a/sep2", "a/tok"]
        )

        // HUD pills show readable labels matching macOS buildHudSeg.
        let segIdle = try XCTUnwrap(doc.node("seg_idle"))
        let segBusy = try XCTUnwrap(doc.node("seg_busy"))
        XCTAssertEqual(TspIosHudSegView.resolvedLabel(for: segIdle, in: doc), "Agents")
        XCTAssertEqual(TspIosHudSegView.resolvedLabel(for: segBusy, in: doc), "2 agents running")
    }

    @MainActor
    func testHostScopedWorkspaceSessionContinuouslySyncsAllTabsForInstantSwitching() async throws {
        let host = MuxPeerHost(id: "peer-sync", name: "Swarmbox", addrs: [], sshHost: nil)
        let serverEnd = try SocketPairHarness()

        let tab1 = MuxTabID()
        let tab2 = MuxTabID()
        let pane1 = MuxPaneID()
        let pane2 = MuxPaneID()
        let manifest = MuxWorkspaceManifest(
            windows: [
                MuxWindowManifest(
                    id: MuxWindowID(),
                    frame: MuxRect(x: 0, y: 0, width: 900, height: 600),
                    tabs: [
                        MuxTabManifest(id: tab1, customTitle: nil, root: .pane(pane1), focusedPaneID: pane1, zoomedPaneID: nil),
                        MuxTabManifest(id: tab2, customTitle: "Deploy", root: .pane(pane2), focusedPaneID: pane2, zoomedPaneID: nil),
                    ],
                    selectedTabID: tab1,
                    isQuickOmp: nil
                ),
            ],
            activeWindowID: nil
        )

        let client = MuxClient(peer: host)
        client.peerDialer = { _ in serverEnd.clientDialResult() }
        let session = IosWorkspaceSession(host: host, client: client)
        session.connect()

        _ = try await serverEnd.readControl()
        try serverEnd.sendControl(.serverHello(major: MuxProtocolVersion.major, instance: UUID(), build: "test", capabilities: nil))
        _ = try await serverEnd.readControl()
        try serverEnd.sendControl(.attachManifest(manifest, revision: 1))
        // Bootstrap BOTH panes upfront while still in host browse mode (TabsListView).
        for (pid, text) in [(pane1, "TAB_ONE_CONTENT\r\n"), (pane2, "TAB_TWO_CONTENT\r\n")] {
            try serverEnd.sendControl(.paneBootstrapBegin(paneID: pid, generation: 1))
            try serverEnd.sendControl(.paneReset(paneID: pid, generation: 1))
            try serverEnd.sendControl(.paneBootstrapGrid(paneID: pid, generation: 1, size: .initial))
            try serverEnd.sendPaneBytes(tag: .paneCheckpoint, paneID: pid, generation: 1, bytes: Data(text.utf8))
            try serverEnd.sendControl(.paneBootstrapEnd(paneID: pid, generation: 1))
        }
        try serverEnd.sendControl(.attachReady)
        try await waitUntil {
            session.isReady && session.panes[pane1]?.isBootstrapped == true && session.panes[pane2]?.isBootstrapped == true
        }

        // Neither tab was dismissed in browse mode; both tabs are ready before tapping either one.
        XCTAssertFalse(session.tabDismissedByServer)
        XCTAssertEqual(session.allTabs.count, 2)
        XCTAssertEqual(session.tabDisplayTitle(for: session.allTabs[1]), "Deploy")

        // Open tab 1 -> instant content, then return to tabs list (clearActiveFocus) -> open tab 2 -> instant content.
        session.selectTab(session.allTabs[0])
        XCTAssertEqual(session.activePaneID, pane1)
        XCTAssertTrue(session.activePane?.readViewportText().contains("TAB_ONE_CONTENT") == true)
        XCTAssertTrue(session.canSelectNextTab)
        XCTAssertFalse(session.canSelectPreviousTab)

        session.clearActiveFocus()
        XCTAssertTrue(session.isConnected)
        XCTAssertTrue(session.isReady)

        session.selectTab(session.allTabs[1])
        XCTAssertEqual(session.activePaneID, pane2)
        XCTAssertEqual(session.activeTabDisplayTitle, "Deploy")
        XCTAssertTrue(session.activePane?.readViewportText().contains("TAB_TWO_CONTENT") == true)
        XCTAssertTrue(session.canSelectPreviousTab)
        XCTAssertFalse(session.canSelectNextTab)

        // Prev tab button switches back to tab 1 immediately with preserved content.
        session.selectAdjacentTab(delta: -1)
        XCTAssertEqual(session.activePaneID, pane1)
        XCTAssertTrue(session.activePane?.readViewportText().contains("TAB_ONE_CONTENT") == true)
    }
}

extension IosAppTests {
    @MainActor
    func testComposerInterruptOvertakesQueuedPromptsWithoutDroppingOrReorderingThem() async throws {
        let server = try SocketPairHarness()
        let host = MuxPeerHost(id: "queued-input", name: "Test Mac", addrs: [], sshHost: nil)
        let client = MuxClient(peer: host)
        client.peerDialer = { _ in server.clientDialResult() }
        client.connect()
        defer { client.disconnectPermanently() }

        guard case .clientHello(_, let capabilities) = try await server.readControl() else {
            return XCTFail("Expected client hello")
        }
        XCTAssertTrue(capabilities?.contains(MuxCapability.queuedInput) == true)
        try server.sendControl(.serverHello(
            major: MuxProtocolVersion.major, instance: UUID(), build: "test",
            capabilities: [MuxCapability.queuedInput]
        ))
        _ = try await server.readControl() // attach
        try server.sendControl(.attachReady)
        try await waitUntil {
            if case .attached = client.state { return true }
            return false
        }

        let pane = IosPaneModel(id: MuxPaneID(rawValue: UUID()))
        pane.onSendInput = { client.sendInput($0, paneID: pane.id) }
        defer { pane.onSendInput = nil }
        let composer = TspIosComposerCoordinator(surfaceID: "main", nodeID: "editor", session: pane.tspSession)

        // More than the old 16 MiB outbound limit, enqueued without yielding to the socket writer.
        let prompt = Data(repeating: 0x61, count: 64 * 1024 - 1)
        let promptCount = MuxLimits.clientQueueBytes / (prompt.count + 1) + 2
        for index in 0..<promptCount {
            var input = Data([UInt8(truncatingIfNeeded: index)])
            input.append(prompt)
            XCTAssertTrue(pane.sendTerminalInput(input))
            XCTAssertTrue(pane.sendTerminalInput(Data([0x0D])))
        }
        composer.interrupt()

        let first = try await server.readRawFrame()
        XCTAssertEqual(MuxFrameTag(rawValue: first.tag), .paneInterrupt)
        let (interruptPane, _, interrupt) = try MuxFrameEncoder.decodePaneBytes(first.payload)
        XCTAssertEqual(interruptPane, pane.id)
        XCTAssertEqual(interrupt, Data([0x03]))

        for index in 0..<promptCount {
            let inputFrame = try await server.readRawFrame()
            XCTAssertEqual(MuxFrameTag(rawValue: inputFrame.tag), .paneInput)
            let (_, _, input) = try MuxFrameEncoder.decodePaneBytes(inputFrame.payload)
            XCTAssertEqual(input.first, UInt8(truncatingIfNeeded: index))
            XCTAssertEqual(input.dropFirst(), prompt)
            let submitFrame = try await server.readRawFrame()
            let (_, _, submit) = try MuxFrameEncoder.decodePaneBytes(submitFrame.payload)
            XCTAssertEqual(submit, Data([0x0D]))
        }
    }

    func testInterruptPreservesPartialSocketFrameButBypassesPartialPtyInput() {
        let prompt = Data("prompt\r".utf8)
        let interrupt = Data([0x03])
        for framed in [true, false] {
            var writes = MuxWriteQueue()
            writes.enqueue(prompt, bounded: false)
            writes.enqueue(prompt, bounded: false)
            XCTAssertEqual(writes.writeNext(preservePartialFrame: framed) { _, _ in 2 }, 2)
            writes.enqueue(interrupt, priority: true, bounded: false)

            var result: [Data] = []
            for _ in 0..<3 {
                _ = writes.writeNext(preservePartialFrame: framed) { data, _ in
                    result.append(data)
                    return data.count
                }
            }
            XCTAssertTrue(writes.isEmpty)
            let remainder = Data(prompt.dropFirst(2))
            XCTAssertEqual(result, framed ? [remainder, interrupt, prompt] : [interrupt, remainder, prompt])
        }
    }
}

extension IosAppTests {
    @MainActor
    func testComposerSubmitsWhenEchoArrivesAfterAutomaticRetries() {
        var sentRawPty: [Data] = []
        let session = makeNativeComposerSession { sentRawPty.append($0) }
        let composer = TspIosComposerCoordinator(surfaceID: "main", nodeID: "ed", session: session)
        composer.handleLocalChange(newText: "first", cursor: 5)
        composer.handleLocalChange(newText: "first and last", cursor: 14)
        composer.submit()

        for _ in 0..<4 {
            composer.retryPendingEdit()
        }
        composer.applyProgramText("first")
        XCTAssertTrue(sentRawPty.isEmpty)

        composer.applyProgramText("first and last")
        XCTAssertEqual(sentRawPty, [Data([0x0D])])
    }

    @MainActor
    func testComposerSubmitsWhenLocalUndoReturnsToInFlightText() {
        var sentRawPty: [Data] = []
        let session = makeNativeComposerSession { sentRawPty.append($0) }
        let composer = TspIosComposerCoordinator(surfaceID: "main", nodeID: "ed", session: session)
        composer.handleLocalChange(newText: "deploy", cursor: 6)
        composer.handleLocalChange(newText: "deployment", cursor: 10)
        composer.handleLocalChange(newText: "deploy", cursor: 6)
        composer.submit()
        XCTAssertTrue(sentRawPty.isEmpty)

        // The final draft was already sent. A redundant no-op edit would never be echoed.
        composer.applyProgramText("deploy")
        XCTAssertEqual(sentRawPty, [Data([0x0D])])
    }

    @MainActor
    private func makeNativeComposerSession(writePty: @escaping (Data) -> Void) -> TspSession {
        let session = TspSession(role: .mirror, writePty: writePty)
        session.handleAppliedPayload(TspAppliedUpdate(
            payload: Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8),
            surfaceID: nil, incarnation: nil, producerSequence: nil,
            updateSequence: 1, transient: false
        ))
        session.handleAppliedPayload(TspAppliedUpdate(
            payload: Data(#"o;{"id":"main","mode":"screen","listen":true,"title":"omp"}"#.utf8),
            surfaceID: "main", incarnation: 1, producerSequence: nil,
            updateSequence: 2, transient: false
        ))
        return session
    }
}

extension IosAppTests {
    @MainActor
    func testTightMarkdownListKeepsNestedMarkersWithFirstGlyph() throws {
        try assertMarkdownListLayout(separator: "\n")
    }

    @MainActor
    func testLooseMarkdownListKeepsNestedMarkersWithFirstGlyph() throws {
        try assertMarkdownListLayout(separator: "\n\n")
    }

    @MainActor
    private func assertMarkdownListLayout(separator: String) throws {
        let items = [
            ("- **Live smoke verified:**", "•", "Live smoke verified:"),
            ("  - 4 KiB inline + 256 KiB non-inline write with `fsync`", "◦", "4 KiB inline + 256 KiB non-inline write with fsync"),
            ("  - `SomeLongNonbreakingIdentifier`", "◦", "SomeLongNonbreakingIdentifier"),
            ("    10. [AnotherLongNonbreakingIdentifier](https://example.com)", "10.", "AnotherLongNonbreakingIdentifier"),
            ("        + `DeeplyNestedNonbreakingIdentifier`", "◦", "DeeplyNestedNonbreakingIdentifier"),
            ("11) `TopLevelNonbreakingIdentifier`", "11)", "TopLevelNonbreakingIdentifier"),
        ]
        let context = TspTextFormatter.MarkdownContext()
        let blocks = TspIosMarkdownCache.parsedBlocks(for: items.map(\.0).joined(separator: separator), context: context)
        guard blocks.count == 1, case let .prose(prose, list) = blocks[0] else {
            return XCTFail("Lists should render as a single attributed prose block")
        }
        let rendered = TspIosMarkdownCache.proseAttributedString(
            prose: prose, list: list, thinking: false, context: context, restyleForThinking: { $0 }
        )
        XCTAssertEqual(
            TspTextFormatter.removingJoiners(rendered.string),
            items.map { "\($0.1)\t\($0.2)" }.joined(separator: separator),
            "Only the source's paragraph breaks should separate list rows"
        )

        let storage = NSTextStorage(attributedString: rendered)
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: 365, height: 1_000))
        container.lineFragmentPadding = 0
        container.lineBreakMode = .byWordWrapping
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        let text = storage.string as NSString

        for width: CGFloat in [365, 144] {
            container.size.width = width
            layout.ensureLayout(for: container)
            func glyphPosition(at character: Int) -> CGPoint {
                let glyph = layout.glyphIndexForCharacter(at: character)
                let fragment = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
                return CGPoint(x: fragment.minX + layout.location(forGlyphAt: glyph).x, y: fragment.minY)
            }

            var columns: [(marker: CGFloat, body: CGFloat)] = []
            for (_, _, body) in items {
                let bodyRange = text.range(of: body)
                let marker = glyphPosition(at: text.paragraphRange(for: bodyRange).location)
                let first = glyphPosition(at: bodyRange.location)
                XCTAssertEqual(marker.y, first.y, "Marker detached from \(body) at width \(width)")
                columns.append((marker.x, first.x))

                if width == 144 && !body.contains(" ") {
                    let last = glyphPosition(at: NSMaxRange(bodyRange) - 1)
                    XCTAssertGreaterThan(last.y, first.y, "Long items must wrap instead of clipping")
                }
            }
            XCTAssertEqual(columns[1].marker, columns[0].body, accuracy: 0.5)
            XCTAssertEqual(columns[2].body, columns[1].body, accuracy: 0.5)
            XCTAssertEqual(columns[3].marker, columns[2].body, accuracy: 0.5)
            XCTAssertEqual(columns[4].marker, columns[3].body, accuracy: 0.5)
            XCTAssertEqual(columns[5].marker, columns[0].marker, accuracy: 0.5)
        }
    }
}

extension IosAppTests {
    @MainActor
    func testAgentsPickerFooterWrapsButtonsOntoSecondRow() throws {
        let session = TspSession(role: .mirror) { _ in }
        session.handleAppliedPayload(TspAppliedUpdate(
            payload: Data(#"o;{"id":"omp","mode":"screen","listen":true}"#.utf8),
            surfaceID: "omp", incarnation: 1, producerSequence: nil,
            updateSequence: 1, transient: false
        ))
        session.handleAppliedPayload(TspAppliedUpdate(
            payload: Data(#"""
            f;{"sf":"omp","s":1,"ops":[
              ["add","agents","omp",null,{"id":"agents","k":"picker","p":{
                "title":"Agents",
                "items":[{"id":"agent","label":"Agent"}],
                "actions":[
                  {"id":"transcript","label":"Open transcript","primary":true},
                  {"id":"revive","label":"Revive"},
                  {"id":"kill","label":"Kill"},
                  {"id":"group","label":"By parent"},
                  {"id":"filter","label":"Filter"},
                  {"id":"close","label":"Close"}
                ]
              }}]
            ]}
            """#.utf8),
            surfaceID: "omp", incarnation: 1, producerSequence: 1,
            updateSequence: 2, transient: false
        ))

        let document = try XCTUnwrap(session.activeSurface?.document)
        let picker = TspIosNodeView(
            nodeID: "agents", document: document, surfaceID: "omp", session: session, isBusy: false
        )
        func height(at width: CGFloat) -> CGFloat {
            let host = UIHostingController(rootView: picker.frame(width: width))
            return host.sizeThatFits(in: CGSize(width: width, height: 900)).height
        }

        let extraHeight = height(at: 400) - height(at: 540)
        XCTAssertGreaterThanOrEqual(extraHeight, 28, "The footer should add a row, not wrap just the text.")
        XCTAssertLessThanOrEqual(extraHeight, 44, "The second row should have single-line buttons.")
    }
}

extension IosAppTests {
    @MainActor
    func testJobsHudPillOmitsUnlabelledWidgetGlance() throws {
        let session = TspSession(role: .mirror, nowMsProvider: { 1000 }, writePty: { _ in })
        session.handleAppliedPayload(TspAppliedUpdate(
            payload: Data(#"o;{"id":"s1","mode":"inline","listen":true}"#.utf8),
            surfaceID: "s1", incarnation: 1, producerSequence: nil, updateSequence: 1, transient: false
        ))
        let frame = Data(#"""
        f;{"sf":"s1","s":1,"ops":[
          ["add","dock","s1",null,{"id":"dock","k":"col","c":[
            {"id":"plain","k":"row","p":{"role":"omp.hud.seg","aria":"1 job running","actions":{"click":"jobs.open"}},"c":[
              {"id":"plain/icon","k":"icon","p":{"name":"job","tone":"warning"}},
              {"id":"plain/count","k":"text","p":{"spans":[{"t":"1","s":"num"}]}}
            ]},
            {"id":"widget","k":"row","p":{"role":"omp.hud.seg","aria":"1 job running","title":"1 job running · passed 3","actions":{"click":"jobs.open"}},"c":[
              {"id":"widget/icon","k":"icon","p":{"name":"job","tone":"warning"}},
              {"id":"widget/count","k":"text","p":{"spans":[{"t":"1","s":"num"}]}},
              {"id":"widget/glance","k":"text","p":{"role":"omp.hud.glance","spans":[{"t":"3","s":"num strong"}]}}
            ]}
          ]}]
        ]}
        """#.utf8)
        session.handleAppliedPayload(TspAppliedUpdate(
            payload: frame, surfaceID: "s1", incarnation: 1, producerSequence: 1, updateSequence: 2, transient: false
        ))
        let doc = try XCTUnwrap(session.activeSurface?.document)

        func width(of id: String) throws -> CGFloat {
            let node = try XCTUnwrap(doc.node(id))
            let view = TspIosHudSegView(node: node, document: doc, surfaceID: "s1", session: session)
            return UIHostingController(rootView: view).sizeThatFits(in: CGSize(width: 500, height: 100)).width
        }

        XCTAssertEqual(try width(of: "widget"), try width(of: "plain"), accuracy: 0.5)
    }
}
// MARK: - Test Helpers

@MainActor
private final class RecordingMuxDelegate: MuxClientDelegate {
    var displacedCount = 0
    func muxClient(_ client: MuxClient, attached manifest: MuxWorkspaceManifest) {}
    func muxClientReady(_ client: MuxClient) {}
    func muxClient(_ client: MuxClient, received message: MuxMessage) -> Bool { true }
    func muxClient(_ client: MuxClient, paneID: MuxPaneID, generation: UInt64, checkpoint: Data) -> Bool { true }
    func muxClient(_ client: MuxClient, paneID: MuxPaneID, liveDisplay: Data) -> Bool { true }
    func muxClient(_ client: MuxClient, failed error: Error) {}
    func muxClientWasDisplaced(_ client: MuxClient) { displacedCount += 1 }
    func muxClientTransportClosed(_ client: MuxClient) {}
}

private final class SocketPairHarness: @unchecked Sendable {
    let clientFD: Int32
    let serverFD: Int32
    private var decoder = MuxFrameDecoder()
    private var pending: [MuxFrame] = []

    init() throws {
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        for fd in fds {
            let flags = fcntl(fd, F_GETFL)
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
        self.clientFD = fds[0]
        self.serverFD = fds[1]
    }

    deinit {
        close(serverFD)
    }

    @MainActor
    func clientDialResult() -> MuxClient.PeerDialResult {
        MuxClient.PeerDialResult(
            socketFD: clientFD,
            cancel: {},
            takeError: { nil }
        )
    }

    func sendControl(_ message: MuxMessage) throws {
        let data = try MuxFrameEncoder.control(message)
        try writeAll(data)
    }

    func sendPaneBytes(tag: MuxFrameTag, paneID: MuxPaneID, generation: UInt64, bytes: Data) throws {
        let data = try MuxFrameEncoder.paneBytes(tag: tag, paneID: paneID, generation: generation, bytes: bytes)
        try writeAll(data)
    }

    func readControl() async throws -> MuxMessage {
        let frame = try await readRawFrame()
        guard MuxFrameTag(rawValue: frame.tag) == .control else {
            throw NSError(domain: "IosAppTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Expected control frame, got tag \(frame.tag)"])
        }
        return try MuxFrameEncoder.decodeControl(frame.payload)
    }

    func drainMessages(count: Int) async throws {
        for _ in 0..<count {
            _ = try await readRawFrame()
        }
    }

    func readRawFrame() async throws -> MuxFrame {
        if !pending.isEmpty {
            return pending.removeFirst()
        }
        let deadline = ContinuousClock.now + .seconds(5)
        var buf = [UInt8](repeating: 0, count: 64 * 1024)
        while ContinuousClock.now < deadline {
            let n = recv(serverFD, &buf, buf.count, 0)
            if n > 0 {
                let frames = try decoder.append(Data(buf.prefix(n)))
                pending.append(contentsOf: frames)
                if !pending.isEmpty {
                    return pending.removeFirst()
                }
            } else if n == 0 {
                throw NSError(domain: "IosAppTests", code: 2, userInfo: [NSLocalizedDescriptionKey: "Unexpected EOF on test socket"])
            } else if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR {
                try await Task.sleep(for: .milliseconds(5))
            } else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        }
        throw NSError(domain: "IosAppTests", code: 3, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for mux frame"])
    }

    private func writeAll(_ data: Data) throws {
        var offset = 0
        while offset < data.count {
            let written = data.withUnsafeBytes { raw in
                Darwin.send(serverFD, raw.baseAddress!.advanced(by: offset), data.count - offset, 0)
            }
            if written > 0 {
                offset += written
            } else if written < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) {
                usleep(1000)
            } else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        }
    }
}

@MainActor
private func waitUntil(timeout: Duration = .seconds(5), _ condition: @MainActor () -> Bool) async throws {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    XCTFail("Timed out waiting for condition")
}

extension IosAppTests {
    @MainActor
    func testMarkdownQuoteAndCalloutHugTheirContents() {
        let quote = "**Normal FalFS uses distributed caching to accelerate durable storage. DC Store uses distributed caching as the storage itself.**"
        let cases = ["> \(quote)", "> [!NOTE]\n> \(quote)"]

        for markdown in cases {
            let host = UIHostingController(rootView: TspIosMarkdownView(text: markdown))
            let size = host.sizeThatFits(in: CGSize(width: 360, height: 600))
            XCTAssertGreaterThan(size.height, 20, markdown)
            XCTAssertLessThan(size.height, 160, markdown)
        }
    }
}

extension IosAppTests {
    @MainActor
    func testUnselectedModelTapActivatesInOneTspEvent() throws {
        let session = TspSession(role: .mirror) { _ in XCTFail("Model picks use structured TSP, not raw input") }
        session.handleAppliedPayload(TspAppliedUpdate(
            payload: Data(#"o;{"id":"s1","mode":"inline","listen":true,"title":"omp"}"#.utf8),
            surfaceID: "s1", incarnation: 1, producerSequence: nil,
            updateSequence: 1, transient: false
        ))
        session.handleAppliedPayload(TspAppliedUpdate(
            payload: Data(#"""
            f;{"sf":"s1","s":1,"ops":[
              ["add","layer","s1",null,{"id":"layer","k":"col","c":[
                {"id":"pick","k":"picker","p":{
                  "anchor":"composer","noun":"models","selected":"google-vertex/gemini-4-neon",
                  "items":[{"id":"google-vertex/gemini-4-neon","label":"Gemini 4 Neon"},{"id":"anthropic/claude-opus-5-5","label":"Claude Opus 5.5"}]
                }}
              ]}]
            ]}
            """#.utf8),
            surfaceID: "s1", incarnation: 1, producerSequence: 1,
            updateSequence: 2, transient: false
        ))
        let picker = try XCTUnwrap(session.activeSurface?.document.node("pick"))
        var payloads: [Data] = []
        session.onMirrorInteraction = { _, _, payload in payloads.append(payload) }

        TspIosInteractions.pickerTap(
            itemID: .string("anthropic/claude-opus-5-5"), node: picker, surfaceID: "s1", session: session
        )

        XCTAssertEqual(payloads.count, 1)
        let payload = try XCTUnwrap(payloads.first)
        let message = try XCTUnwrap(TspWire.split(Data(payload.dropFirst(6).dropLast(2))))
        let event = try TspValue.parseJSON(message.body)
        XCTAssertEqual(event["ev"], .string("activate"))
        XCTAssertEqual(event["id"], .string("pick"))
        XCTAssertEqual(event["item"], .string("anthropic/claude-opus-5-5"))
    }

    @MainActor
    func testModalOverlayOutsideClickDismissalPrecedence() throws {
        var rawPty: [Data] = []
        let session = TspSession(role: .mirror) { rawPty.append($0) }
        var actions: [(nodeID: String, raw: String)] = []
        session.onMirrorInteraction = { _, _, payload in
            if let msg = TspWire.split(Data(payload.dropFirst(6).dropLast(2))),
               let ev = try? TspValue.parseJSON(msg.body),
               ev["ev"]?.stringValue == "action",
               let id = ev["id"]?.stringValue,
               let act = ev["act"]?.stringValue {
                let raw = ev["value"]?.stringValue.map { "\(act)=\($0)" } ?? act
                actions.append((id, raw))
            }
        }
        session.handleAppliedPayload(TspAppliedUpdate(
            payload: Data(#"o;{"id":"s1","mode":"inline","listen":true,"title":"omp"}"#.utf8),
            surfaceID: "s1", incarnation: 1, producerSequence: nil,
            updateSequence: 1, transient: false
        ))
        session.handleAppliedPayload(TspAppliedUpdate(
            payload: Data(#"""
            f;{"sf":"s1","s":1,"ops":[
              ["add","layer","s1",null,{"id":"layer","k":"col","c":[
                {"id":"ov_out","k":"overlay","p":{"layer":"modal","actions":{"outside":"custom-close"}}},
                {"id":"ov_optout","k":"overlay","p":{"layer":"modal","actions":{"outside":null}}},
                {"id":"ov_esc","k":"overlay","p":{"layer":"modal","actions":[{"id":"dismiss","keys":["Esc"]}]}},
                {"id":"ov_pick","k":"picker","p":{"layer":"modal","items":[]}},
                {"id":"ov_tape","k":"overlay","p":{"role":"omp.overlay.tape","layer":"modal"},"c":[
                  {"id":"tape_inner","k":"col","p":{"role":"omp.tape","start":1000,"now":2000}}
                ]},
                {"id":"ov_generic","k":"overlay","p":{"layer":"modal"}}
              ]}]
            ]}
            """#.utf8),
            surfaceID: "s1", incarnation: 1, producerSequence: 1,
            updateSequence: 2, transient: false
        ))
        let doc = try XCTUnwrap(session.activeSurface?.document)

        TspIosInteractions.dismissModalOverlay(top: try XCTUnwrap(doc.node("ov_out")), surfaceID: "s1", session: session)
        XCTAssertEqual(actions.last?.nodeID, "ov_out")
        XCTAssertEqual(actions.last?.raw, "custom-close")

        let countBeforeOptOut = actions.count
        let rawBeforeOptOut = rawPty.count
        TspIosInteractions.dismissModalOverlay(top: try XCTUnwrap(doc.node("ov_optout")), surfaceID: "s1", session: session)
        XCTAssertEqual(actions.count, countBeforeOptOut)
        XCTAssertEqual(rawPty.count, rawBeforeOptOut)

        TspIosInteractions.dismissModalOverlay(top: try XCTUnwrap(doc.node("ov_esc")), surfaceID: "s1", session: session)
        XCTAssertEqual(actions.last?.nodeID, "ov_esc")
        XCTAssertEqual(actions.last?.raw, "dismiss")

        TspIosInteractions.dismissModalOverlay(top: try XCTUnwrap(doc.node("ov_pick")), surfaceID: "s1", session: session)
        XCTAssertEqual(actions.last?.nodeID, "ov_pick")
        XCTAssertEqual(actions.last?.raw, "close")

        TspIosInteractions.dismissModalOverlay(top: try XCTUnwrap(doc.node("ov_tape")), document: doc, surfaceID: "s1", session: session)
        XCTAssertEqual(actions.last?.nodeID, "tape_inner")
        XCTAssertEqual(actions.last?.raw, "fleet.tape=off")

        TspIosInteractions.dismissModalOverlay(top: try XCTUnwrap(doc.node("ov_generic")), surfaceID: "s1", session: session)
        XCTAssertEqual(rawPty.last, Data([0x1B]))
    }

    @MainActor
    func testTurnActionOverlayFiltersCopyAndEditIcons() throws {
        let session = TspSession(role: .mirror) { _ in }
        session.handleAppliedPayload(TspAppliedUpdate(
            payload: Data(#"o;{"id":"s1","mode":"inline","listen":true,"title":"omp"}"#.utf8),
            surfaceID: "s1", incarnation: 1, producerSequence: nil,
            updateSequence: 1, transient: false
        ))
        session.handleAppliedPayload(TspAppliedUpdate(
            payload: Data(#"""
            f;{"sf":"s1","s":1,"ops":[
              ["add","main","s1",null,{"id":"main","k":"col","c":[
                {"id":"u_tools","k":"row","p":{"role":"omp.user.tools"},"c":[
                  {"id":"u/copy","k":"icon","p":{"name":"copy","actions":{"click":"copy-message"}}},
                  {"id":"u/edit","k":"icon","p":{"name":"pen","actions":{"click":"edit-message"}}},
                  {"id":"u/ts","k":"text","p":{"text":"12:01"}}
                ]},
                {"id":"a_usage","k":"row","p":{"role":"omp.turn.usage"},"c":[
                  {"id":"a/copy","k":"icon","p":{"name":"copy","actions":{"click":"copy-answer"}}},
                  {"id":"a/other","k":"icon","p":{"name":"sparkle"}},
                  {"id":"a/tok","k":"text","p":{"text":"1.2k tok"}}
                ]}
              ]}]
            ]}
            """#.utf8),
            surfaceID: "s1", incarnation: 1, producerSequence: 1,
            updateSequence: 2, transient: false
        ))
        let doc = try XCTUnwrap(session.activeSurface?.document)
        let uTools = try XCTUnwrap(doc.node("u_tools"))
        let aUsage = try XCTUnwrap(doc.node("a_usage"))

        XCTAssertEqual(
            TspIosTurnActionOverlayView.actionChildren(for: uTools, copyOnly: false, in: doc).map(\.id),
            ["u/copy", "u/edit"]
        )
        XCTAssertEqual(
            TspIosTurnActionOverlayView.actionChildren(for: aUsage, copyOnly: true, in: doc).map(\.id),
            ["a/copy"]
        )
    }

    @MainActor
    func testPickerWindowedAndGroupedEntries() throws {
        let session = TspSession(role: .mirror) { _ in }
        session.handleAppliedPayload(TspAppliedUpdate(
            payload: Data(#"o;{"id":"s1","mode":"inline","listen":true,"title":"omp"}"#.utf8),
            surfaceID: "s1", incarnation: 1, producerSequence: nil,
            updateSequence: 1, transient: false
        ))
        session.handleAppliedPayload(TspAppliedUpdate(
            payload: Data(#"""
            f;{"sf":"s1","s":1,"ops":[
              ["add","layer","s1",null,{"id":"layer","k":"col","c":[
                {"id":"win_pick","k":"picker","p":{
                  "layer":"modal",
                  "window":{"at":2,"size":5},
                  "order":["m2","m3"],
                  "items":[{"id":"m2","label":"Model 2"},{"id":"m3","label":"Model 3"}]
                }},
                {"id":"grp_pick","k":"picker","p":{
                  "layer":"modal",
                  "order":[{"group":"Favorites","count":1},"fav1",{"group":"All","count":1},"other1"],
                  "items":[{"id":"fav1","label":"Claude"},{"id":"other1","label":"Gemini"}]
                }}
              ]}]
            ]}
            """#.utf8),
            surfaceID: "s1", incarnation: 1, producerSequence: 1,
            updateSequence: 2, transient: false
        ))
        let doc = try XCTUnwrap(session.activeSurface?.document)

        let winEntries = TspIosPickerView.buildEntries(
            for: try XCTUnwrap(doc.node("win_pick")),
            filterQuery: "",
            isInlineAutocomplete: false
        )
        XCTAssertEqual(winEntries.count, 5)
        if case .placeholder(0) = winEntries[0], case .placeholder(1) = winEntries[1],
           case .item(2, .string("m2"), _) = winEntries[2],
           case .item(3, .string("m3"), _) = winEntries[3],
           case .placeholder(4) = winEntries[4] {
            // expected
        } else {
            XCTFail("Unexpected windowed entries: \(winEntries)")
        }

        let grpNode = try XCTUnwrap(doc.node("grp_pick"))
        let grpEntries = TspIosPickerView.buildEntries(for: grpNode, filterQuery: "", isInlineAutocomplete: false)
        XCTAssertEqual(grpEntries.count, 4)
        if case .group(_, "Favorites", 1) = grpEntries[0] {} else { XCTFail("Expected Favorites group") }

        let filtered = TspIosPickerView.buildEntries(for: grpNode, filterQuery: "gem", isInlineAutocomplete: false)
        XCTAssertEqual(filtered.count, 1)
        if case .item(_, .string("other1"), _) = filtered[0] {} else { XCTFail("Expected filtered Gemini item") }
    }

    @MainActor
    func testWorkTapeModelParsingAndGeometry() throws {
        let session = TspSession(role: .mirror) { _ in }
        session.handleAppliedPayload(TspAppliedUpdate(
            payload: Data(#"o;{"id":"s1","mode":"inline","listen":true,"title":"omp"}"#.utf8),
            surfaceID: "s1", incarnation: 1, producerSequence: nil,
            updateSequence: 1, transient: false
        ))
        session.handleAppliedPayload(TspAppliedUpdate(
            payload: Data(#"""
            f;{"sf":"s1","s":1,"ops":[
              ["add","layer","s1",null,{"id":"layer","k":"col","c":[
                {"id":"ov","k":"overlay","p":{"role":"omp.overlay.tape","layer":"modal"},"c":[
                  {"id":"tape","k":"col","p":{"role":"omp.tape","start":1000,"now":5000},"c":[
                    {"id":"l1","k":"row","p":{"role":"omp.tape.lane","ref":"a1","name":"Worker","kind":"agent","status":"running","meta":"2 tools"},"c":[
                      {"id":"sp1","k":"row","p":{"role":"omp.tape.span","t0":1000,"t1":3000,"state":"ok","label":"bash","target":"xcodebuild"},"c":[
                        {"id":"c1","k":"row","p":{"role":"omp.tape.cmd","t0":1500,"t1":2500,"state":"ok","label":"test"}}
                      ]}
                    ]}
                  ]}
                ]}
              ]}]
            ]}
            """#.utf8),
            surfaceID: "s1", incarnation: 1, producerSequence: 1,
            updateSequence: 2, transient: false
        ))
        let doc = try XCTUnwrap(session.activeSurface?.document)
        let tapeNode = try XCTUnwrap(doc.node("tape"))
        let model = TspIosTapeModel.parse(tapeNode: tapeNode, in: doc)

        XCTAssertEqual(model.startMs, 1000)
        XCTAssertEqual(model.nowMs, 5000)
        XCTAssertEqual(model.lanes.count, 1)
        XCTAssertEqual(model.lanes[0].name, "Worker")
        XCTAssertEqual(model.lanes[0].spans.count, 1)
        XCTAssertEqual(model.lanes[0].spans[0].cmds.count, 1)

        let geom = TspIosTapeOverlayView.barGeometry(
            t0: 1000, t1: 3000, startMs: 1000, nowMs: 5000, spanMs: 4000, trackLeft: 10, trackWidth: 200
        )
        XCTAssertEqual(geom.x, 10, accuracy: 0.1)
        XCTAssertEqual(geom.width, 100, accuracy: 0.1)

        // Safe duration clamping for huge/non-finite inputs.
        XCTAssertFalse(TspIosTapeModel.safeDurationText(.infinity).isEmpty)
        XCTAssertFalse(TspIosTapeModel.safeDurationText(1e30).isEmpty)
    }

    @MainActor
    func testTrayHelpersAndVisibility() throws {
        let session = TspSession(role: .mirror) { _ in }
        session.handleAppliedPayload(TspAppliedUpdate(
            payload: Data(#"o;{"id":"s1","mode":"inline","listen":true,"title":"omp"}"#.utf8),
            surfaceID: "s1", incarnation: 1, producerSequence: nil,
            updateSequence: 1, transient: false
        ))
        session.handleAppliedPayload(TspAppliedUpdate(
            payload: Data(#"""
            f;{"sf":"s1","s":1,"ops":[
              ["add","dock","s1",null,{"id":"dock","k":"col","c":[
                {"id":"tray","k":"col","p":{"role":"omp.tray","batch":true},"c":[
                  {"id":"card1","k":"card","p":{"role":"omp.tray.card","ref":"agent-1","item":"agent","status":"running","actions":{"menu":[{"id":"tray.stop=agent-1","label":"Stop turn","tone":"warning"}]}}}
                ]},
                {"id":"to","k":"row","p":{"role":"omp.composer.to","title":"Worker"}}
              ]}]
            ]}
            """#.utf8),
            surfaceID: "s1", incarnation: 1, producerSequence: 1,
            updateSequence: 2, transient: false
        ))
        let doc = try XCTUnwrap(session.activeSurface?.document)
        XCTAssertTrue(TspIosNodeView.hasVisibleContent(try XCTUnwrap(doc.node("tray")), in: doc, inDock: true))
        XCTAssertTrue(TspIosNodeView.hasVisibleContent(try XCTUnwrap(doc.node("to")), in: doc, inDock: true))

        let menu = TspIosTrayCardDescriptor.parseMenuActions(from: try XCTUnwrap(doc.node("card1")))
        XCTAssertEqual(menu.count, 1)
        XCTAssertEqual(menu[0].id, "tray.stop=agent-1")
        XCTAssertEqual(TspIosTrayView.encodeRefArrayJSON(["a1", "a2"]), #"["a1","a2"]"#)

        let rollup = TspIosTrayCardDescriptor(
            ref: "done", nodeID: "c_done", item: "done", status: "done",
            tone: "muted", muted: true, switchModel: false, look: true,
            hasStopMenuAction: false, menuActions: []
        )
        let running = TspIosTrayCardDescriptor(
            ref: "a1", nodeID: "c1", item: "agent", status: "running",
            tone: nil, muted: false, switchModel: false, look: true,
            hasStopMenuAction: false, menuActions: []
        )
        let finished = TspIosTrayCardDescriptor(
            ref: "a2", nodeID: "c2", item: "agent", status: "done",
            tone: "success", muted: false, switchModel: false, look: true,
            hasStopMenuAction: false, menuActions: []
        )
        XCTAssertFalse(rollup.isDismissible)
        XCTAssertFalse(running.isDismissible)
        XCTAssertTrue(finished.isDismissible)
    }

    @MainActor
    func testSoftwareReturnInsertsNewlineInsteadOfSubmitting() {
        var sentPayloads: [Data] = []
        let session = TspSession(role: .mirror) { sentPayloads.append($0) }
        session.handleAppliedPayload(TspAppliedUpdate(
            payload: Data(#"o;{"id":"s1","mode":"inline","listen":true,"title":"omp"}"#.utf8),
            surfaceID: "s1", incarnation: 1, producerSequence: nil,
            updateSequence: 1, transient: false
        ))
        let coordinator = TspIosComposerCoordinator(surfaceID: "s1", nodeID: "ed", session: session)
        let tv = UITextView()
        tv.delegate = coordinator
        coordinator.textView = tv

        tv.insertText("line 1")
        tv.insertText("\n")
        tv.insertText("line 2")

        XCTAssertEqual(tv.text, "line 1\nline 2")
        XCTAssertFalse(sentPayloads.contains(Data([0x0D])), "Software Return must insert a newline, not submit")

        coordinator.submit()
        XCTAssertTrue(
            sentPayloads.contains { String(decoding: $0, as: UTF8.self).contains("\r") },
            "Explicit Send button (submit) must still submit"
        )
    }

    @MainActor
    func testIosInitialTransientDialFailureAutoRecoversWithoutErrorDialog() async throws {
        let host = MuxPeerHost(id: "peer-initial-retry", name: "Offline Mac", addrs: [], sshHost: nil)
        let instance = UUID()
        let monitor = IosNetworkMonitor(autoStartSystemMonitor: false)
        var dialCount = 0
        var secondHarness: SocketPairHarness?
        let client = MuxClient(peer: host)
        client.peerDialer = { _ in
            dialCount += 1
            if dialCount == 1 {
                // Simulate cterm-net async dial failing with transient Unreachable (not denied):
                // socketpair closes immediately with an unreachable dial error.
                let failedHarness = try SocketPairHarness()
                let base = failedHarness.clientDialResult()
                return MuxClient.PeerDialResult(
                    socketFD: base.socketFD,
                    cancel: base.cancel,
                    takeError: { (denied: false, message: "host unreachable") }
                )
            }
            let h = try SocketPairHarness()
            secondHarness = h
            return h.clientDialResult()
        }

        let session = IosWorkspaceSession(host: host, client: client, networkMonitor: monitor)
        session.connect()

        // First dial fails transiently -> must auto-reconnect (no errorMessage, not displaced).
        try await waitUntil { dialCount >= 2 && secondHarness != nil }
        XCTAssertNil(session.errorMessage, "Transient dial failure must not show blocking error dialog")
        XCTAssertFalse(session.isDisplaced)

        let h2 = try XCTUnwrap(secondHarness)
        _ = try await h2.readControl() // clientHello
        try h2.sendControl(.serverHello(
            major: MuxProtocolVersion.major,
            instance: instance,
            build: "test",
            capabilities: [MuxCapability.workspaceSync, MuxCapability.multiClient]
        ))
        let attach = try await h2.readControl()
        guard case .attach(let kind, _) = attach else {
            return XCTFail("Expected attach, got \(attach)")
        }
        XCTAssertEqual(kind, .newOrReplace, "First successful attach after transient retry must use .newOrReplace")
        try h2.sendControl(.attachManifest(.empty, revision: 1))
        try h2.sendControl(.attachReady)
        try await waitUntil { session.isReady }
        XCTAssertNil(session.errorMessage)
        XCTAssertFalse(session.isReconnecting)

        session.detachAndClose()
    }

    @MainActor
    func testIosRetryAfterPermanentErrorAndPullToRefreshWork() async throws {
        let host = MuxPeerHost(id: "peer-retry-fix", name: "Retry Fix Mac", addrs: [], sshHost: nil)
        let instance = UUID()
        let monitor = IosNetworkMonitor(autoStartSystemMonitor: false)
        var dialCount = 0
        var harnesses: [SocketPairHarness] = []
        let client = MuxClient(peer: host)
        client.peerDialer = { _ in
            dialCount += 1
            if dialCount == 1 {
                throw MuxPeerError.dialFailed(host: host.name, detail: "device revoked")
            }
            let h = try SocketPairHarness()
            harnesses.append(h)
            return h.clientDialResult()
        }

        let session = IosWorkspaceSession(host: host, client: client, networkMonitor: monitor)
        session.connect()
        XCTAssertNotNil(session.errorMessage)
        XCTAssertFalse(session.isConnected)
        XCTAssertEqual(dialCount, 1)

        // Retry via reconnect() (and connect()) must actually re-dial and recover.
        session.reconnect()
        XCTAssertEqual(dialCount, 2)
        XCTAssertNil(session.errorMessage)
        let h2 = try XCTUnwrap(harnesses.last)
        _ = try await h2.readControl()
        try h2.sendControl(.serverHello(
            major: MuxProtocolVersion.major,
            instance: instance,
            build: "test",
            capabilities: [MuxCapability.workspaceSync, MuxCapability.multiClient]
        ))
        _ = try await h2.readControl()
        try h2.sendControl(.attachManifest(.empty, revision: 1))
        try h2.sendControl(.attachReady)
        try await waitUntil { session.isReady }

        // Pull-to-refresh (refresh()) forces a fresh reconnect and awaits readiness.
        let refreshTask = Task { @MainActor in
            await session.refresh()
        }
        try await waitUntil { dialCount == 3 }
        let h3 = try XCTUnwrap(harnesses.last)
        _ = try await h3.readControl()
        try h3.sendControl(.serverHello(
            major: MuxProtocolVersion.major,
            instance: instance,
            build: "test",
            capabilities: [MuxCapability.workspaceSync, MuxCapability.multiClient]
        ))
        _ = try await h3.readControl()
        try h3.sendControl(.attachManifest(.empty, revision: 2))
        try h3.sendControl(.attachReady)
        await refreshTask.value
        XCTAssertTrue(session.isReady)
        XCTAssertNil(session.errorMessage)

        session.detachAndClose()
    }

    @MainActor
    func testIosNetworkPathRestoreAndMultiClientBackgroundRestartAutoRecover() async throws {
        let host = MuxPeerHost(id: "peer-net-restore", name: "Roaming Mac", addrs: [], sshHost: nil)
        let instance1 = UUID()
        let instance2 = UUID()
        let monitor = IosNetworkMonitor(autoStartSystemMonitor: false)
        var harnesses: [SocketPairHarness] = []
        let client = MuxClient(peer: host)
        client.peerDialer = { _ in
            let h = try SocketPairHarness()
            harnesses.append(h)
            return h.clientDialResult()
        }

        let session = IosWorkspaceSession(host: host, client: client, networkMonitor: monitor)
        session.connect()
        let h1 = try XCTUnwrap(harnesses.last)
        _ = try await h1.readControl()
        try h1.sendControl(.serverHello(
            major: MuxProtocolVersion.major,
            instance: instance1,
            build: "test",
            capabilities: [MuxCapability.workspaceSync, MuxCapability.multiClient]
        ))
        _ = try await h1.readControl()
        try h1.sendControl(.attachManifest(.empty, revision: 1))
        try h1.sendControl(.attachReady)
        try await waitUntil { session.isReady }

        // 1. Network goes offline -> online: must proactively recycle transport and auto-recover.
        monitor.handlePathUpdate(isSatisfied: true, interfaces: [.wifi])
        monitor.handlePathUpdate(isSatisfied: false, interfaces: [])
        XCTAssertTrue(session.isNetworkOffline)
        monitor.handlePathUpdate(isSatisfied: true, interfaces: [.cellular])
        XCTAssertFalse(session.isNetworkOffline)
        try await waitUntil { harnesses.count == 2 }
        XCTAssertTrue(session.isReconnecting)
        XCTAssertNil(session.errorMessage)

        let h2 = try XCTUnwrap(harnesses.last)
        _ = try await h2.readControl()
        try h2.sendControl(.serverHello(
            major: MuxProtocolVersion.major,
            instance: instance1,
            build: "test",
            capabilities: [MuxCapability.workspaceSync, MuxCapability.multiClient]
        ))
        let attach2 = try await h2.readControl()
        guard case .attach(let kind2, _) = attach2 else {
            return XCTFail("Expected resume attach, got \(attach2)")
        }
        XCTAssertEqual(kind2, .resume)
        try h2.sendControl(.attachManifest(.empty, revision: 1))
        try h2.sendControl(.attachReady)
        try await waitUntil { session.isReady && !session.isReconnecting }

        // 2. App background -> foreground when multi-client server restarted: auto-reattaches without displaced dialog.
        session.handleScenePhase(.background)
        session.handleScenePhase(.active)
        try await waitUntil { harnesses.count == 3 }
        let h3 = try XCTUnwrap(harnesses.last)
        _ = try await h3.readControl()
        try h3.sendControl(.serverHello(
            major: MuxProtocolVersion.major,
            instance: instance2,
            build: "test",
            capabilities: [MuxCapability.workspaceSync, MuxCapability.multiClient]
        ))
        let attach3 = try await h3.readControl()
        guard case .attach(let kind3, _) = attach3 else {
            return XCTFail("Expected newOrReplace attach on multi-client restart, got \(attach3)")
        }
        XCTAssertEqual(kind3, .newOrReplace)
        try h3.sendControl(.attachManifest(.empty, revision: 1))
        try h3.sendControl(.attachReady)
        try await waitUntil { session.isReady }
        XCTAssertFalse(session.isDisplaced)
        XCTAssertNil(session.errorMessage)

        session.detachAndClose()
    }

    @MainActor
    func testHostsRefreshControllerAutoRefreshesOnNetworkRestoreWhenStale() async throws {
        let staleStatus = SwarmStatus(stale: true, swarm_id: "s1", epoch: 1, self_id: "ios", servers: [])
        let freshStatus = SwarmStatus(stale: false, swarm_id: "s1", epoch: 2, self_id: "ios", servers: [
            SwarmServer(id: "host-1", name: "Mac Studio", addrs: [])
        ])
        let monitor = IosNetworkMonitor(autoStartSystemMonitor: false)
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func increment() { lock.withLock { value += 1 } }
            var count: Int { lock.withLock { value } }
        }
        let loads = Counter()
        let controller = HostsRefreshController(
            initialStatus: staleStatus,
            onStatusUpdated: { _ in },
            loader: {
                loads.increment()
                return .joined(freshStatus)
            },
            networkMonitor: monitor
        )
        controller.startObservingNetwork()
        monitor.handlePathUpdate(isSatisfied: false, interfaces: [])
        monitor.handlePathUpdate(isSatisfied: true, interfaces: [.wifi])
        try await waitUntil { loads.count == 1 && !controller.status.stale }
        XCTAssertEqual(controller.status.servers.count, 1)
        controller.stopObservingNetwork()
    }

    @MainActor
    func testLazyTspBootstrapAndHeaderDoNotFlickerToTerminalOrLoseDraft() async throws {
        let pane = IosPaneModel(id: MuxPaneID(rawValue: UUID()))
        var emittedInteractions: [Data] = []
        pane.onTspInteraction = { _, _, payload in
            emittedInteractions.append(payload)
        }
        var emittedPty: [Data] = []
        pane.onSendInput = { data in
            emittedPty.append(data)
            return true
        }

        // Initial active omp TSP surface.
        let helloPayload = Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8)
        let openPayload = Data(#"o;{"id":"main","mode":"screen","listen":true,"chat":true,"title":"omp"}"#.utf8)
        let framePayload = Data(#"f;{"sf":"main","s":1,"ops":[["add","ed","main",null,{"id":"ed","k":"editor","p":{"text":""}}]]}"#.utf8)

        pane.handleTspApplied(MuxTspApplied(
            paneID: pane.id, surfaceID: nil, incarnation: nil, producerSequence: nil,
            updateSequence: 0, offset: 0, final: true, transient: false,
            payload: helloPayload, reset: nil, removedBlobIDs: nil
        ), payload: helloPayload)
        pane.handleTspApplied(MuxTspApplied(
            paneID: pane.id, surfaceID: "main", incarnation: 1, producerSequence: nil,
            updateSequence: 1, offset: 0, final: true, transient: false,
            payload: openPayload, reset: nil, removedBlobIDs: nil
        ), payload: openPayload)
        pane.handleTspApplied(MuxTspApplied(
            paneID: pane.id, surfaceID: "main", incarnation: 1, producerSequence: 1,
            updateSequence: 2, offset: 0, final: true, transient: false,
            payload: framePayload, reset: nil, removedBlobIDs: nil
        ), payload: framePayload)

        XCTAssertTrue(pane.hasActiveTspSurface)
        XCTAssertNotNil(pane.tspSession.activeSurface)

        // User types an unsent prompt draft.
        let textView = UITextView()
        let composer = TspIosComposerCoordinator(surfaceID: "main", nodeID: "ed", session: pane.tspSession)
        composer.textView = textView
        pane.registerComposer(composer)
        textView.text = "keep this prompt"
        textView.selectedRange = NSRange(location: 16, length: 0)
        composer.textViewDidChange(textView)

        // Simulate reconnect bootstrap from a `tspWindow`-capable server (0 inline TSP updates).
        let grid = MuxPaneSize(rows: 24, columns: 80, cellWidthPixels: 8, cellHeightPixels: 16, cellWidthPoints: 8, cellHeightPoints: 16)
        pane.beginBootstrap(generation: 2)
        pane.applyBootstrapReset(generation: 2)
        pane.applyBootstrapGrid(generation: 2, size: grid)
        pane.applyCheckpoint(generation: 2, data: Data("$ omp\r\n".utf8))
        pane.finishBootstrapTransport(generation: 2, expectLazyTsp: true)

        // Must NEVER flicker back to terminal!
        XCTAssertTrue(pane.hasActiveTspSurface)
        XCTAssertNotNil(pane.tspSession.activeSurface)

        // Now server streams lazyHeader (reset: true, lazyHeader: true) + hello + open + frame.
        pane.handleTspApplied(MuxTspApplied(
            paneID: pane.id, surfaceID: nil, incarnation: nil, producerSequence: nil,
            updateSequence: 10, offset: 0, final: true, transient: false,
            payload: Data(), reset: true, removedBlobIDs: nil, lazyHeader: true
        ), payload: Data())
        // Mid-header: activeSurface MUST still be non-nil (no blank flash / no unmount).
        XCTAssertTrue(pane.hasActiveTspSurface)
        XCTAssertNotNil(pane.tspSession.activeSurface)

        pane.handleTspApplied(MuxTspApplied(
            paneID: pane.id, surfaceID: nil, incarnation: nil, producerSequence: nil,
            updateSequence: 11, offset: 0, final: true, transient: false,
            payload: helloPayload, reset: nil, removedBlobIDs: nil
        ), payload: helloPayload)
        pane.handleTspApplied(MuxTspApplied(
            paneID: pane.id, surfaceID: "main", incarnation: 1, producerSequence: nil,
            updateSequence: 12, offset: 0, final: true, transient: false,
            payload: openPayload, reset: nil, removedBlobIDs: nil
        ), payload: openPayload)
        pane.handleTspApplied(MuxTspApplied(
            paneID: pane.id, surfaceID: "main", incarnation: 1, producerSequence: 1,
            updateSequence: 13, offset: 0, final: true, transient: false,
            payload: framePayload, reset: nil, removedBlobIDs: nil
        ), payload: framePayload)
        pane.handleTspWindow(MuxTspWindow(paneID: pane.id, surfaceID: "main", incarnation: 1, olderCount: 0))

        XCTAssertTrue(pane.hasActiveTspSurface)
        XCTAssertNotNil(pane.tspSession.activeSurface)
        XCTAssertEqual(textView.text, "keep this prompt")

        // Even if the composer view is detached and recreated, the unsent draft is restored from pane.
        composer.detach()
        let recreatedTextView = UITextView()
        let recreatedComposer = TspIosComposerCoordinator(surfaceID: "main", nodeID: "ed", session: pane.tspSession)
        recreatedComposer.textView = recreatedTextView
        pane.registerComposer(recreatedComposer)
        XCTAssertEqual(recreatedTextView.text, "keep this prompt")

        // Non-lazy reset (e.g. omp exited to shell) cleanly transitions back to terminal.
        pane.handleTspApplied(MuxTspApplied(
            paneID: pane.id, surfaceID: nil, incarnation: nil, producerSequence: nil,
            updateSequence: 14, offset: 0, final: true, transient: false,
            payload: Data(), reset: true, removedBlobIDs: nil, lazyHeader: nil
        ), payload: Data())
        XCTAssertFalse(pane.hasActiveTspSurface)
        XCTAssertNil(pane.tspSession.activeSurface)
    }

    @MainActor
    func testTransientDialFailureAndMultiClientTokenRejectionAutoRecoverWithoutDialog() async throws {
        let host = MuxPeerHost(id: "peer-auto-recover", name: "AutoRecover Mac", addrs: [], sshHost: nil)
        let instance1 = UUID()
        var attempt = 0
        var harnesses: [SocketPairHarness] = []
        let client = MuxClient(peer: host)
        client.peerDialer = { _ in
            attempt += 1
            if attempt == 2 {
                // Simulate transient failure right when returning from iOS background.
                throw CtermNetError.unreachable("network waking up")
            }
            let h = try SocketPairHarness()
            harnesses.append(h)
            return h.clientDialResult()
        }

        let session = IosWorkspaceSession(host: host, client: client)
        session.connect()
        try await waitUntil { harnesses.count == 1 }
        let h1 = try XCTUnwrap(harnesses.last)
        _ = try await h1.readControl()
        try h1.sendControl(.serverHello(
            major: MuxProtocolVersion.major,
            instance: instance1,
            build: "test",
            capabilities: [MuxCapability.workspaceSync, MuxCapability.multiClient, MuxCapability.tspWindow]
        ))
        _ = try await h1.readControl()
        try h1.sendControl(.attachManifest(.empty, revision: 1))
        try h1.sendControl(.attachReady)
        try await waitUntil { session.isReady }

        // Background -> foreground: attempt 2 throws CtermNetError.unreachable.
        // Must NOT show blocking errorMessage; must auto-retry to attempt 3 and recover on its own!
        session.handleScenePhase(.background)
        session.handleScenePhase(.active)
        try await waitUntil { harnesses.count == 2 }
        XCTAssertNil(session.errorMessage)
        XCTAssertFalse(session.isDisplaced)

        let h2 = try XCTUnwrap(harnesses.last)
        _ = try await h2.readControl()
        try h2.sendControl(.serverHello(
            major: MuxProtocolVersion.major,
            instance: instance1,
            build: "test",
            capabilities: [MuxCapability.workspaceSync, MuxCapability.multiClient, MuxCapability.tspWindow]
        ))
        _ = try await h2.readControl()
        try h2.sendControl(.attachManifest(.empty, revision: 1))
        try h2.sendControl(.attachReady)
        try await waitUntil { session.isReady }
        XCTAssertNil(session.errorMessage)
        XCTAssertFalse(session.isDisplaced)

        session.detachAndClose()
    }

    @MainActor
    func testComposerSubmitResendsUpdatedDraftAndFlushesOnConnectionReady() {
        var sentRawPty: [Data] = []
        var sentEdits: [String] = []
        let session = makeNativeComposerSession(writePty: { sentRawPty.append($0) })
        session.onMirrorInteraction = { _, _, payload in
            sentEdits.append(String(decoding: payload, as: UTF8.self))
        }

        let coordinator = TspIosComposerCoordinator(surfaceID: "main", nodeID: "ed", session: session)
        let textView = UITextView()
        coordinator.textView = textView

        // Start typing while disconnected (first edit goes in flight).
        textView.text = "first"
        textView.selectedRange = NSRange(location: 5, length: 0)
        coordinator.textViewDidChange(textView)
        XCTAssertEqual(sentEdits.count, 1)

        // User edits text further and taps Submit while old inFlightDraft hasn't echoed.
        textView.text = "first and second"
        textView.selectedRange = NSRange(location: 16, length: 0)
        coordinator.textViewDidChange(textView)
        coordinator.submit()

        // Submit must immediately send the updated draft instead of staying stuck on "first".
        XCTAssertTrue(sentEdits.last?.contains("first and second") == true)
        XCTAssertTrue(sentRawPty.isEmpty)

        // Simulate retries exhausting during disconnect, then connection becoming ready.
        for _ in 0..<8 {
            coordinator.retryPendingEdit()
        }
        let editsBeforeReconnect = sentEdits.count
        coordinator.handleConnectionReady()
        XCTAssertGreaterThan(sentEdits.count, editsBeforeReconnect, "Reconnect must flush stuck pending edit")

        // Server echoes the full draft -> pendingSubmit releases CR immediately.
        coordinator.applyProgramText("first and second")
        XCTAssertEqual(sentRawPty, [Data([0x0D])])
    }
}
