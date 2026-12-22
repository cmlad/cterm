import AppKit
import CryptoKit
import os
import XCTest

final class TspDictationTests: XCTestCase {
    @MainActor
    private func makeOffscreenWindow(width: CGFloat = 800, height: CGFloat = 260, contentView: NSView) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: -4000, y: -4000, width: width, height: height),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        contentView.frame = NSRect(x: 0, y: 0, width: width, height: height)
        window.contentView = contentView
        contentView.layoutSubtreeIfNeeded()
        return window
    }

    @MainActor
    private func makeComposerSurface(
        text: String = "",
        cursor: Int = 0,
        hold: [String] = ["space", "f1"],
        readonly: Bool = false,
        mode: String? = nil,
        includeLegacyDictation: Bool = true,
        includeModalOverlay: Bool = false,
        extraMainEditorFocused: Bool = false
    ) -> (TspSession, TspSurfaceView, NSWindow) {
        let session = TspSession(role: .authoritative) { _ in }
        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit","hold"]}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:dict","mode":"inline","title":"omp","font":"sans"}"#.utf8))

        var editorProps: [String: Any] = ["text": text, "cursor": cursor, "hold": hold]
        if readonly { editorProps["readonly"] = true }
        if let mode { editorProps["mode"] = mode }

        var barChildren: [[String: Any]] = [
            ["id": "model", "k": "row", "p": ["role": "omp.composer.model"], "c": [
                ["id": "model/n", "k": "text", "p": ["text": "Gemini 4 Neon"]],
            ]],
        ]
        if includeLegacyDictation {
            barChildren.append([
                "id": "dict",
                "k": "row",
                "p": ["role": "omp.composer.dictation", "title": "Start dictation", "actions": ["click": "dictation.toggle"]],
                "c": [["id": "dict/icon", "k": "icon", "p": ["name": "mic"]]],
            ])
        }

        var mainChildren: [[String: Any]] = []
        if extraMainEditorFocused {
            mainChildren.append([
                "id": "ask_input",
                "k": "editor",
                "p": ["text": "ask", "cursor": 3],
            ])
        }

        var ops: [[Any]] = [
            ["add", "main", "s:dict", NSNull(), ["id": "main", "k": "col", "c": mainChildren]],
            ["add", "dock", "s:dict", NSNull(), [
                "id": "dock",
                "k": "col",
                "c": [
                    ["id": "ed", "k": "col", "p": ["role": "omp.editor"], "c": [
                        ["id": "line", "k": "row", "p": ["role": "omp.composer.line"], "c": [
                            ["id": "input", "k": "editor", "p": editorProps],
                        ]],
                        ["id": "bar", "k": "row", "p": ["role": "omp.composer.bar"], "c": barChildren],
                    ]],
                ],
            ]],
            ["focus", extraMainEditorFocused ? "ask_input" : "input"],
        ]
        if includeModalOverlay {
            ops.append([
                "add", "layer", "s:dict", NSNull(), [
                    "id": "layer",
                    "k": "col",
                    "c": [
                        ["id": "modal", "k": "box", "p": ["modal": true], "c": [
                            ["id": "modal/t", "k": "text", "p": ["text": "Modal"]],
                        ]],
                    ],
                ],
            ])
        }

        let frameObj: [String: Any] = ["sf": "s:dict", "s": 1, "ops": ops]
        let jsonData = try! JSONSerialization.data(withJSONObject: frameObj)
        var payload = Data("f;".utf8)
        payload.append(jsonData)
        session.handleApcPayload(payload)

        let view = TspSurfaceView(session: session)
        view.nativeDictationEnabled = true
        view.isActivePaneProvider = { true }
        let window = makeOffscreenWindow(contentView: view)
        view.renderNow()
        return (session, view, window)
    }

    @MainActor
    private func findView(withIdentifier id: String, in root: NSView) -> NSView? {
        if root.identifier?.rawValue == id { return root }
        for sub in root.subviews {
            if let found = findView(withIdentifier: id, in: sub) { return found }
        }
        return nil
    }

    @MainActor
    func testNativeDictationOwnershipAndSpaceHoldSuppression() throws {
        // 1. Eligible dock composer: cTerm claims ownership, mounts native mic, suppresses legacy dictation, strips "space" from holdKeys.
        let (session, view, window) = makeComposerSurface(hold: ["space", "f1"])
        withExtendedLifetime(window) {
            XCTAssertNotNil(view.activeNativeDictationTarget())
            XCTAssertTrue(view.nativeEditorView.nativeSpaceHoldEnabled)
            XCTAssertEqual(view.nativeEditorView.holdKeys, ["f1"])
            XCTAssertNotNil(findView(withIdentifier: "tsp:cterm.dictation.mic", in: view))
            XCTAssertNil(findView(withIdentifier: "tsp:dict", in: view))

            // In-place dock update keeps "space" stripped and nativeSpaceHoldEnabled true.
            session.handleApcPayload(Data(#"f;{"sf":"s:dict","s":2,"ops":[["set","input",{"text":"hi","cursor":2,"hold":["space","f1"]}]]}"#.utf8))
            view.renderNow()
            XCTAssertTrue(view.nativeEditorView.nativeSpaceHoldEnabled)
            XCTAssertEqual(view.nativeEditorView.holdKeys, ["f1"])
        }

        // 2. Readonly / vim-normal / modal overlay / focused ask editor in main must NOT claim native dictation ownership.
        let (_, roView, roWin) = makeComposerSurface(readonly: true)
        withExtendedLifetime(roWin) {
            XCTAssertNil(roView.activeNativeDictationTarget())
            XCTAssertNil(findView(withIdentifier: "tsp:cterm.dictation.mic", in: roView))
        }

        let (_, vimView, vimWin) = makeComposerSurface(mode: "normal")
        withExtendedLifetime(vimWin) {
            XCTAssertNil(vimView.activeNativeDictationTarget())
            XCTAssertNil(findView(withIdentifier: "tsp:cterm.dictation.mic", in: vimView))
        }

        let (_, modalView, modalWin) = makeComposerSurface(includeModalOverlay: true)
        withExtendedLifetime(modalWin) {
            XCTAssertNil(modalView.activeNativeDictationTarget())
        }

        let (_, askView, askWin) = makeComposerSurface(extraMainEditorFocused: true)
        withExtendedLifetime(askWin) {
            XCTAssertNil(askView.activeNativeDictationTarget())
        }
    }

    @MainActor
    func testImmediateLocalSpaceHoldAndReturnSettle() throws {
        let editor = TspEditorTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 78))
        let window = makeOffscreenWindow(width: 400, height: 120, contentView: editor)
        window.makeFirstResponder(editor)
        withExtendedLifetime(window) {
            editor.activeSurfaceId = "s:1"
            editor.activeNodeId = "input"
            editor.nativeSpaceHoldEnabled = true
            editor.holdDurationSeconds = 0.03

            var sentEdits: [(String, Int)] = []
            editor.onEdit = { _, _, _, _, text, cursor, _ in
                sentEdits.append((text, cursor))
            }

            var startedTokens: [UInt64] = []
            var endedTokens: [UInt64] = []
            var nextToken: UInt64 = 100
            editor.onNativeSpaceHoldStart = { _, _ in
                let t = nextToken
                nextToken += 1
                startedTokens.append(t)
                return t
            }
            editor.onNativeSpaceHoldEnd = { token in
                endedTokens.append(token)
            }

            // 1. Collapsed-caret Space hold deletes initial space and starts immediately WITHOUT waiting for edit ack.
            let commaDown = NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                characters: ",",
                charactersIgnoringModifiers: ",",
                isARepeat: false,
                keyCode: 0x2B
            )!
            editor.keyDown(with: commaDown)
            XCTAssertEqual(editor.string, ",")
            XCTAssertFalse(sentEdits.isEmpty, "Initial comma edit is unacked")

            let holdStarted = expectation(description: "native Comma hold fires immediately without edit ack")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                holdStarted.fulfill()
            }
            wait(for: [holdStarted], timeout: 1.0)

            XCTAssertEqual(startedTokens, [100])
            XCTAssertEqual(editor.string, "", "Initial comma must be deleted when hold threshold fires")

            // Reparenting during dock rebuild must NOT release active hold.
            editor.isReparenting = true
            window.makeFirstResponder(nil)
            window.makeFirstResponder(editor)
            editor.isReparenting = false
            XCTAssertTrue(endedTokens.isEmpty)

            // Releasing Comma calls onNativeSpaceHoldEnd immediately without waiting for ack.
            let commaUp = NSEvent.keyEvent(
                with: .keyUp,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                characters: ",",
                charactersIgnoringModifiers: ",",
                isARepeat: false,
                keyCode: 0x2B
            )!
            editor.keyUp(with: commaUp)
            XCTAssertEqual(endedTokens, [100])

            // 2. Non-empty selection: Comma behaves as normal replacement and does NOT start native hold.
            editor.syncFromProgram(surfaceId: "s:1", nodeId: "input", text: "hello", cursorUtf16: 5)
            editor.setSelectedRange(NSRange(location: 0, length: 5))
            editor.keyDown(with: commaDown)
            let noHoldExp = expectation(description: "selection comma does not trigger hold")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { noHoldExp.fulfill() }
            wait(for: [noHoldExp], timeout: 1.0)
            XCTAssertEqual(startedTokens, [100])
            XCTAssertEqual(editor.string, ",")

            // 3. Return preserves autocomplete-first, otherwise settles dictation synchronously BEFORE submit.
            editor.syncFromProgram(surfaceId: "s:1", nodeId: "input", text: "draft", cursorUtf16: 5)
            editor.applyDictationPartial(sessionID: 7, text: "partial")
            XCTAssertEqual(editor.string, "draft partial")
            XCTAssertTrue(editor.hasActiveDictationAnchor)

            var eventsOrder: [String] = []
            var autocompleteActive = true
            editor.hasCaretAnchoredOverlay = { autocompleteActive }
            editor.onAcceptAutocomplete = {
                if autocompleteActive {
                    eventsOrder.append("autocomplete")
                }
                return autocompleteActive
            }
            editor.onSettleDictationBeforeSubmit = {
                eventsOrder.append("settle")
            }
            editor.onSubmit = {
                eventsOrder.append("submit")
            }
            editor.onForwardKey = { _ in
                eventsOrder.append("forwardKey")
            }

            let returnDown = NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                characters: "\r",
                charactersIgnoringModifiers: "\r",
                isARepeat: false,
                keyCode: 0x24
            )!

            // With autocomplete open and an unacked partial edit, Return must wait for whenEditsAcknowledged
            // before accepting autocomplete (never accepting against a stale draft) and must not settle dictation.
            editor.keyDown(with: returnDown)
            XCTAssertTrue(eventsOrder.isEmpty, "Autocomplete must wait for edit ack before firing")
            XCTAssertTrue(editor.hasActiveDictationAnchor)

            editor.syncFromProgram(surfaceId: "s:1", nodeId: "input", text: "draft partial", cursorUtf16: 13)
            let autocompleteRan = expectation(description: "queued autocomplete runs after ack")
            DispatchQueue.main.async { autocompleteRan.fulfill() }
            wait(for: [autocompleteRan], timeout: 1.0)
            XCTAssertEqual(eventsOrder, ["autocomplete"])
            XCTAssertTrue(editor.hasActiveDictationAnchor)

            // Without autocomplete, Return settles dictation synchronously before whenEditsAcknowledged submits.
            eventsOrder.removeAll()
            autocompleteActive = false
            editor.applyDictationPartial(sessionID: 7, text: "partial2")
            editor.keyDown(with: returnDown)
            XCTAssertEqual(eventsOrder.first, "settle")
            XCTAssertFalse(editor.hasActiveDictationAnchor)
            XCTAssertEqual(editor.string, "draft partial2", "Partial text must remain frozen for submit")

            // Acknowledge the edit so queued submit runs.
            editor.syncFromProgram(surfaceId: "s:1", nodeId: "input", text: "draft partial2", cursorUtf16: 14)
            let submitRan = expectation(description: "queued submit runs after ack")
            DispatchQueue.main.async { submitRan.fulfill() }
            wait(for: [submitRan], timeout: 1.0)
            XCTAssertEqual(eventsOrder, ["settle", "submit", "forwardKey"])
        }
    }

    @MainActor
    func testAnchoredPartialsEchoesAndInvalidation() throws {
        let emptyEditor = TspEditorTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 78))
        emptyEditor.activeSurfaceId = "s:empty"
        emptyEditor.activeNodeId = "input"
        emptyEditor.applyDictationPartial(sessionID: 99, text: "Can you hear this?")
        let firstAttrs = emptyEditor.textStorage?.attributes(at: 0, effectiveRange: nil)
        XCTAssertEqual(firstAttrs?[.foregroundColor] as? NSColor, TspPalette.fg)
        XCTAssertEqual((firstAttrs?[.font] as? NSFont)?.pointSize ?? 0, 14, accuracy: 0.1)

        let editor = TspEditorTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 78))
        editor.activeSurfaceId = "s:1"
        editor.activeNodeId = "input"
        editor.syncFromProgram(surfaceId: "s:1", nodeId: "input", text: "Hello", cursorUtf16: 5)

        var invalidatedSessions: [UInt64] = []
        editor.onDictationAnchorInvalidated = { sid in
            invalidatedSessions.append(sid)
        }

        // First partial inserts leading space after non-whitespace.
        editor.applyDictationPartial(sessionID: 42, text: "world")
        XCTAssertEqual(editor.string, "Hello world")
        XCTAssertTrue(editor.hasActiveDictationAnchor)

        // Second partial replaces the previous partial in place.
        editor.applyDictationPartial(sessionID: 42, text: "world today")
        XCTAssertEqual(editor.string, "Hello world today")

        // Delayed echo of earlier partial must NOT invalidate the anchor or clobber newer text.
        editor.syncFromProgram(surfaceId: "s:1", nodeId: "input", text: "Hello world", cursorUtf16: 11)
        XCTAssertEqual(editor.string, "Hello world today")
        XCTAssertTrue(editor.hasActiveDictationAnchor)
        XCTAssertTrue(invalidatedSessions.isEmpty)

        // Final commits segment and advances anchor; next partial inserts separating space.
        editor.commitDictationFinal(sessionID: 42, text: "world today.")
        XCTAssertEqual(editor.string, "Hello world today.")
        editor.applyDictationPartial(sessionID: 42, text: "Next")
        XCTAssertEqual(editor.string, "Hello world today. Next")

        // Manual caret move outside the partial invalidates the anchor and notifies controller.
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        XCTAssertFalse(editor.hasActiveDictationAnchor)
        XCTAssertEqual(invalidatedSessions, [42])

        // Authoritative replacement (e.g., draft clear) invalidates a new session anchor.
        editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
        editor.applyDictationPartial(sessionID: 43, text: "more")
        XCTAssertTrue(editor.hasActiveDictationAnchor)
        editor.syncFromProgram(surfaceId: "s:1", nodeId: "input", text: "", cursorUtf16: 0)
        XCTAssertFalse(editor.hasActiveDictationAnchor)
        XCTAssertEqual(invalidatedSessions, [42, 43])
    }

    func testUtteranceTimelineRolloverFlushAndStalePartialGuard() throws {
        // Use scaled-down window parameters to exercise exact sample math cleanly.
        var timeline = SttUtteranceTimeline(
            windowSamples: 512,
            preRollSamples: 1024,
            partialIntervalSamples: 1024,
            maxUtteranceSamples: 2048,
            minFlushSamples: 256,
            minFlushRms: 0.003
        )

        // 1. Feed 6 windows (3072 samples) of continuous detected speech -> should emit partial at 1024,
        //    hard rollover segment at 2048 (utterance 1), invoke onHardRollover to reset native VAD,
        //    and continue utterance 2 with zero gap.
        let speechChunk = [Float](repeating: 0.1, count: 512)
        var allEvents: [SttEndpointerEvent] = []
        var rolloverResets = 0
        for _ in 0..<6 {
            let evs = timeline.appendAudio(
                speechChunk,
                onHardRollover: { rolloverResets += 1 },
                feedVadWindow: { _ in (detected: true, completedSegments: []) }
            )
            allEvents.append(contentsOf: evs)
        }

        let rolloverSegments = allEvents.compactMap { ev -> (UInt64, Int)? in
            if case .segment(let uid, let audio) = ev { return (uid, audio.count) }
            return nil
        }
        XCTAssertEqual(rolloverResets, 1, "Forced 20 s rollover must reset native VAD history")
        XCTAssertEqual(rolloverSegments.count, 1)
        XCTAssertEqual(rolloverSegments.first?.0, 1)
        XCTAssertEqual(rolloverSegments.first?.1, 2048)
        XCTAssertEqual(timeline.vadTimelineBaseSample, 2048)
        XCTAssertTrue(timeline.inSpeech, "Timeline must stay inSpeech across forced rollover")
        XCTAssertEqual(timeline.utteranceID, 2)

        // 2. After VAD reset at 2048, Silero emits a segment with local startSample = 0 covering the
        //    next 1536 samples ([2048, 3584) globally) -> translated with zero overlap and zero gap.
        let vadSegSamples = [Float](repeating: 0.2, count: 1536)
        let afterVad = timeline.appendAudio(speechChunk) { _ in
            (detected: false, completedSegments: [(startSample: Int64(0), samples: vadSegSamples)])
        }
        XCTAssertEqual(afterVad.count, 1)
        if case .segment(let uid, let audio) = afterVad[0] {
            XCTAssertEqual(uid, 2)
            XCTAssertEqual(audio.count, 1536)
        } else {
            XCTFail("Expected rebased VAD segment")
        }
        XCTAssertFalse(timeline.inSpeech)
        XCTAssertEqual(timeline.utteranceID, 3)

        // 3. Trailing sub-window (< 512 samples) + flush: must zero-pad into flushVad and flush remaining speech.
        let onset = timeline.appendAudio(speechChunk) { _ in (detected: true, completedSegments: []) }
        XCTAssertTrue(onset.isEmpty)
        let subWindow = [Float](repeating: 0.15, count: 300)
        let noEventsYet = timeline.appendAudio(subWindow) { _ in
            XCTFail("Sub-window < 512 must not call feedVadWindow yet")
            return (detected: false, completedSegments: [])
        }
        XCTAssertTrue(noEventsYet.isEmpty)

        var receivedPaddedCount = 0
        let flushed = timeline.flush { padded in
            receivedPaddedCount = padded.count
            return []
        }
        XCTAssertEqual(receivedPaddedCount, 512, "Trailing sub-window must be zero-padded to 512 samples for Silero flush")
        XCTAssertEqual(flushed.count, 1)
        if case .segment(let uid, let audio) = flushed[0] {
            XCTAssertEqual(uid, 3)
            XCTAssertGreaterThanOrEqual(audio.count, 512 + 300)
        } else {
            XCTFail("Expected final flushed segment")
        }
    }

    @MainActor
    func testComposerCancelRestoresSelectionAndEmptyFinalClearsPartial() throws {
        let editor = TspEditorTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 78))
        editor.activeSurfaceId = "s:1"
        editor.activeNodeId = "input"
        editor.syncFromProgram(surfaceId: "s:1", nodeId: "input", text: "Hello world!", cursorUtf16: 12)

        var emittedTexts: [String] = []
        editor.onEdit = { _, _, from, to, text, _, _ in
            emittedTexts.append("\(from):\(to):\(text)")
        }

        // 1. Select "world", apply provisional partial, then Cancel -> original selection text & range restored.
        editor.setSelectedRange(NSRange(location: 6, length: 5))
        editor.applyDictationPartial(sessionID: 1, text: "dictated")
        XCTAssertEqual(editor.string, "Hello dictated!")
        editor.clearDictationAnchor(sessionID: 1, discardPartial: true)
        XCTAssertEqual(editor.string, "Hello world!")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 6, length: 5))
        XCTAssertFalse(emittedTexts.isEmpty)

        // 2. Provisional partial followed by empty final restores original selection and clears anchor.
        editor.applyDictationPartial(sessionID: 2, text: "noise")
        XCTAssertEqual(editor.string, "Hello noise!")
        editor.commitDictationFinal(sessionID: 2, text: "")
        XCTAssertEqual(editor.string, "Hello world!")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 6, length: 5))
        XCTAssertFalse(editor.hasActiveDictationAnchor)

        // 3. Collapsed-caret partial followed by empty final clears the partial cleanly without deleting pre-existing text.
        editor.syncFromProgram(surfaceId: "s:1", nodeId: "input", text: "Hello", cursorUtf16: 5)
        editor.applyDictationPartial(sessionID: 3, text: "uh")
        XCTAssertEqual(editor.string, "Hello uh")
        editor.commitDictationFinal(sessionID: 3, text: "")
        XCTAssertEqual(editor.string, "Hello")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 5, length: 0))
    }

    @MainActor
    func testModalOpenAndCloseUpdatesOwnershipWithoutDockOrFocusChange() throws {
        let (session, view, window) = makeComposerSurface(hold: ["space", "f1"])
        withExtendedLifetime(window) {
            XCTAssertNotNil(findView(withIdentifier: "tsp:cterm.dictation.mic", in: view))
            XCTAssertTrue(view.nativeEditorView.nativeSpaceHoldEnabled)
            XCTAssertEqual(view.nativeEditorView.holdKeys, ["f1"])

            // Open modal layer WITHOUT modifying dock or document focus.
            session.handleApcPayload(Data(#"f;{"sf":"s:dict","s":2,"ops":[["add","layer","s:dict",null,{"id":"layer","k":"col","c":[{"id":"modal","k":"box","p":{"modal":true},"c":[{"id":"modal/t","k":"text","p":{"text":"Confirm"}}]}]}]]}"#.utf8))
            view.renderNow()
            XCTAssertNil(view.activeNativeDictationTarget())
            XCTAssertNil(findView(withIdentifier: "tsp:cterm.dictation.mic", in: view))
            XCTAssertFalse(view.nativeEditorView.nativeSpaceHoldEnabled)

            // Close modal layer WITHOUT modifying dock or document focus -> native ownership restores.
            session.handleApcPayload(Data(#"f;{"sf":"s:dict","s":3,"ops":[["del","layer"]]}"#.utf8))
            view.renderNow()
            XCTAssertNotNil(view.activeNativeDictationTarget())
            XCTAssertNotNil(findView(withIdentifier: "tsp:cterm.dictation.mic", in: view))
            XCTAssertTrue(view.nativeEditorView.nativeSpaceHoldEnabled)
            XCTAssertEqual(view.nativeEditorView.holdKeys, ["f1"])
        }
    }

    @MainActor
    func testInferenceSchedulerPreservesFinalOrderAndSignalsExplicitOverload() async throws {
        let gate = DispatchSemaphore(value: 0)
        let firstStarted = DispatchSemaphore(value: 0)
        let scheduler = SttInferenceScheduler(
            maxQueuedSegments: 2,
            idleUnloadSeconds: 60,
            decodeAudio: { audio in
                let tag = Int(audio.first ?? 0)
                if tag == 1 {
                    firstStarted.signal()
                    gate.wait()
                }
                return "seg-\(tag)"
            },
            unloadModel: {}
        )

        var delivered: [String] = []
        var overloadedSession: UInt64?
        scheduler.beginSession(
            sessionID: 10,
            onPartial: { _, _, _ in },
            onSegment: { _, _, text in delivered.append(text) },
            onOverload: { sid in overloadedSession = sid }
        )

        // Start decoding seg-1 (blocks on gate), then queue seg-2 and seg-3 (fills 2-slot queue).
        scheduler.enqueue(sessionID: 10, events: [.segment(utteranceID: 1, audio: [1])])
        XCTAssertEqual(firstStarted.wait(timeout: .now() + 2.0), .success)
        scheduler.enqueue(sessionID: 10, events: [
            .segment(utteranceID: 2, audio: [2]),
            .segment(utteranceID: 3, audio: [3]),
        ])
        // Release decoder and finish -> all 3 finals must arrive in exact FIFO order (zero silent drops).
        gate.signal()
        await scheduler.finishSession(sessionID: 10, finalEvents: [])
        XCTAssertEqual(delivered, ["seg-1", "seg-2", "seg-3"])
        XCTAssertNil(overloadedSession)

        // Now exceed maxQueuedSegments while decoder is stalled -> must explicitly signal overload.
        scheduler.beginSession(
            sessionID: 11,
            onPartial: { _, _, _ in },
            onSegment: { _, _, _ in },
            onOverload: { sid in overloadedSession = sid }
        )
        scheduler.enqueue(sessionID: 11, events: [.segment(utteranceID: 1, audio: [1])])
        XCTAssertEqual(firstStarted.wait(timeout: .now() + 2.0), .success)
        scheduler.enqueue(sessionID: 11, events: [
            .segment(utteranceID: 2, audio: [2]),
            .segment(utteranceID: 3, audio: [3]),
            .segment(utteranceID: 4, audio: [4]),
        ])
        gate.signal()
        let deadline = Date().addingTimeInterval(2.0)
        while overloadedSession == nil && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(overloadedSession, 11)
        scheduler.shutdown()
    }

    @MainActor
    func testInferenceSchedulerIdleUnloadAfterNormalStopAndCanceledByNewSession() async throws {
        let unloadCounter = OSAllocatedUnfairLock(initialState: 0)
        let scheduler = SttInferenceScheduler(
            maxQueuedSegments: 4,
            idleUnloadSeconds: 0.06,
            decodeAudio: { _ in "ok" },
            unloadModel: { unloadCounter.withLock { $0 += 1 } }
        )

        // 1. Normal Stop must retire activeSessionID and unload after idle interval.
        scheduler.beginSession(sessionID: 1, onPartial: { _, _, _ in }, onSegment: { _, _, _ in }, onOverload: { _ in })
        scheduler.enqueue(sessionID: 1, events: [.segment(utteranceID: 1, audio: [0.1])])
        await scheduler.finishSession(sessionID: 1, finalEvents: [])
        try await Task.sleep(nanoseconds: 140_000_000)
        XCTAssertEqual(unloadCounter.withLock { $0 }, 1, "Normal Stop must unload model after idle interval")

        // 2. Starting a new session before the idle interval must cancel the pending unload.
        scheduler.beginSession(sessionID: 2, onPartial: { _, _, _ in }, onSegment: { _, _, _ in }, onOverload: { _ in })
        await scheduler.finishSession(sessionID: 2, finalEvents: [])
        try await Task.sleep(nanoseconds: 20_000_000)
        scheduler.beginSession(sessionID: 3, onPartial: { _, _, _ in }, onSegment: { _, _, _ in }, onOverload: { _ in })
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(unloadCounter.withLock { $0 }, 1, "Newer session must not be unloaded by prior session's idle timer")
        scheduler.shutdown()
    }

    @MainActor
    func testInferenceSchedulerAbandonedWarmLoadSchedulesIdleUnload() async throws {
        let unloadCounter = OSAllocatedUnfairLock(initialState: 0)
        let loadGate = DispatchSemaphore(value: 0)
        let loadStarted = DispatchSemaphore(value: 0)
        let scheduler = SttInferenceScheduler(
            maxQueuedSegments: 4,
            idleUnloadSeconds: 0.05,
            decodeAudio: { _ in "ok" },
            unloadModel: { unloadCounter.withLock { $0 += 1 } }
        )

        // Start a gated warm-load that finishes with no active session (abandoned during handoff/cancel).
        let loadTask = Task.detached {
            try await scheduler.runOnInferenceQueue {
                loadStarted.signal()
                loadGate.wait()
            }
        }
        XCTAssertEqual(loadStarted.wait(timeout: .now() + 2.0), .success)
        loadTask.cancel()
        loadGate.signal()
        _ = try? await loadTask.value

        try await Task.sleep(nanoseconds: 140_000_000)
        XCTAssertEqual(unloadCounter.withLock { $0 }, 1, "Abandoned warm-load with no successor must schedule idle unload")
        scheduler.shutdown()
    }

    func testUtteranceTimelineRolloverThenSilenceEndsSpeechAndAllowsNewUtterance() throws {
        // Use partialIntervalSamples < postRolloverGraceSamples (matching production 7200 < 8000)
        // to ensure no spurious partial is emitted during post-rollover silence before grace expiry.
        var timeline = SttUtteranceTimeline(
            windowSamples: 512,
            preRollSamples: 1024,
            partialIntervalSamples: 1024,
            maxUtteranceSamples: 2048,
            minFlushSamples: 512,
            minFlushRms: 0.003,
            postRolloverGraceSamples: 1536
        )
        let speechChunk = [Float](repeating: 0.1, count: 512)
        let silenceChunk = [Float](repeating: 0.0, count: 512)

        // 1. Trigger forced rollover at 2048 samples.
        var rolloverCount = 0
        for _ in 0..<4 {
            _ = timeline.appendAudio(
                speechChunk,
                onHardRollover: { rolloverCount += 1 },
                feedVadWindow: { _ in (detected: true, completedSegments: []) }
            )
        }
        XCTAssertEqual(rolloverCount, 1)
        XCTAssertTrue(timeline.inSpeech)

        // 2. Speaker pauses right at rollover (Silero returns detected == false for >= postRolloverGraceSamples).
        var silenceEvents: [SttEndpointerEvent] = []
        for _ in 0..<4 {
            silenceEvents.append(contentsOf: timeline.appendAudio(silenceChunk) { _ in
                (detected: false, completedSegments: [])
            })
        }
        XCTAssertFalse(timeline.inSpeech, "Post-rollover silence must exit carried speech instead of decoding silence forever")
        XCTAssertTrue(silenceEvents.isEmpty, "Pure silence after rollover must not emit spurious partials or segments")

        // 3. New speech onset later cleanly starts a new utterance.
        var resumedEvents: [SttEndpointerEvent] = []
        for _ in 0..<3 {
            resumedEvents.append(contentsOf: timeline.appendAudio(speechChunk) { _ in
                (detected: true, completedSegments: [])
            })
        }
        XCTAssertTrue(timeline.inSpeech)
        XCTAssertTrue(resumedEvents.contains(where: {
            if case .partial(let uid, _) = $0 { return uid == 2 }
            return false
        }))
    }

    @MainActor
    func testTspOverlayAndModalBlockRawPaneDictation() throws {
        // 1. Empty / hidden TSP overlay does NOT block raw terminal dictation.
        let rawSession = TspSession(role: .authoritative) { _ in }
        let rawOverlay = TspSurfaceView(session: rawSession)
        let rawWindow = makeOffscreenWindow(contentView: rawOverlay)
        withExtendedLifetime(rawWindow) {
            rawOverlay.renderNow()
            XCTAssertTrue(rawOverlay.isHidden)
            XCTAssertFalse(rawOverlay.blocksRawPaneDictation)

            // When a TSP surface opens on the pane, raw dictation is immediately blocked.
            rawSession.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp","features":["edit"]}"#.utf8))
            rawSession.handleApcPayload(Data(#"o;{"id":"s:takeover","mode":"inline","title":"omp","font":"sans"}"#.utf8))
            rawSession.handleApcPayload(Data(#"f;{"sf":"s:takeover","s":1,"ops":[["add","main","s:takeover",null,{"id":"main","k":"col"}]]}"#.utf8))
            rawOverlay.renderNow()
            XCTAssertFalse(rawOverlay.isHidden)
            XCTAssertTrue(rawOverlay.blocksRawPaneDictation)
        }

        // 2. Modal overlay over a TSP composer makes TSP composer ineligible AND blocks raw PTY fallback.
        let (_, modalOverlay, modalWindow) = makeComposerSurface(includeModalOverlay: true)
        withExtendedLifetime(modalWindow) {
            XCTAssertNil(modalOverlay.activeNativeDictationTarget())
            XCTAssertTrue(modalOverlay.blocksRawPaneDictation)
        }
    }

    @MainActor
    func testTwoPaneHandoffLaunchesPaneBWhenPaneAClosesDuringFinalization() throws {
        let coord = SttSessionHandoffCoordinator<String>()
        var launched: [(String, UInt64)] = []

        // Pane A starts recording.
        let entryA = coord.beginActive(target: "paneA", holdToken: nil)
        XCTAssertEqual(coord.active?.target, "paneA")

        // Pane B requests start while Pane A begins finalizing.
        coord.markFinalizing(sessionID: entryA.sessionID)
        coord.queuePending(target: "paneB", holdToken: nil, validate: { true }) { sid, _ in
            launched.append(("paneB", sid))
        }

        // Pane A closes mid-finalization -> retiring A with launchPending: true MUST launch Pane B.
        coord.retireActive(expectedSessionID: entryA.sessionID, launchPending: true) { _ in }
        XCTAssertEqual(launched.count, 1)
        XCTAssertEqual(launched.first?.0, "paneB")
        XCTAssertEqual(coord.active?.target, "paneB")

        // Now queue Pane C via Space hold, release its hold token BEFORE Pane B finishes -> C must NOT launch.
        let holdTokenC = coord.allocateHoldToken()
        coord.queuePending(target: "paneC", holdToken: holdTokenC, validate: { true }) { sid, _ in
            launched.append(("paneC", sid))
        }
        XCTAssertTrue(coord.releasePendingHold(token: holdTokenC))
        coord.retireActive(expectedSessionID: coord.active?.sessionID, launchPending: true) { _ in }
        XCTAssertEqual(launched.count, 1, "Released pending Space hold must not launch after outgoing pane retires")
        XCTAssertNil(coord.active)
    }

    func testModelStoreCancelDuringTransferCleansStagingAndRetries() async throws {
        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("cterm-stt-store-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let payload = Data("hello-stt-model-bytes".utf8)
        let sha = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        let spec = SttModelFileSpec(
            repo: SttModelManifest.fluidRepo,
            revision: SttModelManifest.fluidRevision,
            filename: "vocab.txt",
            expectedBytes: Int64(payload.count),
            expectedSha256: sha
        )

        SttStubURLProtocol.configure(payload: payload, stallFirstRequest: true)
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [SttStubURLProtocol.self]

        let store = SttModelStore(
            sttBaseDir: tmpRoot.appendingPathComponent("stt", isDirectory: true),
            ompCacheDir: tmpRoot.appendingPathComponent("empty-omp", isDirectory: true),
            manifestFiles: [spec],
            urlSessionConfiguration: cfg
        )

        // 1. Start download, wait until request is in flight, then cancel parent task -> must propagate cancellation & remove staging.
        let task1 = Task {
            try await store.ensureModels { _ in }
        }
        XCTAssertTrue(SttStubURLProtocol.waitForFirstRequestStarted(timeout: 2.0))
        task1.cancel()
        do {
            _ = try await task1.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected.
        }

        let sttDir = tmpRoot.appendingPathComponent("stt", isDirectory: true)
        let entriesAfterCancel = (try? FileManager.default.contentsOfDirectory(atPath: sttDir.path)) ?? []
        XCTAssertFalse(
            entriesAfterCancel.contains(where: { $0.hasPrefix("staging-") }),
            "Staging directory must be cleaned up on cancellation: \(entriesAfterCancel)"
        )

        // 2. Retry succeeds and atomically publishes verified bundle.
        let paths = try await store.ensureModels { _ in }
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.tokens))
    }
}

private nonisolated final class SttStubURLProtocol: URLProtocol, @unchecked Sendable {
    private struct State: Sendable {
        var payload = Data()
        var stallFirstRequest = false
        var requestCount = 0
        var stopped = false
    }
    private static let state = OSAllocatedUnfairLock(initialState: State())
    private static let firstStarted = DispatchSemaphore(value: 0)

    static func configure(payload: Data, stallFirstRequest: Bool) {
        state.withLock { s in
            s.payload = payload
            s.stallFirstRequest = stallFirstRequest
            s.requestCount = 0
            s.stopped = false
        }
    }

    static func waitForFirstRequestStarted(timeout: TimeInterval) -> Bool {
        firstStarted.wait(timeout: .now() + timeout) == .success
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let (shouldStall, payload): (Bool, Data) = Self.state.withLock { s in
            s.requestCount += 1
            return (s.stallFirstRequest && s.requestCount == 1, s.payload)
        }
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Length": "\(payload.count)"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if shouldStall {
            // Send partial chunk and stall until cancelled.
            client?.urlProtocol(self, didLoad: payload.prefix(4))
            Self.firstStarted.signal()
            return
        }
        client?.urlProtocol(self, didLoad: payload)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {
        Self.state.withLock { $0.stopped = true }
    }
}
