import AppKit
import XCTest

final class TspTests: XCTestCase {
    // MARK: - Wire Splitting & Chunking (§2.2, §2.4)

    func testSplitTspStopsAtJsonBodyContainingEqualsAndSemicolon() {
        let raw = Data(#"f;{"a":"x=1;y"}"#.utf8)
        let msg = TspWire.split(raw)
        XCTAssertEqual(msg?.verb, "f")
        XCTAssertTrue(msg?.params.isEmpty == true)
        XCTAssertEqual(String(data: msg?.body ?? Data(), encoding: .utf8), #"{"a":"x=1;y"}"#)
    }

    func testSplitTspExtractsValidParamsAndPreservesBody() {
        let raw = Data(#"f;c=chunk-1;m=1;{"sf":"s:1"}"#.utf8)
        let msg = TspWire.split(raw)
        XCTAssertEqual(msg?.verb, "f")
        XCTAssertEqual(msg?.param("c"), "chunk-1")
        XCTAssertEqual(msg?.param("m"), "1")
        XCTAssertEqual(String(data: msg?.body ?? Data(), encoding: .utf8), #"{"sf":"s:1"}"#)
    }

    func testReassemblerHandlesSplitUtf8MultibyteAndInterruptions() {
        let reassembler = TspReassembler()
        // "Ü—😀" split right inside UTF-8 multibyte bytes (including 0x9C in Ü = C3 9C).
        let full = Data(#"{"text":"Ü—😀"}"#.utf8)
        let mid = full.count / 2
        let part1 = TspMessage(verb: "f", params: [("c", "1"), ("m", "1")], body: Data(full[..<mid]))
        let part2 = TspMessage(verb: "f", params: [("c", "1")], body: Data(full[mid...]))

        let out1 = reassembler.feed(part1)
        XCTAssertNil(out1.errorMessage)
        XCTAssertNil(out1.completeMessage)

        let out2 = reassembler.feed(part2)
        XCTAssertNil(out2.errorMessage)
        XCTAssertEqual(out2.completeMessage?.verb, "f")
        XCTAssertEqual(out2.completeMessage?.body, full)

        // Interruption drops pending chunk and emits error while still processing interrupter.
        _ = reassembler.feed(TspMessage(verb: "f", params: [("c", "2"), ("m", "1")], body: Data("abc".utf8)))
        let interrupted = reassembler.feed(TspMessage(verb: "o", params: [], body: Data("{}".utf8)))
        XCTAssertEqual(interrupted.errorMessage, "chunked f message c=2 dropped: interrupted")
        XCTAssertEqual(interrupted.completeMessage?.verb, "o")
    }

    // MARK: - Document Ops & UTF-16 Splice (§5.2)

    func testUtf16SpliceHandlesEmojiAndRejectsSplitSurrogatePair() {
        let doc = TspDocument(surfaceId: "s:1", nowMs: 1000)
        let allowed = TspCapabilities.supportedKindsSet
        let addErrors = doc.applyFrame(ops: [
            .array([.string("add"), .string("ed"), .string("s:1"), .null, .object([
                "id": .string("ed"),
                "k": .string("editor"),
                "p": .object(["text": .string("a😀b")]),
            ])]),
        ], allowedKinds: allowed, nowMs: 1000)
        XCTAssertTrue(addErrors.isEmpty)
        XCTAssertEqual(doc.node("ed")?.props["text"]?.stringValue, "a😀b")

        // "a" (1) + "😀" (2 UTF-16 units: indices 1,2) + "b" (1: index 3) => total 4 UTF-16 units.
        // Splitting inside the surrogate pair at offset 2 MUST fail without mutating text.
        let badStart = doc.applyFrame(ops: [
            .array([.string("splice"), .string("ed"), .number(2), .number(1), .string("X")]),
        ], allowedKinds: allowed, nowMs: 1001)
        XCTAssertEqual(badStart.count, 1)
        XCTAssertEqual(doc.node("ed")?.props["text"]?.stringValue, "a😀b")

        // Replacing the whole emoji at UTF-16 range 1..<3 succeeds.
        let good = doc.applyFrame(ops: [
            .array([.string("splice"), .string("ed"), .number(1), .number(2), .string("OK")]),
        ], allowedKinds: allowed, nowMs: 1002)
        XCTAssertTrue(good.isEmpty)
        XCTAssertEqual(doc.node("ed")?.props["text"]?.stringValue, "aOKb")
    }

    func testAtomicAddValidationAndDirtySubtreeStamps() {
        let doc = TspDocument(surfaceId: "s:1", nowMs: 1000)
        let allowed = TspCapabilities.supportedKindsSet

        // Subtree contains an invalid child kind → entire `add` must be rejected atomically.
        let errs = doc.applyFrame(ops: [
            .array([.string("add"), .string("box"), .string("s:1"), .null, .object([
                "id": .string("box"),
                "k": .string("col"),
                "c": .array([
                    .object(["id": .string("bad"), "k": .string("not_a_real_kind")]),
                ]),
            ])]),
        ], allowedKinds: allowed, nowMs: 1000)
        XCTAssertEqual(errs.count, 1)
        XCTAssertNil(doc.node("box"))
        XCTAssertNil(doc.node("bad"))

        // Valid add + text append updates ancestor subtreeVersion.
        let ok = doc.applyFrame(ops: [
            .array([.string("add"), .string("main"), .string("s:1"), .null, .object(["id": .string("main"), "k": .string("col")])]),
            .array([.string("add"), .string("m1"), .string("main"), .null, .object(["id": .string("m1"), "k": .string("md"), "p": .object(["text": .string("hi")])])]),
        ], allowedKinds: allowed, nowMs: 1000)
        XCTAssertTrue(ok.isEmpty)
        let beforeRootSubtree = doc.root.subtreeVersion

        _ = doc.applyFrame(ops: [
            .array([.string("text"), .string("m1"), .string("append"), .string(" there")]),
        ], allowedKinds: allowed, nowMs: 1005)
        XCTAssertEqual(doc.node("m1")?.props["text"]?.stringValue, "hi there")
        XCTAssertGreaterThan(doc.root.subtreeVersion, beforeRootSubtree)
    }

    // MARK: - Handshake, Credit Backpressure & No-Leak Exit (§3.2, §4.4, §6.1)

    func testSynchronousHelloReplyValidatesVersionOne() throws {
        let valid = Data(#"q;{"q":"hello","v":[1],"app":"omp","ver":"18.10.0"}"#.utf8)
        let reply = try XCTUnwrap(TspCapabilities.synchronousHelloReply(
            afterTspSemi: valid,
            cols: 120,
            cellW: 8,
            cellH: 16,
            dark: true,
            hour12: false
        ))
        let text = try XCTUnwrap(String(data: reply, encoding: .utf8))
        XCTAssertTrue(text.hasPrefix("\u{1B}_tsp;r;"))
        XCTAssertTrue(text.hasSuffix("\u{1B}\\"))
        XCTAssertTrue(text.contains(#""r":"hello""#))
        XCTAssertTrue(text.contains(#""cols":120"#))

        // Unsupported version must produce NO reply at all (§3.2).
        let v2Only = Data(#"q;{"q":"hello","v":[2],"app":"omp"}"#.utf8)
        XCTAssertNil(TspCapabilities.synchronousHelloReply(
            afterTspSemi: v2Only,
            cols: 120,
            cellW: 8,
            cellH: 16
        ))
    }

    @MainActor
    func testCreditBackpressureCoalesces100FramesIntoSingleAckAndZeroLeakOnExit() throws {
        var sent: [String] = []
        let session = TspSession(replyToHelloOnMainActor: true) { data in
            sent.append(String(decoding: data, as: UTF8.self))
        }

        session.handleApcPayload(Data(#"q;{"q":"hello","v":[1],"app":"omp"}"#.utf8))
        session.handleApcPayload(Data(#"o;{"id":"s:1","mode":"inline","title":"omp","role":"omp.session"}"#.utf8))
        session.handleApcPayload(Data(##"t;{"sf":"s:1","dark":{"accent":"#00b4ff"}}"##.utf8)) // legacy theme ignored
        session.handleApcPayload(Data(#"f;{"sf":"s:1","s":1,"ops":[["add","main","s:1",null,{"id":"main","k":"col"}],["add","m","main",null,{"id":"m","k":"md","p":{"text":"start"}}]]}"#.utf8))

        // Flood 99 more frames without drawing.
        for s in 2...100 {
            session.handleApcPayload(Data(#"f;{"sf":"s:1","s":\#(s),"ops":[["text","m","append","."]]}"#.utf8))
        }
        // Only the hello reply should have been sent so far (zero acks before paint).
        XCTAssertEqual(sent.count, 1)

        // Single paint emits resize + exactly ONE ack covering s=100.
        session.didDrawFrame(cols: 120, cellW: 8, cellH: 16)
        let acks = sent.filter { $0.contains(#""ev":"ack""#) }
        XCTAssertEqual(acks.count, 1)
        XCTAssertTrue(acks[0].contains(#""s":100"#))

        // Clean exit (`x` + `OSC 133;A`) must emit ZERO stray bytes on subsequent events.
        let countBeforeExit = sent.count
        session.handleApcPayload(Data(#"x;{"id":"s:1","keep":true}"#.utf8))
        session.handlePromptStart()
        session.didDrawFrame(cols: 120, cellW: 8, cellH: 16)
        session.sendAction(surfaceId: "s:1", nodeId: "m", rawAction: "click")
        session.setDarkMode(false)
        XCTAssertEqual(sent.count, countBeforeExit)
        XCTAssertNil(session.activeSurface)
    }

    // MARK: - Real `omp` Recording Replay (§10)

    @MainActor
    func testReplayRealOmpFixturesIntoSessionAndAppKitSurfaceView() throws {
        let fixturePaths = [
            "/Users/chris/src/tern/crates/tern/goldens/fixtures/omp-composer-idle.jsonl",
            "/Users/chris/src/tern/crates/tern/goldens/fixtures/omp-chat.jsonl",
        ]
        let existing = fixturePaths.filter { FileManager.default.fileExists(atPath: $0) }
        guard !existing.isEmpty else {
            throw XCTSkip("Local Tern golden fixtures not present")
        }

        _ = NSApplication.shared
        for path in existing {
            let content = try String(contentsOfFile: path, encoding: .utf8)
            var sentErrors: [String] = []
            let session = TspSession(replyToHelloOnMainActor: true) { data in
                let s = String(decoding: data, as: UTF8.self)
                if s.contains(#""ev":"error""#) { sentErrors.append(s) }
            }
            let view = TspSurfaceView(session: session)
            view.frame = NSRect(x: 0, y: 0, width: 960, height: 640)

            var replayedFrames = 0
            for rawLine in content.split(separator: "\n") {
                guard let lineData = rawLine.data(using: .utf8),
                      let obj = try? TspValue.parseJSON(lineData),
                      obj["dir"]?.stringValue == "out",
                      let verb = obj["verb"]?.stringValue,
                      let bodyVal = obj["body"],
                      let bodyData = try? bodyVal.toJSONData() else { continue }
                var apc = Data("\(verb);".utf8)
                apc.append(bodyData)
                session.handleApcPayload(apc)
                if verb == "f" {
                    replayedFrames += 1
                    view.renderNow()
                }
            }
            XCTAssertGreaterThan(replayedFrames, 0, "Expected frames in \(path)")
            XCTAssertTrue(sentErrors.isEmpty, "Unexpected TSP errors replaying \(path): \(sentErrors)")
        }
    }
}
