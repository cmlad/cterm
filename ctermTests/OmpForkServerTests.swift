import Darwin
import Foundation
import XCTest

final class OmpForkServerTests: XCTestCase {
    func testUserVarParsingHandlesSessionFileClearAndInvalidBase64() {
        let path = "/Users/chris/.omp/agent/sessions/my session/2026-12-11.jsonl"
        let encoded = Data(path.utf8).base64EncodedString()
        let parsed = OmpUserVar.parse(Data("omp_session_file=\(encoded)".utf8))
        XCTAssertEqual(parsed?.key, "omp_session_file")
        XCTAssertEqual(parsed?.value, path)

        // Empty base64 value clears the user var.
        let cleared = OmpUserVar.parse(Data("omp_session_file=".utf8))
        XCTAssertEqual(cleared?.key, "omp_session_file")
        XCTAssertEqual(cleared?.value, "")

        // Missing '=' or invalid base64 returns nil.
        XCTAssertNil(OmpUserVar.parse(Data("no_equals_here".utf8)))
        XCTAssertNil(OmpUserVar.parse(Data("omp_session_file=!!!not-base64!!!".utf8)))
    }

    func testForkShellCommandQuotesSpacesAndSingleQuotes() {
        let cmd = OmpForkCommand.shellCommand(sessionFile: "/tmp/it's a dir/session.jsonl")
        XCTAssertEqual(cmd, " 'omp' --fork '/tmp/it'\\''s a dir/session.jsonl'\n")
    }

    func testSocketPathUsesStableSiblingForDefaultEndpointAndEphemeralWhenIsolated() {
        let defaultEndpoint = MuxEndpoint(socketPath: "/tmp/cterm-stable-dir/mux-v1.sock", isDefault: true)
        let stable = OmpForkServer.socketPath(for: defaultEndpoint, isolated: false)
        XCTAssertEqual(stable, "/tmp/cterm-stable-dir/fork-v1.sock")

        let isolated = OmpForkServer.socketPath(for: defaultEndpoint, isolated: true)
        XCTAssertNotEqual(isolated, stable)
        XCTAssertTrue(isolated.contains("\(getpid())"))

        let customEndpoint = MuxEndpoint(socketPath: "/tmp/custom-mux.sock", isDefault: false)
        let custom = OmpForkServer.socketPath(for: customEndpoint, isolated: false)
        XCTAssertNotEqual(custom, "/tmp/fork-v1.sock")
        XCTAssertTrue(custom.contains("\(getpid())"))

        let muxDefault = OmpForkServer.muxSocketPath(for: defaultEndpoint)
        XCTAssertEqual(muxDefault, "/tmp/cterm-stable-dir/mux-fork-v1.sock")
        XCTAssertNotEqual(muxDefault, stable)

        let muxCustom = OmpForkServer.muxSocketPath(for: customEndpoint)
        XCTAssertEqual(muxCustom, "/tmp/custom-mux.sock.fork")
    }

    func testUnstartedServerStopDoesNotUnlinkExistingSocket() throws {
        let sockPath = "/tmp/cterm-fork-unstarted-\(getpid())-\(Int.random(in: 1000...9999)).sock"
        defer { unlink(sockPath) }

        let active = OmpForkServer(socketPath: sockPath) { _ in .error(kind: "not_found", message: "") }
        try active.start()
        defer { active.stop() }
        XCTAssertTrue(FileManager.default.fileExists(atPath: sockPath))

        do {
            let unstarted = OmpForkServer(socketPath: sockPath) { _ in .error(kind: "not_found", message: "") }
            unstarted.stop()
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: sockPath))
    }
    @MainActor
    func testUnixSocketWelcomeAndForkRoundTrip() async throws {
        let sockPath = "/tmp/cterm-fork-test-\(getpid())-\(Int.random(in: 1000...9999)).sock"
        defer { unlink(sockPath) }

        final class Recorder {
            var requests: [OmpForkRequest] = []
        }
        let recorder = Recorder()
        let server = OmpForkServer(socketPath: sockPath) { req in
            recorder.requests.append(req)
            if req.block == 7 {
                return req.openInNewTab ? .ok(block: 9, tab: 2) : .ok(block: 8, tab: nil)
            }
            if req.block == 10 {
                return .error(kind: "not_agent", message: "Pane has no active omp session")
            }
            return .error(kind: "not_found", message: "Pane \(req.block) not found")
        }
        try server.start()
        defer { server.stop() }

        try await Task.detached {
            let clientFD = try Self.connectUnixSocket(path: sockPath)
            defer { close(clientFD) }

            // 1. Client sends `{"hello":{}}`; server responds with welcome advertising `fork`.
            try Self.writeJSONFrame(["hello": [:]], to: clientFD)
            let welcomeObj = try Self.readJSONFrame(from: clientFD)
            let welcome = try XCTUnwrap(welcomeObj["welcome"] as? [String: Any])
            XCTAssertEqual(welcome["ops"] as? [String], ["fork"])

            // 2. Pane fork request (`{"id":1,"fork":{"block":7}}`).
            try Self.writeJSONFrame(["id": 1, "fork": ["block": 7]], to: clientFD)
            let paneReply = try Self.readJSONFrame(from: clientFD)
            XCTAssertEqual(paneReply["id"] as? Int, 1)
            let paneFork = try XCTUnwrap(paneReply["fork"] as? [String: Any])
            let paneOk = try XCTUnwrap(paneFork["ok"] as? [String: Any])
            XCTAssertEqual(paneOk["block"] as? Int, 8)
            XCTAssertNil(paneOk["tab"])

            // 3. Tab fork request (`{"id":2,"fork":{"block":7,"tab":true}}`).
            try Self.writeJSONFrame(["id": 2, "fork": ["block": 7, "tab": true]], to: clientFD)
            let tabReply = try Self.readJSONFrame(from: clientFD)
            XCTAssertEqual(tabReply["id"] as? Int, 2)
            let tabFork = try XCTUnwrap(tabReply["fork"] as? [String: Any])
            let tabOk = try XCTUnwrap(tabFork["ok"] as? [String: Any])
            XCTAssertEqual(tabOk["block"] as? Int, 9)
            XCTAssertEqual(tabOk["tab"] as? Int, 2)

            // 4. Error responses (`not_agent`, `not_found`, and unsupported op).
            try Self.writeJSONFrame(["id": 3, "fork": ["block": 10]], to: clientFD)
            let notAgentReply = try Self.readJSONFrame(from: clientFD)
            let notAgentErr = try XCTUnwrap((notAgentReply["fork"] as? [String: Any])?["error"] as? [String: Any])
            XCTAssertEqual(notAgentErr["kind"] as? String, "not_agent")

            try Self.writeJSONFrame(["id": 4, "fork": ["block": 999]], to: clientFD)
            let notFoundReply = try Self.readJSONFrame(from: clientFD)
            let notFoundErr = try XCTUnwrap((notFoundReply["fork"] as? [String: Any])?["error"] as? [String: Any])
            XCTAssertEqual(notFoundErr["kind"] as? String, "not_found")

            try Self.writeJSONFrame(["id": 5, "browser": ["op": "open"]], to: clientFD)
            let unsupportedReply = try Self.readJSONFrame(from: clientFD)
            let unsupportedErr = try XCTUnwrap((unsupportedReply["fork"] as? [String: Any])?["error"] as? [String: Any])
            XCTAssertEqual(unsupportedErr["kind"] as? String, "unsupported")
        }.value

        XCTAssertEqual(recorder.requests.count, 4)
        XCTAssertEqual(recorder.requests[0], OmpForkRequest(id: 1, block: 7, openInNewTab: false, direction: nil))
        XCTAssertEqual(recorder.requests[1], OmpForkRequest(id: 2, block: 7, openInNewTab: true, direction: nil))
    }

    // MARK: - Blocking Unix socket test helpers

    private nonisolated static func connectUnixSocket(path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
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

    private nonisolated static func writeJSONFrame(_ object: [String: Any], to fd: Int32) throws {
        let data = OmpForkWire.encodeFrame(object)
        var offset = 0
        while offset < data.count {
            let n = data.withUnsafeBytes { raw in
                Darwin.send(fd, raw.baseAddress!.advanced(by: offset), data.count - offset, 0)
            }
            if n <= 0 { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            offset += n
        }
    }

    private nonisolated static func readExact(_ count: Int, from fd: Int32) throws -> Data {
        var out = Data(count: count)
        var offset = 0
        while offset < count {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let pr = poll(&pfd, 1, 2000)
            if pr <= 0 {
                throw NSError(domain: "OmpForkServerTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Timed out reading socket"])
            }
            let n = out.withUnsafeMutableBytes { raw in
                Darwin.recv(fd, raw.baseAddress!.advanced(by: offset), count - offset, 0)
            }
            if n <= 0 { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            offset += n
        }
        return out
    }

    private nonisolated static func readJSONFrame(from fd: Int32) throws -> [String: Any] {
        let header = try readExact(4, from: fd)
        let len = UInt32(header[0])
            | (UInt32(header[1]) << 8)
            | (UInt32(header[2]) << 16)
            | (UInt32(header[3]) << 24)
        let payload = try readExact(Int(len), from: fd)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: payload, options: []) as? [String: Any])
    }
}
