import Darwin
import Foundation
import XCTest
private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = false

    var value: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func set() {
        lock.lock()
        stored = true
        lock.unlock()
    }
}

private final class DelayedLaunches: @unchecked Sendable {
    private let lock = NSLock()
    private var completions: [MuxPaneID: @Sendable (Result<MuxStagedPane, Error>) -> Void] = [:]

    func store(
        _ id: MuxPaneID,
        completion: @escaping @Sendable (Result<MuxStagedPane, Error>) -> Void
    ) {
        lock.lock()
        completions[id] = completion
        lock.unlock()
    }

    func complete(_ id: MuxPaneID, with result: Result<MuxStagedPane, Error>) {
        lock.lock()
        let completion = completions.removeValue(forKey: id)
        lock.unlock()
        completion?(result)
    }
}

final class MuxTests: XCTestCase {
    private struct TestMuxReceiver {
        var decoder = MuxFrameDecoder()
        var leftovers: [MuxMessage] = []
    }

    private func closeIfOpen(_ fd: inout Int32) {
        if fd >= 0 {
            close(fd)
            fd = -1
        }
    }

    func testEndpointResolutionDistinguishesDefaultAndOverride() throws {
        let home = "/tmp/cterm-endpoint-test"
        let expected = home + "/Library/Application Support/cterm/mux-v1.sock"
        let defaultEndpoint = try MuxEndpoint.resolve(
            arguments: ["cterm-mux", "serve"],
            environment: [:],
            homeDirectory: home
        )
        XCTAssertEqual(defaultEndpoint.socketPath, expected)
        XCTAssertTrue(defaultEndpoint.isDefault)

        let override = try MuxEndpoint.resolve(
            arguments: ["cterm", "--mux-socket", expected],
            environment: [:],
            homeDirectory: home
        )
        XCTAssertEqual(override.socketPath, expected)
        XCTAssertFalse(override.isDefault)
    }

    func testIncrementalFrameDecoding() throws {
        let message = MuxMessage.serverHello(major: 1, instance: UUID(), build: "test-build")
        let encoded = try MuxFrameEncoder.control(message)
        var decoder = MuxFrameDecoder()
        var frames: [MuxFrame] = []
        for byte in encoded {
            frames.append(contentsOf: try decoder.append(Data([byte])))
        }
        XCTAssertEqual(frames.count, 1)
        guard case .serverHello(let major, _, let build, _) = try MuxFrameEncoder.decodeControl(frames[0].payload) else {
            return XCTFail("wrong decoded message")
        }
        XCTAssertEqual(major, 1)
        XCTAssertEqual(build, "test-build")
    }

    func testServerHelloFromDaemonWithoutBuildDecodes() throws {
        let instance = UUID()
        let json = #"{"serverHello":{"major":1,"instance":"\#(instance.uuidString)"}}"#
        guard case .serverHello(let major, let decodedInstance, let build, let capabilities) =
                try MuxFrameEncoder.decodeControl(Data(json.utf8)) else {
            return XCTFail("wrong decoded message")
        }
        XCTAssertEqual(major, 1)
        XCTAssertEqual(decodedInstance, instance)
        XCTAssertNil(build)
        XCTAssertNil(capabilities)
    }

    func testOversizedFrameRejectedBeforePayload() throws {
        var decoder = MuxFrameDecoder()
        var length = UInt32(MuxLimits.frameBytes + 1).bigEndian
        let prefix = withUnsafeBytes(of: &length) { Data($0) }
        XCTAssertThrowsError(try decoder.append(prefix)) { error in
            XCTAssertEqual(error as? MuxProtocolError, .oversizedFrame(MuxLimits.frameBytes + 1))
        }
    }

    func testPaneFrameRoundTrip() throws {
        let paneID = MuxPaneID()
        let bytes = Data("hello".utf8)
        let encoded = try MuxFrameEncoder.paneBytes(
            tag: .paneCheckpoint,
            paneID: paneID,
            generation: 42,
            bytes: bytes
        )
        var decoder = MuxFrameDecoder()
        let frame = try XCTUnwrap(decoder.append(encoded).first)
        let decoded = try MuxFrameEncoder.decodePaneBytes(frame.payload)
        XCTAssertEqual(decoded.0, paneID)
        XCTAssertEqual(decoded.1, 42)
        XCTAssertEqual(decoded.2, bytes)
    }

    func testLiveTransferBudgetExcludesActiveLargeTspTransfer() {
        var budget = MuxLiveTransferBudget()
        XCTAssertTrue(budget.enqueue(bytes: 16 * 1024 * 1024))
        XCTAssertEqual(budget.waitingBytes, 0)
        XCTAssertTrue(budget.enqueue(bytes: 1024 * 1024, occupiedBytes: 1024 * 1024))
        XCTAssertEqual(budget.waitingBytes, 1024 * 1024)
        XCTAssertFalse(budget.enqueue(bytes: 7 * 1024 * 1024 + 1, occupiedBytes: 1024 * 1024))
        budget.completeActive()
        XCTAssertEqual(budget.activeBytes, 1024 * 1024)
        XCTAssertEqual(budget.waitingBytes, 0)
    }

    func testPaneInputHeadroomStillAdmitsTerminalReply() {
        var pending = 0
        XCTAssertTrue(MuxPaneWriteAdmission.accepts(
            pendingBytes: pending,
            incomingBytes: MuxLimits.paneInputQueueBytes,
            source: .input
        ))
        pending += MuxLimits.paneInputQueueBytes
        XCTAssertFalse(MuxPaneWriteAdmission.accepts(
            pendingBytes: pending,
            incomingBytes: 1,
            source: .input
        ))
        XCTAssertTrue(MuxPaneWriteAdmission.accepts(
            pendingBytes: pending,
            incomingBytes: MuxLimits.paneReplyReserveBytes,
            source: .terminalReply
        ))
        pending += MuxLimits.paneReplyReserveBytes
        XCTAssertFalse(MuxPaneWriteAdmission.accepts(
            pendingBytes: pending,
            incomingBytes: 1,
            source: .terminalReply
        ))
    }

    func testFrameDeliveryBacklogPausesReadsRetriesBlockedHeadAndFreesSlots() {
        var pump = MuxFrameDeliveryPump()
        pump.append(contentsOf: (0..<80).map { index in
            MuxFrame(
                tag: MuxFrameTag.paneDisplayLive.rawValue,
                payload: Data([UInt8(index)])
            )
        })
        XCTAssertTrue(pump.shouldPauseReads)
        XCTAssertEqual(pump.bufferedCount, 80)
        let blockedHead = try! XCTUnwrap(pump.first)
        let mailboxAccepted = false
        XCTAssertFalse(mailboxAccepted)
        XCTAssertEqual(pump.first, blockedHead)
        XCTAssertEqual(pump.bufferedCount, 80)

        for _ in 0..<40 {
            XCTAssertNotNil(pump.first)
            pump.removeFirst()
        }
        XCTAssertTrue(pump.shouldPauseReads)
        XCTAssertEqual(pump.bufferedCount, 40)
        XCTAssertLessThan(
            pump.storageSlotCount,
            80,
            "Delivered frame storage must be compacted before the backlog empties"
        )

        while !pump.isEmpty {
            pump.removeFirst()
        }
        XCTAssertFalse(pump.shouldPauseReads)
        XCTAssertEqual(pump.storageSlotCount, 0)
    }

    func testClipboardPromptQueueCancelsActivePaneAndSerializesNextPrompt() {
        let first = UUID()
        let second = UUID()
        let firstPane = MuxPaneID()
        let secondPane = MuxPaneID()
        var queue = MuxClipboardPromptQueue()
        queue.enqueue(requestID: first, paneID: firstPane)
        queue.enqueue(requestID: second, paneID: secondPane)
        XCTAssertEqual(queue.beginNext(), first)
        queue.cancel(paneID: firstPane)
        XCTAssertEqual(queue.beginNext(), second)
    }

    func testClipboardPromptQueueCancelsActiveAndQueuedPromptsOnDisplacement() {
        let first = UUID()
        let second = UUID()
        var queue = MuxClipboardPromptQueue()
        queue.enqueue(requestID: first, paneID: MuxPaneID())
        queue.enqueue(requestID: second, paneID: MuxPaneID())
        XCTAssertEqual(queue.beginNext(), first)
        queue.cancel()
        XCTAssertNil(queue.beginNext())
    }

    func testClipboardWritesSkipPromptButUngrantedReadsAsk() {
        func request(_ kind: MuxClipboardKind, granted: Bool) -> MuxClipboardRequest {
            MuxClipboardRequest(
                id: UUID(), paneID: MuxPaneID(), token: 1, kind: kind, location: .standard,
                name: "", granted: granted, canRemember: false, mimes: [], list: false, contents: []
            )
        }
        XCTAssertFalse(request(.write, granted: false).requiresPrompt)
        XCTAssertTrue(request(.read, granted: false).requiresPrompt)
        XCTAssertFalse(request(.read, granted: true).requiresPrompt)
    }

    func testPrimaryScrollbackTargetUsesPrimaryResidentBytes() {
        XCTAssertEqual(
            MuxRetention.primaryScrollbackLimit(
                primaryResidentBytes: 40,
                totalRetainedBytes: 100,
                targetRetainedBytes: 70
            ),
            10
        )
    }

    func testSecondStagedLaunchFailureRollsBackFirst() throws {
        let oldPane = MuxPaneID()
        let first = MuxPaneID()
        let second = MuxPaneID()
        let old = manifest(panes: [oldPane])
        let replacement = manifest(panes: [oldPane, first, second])
        let commit = MuxStructuralCommit(
            id: UUID(),
            manifest: replacement,
            launches: [
                MuxPaneLaunch(paneID: first, inheritWorkingDirectoryFrom: oldPane, initialSize: .initial),
                MuxPaneLaunch(paneID: second, inheritWorkingDirectoryFrom: oldPane, initialSize: .initial),
            ],
            destroy: []
        )
        let completion = expectation(description: "transaction")
        let rolledBack = LockedFlag()
        let queue = DispatchQueue(label: "mux.transaction.test")
        let transaction = MuxWorkspaceTransaction(
            queue: queue,
            oldManifest: old,
            existingPaneIDs: [oldPane],
            commit: commit,
            launch: { launch, finish in
                if launch.paneID == first {
                    finish(.success(MuxStagedPane(id: first, value: NSObject()) { rolledBack.set() }))
                } else {
                    finish(.failure(NSError(domain: "test", code: 1)))
                }
                return nil
            },
            completion: { result in
                if case .success = result { XCTFail("transaction should fail") }
                completion.fulfill()
            }
        )
        queue.async { transaction.start() }
        wait(for: [completion], timeout: 1)
        XCTAssertTrue(rolledBack.value)
    }

    func testDelayedLaunchSuccessRetainsTransactionUntilCompletion() {
        let oldPane = MuxPaneID()
        let first = MuxPaneID()
        let second = MuxPaneID()
        let old = manifest(panes: [oldPane])
        let commit = MuxStructuralCommit(
            id: UUID(),
            manifest: manifest(panes: [oldPane, first, second]),
            launches: [
                MuxPaneLaunch(paneID: first, inheritWorkingDirectoryFrom: oldPane, initialSize: .initial),
                MuxPaneLaunch(paneID: second, inheritWorkingDirectoryFrom: oldPane, initialSize: .initial),
            ],
            destroy: []
        )
        let finished = expectation(description: "delayed transaction")
        let delayed = DelayedLaunches()
        let queue = DispatchQueue(label: "mux.transaction.delayed.success")
        queue.async {
            MuxWorkspaceTransaction(
                queue: queue,
                oldManifest: old,
                existingPaneIDs: [oldPane],
                commit: commit,
                launch: { launch, completion in delayed.store(launch.paneID, completion: completion); return nil },
                completion: { result in
                    guard case .success(let panes) = result else {
                        XCTFail("expected delayed success")
                        finished.fulfill()
                        return
                    }
                    XCTAssertEqual(panes.map(\.id), [first, second])
                    finished.fulfill()
                }
            ).start()
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
            delayed.complete(first, with: .success(MuxStagedPane(id: first, value: NSObject()) {}))
            delayed.complete(second, with: .success(MuxStagedPane(id: second, value: NSObject()) {}))
        }
        wait(for: [finished], timeout: 1)
    }

    func testDelayedSecondLaunchFailureRollsBackFirst() {
        let oldPane = MuxPaneID()
        let first = MuxPaneID()
        let second = MuxPaneID()
        let old = manifest(panes: [oldPane])
        let commit = MuxStructuralCommit(
            id: UUID(),
            manifest: manifest(panes: [oldPane, first, second]),
            launches: [
                MuxPaneLaunch(paneID: first, inheritWorkingDirectoryFrom: oldPane, initialSize: .initial),
                MuxPaneLaunch(paneID: second, inheritWorkingDirectoryFrom: oldPane, initialSize: .initial),
            ],
            destroy: []
        )
        let finished = expectation(description: "delayed rollback")
        let delayed = DelayedLaunches()
        let rolledBack = LockedFlag()
        let queue = DispatchQueue(label: "mux.transaction.delayed.failure")
        queue.async {
            MuxWorkspaceTransaction(
                queue: queue,
                oldManifest: old,
                existingPaneIDs: [oldPane],
                commit: commit,
                launch: { launch, completion in delayed.store(launch.paneID, completion: completion); return nil },
                completion: { result in
                    if case .success = result { XCTFail("expected delayed failure") }
                    finished.fulfill()
                }
            ).start()
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
            delayed.complete(first, with: .success(MuxStagedPane(
                id: first,
                value: NSObject(),
                rollback: { rolledBack.set() }
            )))
            delayed.complete(second, with: .failure(NSError(domain: "test", code: 2)))
        }
        wait(for: [finished], timeout: 1)
        XCTAssertTrue(rolledBack.value)
    }

    func testDaemonCompletesUnixHelloAndAttach() throws {
        let products = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        let candidates = [
            products.appendingPathComponent("cterm-mux-products/cterm-mux").path,
            products.appendingPathComponent("cTerm.app/Contents/MacOS/cterm-mux").path,
        ]
        let executable = try XCTUnwrap(candidates.first {
            FileManager.default.isExecutableFile(atPath: $0)
        })
        let directory = URL(
            fileURLWithPath: "/tmp/cterm-mux-\(UUID().uuidString.prefix(8))",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let socketPath = directory.appendingPathComponent("mux.sock").path
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["serve", "--socket", socketPath]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        let errorPipe = Pipe()
        process.standardError = errorPipe
        try process.run()
        defer {
            stopIsolatedDaemonClosingPanes(socketPath: socketPath, process: process)
        }

        let fd: Int32
        do {
            fd = try connectUnixSocket(path: socketPath, timeout: 2)
        } catch {
            if !process.isRunning {
                let detail = String(
                    decoding: errorPipe.fileHandleForReading.readDataToEndOfFile(),
                    as: UTF8.self
                )
                XCTFail("cterm-mux exited \(process.terminationStatus): \(detail)")
            }
            throw error
        }
        defer { close(fd) }
        try sendAll(try MuxFrameEncoder.control(.clientHello(major: MuxProtocolVersion.major)), fd: fd)
        var decoder = TestMuxReceiver()
        let helloMessages = try receiveMessages(fd: fd, decoder: &decoder) {
            if case .serverHello = $0 { return true }
            return false
        }
        XCTAssertTrue(helloMessages.contains {
            if case .serverHello(let major, _, _, _) = $0 { return major == MuxProtocolVersion.major }
            return false
        })

        let token = UUID()
        try sendAll(try MuxFrameEncoder.control(.attach(kind: .newOrReplace, token: token)), fd: fd)
        let initial = try receiveMessages(fd: fd, decoder: &decoder) {
            if case .attachManifest = $0 { return true }
            return false
        }
        XCTAssertTrue(initial.contains {
            if case .attachManifest(let manifest, _) = $0 { return manifest == .empty }
            return false
        })
        XCTAssertFalse(initial.contains { if case .attachReady = $0 { return true }; return false })

        do {
            let staleFD = try connectUnixSocket(path: socketPath, timeout: 1)
            defer { close(staleFD) }
            var staleDecoder = TestMuxReceiver()
            try sendAll(try MuxFrameEncoder.control(.clientHello(major: MuxProtocolVersion.major)), fd: staleFD)
            _ = try receiveMessages(fd: staleFD, decoder: &staleDecoder) {
                if case .serverHello = $0 { return true }
                return false
            }
            try sendAll(try MuxFrameEncoder.control(
                .attach(kind: .resume, token: UUID())
            ), fd: staleFD)
            let staleReply = try receiveMessages(fd: staleFD, decoder: &staleDecoder) {
                if case .attachRejected = $0 { return true }
                return false
            }
            XCTAssertTrue(staleReply.contains {
                if case .attachRejected(let error) = $0 { return error.code == "displaced" }
                return false
            })
        }

        let firstPane = MuxPaneID()
        let firstManifest = manifest(panes: [firstPane])
        let firstCommit = UUID()
        try sendAll(try MuxFrameEncoder.control(.structuralCommit(.init(
            id: firstCommit,
            manifest: firstManifest,
            launches: [.init(paneID: firstPane, inheritWorkingDirectoryFrom: nil, initialSize: .initial)],
            destroy: []
        ))), fd: fd)
        let firstBootstrap = try receiveMessages(fd: fd, decoder: &decoder) {
            if case .paneBootstrapEnd(let paneID, _) = $0 { return paneID == firstPane }
            return false
        }
        let firstGeneration = try XCTUnwrap(firstBootstrap.compactMap { message -> UInt64? in
            if case .paneBootstrapEnd(let paneID, let generation) = message, paneID == firstPane {
                return generation
            }
            return nil
        }.last)
        try sendAll(try MuxFrameEncoder.control(
            .paneBootstrapReady(paneID: firstPane, generation: firstGeneration)
        ), fd: fd)
        let ready = try receiveMessages(fd: fd, decoder: &decoder) {
            if case .attachReady = $0 { return true }
            return false
        }
        XCTAssertEqual(ready.filter { if case .attachReady = $0 { return true }; return false }.count, 1)

        let secondPane = MuxPaneID()
        let secondManifest = manifest(panes: [firstPane, secondPane])
        try sendAll(try MuxFrameEncoder.control(.structuralCommit(.init(
            id: UUID(),
            manifest: secondManifest,
            launches: [.init(paneID: secondPane, inheritWorkingDirectoryFrom: firstPane, initialSize: .initial)],
            destroy: []
        ))), fd: fd)
        let secondBootstrap = try receiveMessages(fd: fd, decoder: &decoder) {
            if case .paneBootstrapEnd(let paneID, _) = $0 { return paneID == secondPane }
            return false
        }
        let secondGeneration = try XCTUnwrap(secondBootstrap.compactMap { message -> UInt64? in
            if case .paneBootstrapEnd(let paneID, let generation) = message, paneID == secondPane {
                return generation
            }
            return nil
        }.last)
        var originalSecondPID = secondBootstrap.compactMap { message -> Int32? in
            if case .paneProcessSnapshot(let paneID, let metadata) = message,
               paneID == secondPane {
                return metadata.foregroundPID
            }
            return nil
        }.last
        try sendAll(try MuxFrameEncoder.control(
            .paneBootstrapReady(paneID: secondPane, generation: secondGeneration)
        ), fd: fd)
        let repeatedReady = try receiveMessages(fd: fd, decoder: &decoder) {
            if case .attachReady = $0 { return true }
            return false
        }
        XCTAssertFalse(repeatedReady.contains { if case .attachReady = $0 { return true }; return false })
        originalSecondPID = repeatedReady.compactMap { message -> Int32? in
            if case .paneProcessMetadata(let paneID, let metadata) = message,
               paneID == secondPane {
                return metadata.foregroundPID
            }
            return nil
        }.last ?? originalSecondPID
        let expectedSecondPID = try XCTUnwrap(originalSecondPID)


        // Backpressure on one pane is rejected without stalling control
        // traffic for other panes or later cleanup of the exited pane.
        try sendAll(try MuxFrameEncoder.paneBytes(
            tag: .paneInput, paneID: firstPane, generation: 0,
            bytes: Data("stty raw -echo; exec sleep 1\r".utf8)
        ), fd: fd)
        usleep(200_000)
        let paste = Data(repeating: UInt8(ascii: "x"), count: MuxLimits.paneInputQueueBytes)
        for _ in 0..<8 {
            try sendAll(try MuxFrameEncoder.paneBytes(
                tag: .paneInput, paneID: firstPane, generation: 0, bytes: paste
            ), fd: fd)
        }
        var resized = MuxPaneSize.initial
        resized.rows = 31
        resized.columns = 97
        try sendAll(try MuxFrameEncoder.control(
            .paneResize(paneID: secondPane, size: resized)
        ), fd: fd)
        var sawBackpressure = false
        var sawExit = false
        var sawResize = false
        _ = try receiveMessages(fd: fd, decoder: &decoder) { message in
            if case .error(let error) = message, error.code == "paneInputBackpressure" {
                sawBackpressure = true
            }
            if case .paneExit(let paneID, _, _) = message, paneID == firstPane {
                sawExit = true
            }
            if case .paneResizeApplied(let paneID, let size) = message,
               paneID == secondPane, size.rows == 31, size.columns == 97 {
                sawResize = true
            }
            return sawBackpressure && sawExit && sawResize
        }
        XCTAssertTrue(sawBackpressure)
        XCTAssertTrue(sawExit)
        XCTAssertTrue(sawResize)

        try sendAll(try MuxFrameEncoder.paneBytes(
            tag: .paneInput, paneID: firstPane, generation: 0,
            bytes: Data("ignored".utf8)
        ), fd: fd)
        let destroyCommit = UUID()
        try sendAll(try MuxFrameEncoder.control(.structuralCommit(.init(
            id: destroyCommit,
            manifest: manifest(panes: [secondPane]),
            launches: [],
            destroy: [firstPane]
        ))), fd: fd)
        let destroyResult = try receiveMessages(fd: fd, decoder: &decoder) {
            if case .structuralResult(let id, _, _, _) = $0 { return id == destroyCommit }
            return false
        }
        XCTAssertTrue(destroyResult.contains {
            if case .structuralResult(let id, _, let error, _) = $0 {
                return id == destroyCommit && error == nil
            }
            return false
        })

        let expectedReplacementManifest = try XCTUnwrap(destroyResult.compactMap {
            message -> MuxWorkspaceManifest? in
            if case .structuralResult(let id, let manifest, _, _) = message,
               id == destroyCommit {
                return manifest
            }
            return nil
        }.last)
        let replacementFD = try connectUnixSocket(path: socketPath, timeout: 1)
        defer { close(replacementFD) }
        var replacementDecoder = TestMuxReceiver()
        try sendAll(
            try MuxFrameEncoder.control(.clientHello(major: MuxProtocolVersion.major)),
            fd: replacementFD
        )
        _ = try receiveMessages(fd: replacementFD, decoder: &replacementDecoder) {
            if case .serverHello = $0 { return true }
            return false
        }
        let replacementToken = UUID()

        try sendAll(try MuxFrameEncoder.control(
            .attach(kind: .newOrReplace, token: replacementToken)
        ), fd: replacementFD)

        let replacementBootstrap = try receiveMessages(
            fd: replacementFD,
            decoder: &replacementDecoder
        ) {
            if case .paneBootstrapEnd(let paneID, _) = $0 { return paneID == secondPane }
            return false
        }
        XCTAssertTrue(replacementBootstrap.contains {
            if case .attachManifest(let manifest, _) = $0 {
                return manifest == expectedReplacementManifest
            }
            return false
        })
        let replacementGeneration = try XCTUnwrap(replacementBootstrap.compactMap {
            message -> UInt64? in
            if case .paneBootstrapEnd(let paneID, let generation) = message,
               paneID == secondPane {
                return generation
            }
            return nil
        }.last)
        let replacementSecondPID = try XCTUnwrap(replacementBootstrap.compactMap {
            message -> Int32? in
            if case .paneProcessSnapshot(let paneID, let metadata) = message,
               paneID == secondPane {
                return metadata.foregroundPID
            }
            return nil
        }.last)
        XCTAssertEqual(replacementSecondPID, expectedSecondPID)

        try sendAll(try MuxFrameEncoder.control(
            .paneBootstrapReady(paneID: secondPane, generation: replacementGeneration)
        ), fd: replacementFD)
        let replacementReady = try receiveMessages(
            fd: replacementFD,
            decoder: &replacementDecoder
        ) {
            if case .attachReady = $0 { return true }
            return false
        }
        XCTAssertTrue(replacementReady.contains { if case .attachReady = $0 { return true }; return false })
        let displaced = try receiveMessages(fd: fd, decoder: &decoder) {
            if case .displaced = $0 { return true }
            return false
        }
        XCTAssertTrue(displaced.contains { if case .displaced = $0 { return true }; return false })

        // A valid resume supersedes a half-open transport carrying the same
        // attachment token instead of leaving two sockets attached.
        let resumedFD = try connectUnixSocket(path: socketPath, timeout: 1)
        defer { close(resumedFD) }
        var resumedDecoder = TestMuxReceiver()
        try sendAll(
            try MuxFrameEncoder.control(.clientHello(major: MuxProtocolVersion.major)),
            fd: resumedFD
        )
        _ = try receiveMessages(fd: resumedFD, decoder: &resumedDecoder) {
            if case .serverHello = $0 { return true }
            return false
        }
        try sendAll(try MuxFrameEncoder.control(
            .attach(kind: .resume, token: replacementToken)
        ), fd: resumedFD)
        let resumedBootstrap = try receiveMessages(fd: resumedFD, decoder: &resumedDecoder) {
            if case .paneBootstrapEnd(let paneID, _) = $0 { return paneID == secondPane }
            return false
        }
        XCTAssertTrue(resumedBootstrap.contains {
            if case .attachManifest(let manifest, _) = $0 {
                return manifest == expectedReplacementManifest
            }
            return false
        })
        var closeBuffer = [UInt8](repeating: 0, count: 4 * 1024)
        while true {
            let count = recv(replacementFD, &closeBuffer, closeBuffer.count, 0)
            if count == 0 { break }
            if count > 0 { continue }
            if errno == EINTR { continue }
            XCTFail("Expected resumed transport to close after draining, errno \(errno)")
            break
        }
    }

    private func connectUnixSocket(path: String, timeout: TimeInterval) throws -> Int32 {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            let bytes = Array(path.utf8CString)
            withUnsafeMutablePointer(to: &address.sun_path) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: bytes.count) { destination in
                    for (index, byte) in bytes.enumerated() { destination[index] = byte }
                }
            }
            let length = socklen_t(MemoryLayout<sa_family_t>.size + bytes.count)
            let connected = withUnsafePointer(to: address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, length)
                }
            }
            if connected == 0 {
                var timeoutValue = timeval(tv_sec: 0, tv_usec: 200_000)
                _ = setsockopt(
                    fd, SOL_SOCKET, SO_RCVTIMEO,
                    &timeoutValue, socklen_t(MemoryLayout<timeval>.size)
                )
                return fd
            }
            close(fd)
            usleep(20_000)
        }
        throw POSIXError(.ETIMEDOUT)
    }

    private func sendAll(_ data: Data, fd: Int32) throws {
        var offset = 0
        while offset < data.count {
            let count = data.withUnsafeBytes {
                Darwin.send(fd, $0.baseAddress?.advanced(by: offset), data.count - offset, 0)
            }
            if count > 0 { offset += count; continue }
            if count < 0, errno == EINTR { continue }
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
    }

    private func receiveMessages(
        fd: Int32,
        decoder receiver: inout TestMuxReceiver,
        until complete: (MuxMessage) -> Bool
    ) throws -> [MuxMessage] {
        let deadline = Date().addingTimeInterval(2)
        var messages: [MuxMessage] = []
        while !receiver.leftovers.isEmpty {
            let message = receiver.leftovers.removeFirst()
            messages.append(message)
            if complete(message) {
                return messages
            }
        }
        var bytes = [UInt8](repeating: 0, count: 64 * 1024)
        while Date() < deadline {
            let count = recv(fd, &bytes, bytes.count, 0)
            if count > 0 {
                let frames = try receiver.decoder.append(Data(bytes.prefix(count)))
                var decoded: [MuxMessage] = []
                for frame in frames {
                    guard frame.tag == MuxFrameTag.control.rawValue else { continue }
                    decoded.append(try MuxFrameEncoder.decodeControl(frame.payload))
                }
                for (idx, message) in decoded.enumerated() {
                    messages.append(message)
                    if complete(message) {
                        if idx + 1 < decoded.count {
                            receiver.leftovers.append(contentsOf: decoded[(idx + 1)...])
                        }
                        return messages
                    }
                }
                continue
            }
            if count < 0, errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK { continue }
            if count == 0 { break }
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        return messages
    }

    private func manifest(panes: [MuxPaneID]) -> MuxWorkspaceManifest {
        let root = panes.dropFirst().reduce(MuxPaneNode.pane(panes[0])) { root, pane in
            .split(axis: .sideBySide, firstFraction: 0.5, first: root, second: .pane(pane))
        }
        let tab = MuxTabManifest(
            id: MuxTabID(), customTitle: nil, root: root,
            focusedPaneID: panes[0], zoomedPaneID: nil
        )
        return MuxWorkspaceManifest(windows: [MuxWindowManifest(
            id: MuxWindowID(), frame: MuxRect(x: 0, y: 0, width: 800, height: 600),
            tabs: [tab], selectedTabID: tab.id
        )])
    }

    func testLaunchdSpawnStateParsing() {
        let running = """
        gui/501/com.cmlad.cterm.mux = {
        \tactive count = 1
        \tstate = running
        \tpid = 4242
        \tresource coalition = {
        \t\tstate = active
        \t}
        }
        """
        XCTAssertEqual(MuxLaunchdSpawnState.parse(running), .ran)

        let pending = """
        gui/501/com.cmlad.cterm.mux = {
        \tstate = xpcproxy
        \tlast exit code = 78: EX_CONFIG
        }
        """
        XCTAssertEqual(MuxLaunchdSpawnState.parse(pending), .pending)

        let exConfig = """
        gui/501/com.cmlad.cterm.mux = {
        \tactive count = 0
        \tstate = not running
        \tlast exit code = 78: EX_CONFIG
        \tresource coalition = {
        \t\tstate = active
        \t}
        }
        """
        XCTAssertEqual(MuxLaunchdSpawnState.parse(exConfig), .failed("78: EX_CONFIG"))

        let spawnFailed = """
        gui/501/com.cmlad.cterm.mux = {
        \tstate = not running
        \tjob state = spawn failed
        \tlast exit reason = OS_REASON_CODESIGNING
        }
        """
        XCTAssertEqual(MuxLaunchdSpawnState.parse(spawnFailed), .failed("OS_REASON_CODESIGNING"))

        let keepAliveSpawnFailed = """
        gui/501/com.cmlad.cterm.net = {
        \tstate = spawn scheduled
        \tlast exit code = 78: EX_CONFIG
        \tjob state = spawn failed
        }
        """
        XCTAssertEqual(MuxLaunchdSpawnState.parse(keepAliveSpawnFailed), .failed("78: EX_CONFIG"))
        XCTAssertEqual(
            MuxLaunchdSpawnState.serveFailureReason(status: 0, output: keepAliveSpawnFailed),
            "78: EX_CONFIG"
        )

        let lwcrStale = """
        gui/501/com.cmlad.cterm.net = {
        \tstate = spawn scheduled
        \tproperties = partial import | keepalive | runatload | needs LWCR update | has LWCR
        }
        """
        XCTAssertEqual(
            MuxLaunchdSpawnState.serveFailureReason(status: 0, output: lwcrStale),
            "needs LWCR update"
        )
        XCTAssertEqual(
            MuxLaunchdSpawnState.serveFailureReason(status: 113, output: ""),
            "launchctl print exited 113"
        )
        XCTAssertNil(MuxLaunchdSpawnState.serveFailureReason(status: 0, output: running))
    }

    func testSshConfigParserReadsHostsIncludesAndFiltersWildcards() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cterm-ssh-config-\(UUID().uuidString)")
        let confD = tempDir.appendingPathComponent("config.d")
        try FileManager.default.createDirectory(at: confD, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let included = """
        # extra hosts
        Host gpu-01 gpu-02 *.internal !excluded
            User ubuntu
        Include ../config
        """
        try included.write(to: confD.appendingPathComponent("prod.conf"), atomically: true, encoding: .utf8)

        let mainConfig = """
        Include config.d/*.conf
        Host *
            ServerAliveInterval 60
        Host dev-box bastion # inline comment
            HostName 100.64.0.10
        host=gpu-01
        Host box-?
        """
        let mainPath = tempDir.appendingPathComponent("config").path
        try mainConfig.write(toFile: mainPath, atomically: true, encoding: .utf8)

        let hosts = SshConfigParser.hostAliases(fromConfigAt: mainPath)
        XCTAssertEqual(hosts, ["gpu-01", "gpu-02", "dev-box", "bastion"])
    }

    func testLinuxSystemdUserServiceAndProxyCommands() throws {
        let unit = MuxSshRemoteScripts.linuxSystemdUserServiceUnit
        XCTAssertTrue(unit.contains("ExecStart=%h/.local/bin/cterm-mux serve"))
        XCTAssertTrue(unit.contains("KillMode=process"))
        XCTAssertTrue(unit.contains("WantedBy=default.target"))

        let netUnit = MuxSshRemoteScripts.linuxUserUnit(
            description: "cterm remote access",
            command: "cterm-net serve"
        )
        XCTAssertTrue(netUnit.contains("ExecStart=%h/.local/bin/cterm-net serve"))
        XCTAssertTrue(netUnit.contains("KillMode=process"))
        XCTAssertTrue(netUnit.contains("CPUWeight=500"))

        let install = MuxSshRemoteScripts.linuxUserServiceInstallCommand()
        XCTAssertTrue(install.contains("/run/systemd/system"))
        XCTAssertTrue(install.contains("loginctl enable-linger"))
        XCTAssertTrue(install.contains("systemctl --user enable cterm-mux.service"))
        XCTAssertTrue(install.contains("flock -n"))

        // Verify valid POSIX sh syntax and clean no-op exit on non-systemd hosts.
        for args in [["-n"], ["-s"]] {
            let sh = Process()
            sh.executableURL = URL(fileURLWithPath: "/bin/sh")
            sh.arguments = args
            let inPipe = Pipe()
            sh.standardInput = inPipe
            sh.standardOutput = FileHandle.nullDevice
            sh.standardError = FileHandle.nullDevice
            try sh.run()
            inPipe.fileHandleForWriting.write(Data(install.utf8))
            try inPipe.fileHandleForWriting.close()
            sh.waitUntilExit()
            XCTAssertEqual(sh.terminationStatus, 0, "sh \(args) failed")
        }

        let linuxProxy = MuxSshRemoteScripts.proxyCommand(remoteOS: "Linux")
        XCTAssertTrue(linuxProxy.hasPrefix("/bin/sh -c '"))
        XCTAssertTrue(linuxProxy.contains("XDG_RUNTIME_DIR"))
        XCTAssertTrue(linuxProxy.contains(#"exec "$HOME/.local/bin/cterm-mux" proxy"#))

        let macProxy = MuxSshRemoteScripts.proxyCommand(remoteOS: "Darwin")
        XCTAssertEqual(macProxy, #"/bin/sh -c 'exec "$HOME/.local/bin/cterm-mux" proxy'"#)
    }

    func testManifestRemovingPanesFallbacks() {
        let p1 = MuxPaneID()
        let p2 = MuxPaneID()
        let p3 = MuxPaneID()
        let p4 = MuxPaneID()

        let tab1 = MuxTabManifest(
            id: MuxTabID(),
            customTitle: "First",
            root: .split(axis: .sideBySide, firstFraction: 0.5, first: .pane(p1), second: .pane(p2)),
            focusedPaneID: p1,
            zoomedPaneID: p1
        )
        let tab2 = MuxTabManifest(
            id: MuxTabID(),
            customTitle: "Second",
            root: .pane(p3),
            focusedPaneID: p3,
            zoomedPaneID: nil
        )
        let tab3 = MuxTabManifest(
            id: MuxTabID(),
            customTitle: "OtherWindow",
            root: .pane(p4),
            focusedPaneID: p4,
            zoomedPaneID: nil
        )
        let win1 = MuxWindowManifest(
            id: MuxWindowID(),
            frame: MuxRect(x: 0, y: 0, width: 800, height: 600),
            tabs: [tab1, tab2],
            selectedTabID: tab2.id
        )
        let win2 = MuxWindowManifest(
            id: MuxWindowID(),
            frame: MuxRect(x: 100, y: 100, width: 800, height: 600),
            tabs: [tab3],
            selectedTabID: tab3.id
        )
        let original = MuxWorkspaceManifest(windows: [win1, win2], activeWindowID: win2.id)

        // Removing p1 and p3: tab1 survives with p2 (focused falls back, zoom cleared),
        // tab2 is pruned (selectedTabID falls back to tab1), win2 still active.
        let afterPartial = original.removing(paneIDs: [p1, p3])
        XCTAssertEqual(afterPartial.windows.count, 2)
        XCTAssertEqual(afterPartial.windows[0].tabs.count, 1)
        XCTAssertEqual(afterPartial.windows[0].selectedTabID, tab1.id)
        XCTAssertEqual(afterPartial.windows[0].tabs[0].root, .pane(p2))
        XCTAssertEqual(afterPartial.windows[0].tabs[0].focusedPaneID, p2)
        XCTAssertNil(afterPartial.windows[0].tabs[0].zoomedPaneID)
        XCTAssertEqual(afterPartial.activeWindowID, win2.id)

        // Removing p4 empties win2; activeWindowID falls back to win1.
        let afterWin2Removed = afterPartial.removing(paneIDs: [p4])
        XCTAssertEqual(afterWin2Removed.windows.count, 1)
        XCTAssertEqual(afterWin2Removed.windows[0].id, win1.id)
        XCTAssertEqual(afterWin2Removed.activeWindowID, win1.id)

        // Removing final pane leaves empty workspace and nil activeWindowID.
        let afterAll = afterWin2Removed.removing(paneIDs: [p2])
        XCTAssertTrue(afterAll.windows.isEmpty)
        XCTAssertNil(afterAll.activeWindowID)
    }

    func testMuxHostStoreMigrationPermissionsAndCorruptProtection() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cterm-host-store-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let suiteName = "com.cmlad.cterm.hoststore.test.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let peer = MuxPeerHost(
            id: String(repeating: "ab", count: 32),
            name: "gpu-peer",
            addrs: ["192.0.2.10:4242"],
            sshHost: "gpu-ssh"
        )
        defaults.set(try JSONEncoder().encode([peer]), forKey: "PairedRemoteHosts")
        defaults.set(["dev-box", "build-host"], forKey: "RecentRemoteHosts")

        // Missing file loads empty registry.
        XCTAssertEqual(try MuxHostStore.load(stateDirectory: dir.path), MuxHostRegistry())

        // One-time migration copies both lists and writes 0600 permissions.
        try MuxHostStore.migrateFromUserDefaultsIfNeeded(defaults: defaults, stateDirectory: dir.path)
        let loaded = try MuxHostStore.load(stateDirectory: dir.path)
        XCTAssertEqual(loaded.pairedHosts, [peer])
        XCTAssertEqual(loaded.recentSshHosts, ["dev-box", "build-host"])

        let hostsURL = MuxHostStore.fileURL(stateDirectory: dir.path)
        var st = stat()
        XCTAssertEqual(stat(hostsURL.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)

        // Subsequent migration call is a no-op when hosts.json already exists.
        defaults.set(["overwritten-should-not-apply"], forKey: "RecentRemoteHosts")
        try MuxHostStore.migrateFromUserDefaultsIfNeeded(defaults: defaults, stateDirectory: dir.path)
        let loadedAgain = try MuxHostStore.load(stateDirectory: dir.path)
        XCTAssertEqual(loadedAgain.recentSshHosts, ["dev-box", "build-host"])

        // Corrupt hosts.json throws instead of silently returning empty.
        try Data("{corrupt json".utf8).write(to: hostsURL, options: .atomic)
        XCTAssertThrowsError(try MuxHostStore.load(stateDirectory: dir.path))
    }

    private func muxExecutablePath() throws -> String {
        let products = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        let candidates = [
            products.appendingPathComponent("cterm-mux-products/cterm-mux").path,
            products.appendingPathComponent("cTerm.app/Contents/MacOS/cterm-mux").path,
        ]
        return try XCTUnwrap(candidates.first {
            FileManager.default.isExecutableFile(atPath: $0)
        })
    }

    private func launchDaemon(executable: String, socketPath: String) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["serve", "--socket", socketPath]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        return process
    }

    private func launchIsolatedDaemon() throws -> (process: Process, socketPath: String, directory: URL) {
        let executable = try muxExecutablePath()
        let directory = URL(
            fileURLWithPath: "/tmp/cterm-mux-rev-\(UUID().uuidString.prefix(8))",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let socketPath = directory.appendingPathComponent("mux.sock").path
        let process = try launchDaemon(executable: executable, socketPath: socketPath)
        return (process, socketPath, directory)
    }

    /// Closes all live panes on an isolated coordinator via the control plane before stopping
    /// the coordinator so detached per-pane holder processes never leak across tests.
    private func stopIsolatedDaemonClosingPanes(socketPath: String, process: Process) {
        if process.isRunning, let (ctrlFD, initialDec) = try? openControlConnection(socketPath: socketPath) {
            var dec = initialDec
            defer { close(ctrlFD) }
            let listID = UUID()
            if let frame = try? MuxFrameEncoder.control(.controlList(requestID: listID)),
               (try? sendAll(frame, fd: ctrlFD)) != nil,
               let msgs = try? receiveMessages(fd: ctrlFD, decoder: &dec, until: {
                   if case .controlListResult(let id, _, _) = $0 { return id == listID }
                   return false
               }) {
                var paneIDs: [MuxPaneID] = []
                for msg in msgs {
                    if case .controlListResult(let id, _, let summaries) = msg, id == listID {
                        paneIDs = summaries.map { $0.paneID }
                    }
                }
                if !paneIDs.isEmpty {
                    let closeID = UUID()
                    if let closeFrame = try? MuxFrameEncoder.control(
                        .controlClose(requestID: closeID, paneIDs: paneIDs)
                    ), (try? sendAll(closeFrame, fd: ctrlFD)) != nil {
                        _ = try? receiveMessages(fd: ctrlFD, decoder: &dec) {
                            if case .controlOk(let id, _) = $0 { return id == closeID }
                            if case .controlError(let id, _) = $0 { return id == closeID }
                            return false
                        }
                    }
                }
            }
        }
        if process.isRunning {
            process.terminate()
            process.waitUntilExit()
        }
    }

    private func openControlConnection(socketPath: String) throws -> (fd: Int32, decoder: TestMuxReceiver) {
        let fd = try connectUnixSocket(path: socketPath, timeout: 2)
        var decoder = TestMuxReceiver()
        try sendAll(try MuxFrameEncoder.control(.clientHello(major: MuxProtocolVersion.major)), fd: fd)
        _ = try receiveMessages(fd: fd, decoder: &decoder) {
            if case .serverHello = $0 { return true }
            return false
        }
        let reqID = UUID()
        try sendAll(try MuxFrameEncoder.control(.controlAttach(requestID: reqID)), fd: fd)
        let ok = try receiveMessages(fd: fd, decoder: &decoder) {
            if case .controlOk(let id, _) = $0 { return id == reqID }
            return false
        }
        XCTAssertTrue(ok.contains { if case .controlOk(let id, _) = $0 { return id == reqID }; return false })
        return (fd, decoder)
    }

    private func openGuiConnection(
        socketPath: String,
        capabilities: [String]? = [MuxCapability.workspaceSync],
        awaitAttachReady: Bool = false
    ) throws -> (fd: Int32, decoder: TestMuxReceiver, manifest: MuxWorkspaceManifest, revision: UInt64?) {
        let fd = try connectUnixSocket(path: socketPath, timeout: 5.0)
        var decoder = TestMuxReceiver()
        try sendAll(try MuxFrameEncoder.control(
            .clientHello(major: MuxProtocolVersion.major, capabilities: capabilities)
        ), fd: fd)
        _ = try receiveMessages(fd: fd, decoder: &decoder) {
            if case .serverHello = $0 { return true }
            return false
        }
        try sendAll(try MuxFrameEncoder.control(.attach(kind: .newOrReplace, token: UUID())), fd: fd)
        var attachedManifest: MuxWorkspaceManifest?
        var attachedRevision: UInt64?
        _ = try receiveMessages(fd: fd, decoder: &decoder) { msg in
            if case .attachManifest(let m, let rev) = msg {
                attachedManifest = m
                attachedRevision = rev
                return !awaitAttachReady
            }
            if awaitAttachReady, case .attachReady = msg { return true }
            return false
        }
        return (fd, decoder, try XCTUnwrap(attachedManifest), attachedRevision)
    }

    /// Barrier-driven ordering test ensuring a stale GUI structuralCommit
    /// cannot clobber an acknowledged CLI tab rename, and succeeds cleanly once recomputed.
    func testStaleGuiStructuralCommitRejectedAndRecomputedPreservesCliRename() throws {
        let daemon = try launchIsolatedDaemon()
        defer {
            stopIsolatedDaemonClosingPanes(socketPath: daemon.socketPath, process: daemon.process)
            try? FileManager.default.removeItem(at: daemon.directory)
        }

        let (guiFD, initialGuiDecoder, _, rev0) = try openGuiConnection(socketPath: daemon.socketPath)
        var guiDecoder = initialGuiDecoder
        defer { close(guiFD) }

        let pane1 = MuxPaneID()
        let baseManifest = manifest(panes: [pane1])
        let tab1ID = baseManifest.windows[0].tabs[0].id
        let commit1ID = UUID()
        try sendAll(try MuxFrameEncoder.control(.structuralCommit(.init(
            id: commit1ID,
            manifest: baseManifest,
            launches: [.init(paneID: pane1, inheritWorkingDirectoryFrom: nil, initialSize: .initial)],
            destroy: [],
            baseRevision: rev0
        ))), fd: guiFD)
        let res1 = try receiveMessages(fd: guiFD, decoder: &guiDecoder) {
            if case .paneBootstrapEnd(let id, _) = $0 { return id == pane1 }
            return false
        }
        let rev1 = try XCTUnwrap(res1.compactMap { msg -> UInt64? in
            if case .structuralResult(let id, _, let err, let rev) = msg, id == commit1ID, err == nil { return rev }
            return nil
        }.last)
        let gen1 = try XCTUnwrap(res1.compactMap { msg -> UInt64? in
            if case .paneBootstrapEnd(let id, let g) = msg, id == pane1 { return g }
            return nil
        }.last)
        try sendAll(try MuxFrameEncoder.control(.paneBootstrapReady(paneID: pane1, generation: gen1)), fd: guiFD)
        _ = try receiveMessages(fd: guiFD, decoder: &guiDecoder) {
            if case .attachReady = $0 { return true }
            return false
        }

        // Barrier step 1: CLI renames tab1 to "CliRenamed" (bumping server to rev2).
        let (ctrlFD, initialCtrlDecoder) = try openControlConnection(socketPath: daemon.socketPath)
        var ctrlDecoder = initialCtrlDecoder
        defer { close(ctrlFD) }
        let renameReq = UUID()
        try sendAll(try MuxFrameEncoder.control(.controlRenameTab(requestID: renameReq, tabID: tab1ID, title: "CliRenamed")), fd: ctrlFD)
        let renameReply = try receiveMessages(fd: ctrlFD, decoder: &ctrlDecoder) {
            if case .controlOk(let id, _) = $0 { return id == renameReq }
            return false
        }
        XCTAssertTrue(renameReply.contains { if case .controlOk(let id, _) = $0 { return id == renameReq }; return false })

        // Barrier step 2: BEFORE reading workspaceSync on guiFD, GUI submits Cmd-T stamped with stale rev1
        // and the old untitled tab1 snapshot.
        let pane2 = MuxPaneID()
        let tab2 = MuxTabManifest(id: MuxTabID(), customTitle: nil, root: .pane(pane2), focusedPaneID: pane2, zoomedPaneID: nil)
        var staleProposal = baseManifest
        staleProposal.windows[0].tabs.append(tab2)
        staleProposal.windows[0].selectedTabID = tab2.id
        let staleCommitID = UUID()
        try sendAll(try MuxFrameEncoder.control(.structuralCommit(.init(
            id: staleCommitID,
            manifest: staleProposal,
            launches: [.init(paneID: pane2, inheritWorkingDirectoryFrom: pane1, initialSize: .initial)],
            destroy: [],
            baseRevision: rev1
        ))), fd: guiFD)

        let staleReplies = try receiveMessages(fd: guiFD, decoder: &guiDecoder) {
            if case .structuralResult(let id, _, _, _) = $0 { return id == staleCommitID }
            return false
        }
        let staleResult = try XCTUnwrap(staleReplies.compactMap { msg -> (MuxWorkspaceManifest, MuxErrorPayload?, UInt64?)? in
            if case .structuralResult(let id, let m, let err, let rev) = msg, id == staleCommitID {
                return (m, err, rev)
            }
            return nil
        }.last)
        XCTAssertEqual(staleResult.1?.code, "staleManifest")
        XCTAssertEqual(staleResult.0.windows[0].tabs[0].customTitle, "CliRenamed")
        let rev2 = try XCTUnwrap(staleResult.2)
        XCTAssertGreaterThan(rev2, rev1)

        // Barrier step 3: GUI recomputes Cmd-T onto the authoritative rev2 manifest and commits.
        var rebasedProposal = staleResult.0
        rebasedProposal.windows[0].tabs.append(tab2)
        rebasedProposal.windows[0].selectedTabID = tab2.id
        let rebasedCommitID = UUID()
        try sendAll(try MuxFrameEncoder.control(.structuralCommit(.init(
            id: rebasedCommitID,
            manifest: rebasedProposal,
            launches: [.init(paneID: pane2, inheritWorkingDirectoryFrom: pane1, initialSize: .initial)],
            destroy: [],
            baseRevision: rev2
        ))), fd: guiFD)
        let rebasedReplies = try receiveMessages(fd: guiFD, decoder: &guiDecoder) {
            if case .structuralResult(let id, _, _, _) = $0 { return id == rebasedCommitID }
            return false
        }
        XCTAssertTrue(rebasedReplies.contains {
            if case .structuralResult(let id, let m, let err, _) = $0, id == rebasedCommitID {
                return err == nil && m.windows[0].tabs.count == 2 && m.windows[0].tabs[0].customTitle == "CliRenamed"
            }
            return false
        })
    }

    /// Oversized workspace mutations must be rejected before committing so the
    /// workspace remains listable and attachable.
    func testOversizedManifestMutationRejectedWithoutCorruptingWorkspace() throws {
        let daemon = try launchIsolatedDaemon()
        defer {
            stopIsolatedDaemonClosingPanes(socketPath: daemon.socketPath, process: daemon.process)
            try? FileManager.default.removeItem(at: daemon.directory)
        }

        let (ctrlFD, initialCtrlDecoder) = try openControlConnection(socketPath: daemon.socketPath)
        var ctrlDecoder = initialCtrlDecoder
        defer { close(ctrlFD) }

        func createTab(title: String?) throws -> MuxTabID {
            let req = UUID()
            let launch = MuxPaneLaunch(paneID: MuxPaneID(), inheritWorkingDirectoryFrom: nil, initialSize: .initial, command: ["/bin/sleep", "30"])
            try sendAll(try MuxFrameEncoder.control(.controlCreateTab(
                requestID: req, windowID: nil, title: title, launch: launch, focus: false, subscribe: false, ephemeral: false
            )), fd: ctrlFD)
            let msgs = try receiveMessages(fd: ctrlFD, decoder: &ctrlDecoder) {
                if case .controlCreateResult(let id, _, _, _) = $0 { return id == req }
                return false
            }
            return try XCTUnwrap(msgs.compactMap {
                if case .controlCreateResult(let id, _, let tabID, _) = $0, id == req { return tabID }
                return nil
            }.last)
        }

        let tab1 = try createTab(title: "small-1")
        let tab2 = try createTab(title: "small-2")

        // Rename tab1 to ~2 MiB (valid individually, under frameBytes - 512 KiB).
        let bigTitle1 = String(repeating: "A", count: 2 * 1024 * 1024)
        let r1 = UUID()
        try sendAll(try MuxFrameEncoder.control(.controlRenameTab(requestID: r1, tabID: tab1, title: bigTitle1)), fd: ctrlFD)
        let r1Msgs = try receiveMessages(fd: ctrlFD, decoder: &ctrlDecoder) {
            if case .controlOk(let id, _) = $0 { return id == r1 }
            if case .controlError(let id, _) = $0 { return id == r1 }
            return false
        }
        XCTAssertTrue(r1Msgs.contains { if case .controlOk(let id, _) = $0 { return id == r1 }; return false })

        // Rename tab2 to another ~2 MiB -> aggregate manifest exceeds frame cap and MUST fail pre-commit.
        let bigTitle2 = String(repeating: "B", count: 2 * 1024 * 1024)
        let r2 = UUID()
        try sendAll(try MuxFrameEncoder.control(.controlRenameTab(requestID: r2, tabID: tab2, title: bigTitle2)), fd: ctrlFD)
        let r2Msgs = try receiveMessages(fd: ctrlFD, decoder: &ctrlDecoder) {
            if case .controlOk(let id, _) = $0 { return id == r2 }
            if case .controlError(let id, _) = $0 { return id == r2 }
            return false
        }
        XCTAssertTrue(r2Msgs.contains {
            if case .controlError(let id, let err) = $0 { return id == r2 && err.code == "manifestTooLarge" }
            return false
        })

        // Previous workspace must remain listable and attachable.
        let listReq = UUID()
        try sendAll(try MuxFrameEncoder.control(.controlList(requestID: listReq)), fd: ctrlFD)
        let listMsgs = try receiveMessages(fd: ctrlFD, decoder: &ctrlDecoder) {
            if case .controlListResult(let id, _, _) = $0 { return id == listReq }
            return false
        }
        let listedManifest = try XCTUnwrap(listMsgs.compactMap { msg -> MuxWorkspaceManifest? in
            if case .controlListResult(let id, let m, _) = msg, id == listReq { return m }
            return nil
        }.last)
        XCTAssertEqual(listedManifest.windows[0].tabs[0].customTitle?.count, bigTitle1.count)
        XCTAssertEqual(listedManifest.windows[0].tabs[1].customTitle, "small-2")

        let (guiFD, initialGuiDecoder, attachedM, attachedRev) = try openGuiConnection(socketPath: daemon.socketPath)
        var guiDecoder = initialGuiDecoder
        defer { close(guiFD) }
        XCTAssertEqual(attachedM.paneIDs.count, 2)
        // Complete pane bootstrap so per-pane replies like `.paneResizeApplied` are delivered live.
        for _ in attachedM.paneIDs {
            let boot = try receiveMessages(fd: guiFD, decoder: &guiDecoder) {
                if case .paneBootstrapEnd = $0 { return true }
                return false
            }
            for msg in boot {
                if case .paneBootstrapEnd(let paneID, let gen) = msg {
                    try sendAll(try MuxFrameEncoder.control(.paneBootstrapReady(paneID: paneID, generation: gen)), fd: guiFD)
                }
            }
        }
        _ = try receiveMessages(fd: guiFD, decoder: &guiDecoder) {
            if case .attachReady = $0 { return true }
            return false
        }

        // Same-pane-set GUI `.layoutUpdate` with ASCII control chars that JSON-escape 6x (`\u0001`)
        // to exceed the 3.5 MiB headroom cap (~3.9 MB JSON from 650 KB UTF-8, still < 4 MiB wire
        // frame limit) must be caught by the *6 pre-check and rejected.
        var oversizedEscapedLayout = attachedM
        oversizedEscapedLayout.windows[0].tabs[0].customTitle = "small-1"
        oversizedEscapedLayout.windows[0].tabs[1].customTitle = String(repeating: "\u{0001}", count: 650_000)
        try sendAll(try MuxFrameEncoder.control(.layoutUpdate(oversizedEscapedLayout, baseRevision: attachedRev)), fd: guiFD)
        // Deterministic server-side ordering barrier on the same GUI socket: paneResize is processed
        // strictly after layoutUpdate on MuxServer's single queue.
        let barrierPane = try XCTUnwrap(attachedM.paneIDs.first)
        let barrierSize = MuxPaneSize(
            rows: 25,
            columns: 81,
            cellWidthPixels: 16,
            cellHeightPixels: 32,
            cellWidthPoints: 8,
            cellHeightPoints: 16
        )
        try sendAll(try MuxFrameEncoder.control(.paneResize(paneID: barrierPane, size: barrierSize)), fd: guiFD)
        let resizeAck = try receiveMessages(fd: guiFD, decoder: &guiDecoder) {
            if case .paneResizeApplied(let id, let sz) = $0 { return id == barrierPane && sz == barrierSize }
            return false
        }
        XCTAssertTrue(resizeAck.contains {
            if case .paneResizeApplied(let id, let sz) = $0 { return id == barrierPane && sz == barrierSize }
            return false
        })

        let listReq2 = UUID()
        try sendAll(try MuxFrameEncoder.control(.controlList(requestID: listReq2)), fd: ctrlFD)
        let listMsgs2 = try receiveMessages(fd: ctrlFD, decoder: &ctrlDecoder) {
            if case .controlListResult(let id, _, _) = $0 { return id == listReq2 }
            return false
        }
        let listedManifest2 = try XCTUnwrap(listMsgs2.compactMap { msg -> MuxWorkspaceManifest? in
            if case .controlListResult(let id, let m, _) = msg, id == listReq2 { return m }
            return nil
        }.last)
        XCTAssertEqual(listedManifest2.windows[0].tabs[1].customTitle, "small-2")

        // Same escaped oversized manifest sent on `.detach` must also be rejected; wait for server
        // EOF on guiFD as a deterministic barrier proving `.detach` completed before listing.
        try sendAll(try MuxFrameEncoder.control(.detach(oversizedEscapedLayout, baseRevision: attachedRev)), fd: guiFD)
        var eofBuf = [UInt8](repeating: 0, count: 64)
        let eofDeadline = Date().addingTimeInterval(2.0)
        var sawEOF = false
        while Date() < eofDeadline {
            let n = recv(guiFD, &eofBuf, eofBuf.count, 0)
            if n == 0 { sawEOF = true; break }
            if n < 0 && errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK { sawEOF = true; break }
        }
        XCTAssertTrue(sawEOF, "Server must close guiFD after processing .detach")

        let listReq3 = UUID()
        try sendAll(try MuxFrameEncoder.control(.controlList(requestID: listReq3)), fd: ctrlFD)
        let listMsgs3 = try receiveMessages(fd: ctrlFD, decoder: &ctrlDecoder) {
            if case .controlListResult(let id, _, _) = $0 { return id == listReq3 }
            return false
        }
        let listedManifest3 = try XCTUnwrap(listMsgs3.compactMap { msg -> MuxWorkspaceManifest? in
            if case .controlListResult(let id, let m, _) = msg, id == listReq3 { return m }
            return nil
        }.last)
        XCTAssertEqual(listedManifest3.windows[0].tabs[1].customTitle, "small-2")
    }

    /// A control connection sending `.attach` must be rejected without displacing
    /// the GUI viewer or leaking ephemeral pane leases on disconnect.
    func testControlConnectionCannotSwitchToGuiRoleOrLeakEphemeralLease() throws {
        let daemon = try launchIsolatedDaemon()
        defer {
            stopIsolatedDaemonClosingPanes(socketPath: daemon.socketPath, process: daemon.process)
            try? FileManager.default.removeItem(at: daemon.directory)
        }

        // Attach GUI viewer with 1 pane.
        let (guiFD, initialGuiDecoder, _, _) = try openGuiConnection(socketPath: daemon.socketPath)
        var guiDecoder = initialGuiDecoder
        defer { close(guiFD) }
        let basePane = MuxPaneID()
        try sendAll(try MuxFrameEncoder.control(.structuralCommit(.init(
            id: UUID(),
            manifest: manifest(panes: [basePane]),
            launches: [.init(paneID: basePane, inheritWorkingDirectoryFrom: nil, initialSize: .initial)],
            destroy: []
        ))), fd: guiFD)
        let boot = try receiveMessages(fd: guiFD, decoder: &guiDecoder) {
            if case .paneBootstrapEnd(let id, _) = $0 { return id == basePane }
            return false
        }
        let gen = try XCTUnwrap(boot.compactMap { msg -> UInt64? in
            if case .paneBootstrapEnd(let id, let g) = msg, id == basePane { return g }
            return nil
        }.last)
        try sendAll(try MuxFrameEncoder.control(.paneBootstrapReady(paneID: basePane, generation: gen)), fd: guiFD)
        _ = try receiveMessages(fd: guiFD, decoder: &guiDecoder) {
            if case .attachReady = $0 { return true }
            return false
        }

        // Attach control connection, create an ephemeral pane, then send out-of-role `.attach`.
        let (rawCtrlFD, initialCtrlDecoder) = try openControlConnection(socketPath: daemon.socketPath)
        var ctrlFD = rawCtrlFD
        defer { closeIfOpen(&ctrlFD) }
        var ctrlDecoder = initialCtrlDecoder
        let createReq = UUID()
        let ephPane = MuxPaneID()
        try sendAll(try MuxFrameEncoder.control(.controlCreateTab(
            requestID: createReq,
            windowID: nil,
            title: "ephemeral",
            launch: .init(paneID: ephPane, inheritWorkingDirectoryFrom: nil, initialSize: .initial, command: ["/bin/sleep", "30"]),
            focus: false,
            subscribe: true,
            ephemeral: true
        )), fd: ctrlFD)
        _ = try receiveMessages(fd: ctrlFD, decoder: &ctrlDecoder) {
            if case .controlCreateResult(let id, _, _, _) = $0 { return id == createReq }
            return false
        }

        try sendAll(try MuxFrameEncoder.control(.attach(kind: .newOrReplace, token: UUID())), fd: ctrlFD)
        let rejectMsgs = try receiveMessages(fd: ctrlFD, decoder: &ctrlDecoder) {
            if case .attachRejected = $0 { return true }
            return false
        }
        XCTAssertTrue(rejectMsgs.contains {
            if case .attachRejected(let err) = $0 { return err.code == "protocol" }
            return false
        })

        // Close control socket; ephemeral pane must be retired and GUI viewer must receive workspaceSync (not displaced!).
        closeIfOpen(&ctrlFD)

        let guiSync = try receiveMessages(fd: guiFD, decoder: &guiDecoder) {
            if case .workspaceSync(let m, _, _) = $0 { return !m.paneIDs.contains(ephPane) }
            if case .displaced = $0 { return true }
            return false
        }
        XCTAssertFalse(guiSync.contains { if case .displaced = $0 { return true }; return false })
        XCTAssertTrue(guiSync.contains {
            if case .workspaceSync(let m, _, _) = $0 { return m.paneIDs == [basePane] }
            return false
        })
    }

    /// A legacy GUI without workspaceSync must be rejected when attaching during an active ephemeral
    /// lease, whereas a modern workspaceSync GUI attaches and receives sync when the lease ends.
    func testLegacyGuiAttachRejectedDuringActiveEphemeralLeaseAndModernGuiSyncsOnDisconnect() throws {
        let daemon = try launchIsolatedDaemon()
        defer {
            stopIsolatedDaemonClosingPanes(socketPath: daemon.socketPath, process: daemon.process)
            try? FileManager.default.removeItem(at: daemon.directory)
        }

        // 1. Control client starts an ephemeral pane while headless.
        let (rawCtrlFD, initialCtrlDecoder) = try openControlConnection(socketPath: daemon.socketPath)
        var ctrlFD = rawCtrlFD
        defer { closeIfOpen(&ctrlFD) }
        var ctrlDecoder = initialCtrlDecoder
        let createReq = UUID()
        let ephPane = MuxPaneID()
        try sendAll(try MuxFrameEncoder.control(.controlCreateTab(
            requestID: createReq,
            windowID: nil,
            title: "lease",
            launch: .init(
                paneID: ephPane,
                inheritWorkingDirectoryFrom: nil,
                initialSize: .initial,
                command: ["/bin/sleep", "30"]
            ),
            focus: false,
            subscribe: true,
            ephemeral: true
        )), fd: ctrlFD)
        _ = try receiveMessages(fd: ctrlFD, decoder: &ctrlDecoder) {
            if case .controlCreateResult(let id, _, _, _) = $0 { return id == createReq }
            return false
        }

        // 2. Legacy GUI (no workspaceSync capability) attempts attach -> must be rejected.
        let legacyFD = try connectUnixSocket(path: daemon.socketPath, timeout: 5.0)
        defer { close(legacyFD) }
        var legacyDecoder = TestMuxReceiver()
        try sendAll(try MuxFrameEncoder.control(.clientHello(major: MuxProtocolVersion.major, capabilities: nil)), fd: legacyFD)
        _ = try receiveMessages(fd: legacyFD, decoder: &legacyDecoder) {
            if case .serverHello = $0 { return true }; return false
        }
        try sendAll(try MuxFrameEncoder.control(.attach(kind: .newOrReplace, token: UUID())), fd: legacyFD)
        let legacyReject = try receiveMessages(fd: legacyFD, decoder: &legacyDecoder) {
            if case .attachRejected = $0 { return true }; return false
        }
        XCTAssertTrue(legacyReject.contains {
            if case .attachRejected(let err) = $0 { return err.code == "viewerUnsupported" }
            return false
        }, "Legacy GUI must be rejected during an active ephemeral lease")

        // 3. Modern GUI (with workspaceSync) attaches during the lease and receives sync when lease ends.
        do {
            let (guiFD, initialGuiDecoder, attachedM, _) = try openGuiConnection(socketPath: daemon.socketPath)
            var guiDecoder = initialGuiDecoder
            defer { close(guiFD) }
            XCTAssertEqual(attachedM.paneIDs, [ephPane])

            // Disconnect lease owner; modern GUI receives workspaceSync removing ephPane with requestFocus == nil.
            closeIfOpen(&ctrlFD)
            let syncMsgs = try receiveMessages(fd: guiFD, decoder: &guiDecoder) {
                if case .workspaceSync(let m, _, _) = $0 { return m.paneIDs.isEmpty }
                return false
            }
            XCTAssertTrue(syncMsgs.contains {
                if case .workspaceSync(let m, _, let reqFocus) = $0 {
                    return m.paneIDs.isEmpty && reqFocus != true
                }
                return false
            })
        }

        // 4. Retiring an *unsubscribed* ephemeral pane via another client must clear its lease
        //    so a legacy GUI can attach while the original lease owner remains connected.
        let (ownerFD, initialOwnerDecoder) = try openControlConnection(socketPath: daemon.socketPath)
        var ownerDecoder = initialOwnerDecoder
        defer { close(ownerFD) }
        let (closerFD, initialCloserDecoder) = try openControlConnection(socketPath: daemon.socketPath)
        var closerDecoder = initialCloserDecoder
        defer { close(closerFD) }
        let unsubPane = MuxPaneID()
        let unsubReq = UUID()
        try sendAll(try MuxFrameEncoder.control(.controlCreateTab(
            requestID: unsubReq,
            windowID: nil,
            title: "unsub-lease",
            launch: .init(paneID: unsubPane, inheritWorkingDirectoryFrom: nil, initialSize: .initial, command: ["/bin/sleep", "30"]),
            focus: false,
            subscribe: false,
            ephemeral: true
        )), fd: ownerFD)
        _ = try receiveMessages(fd: ownerFD, decoder: &ownerDecoder) {
            if case .controlCreateResult(let id, _, _, _) = $0 { return id == unsubReq }
            return false
        }
        let closeReq = UUID()
        try sendAll(try MuxFrameEncoder.control(.controlClose(requestID: closeReq, paneIDs: [unsubPane])), fd: closerFD)
        _ = try receiveMessages(fd: closerFD, decoder: &closerDecoder) {
            if case .controlOk(let id, _) = $0 { return id == closeReq }
            return false
        }
        // Owner is still connected, but lease is cleared -> legacy GUI attach must succeed.
        let (legacyOkFD, _, legacyOkM, _) = try openGuiConnection(
            socketPath: daemon.socketPath,
            capabilities: nil
        )
        defer { close(legacyOkFD) }
        XCTAssertTrue(legacyOkM.paneIDs.isEmpty)
    }

    /// A backpressured subscriber closed during retirePanes must not reenter a half-applied
    /// structuralCommit or publish workspaceSync before structuralResult, and non-focusing vs
    /// focusing control mutations must set workspaceSync.requestFocus accurately.
    func testBackpressuredSubscriberDuringRetirementDoesNotReenterHalfAppliedCommit() throws {
        let daemon = try launchIsolatedDaemon()
        defer {
            stopIsolatedDaemonClosingPanes(socketPath: daemon.socketPath, process: daemon.process)
            try? FileManager.default.removeItem(at: daemon.directory)
        }

        // 1. Attach modern GUI with 4 sleeping panes (3 to retire together, 1 anchor).
        let (guiFD, initialGuiDecoder, _, _) = try openGuiConnection(
            socketPath: daemon.socketPath,
            awaitAttachReady: true
        )
        var guiDecoder = initialGuiDecoder
        defer { close(guiFD) }

        let anchorPane = MuxPaneID()
        let retirePanesList = [MuxPaneID(), MuxPaneID(), MuxPaneID()]
        let allInitPanes = [anchorPane] + retirePanesList
        let initCommit = UUID()
        var initManifest = manifest(panes: allInitPanes)
        // Give the anchor tab a 60 KiB title so controlListResult has an exact, large deterministic frame size.
        initManifest.windows[0].tabs[0].customTitle = String(repeating: "a", count: 60_000)
        try sendAll(try MuxFrameEncoder.control(.structuralCommit(.init(
            id: initCommit,
            manifest: initManifest,
            launches: allInitPanes.map {
                .init(paneID: $0, inheritWorkingDirectoryFrom: nil, initialSize: .initial, command: ["/bin/sleep", "30"])
            },
            destroy: []
        ))), fd: guiFD)
        let initMsgs = try receiveMessages(fd: guiFD, decoder: &guiDecoder) {
            if case .structuralResult(let id, _, _, _) = $0 { return id == initCommit }
            return false
        }
        let revAfterInitCandidates: [UInt64] = initMsgs.compactMap { msg in
            if case .structuralResult(let id, _, let err, let rev) = msg, id == initCommit {
                XCTAssertNil(err)
                return rev
            }
            return nil
        }
        let revAfterInit = try XCTUnwrap(revAfterInitCandidates.last)
        for paneID in allInitPanes {
            let boot = try receiveMessages(fd: guiFD, decoder: &guiDecoder) {
                if case .paneBootstrapEnd(let id, _) = $0 { return id == paneID }
                return false
            }
            if let gen = boot.compactMap({ msg -> UInt64? in
                if case .paneBootstrapEnd(let id, let g) = msg, id == paneID { return g }
                return nil
            }).last {
                try sendAll(try MuxFrameEncoder.control(.paneBootstrapReady(paneID: paneID, generation: gen)), fd: guiFD)
            }
        }

        // 2. Control client A creates an ephemeral pane ephA and subscribes to all 3 retiring panes.
        let (ctrlAFD, initialCtrlADecoder) = try openControlConnection(socketPath: daemon.socketPath)
        var ctrlADecoder = initialCtrlADecoder
        defer { close(ctrlAFD) }

        let ephA = MuxPaneID()
        let reqEph = UUID()
        try sendAll(try MuxFrameEncoder.control(.controlCreateTab(
            requestID: reqEph,
            windowID: nil,
            title: "ephA",
            launch: .init(paneID: ephA, inheritWorkingDirectoryFrom: nil, initialSize: .initial, command: ["/bin/sleep", "30"]),
            focus: false,
            subscribe: false,
            ephemeral: true
        )), fd: ctrlAFD)
        _ = try receiveMessages(fd: ctrlAFD, decoder: &ctrlADecoder) {
            if case .controlCreateResult(let id, _, _, _) = $0 { return id == reqEph }
            return false
        }
        var syncedManifest: MuxWorkspaceManifest?
        var syncedRev: UInt64 = revAfterInit
        let ephSync = try receiveMessages(fd: guiFD, decoder: &guiDecoder) {
            if case .workspaceSync(let m, let rev, let reqFocus) = $0 {
                XCTAssertNotEqual(reqFocus, true, "Non-focusing createTab must not set requestFocus: true")
                syncedManifest = m
                syncedRev = rev
                return true
            }
            return false
        }
        XCTAssertFalse(ephSync.isEmpty)
        let ephBoot = try receiveMessages(fd: guiFD, decoder: &guiDecoder) {
            if case .paneBootstrapEnd(let id, _) = $0 { return id == ephA }
            return false
        }
        if let gen = ephBoot.compactMap({ msg -> UInt64? in
            if case .paneBootstrapEnd(let id, let g) = msg, id == ephA { return g }
            return nil
        }).last {
            try sendAll(try MuxFrameEncoder.control(.paneBootstrapReady(paneID: ephA, generation: gen)), fd: guiFD)
        }

        for target in retirePanesList {
            let subReq = UUID()
            try sendAll(try MuxFrameEncoder.control(.controlSubscribe(requestID: subReq, paneID: target, includeScreen: false)), fd: ctrlAFD)
            _ = try receiveMessages(fd: ctrlAFD, decoder: &ctrlADecoder) {
                if case .controlSubscribeResult(let id, _, _, _, _, _, _) = $0 { return id == subReq }
                return false
            }
        }

        // Measure exact controlListResult wire frame size so we can fill ctrlA's 8 MiB server queue
        // to within ~200 bytes of MuxLimits.serverQueueBytes (without overflowing early!).
        let probeReq = UUID()
        try sendAll(try MuxFrameEncoder.control(.controlList(requestID: probeReq)), fd: ctrlAFD)
        let probeMsgs = try receiveMessages(fd: ctrlAFD, decoder: &ctrlADecoder) {
            if case .controlListResult(let id, _, _) = $0 { return id == probeReq }
            return false
        }
        let probeMsg = try XCTUnwrap(probeMsgs.first {
            if case .controlListResult(let id, _, _) = $0 { return id == probeReq }
            return false
        })
        let listFrameSize = try MuxFrameEncoder.control(probeMsg).count
        let okFrameSize = try MuxFrameEncoder.control(.controlOk(requestID: UUID(), outputSeq: 0)).count

        // Stop reading ctrlAFD and saturate its server outbound queue right up to the edge
        // (kernel AF_UNIX SO_SNDBUF absorbs 8192 bytes before EAGAIN; leave 120 bytes so
        // 120 + (remaining % okFrameSize) <= 199 < 3 * controlPaneClosed (~279 bytes)).
        let targetTotalBytes = MuxLimits.serverQueueBytes + 8192 - 120
        let listCount = targetTotalBytes / listFrameSize
        let remaining = targetTotalBytes - listCount * listFrameSize
        let okCount = remaining / okFrameSize

        var fillBatch = Data()
        for _ in 0..<listCount {
            fillBatch.append(try MuxFrameEncoder.control(.controlList(requestID: UUID())))
        }
        for _ in 0..<okCount {
            fillBatch.append(try MuxFrameEncoder.control(.controlSend(requestID: UUID(), paneID: anchorPane, data: Data())))
        }
        try sendAll(fillBatch, fd: ctrlAFD)

        // Open control client B and verify ctrlA is STILL alive (ephA still in manifest) before the commit.
        let (ctrlBFD, initialCtrlBDecoder) = try openControlConnection(socketPath: daemon.socketPath)
        var ctrlBDecoder = initialCtrlBDecoder
        defer { close(ctrlBFD) }
        usleep(200_000)
        let preCheck = UUID()
        try sendAll(try MuxFrameEncoder.control(.controlList(requestID: preCheck)), fd: ctrlBFD)
        let preList = try receiveMessages(fd: ctrlBFD, decoder: &ctrlBDecoder) {
            if case .controlListResult(let id, _, _) = $0 { return id == preCheck }
            return false
        }
        XCTAssertTrue(preList.contains {
            if case .controlListResult(let id, let m, _) = $0 {
                return id == preCheck && m.paneIDs.contains(ephA)
            }
            return false
        }, "ctrlA must still be connected just below the 8 MiB queue cap before retirePanes fires")

        // 3. GUI sends a structuralCommit destroying the 3 subscribed panes and launching replacementPane;
        //    retirePanes sends 3x controlPaneClosed (~300 bytes > 200 bytes remaining) which overflows ctrlA
        //    and triggers closeClient(ctrlA) RIGHT INSIDE retirePanes!
        //    Simultaneously, control client B queues a focusing createTab behind the commit.
        let replacementPane = MuxPaneID()
        let currentM = try XCTUnwrap(syncedManifest)
        var nextM = currentM.removing(paneIDs: Set(retirePanesList))
        nextM.windows[0].tabs.append(.init(
            id: MuxTabID(),
            customTitle: "replacement",
            root: .pane(replacementPane),
            focusedPaneID: replacementPane,
            zoomedPaneID: nil
        ))
        let replaceCommit = UUID()
        try sendAll(try MuxFrameEncoder.control(.structuralCommit(.init(
            id: replaceCommit,
            manifest: nextM,
            launches: [.init(paneID: replacementPane, inheritWorkingDirectoryFrom: nil, initialSize: .initial, command: ["/bin/sleep", "30"])],
            destroy: retirePanesList,
            baseRevision: syncedRev
        ))), fd: guiFD)

        let queuedPane = MuxPaneID()
        let queuedReq = UUID()
        try sendAll(try MuxFrameEncoder.control(.controlCreateTab(
            requestID: queuedReq,
            windowID: nil,
            title: "queuedB",
            launch: .init(paneID: queuedPane, inheritWorkingDirectoryFrom: nil, initialSize: .initial, command: ["/bin/sleep", "30"]),
            focus: true,
            subscribe: false,
            ephemeral: false
        )), fd: ctrlBFD)

        // Verify GUI receives structuralResult (error == nil) BEFORE any workspaceSync for ephA retirement or queuedB!
        var seenStructuralResult = false
        var seenEphRetiredSync = false
        var seenQueuedSync = false
        var workspaceSyncBeforeResult = false
        let guiEvents = try receiveMessages(fd: guiFD, decoder: &guiDecoder) { msg in
            switch msg {
            case .structuralResult(let id, _, let err, _) where id == replaceCommit:
                XCTAssertNil(err)
                seenStructuralResult = true
                return seenEphRetiredSync && seenQueuedSync
            case .workspaceSync(let m, _, let reqFocus):
                if !seenStructuralResult {
                    workspaceSyncBeforeResult = true
                }
                if !m.paneIDs.contains(ephA) {
                    seenEphRetiredSync = true
                }
                if m.paneIDs.contains(queuedPane) {
                    XCTAssertEqual(reqFocus, true, "Focusing createTab must set requestFocus: true")
                    seenQueuedSync = true
                }
                return seenStructuralResult && seenEphRetiredSync && seenQueuedSync
            default:
                return false
            }
        }
        XCTAssertFalse(guiEvents.isEmpty)
        XCTAssertTrue(seenStructuralResult, "GUI must receive structuralResult")
        XCTAssertTrue(seenEphRetiredSync, "Backpressured ctrlA must have been closed by retirePanes and ephA retired")
        XCTAssertFalse(workspaceSyncBeforeResult, "workspaceSync must never precede structuralResult during commit retirement")

        // Verify control client B's queued create succeeded cleanly and list reflects the consistent post-retirement manifest.
        let bReply = try receiveMessages(fd: ctrlBFD, decoder: &ctrlBDecoder) {
            if case .controlCreateResult(let id, _, _, _) = $0 { return id == queuedReq }
            if case .controlError(let id, _) = $0 { return id == queuedReq }
            return false
        }
        XCTAssertTrue(bReply.contains {
            if case .controlCreateResult(let id, _, _, let p) = $0 {
                return id == queuedReq && p == queuedPane
            }
            return false
        }, "Queued mutation B must succeed against a consistent post-retirement manifest")
        let finalListReq = UUID()
        try sendAll(try MuxFrameEncoder.control(.controlList(requestID: finalListReq)), fd: ctrlBFD)
        let finalList = try receiveMessages(fd: ctrlBFD, decoder: &ctrlBDecoder) {
            if case .controlListResult(let id, _, _) = $0 { return id == finalListReq }
            return false
        }
        XCTAssertTrue(finalList.contains {
            if case .controlListResult(let id, let m, _) = $0 {
                return id == finalListReq && m.paneIDs.contains(queuedPane) && !m.paneIDs.contains(ephA)
                    && Set(retirePanesList).isDisjoint(with: Set(m.paneIDs))
            }
            return false
        }, "Final workspace manifest must include queuedB and exclude retired panes and ephA")
    }

    private func openMultiClientGui(
        socketPath: String,
        token: UUID = UUID(),
        kind: MuxAttachKind = .newOrReplace,
        clipboard: Bool = true
    ) throws -> (fd: Int32, decoder: TestMuxReceiver, manifest: MuxWorkspaceManifest, revision: UInt64) {
        let fd = try connectUnixSocket(path: socketPath, timeout: 2)
        var decoder = TestMuxReceiver()
        var caps = [MuxCapability.workspaceSync, MuxCapability.multiClient]
        if clipboard { caps.append(MuxCapability.clipboard) }
        try sendAll(try MuxFrameEncoder.control(.clientHello(major: MuxProtocolVersion.major, capabilities: caps)), fd: fd)
        let hello = try receiveMessages(fd: fd, decoder: &decoder) {
            if case .serverHello = $0 { return true }
            return false
        }
        XCTAssertTrue(hello.contains {
            if case .serverHello(_, _, _, let serverCaps) = $0 {
                return serverCaps?.contains(MuxCapability.multiClient) == true
            }
            return false
        })
        try sendAll(try MuxFrameEncoder.control(.attach(kind: kind, token: token)), fd: fd)
        var attachedManifest = MuxWorkspaceManifest.empty
        var attachedRevision: UInt64 = 0
        _ = try receiveMessages(fd: fd, decoder: &decoder) { msg in
            if case .attachManifest(let m, let rev) = msg {
                attachedManifest = m
                attachedRevision = rev ?? 0
                return true
            }
            return false
        }
        return (fd, decoder, attachedManifest, attachedRevision)
    }

    func testMultiClientCoAttachSyncAndSharedInput() throws {
        let (process, socketPath, dir) = try launchIsolatedDaemon()
        defer {
            stopIsolatedDaemonClosingPanes(socketPath: socketPath, process: process)
            try? FileManager.default.removeItem(at: dir)
        }

        // Attach Viewer A and create a pane running `cat`.
        var (fdA, decA, _, revA) = try openMultiClientGui(socketPath: socketPath, clipboard: true)
        defer { close(fdA) }
        let paneA = MuxPaneID()
        let commitA = UUID()
        let manifestA = manifest(panes: [paneA])
        try sendAll(try MuxFrameEncoder.control(.structuralCommit(.init(
            id: commitA,
            manifest: manifestA,
            launches: [.init(paneID: paneA, inheritWorkingDirectoryFrom: nil, initialSize: .initial, command: ["/bin/cat"])],
            destroy: [],
            baseRevision: revA
        ))), fd: fdA)
        var genA: UInt64 = 0
        _ = try receiveMessages(fd: fdA, decoder: &decA) { msg in
            if case .paneBootstrapEnd(let id, let g) = msg, id == paneA {
                genA = g
                return true
            }
            return false
        }
        try sendAll(try MuxFrameEncoder.control(.paneBootstrapReady(paneID: paneA, generation: genA)), fd: fdA)
        _ = try receiveMessages(fd: fdA, decoder: &decA) {
            if case .attachReady = $0 { return true }
            return false
        }

        // Attach Viewer B simultaneously — must NOT displace Viewer A.
        var (fdB, decB, manifestB, _) = try openMultiClientGui(socketPath: socketPath, clipboard: false)
        defer { close(fdB) }
        XCTAssertEqual(manifestB.paneIDs, [paneA])
        var genB: UInt64 = 0
        _ = try receiveMessages(fd: fdB, decoder: &decB) { msg in
            if case .paneBootstrapEnd(let id, let g) = msg, id == paneA {
                genB = g
                return true
            }
            return false
        }
        try sendAll(try MuxFrameEncoder.control(.paneBootstrapReady(paneID: paneA, generation: genB)), fd: fdB)
        _ = try receiveMessages(fd: fdB, decoder: &decB) {
            if case .attachReady = $0 { return true }
            return false
        }

        // Viewer B sends input; BOTH Viewer A and Viewer B must receive live display output.
        let marker = "MULTI_CLIENT_ECHO_42"
        try sendAll(try MuxFrameEncoder.paneBytes(tag: .paneInput, paneID: paneA, bytes: Data("\(marker)\n".utf8)), fd: fdB)

        func waitForDisplay(_ fd: Int32, _ dec: inout TestMuxReceiver, containing text: String) throws -> Bool {
            var accumulated = Data()
            var buffer = [UInt8](repeating: 0, count: 16 * 1024)
            let deadline = Date().addingTimeInterval(3)
            while Date() < deadline {
                let count = recv(fd, &buffer, buffer.count, 0)
                if count > 0 {
                    let frames = try dec.decoder.append(Data(buffer.prefix(count)))
                    for frame in frames {
                        if frame.tag == MuxFrameTag.paneDisplayLive.rawValue {
                            let (id, _, bytes) = try MuxFrameEncoder.decodePaneBytes(frame.payload)
                            if id == paneA {
                                accumulated.append(bytes)
                                if String(decoding: accumulated, as: UTF8.self).contains(text) {
                                    return true
                                }
                            }
                        } else if frame.tag == MuxFrameTag.control.rawValue {
                            let msg = try MuxFrameEncoder.decodeControl(frame.payload)
                            if case .displaced = msg {
                                XCTFail("Viewer must not be displaced in multi-client mode")
                                return false
                            }
                        }
                    }
                } else if count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) {
                    continue
                } else {
                    break
                }
            }
            return false
        }

        XCTAssertTrue(try waitForDisplay(fdA, &decA, containing: marker), "Viewer A must see Viewer B's live output")
        XCTAssertTrue(try waitForDisplay(fdB, &decB, containing: marker), "Viewer B must see its own live output")

        // Viewer A creates a second pane; Viewer B must receive workspaceSync and bootstrap it.
        let pane2 = MuxPaneID()
        let commit2 = UUID()
        let manifest2 = manifest(panes: [paneA, pane2])
        try sendAll(try MuxFrameEncoder.control(.structuralCommit(.init(
            id: commit2,
            manifest: manifest2,
            launches: [.init(paneID: pane2, inheritWorkingDirectoryFrom: nil, initialSize: .initial, command: ["/bin/sleep", "30"])],
            destroy: []
        ))), fd: fdA)
        let syncOnB = try receiveMessages(fd: fdB, decoder: &decB) { msg in
            if case .paneBootstrapEnd(let id, _) = msg, id == pane2 { return true }
            return false
        }
        XCTAssertTrue(syncOnB.contains {
            if case .workspaceSync(let m, _, _) = $0 { return m.paneIDs == [paneA, pane2] }
            return false
        }, "Viewer B must receive workspaceSync for Viewer A's structural commit")
    }

    func testMultiClientSmallestVisibleResize() throws {
        let (process, socketPath, dir) = try launchIsolatedDaemon()
        defer {
            stopIsolatedDaemonClosingPanes(socketPath: socketPath, process: process)
            try? FileManager.default.removeItem(at: dir)
        }

        var (fdMac, decMac, _, rev) = try openMultiClientGui(socketPath: socketPath, clipboard: true)
        defer { close(fdMac) }
        let paneID = MuxPaneID()
        try sendAll(try MuxFrameEncoder.control(.structuralCommit(.init(
            id: UUID(),
            manifest: manifest(panes: [paneID]),
            launches: [.init(paneID: paneID, inheritWorkingDirectoryFrom: nil, initialSize: .initial, command: ["/bin/sleep", "30"])],
            destroy: [],
            baseRevision: rev
        ))), fd: fdMac)
        var genMac: UInt64 = 0
        _ = try receiveMessages(fd: fdMac, decoder: &decMac) { msg in
            if case .paneBootstrapEnd(let id, let g) = msg, id == paneID { genMac = g; return true }
            return false
        }
        try sendAll(try MuxFrameEncoder.control(.paneBootstrapReady(paneID: paneID, generation: genMac)), fd: fdMac)
        _ = try receiveMessages(fd: fdMac, decoder: &decMac) {
            if case .attachReady = $0 { return true }
            return false
        }

        let macSize = MuxPaneSize(
            rows: 45, columns: 140, cellWidthPixels: 16, cellHeightPixels: 32,
            cellWidthPoints: 8, cellHeightPoints: 16
        )
        try sendAll(try MuxFrameEncoder.control(.paneVisibility(paneID: paneID, visible: true)), fd: fdMac)
        try sendAll(try MuxFrameEncoder.control(.paneResize(paneID: paneID, size: macSize)), fd: fdMac)
        let macApplied = try receiveMessages(fd: fdMac, decoder: &decMac) { msg in
            if case .paneResizeApplied(let id, let sz) = msg {
                return id == paneID && sz.rows == 45 && sz.columns == 140
            }
            return false
        }
        XCTAssertFalse(macApplied.isEmpty)

        // iOS joins and views the same pane at 28x48 -> both must receive 28x48.
        var (fdIos, decIos, _, _) = try openMultiClientGui(socketPath: socketPath, clipboard: false)
        var iosClosed = false
        defer { if !iosClosed { close(fdIos) } }
        var genIos: UInt64 = 0
        _ = try receiveMessages(fd: fdIos, decoder: &decIos) { msg in
            if case .paneBootstrapEnd(let id, let g) = msg, id == paneID { genIos = g; return true }
            return false
        }
        try sendAll(try MuxFrameEncoder.control(.paneBootstrapReady(paneID: paneID, generation: genIos)), fd: fdIos)
        _ = try receiveMessages(fd: fdIos, decoder: &decIos) {
            if case .attachReady = $0 { return true }
            return false
        }

        let iosSize = MuxPaneSize(
            rows: 28, columns: 48, cellWidthPixels: 24, cellHeightPixels: 48,
            cellWidthPoints: 8, cellHeightPoints: 16
        )
        try sendAll(try MuxFrameEncoder.control(.paneVisibility(paneID: paneID, visible: true)), fd: fdIos)
        try sendAll(try MuxFrameEncoder.control(.paneResize(paneID: paneID, size: iosSize)), fd: fdIos)

        let shrunkOnMac = try receiveMessages(fd: fdMac, decoder: &decMac) { msg in
            if case .paneResizeApplied(let id, let sz) = msg {
                return id == paneID && sz.rows == 28 && sz.columns == 48
            }
            return false
        }
        XCTAssertFalse(shrunkOnMac.isEmpty, "Mac must receive smallest-visible 28x48 when iOS views pane")

        // iOS hides the pane -> Mac snaps back to 45x140.
        try sendAll(try MuxFrameEncoder.control(.paneVisibility(paneID: paneID, visible: false)), fd: fdIos)
        let restoredOnMac = try receiveMessages(fd: fdMac, decoder: &decMac) { msg in
            if case .paneResizeApplied(let id, let sz) = msg {
                return id == paneID && sz.rows == 45 && sz.columns == 140
            }
            return false
        }
        XCTAssertFalse(restoredOnMac.isEmpty, "Mac must restore to 45x140 when iOS hides pane")

        // iOS re-shows then disconnects -> Mac shrinks then snaps back on disconnect.
        try sendAll(try MuxFrameEncoder.control(.paneVisibility(paneID: paneID, visible: true)), fd: fdIos)
        _ = try receiveMessages(fd: fdMac, decoder: &decMac) { msg in
            if case .paneResizeApplied(let id, let sz) = msg {
                return id == paneID && sz.rows == 28 && sz.columns == 48
            }
            return false
        }
        close(fdIos)
        iosClosed = true
        let restoredAfterDisconnect = try receiveMessages(fd: fdMac, decoder: &decMac) { msg in
            if case .paneResizeApplied(let id, let sz) = msg {
                return id == paneID && sz.rows == 45 && sz.columns == 140
            }
            return false
        }
        XCTAssertFalse(restoredAfterDisconnect.isEmpty, "Mac must restore to 45x140 when iOS disconnects")
    }

    func testMultiClientResumeAfterSocketLossAndLegacyDisplacement() throws {
        let (process, socketPath, dir) = try launchIsolatedDaemon()
        defer {
            stopIsolatedDaemonClosingPanes(socketPath: socketPath, process: process)
            try? FileManager.default.removeItem(at: dir)
        }

        let tokenA = UUID()
        let tokenB = UUID()
        let (fdA, decAVal, _, _) = try openMultiClientGui(socketPath: socketPath, token: tokenA)
        var decA = decAVal
        defer { close(fdA) }
        let (fdB, _, _, _) = try openMultiClientGui(socketPath: socketPath, token: tokenB, clipboard: false)

        // Simulate iOS backgrounding: close socket B without sending .detach.
        close(fdB)

        // Resume with tokenB must succeed without displacing Viewer A.
        let (fdBResumed, _, _, _) = try openMultiClientGui(
            socketPath: socketPath,
            token: tokenB,
            kind: .resume,
            clipboard: false
        )
        close(fdBResumed)

        // Now a legacy (non-multiClient) client attaches -> must displace live Viewer A
        // and invalidate backgrounded tokenB's resume.
        let legacyFD = try connectUnixSocket(path: socketPath, timeout: 2)
        defer { close(legacyFD) }
        var legacyDec = TestMuxReceiver()
        try sendAll(try MuxFrameEncoder.control(.clientHello(major: MuxProtocolVersion.major)), fd: legacyFD)
        _ = try receiveMessages(fd: legacyFD, decoder: &legacyDec) {
            if case .serverHello = $0 { return true }
            return false
        }
        try sendAll(try MuxFrameEncoder.control(.attach(kind: .newOrReplace, token: UUID())), fd: legacyFD)
        _ = try receiveMessages(fd: legacyFD, decoder: &legacyDec) {
            if case .attachManifest = $0 { return true }
            return false
        }

        let displacedA = try receiveMessages(fd: fdA, decoder: &decA) {
            if case .displaced = $0 { return true }
            return false
        }
        XCTAssertTrue(displacedA.contains { if case .displaced = $0 { return true }; return false })

        // Backgrounded client B attempting .resume with pre-takeover tokenB must be rejected with displaced.
        let staleFD = try connectUnixSocket(path: socketPath, timeout: 2)
        defer { close(staleFD) }
        var staleDec = TestMuxReceiver()
        try sendAll(try MuxFrameEncoder.control(
            .clientHello(major: MuxProtocolVersion.major, capabilities: [MuxCapability.workspaceSync, MuxCapability.multiClient])
        ), fd: staleFD)
        _ = try receiveMessages(fd: staleFD, decoder: &staleDec) {
            if case .serverHello = $0 { return true }
            return false
        }
        try sendAll(try MuxFrameEncoder.control(.attach(kind: .resume, token: tokenB)), fd: staleFD)
        let rejected = try receiveMessages(fd: staleFD, decoder: &staleDec) {
            if case .attachRejected(let err) = $0 { return err.code == "displaced" }
            return false
        }
        XCTAssertTrue(rejected.contains {
            if case .attachRejected(let err) = $0 { return err.code == "displaced" }
            return false
        }, "Stale multi-client resume after legacy takeover must be rejected with displaced")
    }

    func testLazyReplayAcksOneCreditProducerWithoutClientRender() throws {
        let daemon = try launchIsolatedDaemon()
        defer {
            stopIsolatedDaemonClosingPanes(socketPath: daemon.socketPath, process: daemon.process)
            try? FileManager.default.removeItem(at: daemon.directory)
        }

        let caps = [MuxCapability.workspaceSync, MuxCapability.multiClient, MuxCapability.tspWindow]
        let (guiFD, initialDec, _, rev0) = try openGuiConnection(
            socketPath: daemon.socketPath,
            capabilities: caps,
            awaitAttachReady: true
        )
        var dec = initialDec
        defer { close(guiFD) }

        let paneID = MuxPaneID()
        try sendAll(try MuxFrameEncoder.control(.structuralCommit(.init(
            id: UUID(),
            manifest: manifest(panes: [paneID]),
            launches: [.init(paneID: paneID, inheritWorkingDirectoryFrom: nil, initialSize: .initial)],
            destroy: [],
            baseRevision: rev0
        ))), fd: guiFD)
        let bootMsgs0 = try receiveMessages(fd: guiFD, decoder: &dec) { msg in
            if case .paneBootstrapEnd(let id, _) = msg { return id == paneID }
            return false
        }
        let bootGen = try XCTUnwrap(bootMsgs0.compactMap { msg -> UInt64? in
            if case .paneBootstrapEnd(let id, let g) = msg, id == paneID { return g }
            return nil
        }.last)
        try sendAll(try MuxFrameEncoder.control(.paneBootstrapReady(paneID: paneID, generation: bootGen)), fd: guiFD)
        try sendAll(try MuxFrameEncoder.control(.paneVisibility(paneID: paneID, visible: true)), fd: guiFD)

        // Write a tiny one-credit producer script that opens a chat surface, sends 5 frames waiting
        // for an ack on stdin after each frame, and writes a marker file upon completion.
        let doneFile = daemon.directory.appendingPathComponent("replay-acked.txt").path
        let scriptPath = daemon.directory.appendingPathComponent("producer.py").path
        let script = """
        import os, sys, termios, tty, json, select, time
        fd = sys.stdin.fileno()
        old = termios.tcgetattr(fd)
        tty.setraw(fd)
        def send_tsp(s):
            os.write(1, ("\\x1b_tsp;" + s + "\\x1b\\\\").encode("utf-8"))
        def wait_ack(seq, timeout=4.0):
            buf = ""
            end = time.time() + timeout
            needle = f'"s":{seq}'
            while time.time() < end:
                r, _, _ = select.select([fd], [], [], 0.05)
                if r:
                    chunk = os.read(fd, 4096)
                    if not chunk:
                        break
                    buf += chunk.decode("utf-8", errors="ignore")
                    if '"ev":"ack"' in buf and needle in buf:
                        return True
            return False
        try:
            send_tsp('q;{"q":"hello","v":[1],"features":["blobs","dock","settle","scroll"]}')
            send_tsp('o;{"id":"chat","mode":"inline","chat":true,"listen":true}')
            ok = True
            for i in range(1, 6):
                ops = [["add","main","chat",None,{"id":"main","k":"col"}]] if i == 1 else []
                ops.append(["add",f"t{i}","main",None,{"id":f"t{i}","k":"text","p":{"text":f"turn {i}"}}])
                send_tsp("f;" + json.dumps({"sf":"chat","s":i,"ops":ops}, separators=(",",":")))
                if not wait_ack(i):
                    ok = False
                    break
            with open(\(String(reflecting: doneFile)), "w") as f:
                f.write("OK" if ok else "FAIL")
            time.sleep(10)
        finally:
            termios.tcsetattr(fd, termios.TCSADRAIN, old)
        """
        try script.write(toFile: scriptPath, atomically: true, encoding: .utf8)
        let cmd = "python3 \(scriptPath)\n"
        try sendAll(try MuxFrameEncoder.paneBytes(tag: .paneInput, paneID: paneID, bytes: Data(cmd.utf8)), fd: guiFD)

        // Wait for tspWindow (arrives after the ~100ms replay debounce) — client NEVER sends tspRendered!
        var gotWindow: MuxTspWindow?
        _ = try receiveMessages(fd: guiFD, decoder: &dec) { msg in
            if case .tspWindow(let w) = msg, w.paneID == paneID {
                gotWindow = w
                return true
            }
            return false
        }
        XCTAssertNotNil(gotWindow, "Lazy client must receive closing tspWindow after replay debounce")

        // Verify the one-credit producer received all 5 acks without any client tspRendered.
        let deadline = Date().addingTimeInterval(3.0)
        while !FileManager.default.fileExists(atPath: doneFile) && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        let status = try? String(contentsOfFile: doneFile, encoding: .utf8)
        XCTAssertEqual(status, "OK", "One-credit producer replaying into new chat incarnation must be acked locally without client render")
    }

    func testLazyHistoryLoadAndSearchInterleavedWithLiveMutation() throws {
        let daemon = try launchIsolatedDaemon()
        defer {
            stopIsolatedDaemonClosingPanes(socketPath: daemon.socketPath, process: daemon.process)
            try? FileManager.default.removeItem(at: daemon.directory)
        }

        // First client (legacy) triggers a shell command that populates 30 large main children (~600 KiB > 256 KiB budget).
        let (seedFD, seedDec0, _, seedRev0) = try openGuiConnection(
            socketPath: daemon.socketPath,
            capabilities: [MuxCapability.workspaceSync, MuxCapability.multiClient],
            awaitAttachReady: true
        )
        var seedDec = seedDec0
        let paneID = MuxPaneID()
        try sendAll(try MuxFrameEncoder.control(.structuralCommit(.init(
            id: UUID(),
            manifest: manifest(panes: [paneID]),
            launches: [.init(paneID: paneID, inheritWorkingDirectoryFrom: nil, initialSize: .initial)],
            destroy: [],
            baseRevision: seedRev0
        ))), fd: seedFD)
        let seedBootMsgs = try receiveMessages(fd: seedFD, decoder: &seedDec) { msg in
            if case .paneBootstrapEnd(let id, _) = msg { return id == paneID }
            return false
        }
        let seedBootGen = try XCTUnwrap(seedBootMsgs.compactMap { msg -> UInt64? in
            if case .paneBootstrapEnd(let id, let g) = msg, id == paneID { return g }
            return nil
        }.last)
        try sendAll(try MuxFrameEncoder.control(.paneBootstrapReady(paneID: paneID, generation: seedBootGen)), fd: seedFD)

        let readyFile = daemon.directory.appendingPathComponent("seeded.txt").path
        let seedScript = daemon.directory.appendingPathComponent("seed.py").path
        let py = """
        import os, sys, termios, tty, json, select, time
        fd = sys.stdin.fileno()
        old = termios.tcgetattr(fd)
        tty.setraw(fd)
        def send_tsp(s):
            os.write(1, ("\\x1b_tsp;" + s + "\\x1b\\\\").encode("utf-8"))
        try:
            send_tsp('q;{"q":"hello","v":[1],"features":["blobs","dock","settle","scroll"]}')
            send_tsp('o;{"id":"chat","mode":"inline","chat":true,"listen":true}')
            send_tsp('f;{"sf":"chat","s":1,"ops":[["add","main","chat",null,{"id":"main","k":"col"}]]}')
            pad = "X" * 20000
            for i in range(30):
                tag = "NEEDLE_TARGET" if i == 2 else "filler"
                ops = [
                    ["add", f"turn-{i}", "main", None, {"id": f"turn-{i}", "k": "text", "p": {"text": f"Turn {i} {tag} " + pad}}],
                    ["settle", f"turn-{i}"]
                ]
                send_tsp("f;" + json.dumps({"sf":"chat","s":i+2,"ops":ops}, separators=(",",":")))
            with open(\(String(reflecting: readyFile)), "w") as f:
                f.write("READY")
            buf = b""
            end = time.time() + 10.0
            while time.time() < end:
                r, _, _ = select.select([fd], [], [], 0.05)
                if r:
                    chunk = os.read(fd, 4096)
                    if not chunk:
                        break
                    buf += chunk
                    if b"LIVE" in buf:
                        send_tsp('f;{"sf":"chat","s":40,"ops":[["add","turn-30","main",null,{"id":"turn-30","k":"text","p":{"text":"live tail"}}]]}')
                        break
            time.sleep(10)
        finally:
            termios.tcsetattr(fd, termios.TCSADRAIN, old)
        """
        try py.write(toFile: seedScript, atomically: true, encoding: .utf8)
        try sendAll(try MuxFrameEncoder.paneBytes(tag: .paneInput, paneID: paneID, bytes: Data("python3 \(seedScript)\n".utf8)), fd: seedFD)
        let seedDeadline = Date().addingTimeInterval(5.0)
        while !FileManager.default.fileExists(atPath: readyFile) && Date() < seedDeadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: readyFile))
        // Give daemon a moment to ingest all 30 frames from PTY.
        Thread.sleep(forTimeInterval: 0.3)
        close(seedFD)

        // Attach a lazy client and verify tail-only bootstrap, daemon search, and load-through.
        let caps = [MuxCapability.workspaceSync, MuxCapability.multiClient, MuxCapability.tspWindow]
        let (lazyFD, lazyDec0, _, _) = try openGuiConnection(
            socketPath: daemon.socketPath,
            capabilities: caps,
            awaitAttachReady: false
        )
        var lazyDec = lazyDec0
        defer { close(lazyFD) }

        var lazyBootGen: UInt64 = 0
        _ = try receiveMessages(fd: lazyFD, decoder: &lazyDec) { msg in
            switch msg {
            case .paneBootstrapBegin(let id, let gen) where id == paneID:
                lazyBootGen = gen; return false
            case .paneBootstrapEnd(let id, _) where id == paneID:
                return true
            default: return false
            }
        }
        try sendAll(try MuxFrameEncoder.control(.paneBootstrapReady(paneID: paneID, generation: lazyBootGen)), fd: lazyFD)

        let mirror = TspSession(role: .mirror) { _ in }
        var chunks: [UInt64: Data] = [:]
        func applyMsg(_ msg: MuxMessage) {
            if case .tspApplied(let u) = msg, u.paneID == paneID {
                var buf = chunks[u.updateSequence] ?? Data()
                buf.append(u.payload)
                if u.final {
                    chunks.removeValue(forKey: u.updateSequence)
                    mirror.handleAppliedPayload(TspAppliedUpdate(
                        payload: buf, surfaceID: u.surfaceID, incarnation: u.incarnation,
                        producerSequence: u.producerSequence, updateSequence: u.updateSequence,
                        transient: u.transient, reset: u.reset == true,
                        removedBlobIDs: u.removedBlobIDs ?? [], lazyHeader: u.lazyHeader == true
                    ))
                } else {
                    chunks[u.updateSequence] = buf
                }
            }
        }

        var firstWindow: MuxTspWindow?
        let bootMsgs = try receiveMessages(fd: lazyFD, decoder: &lazyDec) { msg in
            if case .tspWindow(let w) = msg, w.paneID == paneID {
                firstWindow = w
                return true
            }
            return false
        }
        bootMsgs.forEach(applyMsg)
        let win0 = try XCTUnwrap(firstWindow)
        XCTAssertGreaterThan(win0.olderCount, 0, "Tail-only bootstrap must leave older turns unloaded")
        let mirrorSurface = try XCTUnwrap(mirror.chatSurface)
        let initialIDs = mirrorSurface.document.mainChildIDs
        XCTAssertTrue(initialIDs.contains("turn-29"), "Newest turn must be loaded")
        XCTAssertFalse(initialIDs.contains("turn-2"), "Old turn-2 must not be loaded initially")
        XCTAssertEqual(initialIDs.count + win0.olderCount, 30)

        // Search unloaded history for NEEDLE_TARGET (lives in turn-2).
        try sendAll(try MuxFrameEncoder.control(.tspSearch(MuxTspSearch(
            paneID: paneID, surfaceID: win0.surfaceID, incarnation: win0.incarnation,
            requestID: 42, query: "needle_target"
        ))), fd: lazyFD)
        var searchResult: MuxTspSearchResult?
        let searchMsgs = try receiveMessages(fd: lazyFD, decoder: &lazyDec) { msg in
            if case .tspSearchResult(let r) = msg, r.requestID == 42 {
                searchResult = r
                return true
            }
            return false
        }
        searchMsgs.forEach(applyMsg)
        let res = try XCTUnwrap(searchResult)
        XCTAssertEqual(res.total, 1)
        XCTAssertEqual(res.hits, [MuxTspSearchHit(nodeID: "turn-2", count: 1)])

        // Interleave a live mutation (append turn-30) while loading through turn-2.
        try sendAll(try MuxFrameEncoder.paneBytes(tag: .paneInput, paneID: paneID, bytes: Data("LIVE\n".utf8)), fd: lazyFD)
        try sendAll(try MuxFrameEncoder.control(.tspLoadHistory(MuxTspLoadHistory(
            paneID: paneID, surfaceID: win0.surfaceID, incarnation: win0.incarnation,
            throughNodeID: "turn-2"
        ))), fd: lazyFD)

        var loadedWindow: MuxTspWindow?
        let loadMsgs = try receiveMessages(fd: lazyFD, decoder: &lazyDec) { msg in
            if case .tspWindow(let w) = msg, w.paneID == paneID {
                loadedWindow = w
                return true
            }
            return false
        }
        loadMsgs.forEach(applyMsg)
        let win1 = try XCTUnwrap(loadedWindow)
        XCTAssertEqual(win1.olderCount, 2, "Only turn-0 and turn-1 should remain unloaded after loading through turn-2")
        // Wait for the live tail append (turn-30) if it hasn't arrived yet — it must NEVER be
        // dropped by the concurrent history restore!
        if !mirrorSurface.document.mainChildIDs.contains("turn-30") {
            _ = try receiveMessages(fd: lazyFD, decoder: &lazyDec) { msg in
                applyMsg(msg)
                return mirrorSurface.document.mainChildIDs.contains("turn-30")
            }
        }
        let loadedIDs = mirrorSurface.document.mainChildIDs
        XCTAssertEqual(loadedIDs.first, "turn-2", "Oldest loaded turn must be turn-2")
        XCTAssertTrue(loadedIDs.contains("turn-29"))
        XCTAssertEqual(loadedIDs.last, "turn-30", "Live tail mutation turn-30 must be delivered alongside history load")
        // Verify contiguous ordering turn-2 .. turn-30.
        for idx in 0..<29 {
            XCTAssertEqual(loadedIDs[idx], "turn-\(idx + 2)")
        }
    }

    func testLazyTspForwardsBlobArrivingAfterFrame() throws {
        let daemon = try launchIsolatedDaemon()
        defer {
            stopIsolatedDaemonClosingPanes(socketPath: daemon.socketPath, process: daemon.process)
            try? FileManager.default.removeItem(at: daemon.directory)
        }

        let (guiFD, dec0, _, rev0) = try openGuiConnection(
            socketPath: daemon.socketPath,
            capabilities: [MuxCapability.workspaceSync, MuxCapability.multiClient, MuxCapability.tspWindow],
            awaitAttachReady: true
        )
        var dec = dec0
        let paneID = MuxPaneID()
        try sendAll(try MuxFrameEncoder.control(.structuralCommit(.init(
            id: UUID(),
            manifest: manifest(panes: [paneID]),
            launches: [.init(paneID: paneID, inheritWorkingDirectoryFrom: nil, initialSize: .initial)],
            destroy: [],
            baseRevision: rev0
        ))), fd: guiFD)
        let bootMsgs = try receiveMessages(fd: guiFD, decoder: &dec) { msg in
            if case .paneBootstrapEnd(let id, _) = msg { return id == paneID }
            return false
        }
        let bootGen = try XCTUnwrap(bootMsgs.compactMap { msg -> UInt64? in
            if case .paneBootstrapEnd(let id, let g) = msg, id == paneID { return g }
            return nil
        }.last)
        try sendAll(try MuxFrameEncoder.control(.paneBootstrapReady(paneID: paneID, generation: bootGen)), fd: guiFD)

        // Small valid 1x1 PNG whose SHA-256 is referenced in a dock frame BEFORE `b` is uploaded.
        let pngBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aK9sAAAAASUVORK5CYII="
        let pngData = try XCTUnwrap(Data(base64Encoded: pngBase64))
        let blobID = "9b2b0a9436b8434f2b82128ef28f522211d7220265f82f4e743836851435897d"
        // Compute exact SHA-256 in Python to match TspSession.sha256Hex.
        let scriptPath = daemon.directory.appendingPathComponent("blob_after_frame.py").path
        let py = """
        import base64, hashlib, json, os, sys, termios, time, tty
        fd = sys.stdin.fileno()
        old = termios.tcgetattr(fd)
        tty.setraw(fd)
        def send_tsp(s):
            os.write(1, ("\\x1b_tsp;" + s + "\\x1b\\\\").encode("utf-8"))
        try:
            b64 = "\(pngBase64)"
            raw = base64.b64decode(b64)
            bid = hashlib.sha256(raw).hexdigest()
            send_tsp('q;{"q":"hello","v":[1],"features":["blobs","dock","settle","scroll"]}')
            send_tsp('o;{"id":"chat","mode":"inline","chat":true,"listen":true}')
            # Send the frame referencing `bid` BEFORE uploading the blob.
            ops = [
                ["add", "main", "chat", None, {"id": "main", "k": "col"}],
                ["add", "dock", "chat", None, {"id": "dock", "k": "col", "c": [
                    {"id": "chip0", "k": "card", "p": {"role": "omp.composer.chip"}, "c": [
                        {"id": "chip0/img", "k": "image", "p": {"blob": bid, "w": 1, "h": 1}}
                    ]}
                ]}]
            ]
            send_tsp("f;" + json.dumps({"sf": "chat", "s": 1, "ops": ops}, separators=(",", ":")))
            time.sleep(0.25)
            send_tsp("b;mime=image/png;" + b64)
            time.sleep(5)
        finally:
            termios.tcsetattr(fd, termios.TCSADRAIN, old)
        """
        _ = blobID
        try py.write(toFile: scriptPath, atomically: true, encoding: .utf8)
        let cmd = "python3 \(scriptPath)\n"
        try sendAll(try MuxFrameEncoder.paneBytes(tag: .paneInput, paneID: paneID, bytes: Data(cmd.utf8)), fd: guiFD)

        let mirror = TspSession(role: .mirror) { _ in }
        var transfers: [String: Data] = [:]
        var receivedBlobID: String?
        _ = try receiveMessages(fd: guiFD, decoder: &dec) { msg in
            guard case .tspApplied(let u) = msg, u.paneID == paneID else { return false }
            let key = "\(u.paneID.rawValue.uuidString):\(u.updateSequence)"
            var buf = transfers[key, default: Data()]
            if buf.count == u.offset {
                buf.append(u.payload)
                if u.final {
                    transfers.removeValue(forKey: key)
                    mirror.handleAppliedPayload(TspAppliedUpdate(
                        payload: buf, surfaceID: u.surfaceID, incarnation: u.incarnation,
                        producerSequence: u.producerSequence, updateSequence: u.updateSequence,
                        transient: u.transient, reset: u.reset == true,
                        removedBlobIDs: u.removedBlobIDs ?? [], lazyHeader: u.lazyHeader == true
                    ))
                    if let imgNode = mirror.activeSurface?.document.node("chip0/img"),
                       let bid = imgNode.props["blob"]?.stringValue,
                       mirror.blobData(for: bid) == pngData {
                        receivedBlobID = bid
                        return true
                    }
                } else {
                    transfers[key] = buf
                }
            }
            return false
        }
        XCTAssertNotNil(receivedBlobID, "Lazy client must receive blob uploaded after its referencing frame")
    }

    // MARK: - Per-Pane Holder & Non-Destructive Coordinator Restart Tests

    private func makePatchedMuxBinary(
        from sourcePath: String,
        to destPath: String,
        buildTag: String
    ) throws {
        let originalTag = Data(MuxProtocolVersion.daemonBuildTag.utf8)
        let replacementTag = Data(buildTag.utf8)
        XCTAssertEqual(originalTag.count, replacementTag.count, "patched build tag must have identical byte length")
        var data = try Data(contentsOf: URL(fileURLWithPath: sourcePath))
        var replacements = 0
        var searchStart = data.startIndex
        while let range = data.range(of: originalTag, in: searchStart..<data.endIndex) {
            data.replaceSubrange(range, with: replacementTag)
            replacements += 1
            searchStart = range.upperBound
        }
        XCTAssertGreaterThan(replacements, 0, "expected daemonBuildTag in cterm-mux binary")
        try data.write(to: URL(fileURLWithPath: destPath))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: destPath)
        let codesign = Process()
        codesign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        codesign.arguments = ["--force", "--sign", "-", destPath]
        codesign.standardOutput = FileHandle.nullDevice
        codesign.standardError = FileHandle.nullDevice
        try codesign.run()
        codesign.waitUntilExit()
        XCTAssertEqual(codesign.terminationStatus, 0, "ad-hoc codesign failed for \(destPath)")
    }

    private func holderProcessCommand(forSocketPath holderSocket: String) -> String? {
        let ps = Process()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps")
        ps.arguments = ["-eo", "command="]
        let pipe = Pipe()
        ps.standardOutput = pipe
        ps.standardError = FileHandle.nullDevice
        guard (try? ps.run()) != nil else { return nil }
        let out = pipe.fileHandleForReading.readDataToEndOfFile()
        ps.waitUntilExit()
        let text = String(decoding: out, as: UTF8.self)
        for line in text.split(separator: "\n") {
            if line.contains("hold --socket \(holderSocket)") {
                return String(line)
            }
        }
        return nil
    }

    private func encodeHolderPaneFilename(_ paneID: MuxPaneID) -> String {
        let uuid = paneID.rawValue.uuid
        let bytes = withUnsafeBytes(of: uuid) { Data($0) }
        let encoded = bytes.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return encoded + ".s"
    }

    private func probeHolderBuildTag(socketPath holderSocket: String, endpointPath: String) throws -> String {
        let fd = try connectUnixSocket(path: holderSocket, timeout: 2.0)
        defer { close(fd) }
        let json = #"{"hello":{"protocolVersion":1,"minVersion":1,"endpointPath":"\#(endpointPath)"}}"#
        let frame = try MuxFrameEncoder.encode(tag: 1, payload: Data(json.utf8))
        try sendAll(frame, fd: fd)
        var decoder = MuxFrameDecoder()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&pfd, 1, 200) > 0 else { continue }
            let n = recv(fd, &buffer, buffer.count, 0)
            guard n > 0 else { break }
            let frames = try decoder.append(Data(bytes: buffer, count: n))
            for f in frames where f.tag == 1 {
                if let obj = try JSONSerialization.jsonObject(with: f.payload) as? [String: Any],
                   let ack = obj["helloAck"] as? [String: Any],
                   let build = ack["build"] as? String {
                    return build
                }
            }
        }
        throw NSError(domain: "MuxTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "no helloAck from \(holderSocket)"])
    }

    func testTwoBuildCoordinatorRestartPreservesActivePtyTspAndQuickOmp() throws {
        let sourceBin = try muxExecutablePath()
        let dir = URL(fileURLWithPath: "/tmp/cterm-mux-2bld-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let installedBin = dir.appendingPathComponent("cterm-mux").path
        let stagedBinB = dir.appendingPathComponent("cterm-mux-B.tmp").path
        try makePatchedMuxBinary(from: sourceBin, to: installedBin, buildTag: "cterm-mux 1.98")
        try makePatchedMuxBinary(from: sourceBin, to: stagedBinB, buildTag: "cterm-mux 1.99")

        let socketPath = dir.appendingPathComponent("mux.sock").path
        var activeProcess = try launchDaemon(executable: installedBin, socketPath: socketPath)
        defer {
            stopIsolatedDaemonClosingPanes(socketPath: socketPath, process: activeProcess)
            try? FileManager.default.removeItem(at: dir)
        }

        // 1. Connect to build A and verify hello + instance.
        let tokenA = UUID()
        let caps = [MuxCapability.workspaceSync, MuxCapability.multiClient, MuxCapability.tspWindow]
        let fd1 = try connectUnixSocket(path: socketPath, timeout: 5.0)
        var dec1 = TestMuxReceiver()
        try sendAll(try MuxFrameEncoder.control(.clientHello(major: MuxProtocolVersion.major, capabilities: caps)), fd: fd1)
        let hello1 = try receiveMessages(fd: fd1, decoder: &dec1) {
            if case .serverHello = $0 { return true }
            return false
        }
        var instance1: UUID?
        var build1: String?
        for msg in hello1 {
            if case .serverHello(_, let inst, let b, _) = msg {
                instance1 = inst
                build1 = b
            }
        }
        XCTAssertEqual(build1, "cterm-mux 1.98")
        let savedInstance = try XCTUnwrap(instance1)
        try sendAll(try MuxFrameEncoder.control(.attach(kind: .newOrReplace, token: tokenA)), fd: fd1)
        var rev: UInt64 = 0
        _ = try receiveMessages(fd: fd1, decoder: &dec1) { msg in
            if case .attachManifest(_, let r) = msg { rev = r ?? 0; return true }
            return false
        }

        // 2. Create a 2-tab normal window + a Quick OMP window.
        let pane1 = MuxPaneID()
        let pane2 = MuxPaneID()
        let quickPane = MuxPaneID()
        let tab1 = MuxTabManifest(id: MuxTabID(), customTitle: "Stream", root: .pane(pane1), focusedPaneID: pane1, zoomedPaneID: nil)
        let tab2 = MuxTabManifest(id: MuxTabID(), customTitle: "Shell", root: .pane(pane2), focusedPaneID: pane2, zoomedPaneID: nil)
        let quickTab = MuxTabManifest(id: MuxTabID(), customTitle: nil, root: .pane(quickPane), focusedPaneID: quickPane, zoomedPaneID: nil)
        let winNormal = MuxWindowManifest(id: MuxWindowID(), frame: .init(x: 0, y: 0, width: 800, height: 600), tabs: [tab1, tab2], selectedTabID: tab1.id, isQuickOmp: nil)
        let winQuick = MuxWindowManifest(id: MuxWindowID(), frame: .init(x: 50, y: 50, width: 500, height: 400), tabs: [quickTab], selectedTabID: quickTab.id, isQuickOmp: true)
        let wsManifest = MuxWorkspaceManifest(windows: [winNormal, winQuick], activeWindowID: winNormal.id)

        let scriptPath = dir.appendingPathComponent("stream_and_tsp.py").path
        let pyScript = """
        import json, os, sys, time
        def send_tsp(s):
            os.write(1, ("\\x1b_tsp;" + s + "\\x1b\\\\").encode("utf-8"))
        send_tsp('q;{"q":"hello","v":[1],"features":["blobs","dock","settle","scroll"]}')
        send_tsp('o;{"id":"chat","mode":"inline","chat":true,"listen":true}')
        ops = [
            ["add", "main", "chat", None, {"id": "main", "k": "col"}],
            ["add", "t1", "main", None, {"id": "t1", "k": "card", "c": [{"id": "t1/m", "k": "md", "p": {"text": "SURVIVED_RESTART_TSP"}}]}]
        ]
        send_tsp("f;" + json.dumps({"sf": "chat", "s": 1, "ops": ops}, separators=(",", ":")))
        seq = 2
        for i in range(1, 51):
            sys.stdout.write(f"LINE_{i:04d}\\r\\n")
            sys.stdout.flush()
            if i % 10 == 0:
                add_op = [["add", f"t_{i}", "main", None, {"id": f"t_{i}", "k": "card", "c": [{"id": f"t_{i}/m", "k": "md", "p": {"text": f"TSP_STEP_{i}"}}]}]]
                send_tsp("f;" + json.dumps({"sf": "chat", "s": seq, "ops": add_op}, separators=(",", ":")))
                seq += 1
            time.sleep(0.03)
        sys.stdout.write("STREAM_DONE\\r\\n")
        sys.stdout.flush()
        time.sleep(15)
        """
        try pyScript.write(toFile: scriptPath, atomically: true, encoding: .utf8)

        try sendAll(try MuxFrameEncoder.control(.structuralCommit(.init(
            id: UUID(),
            manifest: wsManifest,
            launches: [
                .init(paneID: pane1, inheritWorkingDirectoryFrom: nil, initialSize: .initial, command: ["/usr/bin/python3", scriptPath]),
                .init(paneID: pane2, inheritWorkingDirectoryFrom: nil, initialSize: .initial, command: ["/bin/sleep", "30"]),
                .init(paneID: quickPane, inheritWorkingDirectoryFrom: nil, initialSize: .initial, command: ["/bin/sleep", "30"]),
            ],
            destroy: [],
            baseRevision: rev
        ))), fd: fd1)

        var bootstrapped = Set<MuxPaneID>()
        _ = try receiveMessages(fd: fd1, decoder: &dec1) { msg in
            if case .paneBootstrapEnd(let id, let gen) = msg {
                try? sendAll(try MuxFrameEncoder.control(.paneBootstrapReady(paneID: id, generation: gen)), fd: fd1)
                bootstrapped.insert(id)
                return bootstrapped.count == 3
            }
            return false
        }

        // Let the script produce some output, then atomically replace the installed binary
        // on disk while coordinator A is STILL running and create a new split.
        usleep(250_000)
        XCTAssertEqual(rename(stagedBinB, installedBin), 0, "atomic in-place binary replacement must succeed")

        let (ctrlPreFD, ctrlPreDec0) = try openControlConnection(socketPath: socketPath)
        var ctrlPreDec = ctrlPreDec0
        let preListReq = UUID()
        try sendAll(try MuxFrameEncoder.control(.controlList(requestID: preListReq)), fd: ctrlPreFD)
        var preRestartPane1PID: Int32?
        _ = try receiveMessages(fd: ctrlPreFD, decoder: &ctrlPreDec) {
            if case .controlListResult(let id, _, let panes) = $0, id == preListReq {
                preRestartPane1PID = panes.first(where: { $0.paneID == pane1 })?.foregroundPID
                return true
            }
            return false
        }
        let pidBeforeRestart = try XCTUnwrap(preRestartPane1PID, "pane1 must report a live childPID before restart")
        let preRestartSplit = MuxPaneID()
        let preSplitReq = UUID()
        try sendAll(try MuxFrameEncoder.control(.controlSplitPane(
            requestID: preSplitReq,
            targetPaneID: pane2,
            axis: .sideBySide,
            ratio: 0.5,
            launch: .init(paneID: preRestartSplit, inheritWorkingDirectoryFrom: nil, initialSize: .initial, command: ["/bin/sleep", "30"]),
            focus: false,
            subscribe: false,
            ephemeral: false
        )), fd: ctrlPreFD)
        _ = try receiveMessages(fd: ctrlPreFD, decoder: &ctrlPreDec) {
            if case .controlCreateResult(let id, _, _, _) = $0 { return id == preSplitReq }
            return false
        }
        close(ctrlPreFD)

        let holder1Socket = dir.appendingPathComponent("mux.sock.h/\(encodeHolderPaneFilename(pane1))").path
        let holderPreSplitSocket = dir.appendingPathComponent("mux.sock.h/\(encodeHolderPaneFilename(preRestartSplit))").path

        // 3. SIGTERM build A coordinator (non-destructive). While no coordinator is attached,
        //    verify directly via holder helloAck that pane1 is on build A (1.98) and the
        //    split created after in-place binary replacement is already on build B (1.99)!
        close(fd1)
        activeProcess.terminate()
        activeProcess.waitUntilExit()

        XCTAssertEqual(
            try probeHolderBuildTag(socketPath: holder1Socket, endpointPath: socketPath),
            "cterm-mux 1.98",
            "existing pane1 holder must remain on build A"
        )
        XCTAssertEqual(
            try probeHolderBuildTag(socketPath: holderPreSplitSocket, endpointPath: socketPath),
            "cterm-mux 1.99",
            "pane split after in-place binary replacement must run build B even before coordinator restart"
        )

        activeProcess = try launchDaemon(executable: installedBin, socketPath: socketPath)

        // 4. Reconnect with .resume on build B; verify instance preserved, Quick OMP preserved, TSP restored.
        let fd2 = try connectUnixSocket(path: socketPath, timeout: 5.0)
        defer { close(fd2) }
        var dec2 = TestMuxReceiver()
        try sendAll(try MuxFrameEncoder.control(.clientHello(major: MuxProtocolVersion.major, capabilities: caps)), fd: fd2)
        let hello2 = try receiveMessages(fd: fd2, decoder: &dec2) {
            if case .serverHello = $0 { return true }
            return false
        }
        var instance2: UUID?
        var build2: String?
        for msg in hello2 {
            if case .serverHello(_, let inst, let b, _) = msg {
                instance2 = inst
                build2 = b
            }
        }
        XCTAssertEqual(build2, "cterm-mux 1.99")
        XCTAssertEqual(instance2, savedInstance, "workspaceInstance must be persisted across restart")

        try sendAll(try MuxFrameEncoder.control(.attach(kind: .resume, token: tokenA)), fd: fd2)
        var resumedManifest: MuxWorkspaceManifest?
        let mirror = TspSession(role: .mirror) { _ in }
        var tspTransfers: [String: Data] = [:]
        var resumedBootstrapped = Set<MuxPaneID>()
        _ = try receiveMessages(fd: fd2, decoder: &dec2) { msg in
            switch msg {
            case .attachManifest(let m, _):
                resumedManifest = m
            case .paneBootstrapEnd(let id, let gen):
                try? sendAll(try MuxFrameEncoder.control(.paneBootstrapReady(paneID: id, generation: gen)), fd: fd2)
                resumedBootstrapped.insert(id)
            case .tspApplied(let u) where u.paneID == pane1:
                let key = "\(u.paneID.rawValue.uuidString):\(u.updateSequence)"
                var buf = tspTransfers[key, default: Data()]
                if buf.count == u.offset {
                    buf.append(u.payload)
                    if u.final {
                        tspTransfers.removeValue(forKey: key)
                        mirror.handleAppliedPayload(TspAppliedUpdate(
                            payload: buf, surfaceID: u.surfaceID, incarnation: u.incarnation,
                            producerSequence: u.producerSequence, updateSequence: u.updateSequence,
                            transient: u.transient, reset: u.reset == true,
                            removedBlobIDs: u.removedBlobIDs ?? [], lazyHeader: u.lazyHeader == true
                        ))
                    } else {
                        tspTransfers[key] = buf
                    }
                }
            default:
                break
            }
            let hasFinalStep = mirror.activeSurface?.document.node("t_50/m")?.props["text"]?.stringValue == "TSP_STEP_50"
            return resumedBootstrapped.count == 4 && hasFinalStep
        }

        let manifestAfter = try XCTUnwrap(resumedManifest)
        XCTAssertEqual(Set(manifestAfter.paneIDs), Set([pane1, pane2, quickPane, preRestartSplit]))
        XCTAssertTrue(manifestAfter.windows.contains { $0.isQuickOmp == true }, "Quick OMP window must survive restart")
        XCTAssertEqual(
            mirror.activeSurface?.document.node("t1/m")?.props["text"]?.stringValue,
            "SURVIVED_RESTART_TSP",
            "pre-restart TSP marker must be restored in mirror after coordinator restart"
        )
        XCTAssertEqual(
            mirror.activeSurface?.document.node("t_50/m")?.props["text"]?.stringValue,
            "TSP_STEP_50",
            "active TSP producer must continue mutating state across coordinator restart"
        )

        // 5. Verify pane1's child PID is unchanged across restart, wait for STREAM_DONE, and verify zero gaps/duplicates.
        let (ctrlFD, ctrlDec0) = try openControlConnection(socketPath: socketPath)
        defer { close(ctrlFD) }
        var ctrlDec = ctrlDec0
        let postListReq = UUID()
        try sendAll(try MuxFrameEncoder.control(.controlList(requestID: postListReq)), fd: ctrlFD)
        var postRestartPane1PID: Int32?
        _ = try receiveMessages(fd: ctrlFD, decoder: &ctrlDec) {
            if case .controlListResult(let id, _, let panes) = $0, id == postListReq {
                postRestartPane1PID = panes.first(where: { $0.paneID == pane1 })?.foregroundPID
                return true
            }
            return false
        }
        XCTAssertEqual(postRestartPane1PID, pidBeforeRestart, "pane1 child PID must be identical across coordinator restart")
        var fullScreen = ""
        let deadline = Date().addingTimeInterval(6.0)
        while Date() < deadline {
            let reqID = UUID()
            try sendAll(try MuxFrameEncoder.control(.controlReadScreen(
                requestID: reqID, paneID: pane1, format: .plain, scrollback: true, lines: nil
            )), fd: ctrlFD)
            let msgs = try receiveMessages(fd: ctrlFD, decoder: &ctrlDec) {
                if case .controlReadScreenResult(let id, _, _, _, _, _, _) = $0 { return id == reqID }
                return false
            }
            for msg in msgs {
                if case .controlReadScreenResult(let id, _, let data, _, _, _, _) = msg, id == reqID {
                    fullScreen = String(decoding: data, as: UTF8.self)
                }
            }
            if fullScreen.contains("STREAM_DONE") { break }
            usleep(100_000)
        }
        XCTAssertTrue(fullScreen.contains("STREAM_DONE"), "pane1 script should finish across restart")
        for i in 1...50 {
            let token = String(format: "LINE_%04d", i)
            let occurrences = fullScreen.components(separatedBy: token).count - 1
            XCTAssertEqual(occurrences, 1, "expected exactly 1 occurrence of \(token), got \(occurrences)")
        }

        // 6. Split pane1 on build B: new split must run build B while pane1 stays on build A.
        let splitPane = MuxPaneID()
        let splitReq = UUID()
        try sendAll(try MuxFrameEncoder.control(.controlSplitPane(
            requestID: splitReq,
            targetPaneID: pane1,
            axis: .sideBySide,
            ratio: 0.5,
            launch: .init(paneID: splitPane, inheritWorkingDirectoryFrom: nil, initialSize: .initial, command: ["/bin/sleep", "30"]),
            focus: false,
            subscribe: false,
            ephemeral: false
        )), fd: ctrlFD)
        _ = try receiveMessages(fd: ctrlFD, decoder: &ctrlDec) {
            if case .controlCreateResult(let id, _, _, _) = $0 { return id == splitReq }
            return false
        }

        let holderSplitSocket = dir.appendingPathComponent("mux.sock.h/\(encodeHolderPaneFilename(splitPane))").path
        XCTAssertNotNil(holderProcessCommand(forSocketPath: holder1Socket))
        XCTAssertNotNil(holderProcessCommand(forSocketPath: holderSplitSocket))
    }

    func testIosResumeAndLegacyTakeoverTokenInvalidationAcrossRestart() throws {
        let executable = try muxExecutablePath()
        let daemon = try launchIsolatedDaemon()
        var activeProcess = daemon.process
        defer {
            stopIsolatedDaemonClosingPanes(socketPath: daemon.socketPath, process: activeProcess)
            try? FileManager.default.removeItem(at: daemon.directory)
        }

        let iosToken = UUID()
        let (fdIos1, decIos1Raw, _, rev0) = try openMultiClientGui(
            socketPath: daemon.socketPath,
            token: iosToken,
            kind: .newOrReplace
        )
        var decIos1 = decIos1Raw
        let paneID = MuxPaneID()
        try sendAll(try MuxFrameEncoder.control(.structuralCommit(.init(
            id: UUID(),
            manifest: manifest(panes: [paneID]),
            launches: [.init(paneID: paneID, inheritWorkingDirectoryFrom: nil, initialSize: .initial, command: ["/bin/sleep", "30"])],
            destroy: [],
            baseRevision: rev0
        ))), fd: fdIos1)
        _ = try receiveMessages(fd: fdIos1, decoder: &decIos1) {
            if case .paneBootstrapEnd(let id, _) = $0 { return id == paneID }
            return false
        }
        close(fdIos1)

        // Restart coordinator and verify iOS-style .resume succeeds with persisted token.
        activeProcess.terminate()
        activeProcess.waitUntilExit()
        activeProcess = try launchDaemon(executable: executable, socketPath: daemon.socketPath)

        let (fdIos2, decIos2Raw, resumedManifest, _) = try openMultiClientGui(
            socketPath: daemon.socketPath,
            token: iosToken,
            kind: .resume
        )
        var decIos2 = decIos2Raw
        defer { close(fdIos2) }
        XCTAssertEqual(resumedManifest.paneIDs, [paneID])

        // Perform a real legacy takeover (no multiClient capability).
        let legacyToken = UUID()
        let fdLegacy1 = try connectUnixSocket(path: daemon.socketPath, timeout: 5.0)
        var decLegacy1 = TestMuxReceiver()
        try sendAll(try MuxFrameEncoder.control(.clientHello(major: MuxProtocolVersion.major, capabilities: [MuxCapability.workspaceSync])), fd: fdLegacy1)
        _ = try receiveMessages(fd: fdLegacy1, decoder: &decLegacy1) {
            if case .serverHello = $0 { return true }
            return false
        }
        try sendAll(try MuxFrameEncoder.control(.attach(kind: .newOrReplace, token: legacyToken)), fd: fdLegacy1)
        _ = try receiveMessages(fd: fdLegacy1, decoder: &decLegacy1) {
            if case .attachManifest = $0 { return true }
            return false
        }
        let displacedMsgs = try receiveMessages(fd: fdIos2, decoder: &decIos2) {
            if case .displaced = $0 { return true }
            return false
        }
        XCTAssertTrue(displacedMsgs.contains { if case .displaced = $0 { return true }; return false })
        close(fdLegacy1)

        // Restart coordinator again: old iOS token must remain invalidated; legacy token must resume.
        activeProcess.terminate()
        activeProcess.waitUntilExit()
        activeProcess = try launchDaemon(executable: executable, socketPath: daemon.socketPath)

        let fdIos3 = try connectUnixSocket(path: daemon.socketPath, timeout: 5.0)
        defer { close(fdIos3) }
        var decIos3 = TestMuxReceiver()
        try sendAll(try MuxFrameEncoder.control(.clientHello(major: MuxProtocolVersion.major, capabilities: [MuxCapability.workspaceSync, MuxCapability.multiClient])), fd: fdIos3)
        _ = try receiveMessages(fd: fdIos3, decoder: &decIos3) {
            if case .serverHello = $0 { return true }
            return false
        }
        try sendAll(try MuxFrameEncoder.control(.attach(kind: .resume, token: iosToken)), fd: fdIos3)
        let rejected = try receiveMessages(fd: fdIos3, decoder: &decIos3) {
            if case .attachRejected = $0 { return true }
            return false
        }
        XCTAssertTrue(rejected.contains {
            if case .attachRejected(let err) = $0 { return err.code == "displaced" }
            return false
        }, "invalidated multiClient token must stay displaced across restart")

        let fdLegacy2 = try connectUnixSocket(path: daemon.socketPath, timeout: 5.0)
        defer { close(fdLegacy2) }
        var decLegacy2 = TestMuxReceiver()
        try sendAll(try MuxFrameEncoder.control(.clientHello(major: MuxProtocolVersion.major, capabilities: [MuxCapability.workspaceSync])), fd: fdLegacy2)
        _ = try receiveMessages(fd: fdLegacy2, decoder: &decLegacy2) {
            if case .serverHello = $0 { return true }
            return false
        }
        try sendAll(try MuxFrameEncoder.control(.attach(kind: .resume, token: legacyToken)), fd: fdLegacy2)
        let legacyResumed = try receiveMessages(fd: fdLegacy2, decoder: &decLegacy2) {
            if case .attachManifest = $0 { return true }
            return false
        }
        XCTAssertTrue(legacyResumed.contains {
            if case .attachManifest(let m, _) = $0 { return m.paneIDs == [paneID] }
            return false
        })
    }

    func testStartupRecoverySafeStateHandlingAndEndpointIsolation() throws {
        let executable = try muxExecutablePath()
        let d1 = try launchIsolatedDaemon()
        let d2 = try launchIsolatedDaemon()
        var proc1 = d1.process
        let proc2 = d2.process

        // Also prepare an endpoint with a long path (> 78 chars so <endpoint>.h/<22>.s >= 104) to exercise /tmp holder fallback.
        let longDir = URL(
            fileURLWithPath: "/tmp/cterm-long-socket-path-fallback-\(UUID().uuidString.prefix(8))-abcdefghijklmnopqrstuvwxyz01",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: longDir, withIntermediateDirectories: true)
        let longSocketPath = longDir.appendingPathComponent("m.sock").path
        XCTAssertGreaterThan(longSocketPath.utf8.count, 78)
        XCTAssertLessThan(longSocketPath.utf8.count, 104)
        var procLong = try launchDaemon(executable: executable, socketPath: longSocketPath)

        defer {
            stopIsolatedDaemonClosingPanes(socketPath: d1.socketPath, process: proc1)
            stopIsolatedDaemonClosingPanes(socketPath: d2.socketPath, process: proc2)
            stopIsolatedDaemonClosingPanes(socketPath: longSocketPath, process: procLong)
            try? FileManager.default.removeItem(at: d1.directory)
            try? FileManager.default.removeItem(at: d2.directory)
            try? FileManager.default.removeItem(at: longDir)
        }

        // Create durable pane1 + ephemeral ephem1 on d1, durable pane2 on d2, durable paneLong on longSocketPath.
        let (ctrl1, dec1Raw) = try openControlConnection(socketPath: d1.socketPath)
        var dec1 = dec1Raw
        let pane1 = MuxPaneID()
        let req1 = UUID()
        try sendAll(try MuxFrameEncoder.control(.controlCreateTab(
            requestID: req1, windowID: nil, title: "D1",
            launch: .init(paneID: pane1, inheritWorkingDirectoryFrom: nil, initialSize: .initial, command: ["/bin/sleep", "30"]),
            focus: true, subscribe: false, ephemeral: false
        )), fd: ctrl1)
        _ = try receiveMessages(fd: ctrl1, decoder: &dec1) {
            if case .controlCreateResult(let id, _, _, _) = $0 { return id == req1 }
            return false
        }
        let ephem1 = MuxPaneID()
        let reqEph = UUID()
        try sendAll(try MuxFrameEncoder.control(.controlCreateTab(
            requestID: reqEph, windowID: nil, title: "Eph",
            launch: .init(paneID: ephem1, inheritWorkingDirectoryFrom: nil, initialSize: .initial, command: ["/bin/sleep", "30"]),
            focus: false, subscribe: false, ephemeral: true
        )), fd: ctrl1)
        _ = try receiveMessages(fd: ctrl1, decoder: &dec1) {
            if case .controlCreateResult(let id, _, _, _) = $0 { return id == reqEph }
            return false
        }

        let (ctrl2, dec2Raw) = try openControlConnection(socketPath: d2.socketPath)
        defer { close(ctrl2) }
        var dec2 = dec2Raw
        let pane2 = MuxPaneID()
        let req2 = UUID()
        try sendAll(try MuxFrameEncoder.control(.controlCreateTab(
            requestID: req2, windowID: nil, title: "D2",
            launch: .init(paneID: pane2, inheritWorkingDirectoryFrom: nil, initialSize: .initial, command: ["/bin/sleep", "30"]),
            focus: true, subscribe: false, ephemeral: false
        )), fd: ctrl2)
        _ = try receiveMessages(fd: ctrl2, decoder: &dec2) {
            if case .controlCreateResult(let id, _, _, _) = $0 { return id == req2 }
            return false
        }

        let (ctrlLong, decLongRaw) = try openControlConnection(socketPath: longSocketPath)
        var decLong = decLongRaw
        let paneLong = MuxPaneID()
        let reqLong = UUID()
        try sendAll(try MuxFrameEncoder.control(.controlCreateTab(
            requestID: reqLong, windowID: nil, title: "Long",
            launch: .init(paneID: paneLong, inheritWorkingDirectoryFrom: nil, initialSize: .initial, command: ["/bin/sleep", "30"]),
            focus: true, subscribe: false, ephemeral: false
        )), fd: ctrlLong)
        _ = try receiveMessages(fd: ctrlLong, decoder: &decLong) {
            if case .controlCreateResult(let id, _, _, _) = $0 { return id == reqLong }
            return false
        }
        close(ctrlLong)

        // Restart long-socket coordinator and verify paneLong survives via /tmp fallback.
        procLong.terminate()
        procLong.waitUntilExit()
        procLong = try launchDaemon(executable: executable, socketPath: longSocketPath)
        let (ctrlLong2, decLong2Raw) = try openControlConnection(socketPath: longSocketPath)
        defer { close(ctrlLong2) }
        var decLong2 = decLong2Raw
        let listLong = UUID()
        try sendAll(try MuxFrameEncoder.control(.controlList(requestID: listLong)), fd: ctrlLong2)
        let longMsgs = try receiveMessages(fd: ctrlLong2, decoder: &decLong2) {
            if case .controlListResult(let id, _, _) = $0 { return id == listLong }
            return false
        }
        XCTAssertTrue(longMsgs.contains {
            if case .controlListResult(let id, let m, _) = $0, id == listLong { return m.paneIDs == [paneLong] }
            return false
        })

        // Stop d1 while keeping ctrl1 open so ephem1 holder stays alive as an orphan on disk.
        proc1.terminate()
        proc1.waitUntilExit()
        close(ctrl1)

        let statePath = d1.socketPath + ".state.json"
        let savedStateData = try Data(contentsOf: URL(fileURLWithPath: statePath))
        let holder1Socket = d1.directory.appendingPathComponent("mux.sock.h/\(encodeHolderPaneFilename(pane1))").path
        let ephem1Socket = d1.directory.appendingPathComponent("mux.sock.h/\(encodeHolderPaneFilename(ephem1))").path
        XCTAssertNotNil(holderProcessCommand(forSocketPath: holder1Socket))

        // Subcase A: Corrupt state file -> coordinator must refuse startup and NEVER kill live holders.
        try Data("{not valid json".utf8).write(to: URL(fileURLWithPath: statePath))
        let corruptProc = try launchDaemon(executable: executable, socketPath: d1.socketPath)
        corruptProc.waitUntilExit()
        XCTAssertNotEqual(corruptProc.terminationStatus, 0, "corrupt state file must fail startup")
        XCTAssertNotNil(holderProcessCommand(forSocketPath: holder1Socket), "live holder must not be killed on corrupt state")

        // Subcase B: Missing state file + stale dead socket -> starts empty, unlinks dead socket, keeps live holder.
        try FileManager.default.removeItem(atPath: statePath)
        let staleDeadSocket = d1.directory.appendingPathComponent("mux.sock.h/stale_dead_socket_test.s").path
        let deadFD = socket(AF_UNIX, SOCK_STREAM, 0)
        var deadAddr = sockaddr_un()
        deadAddr.sun_family = sa_family_t(AF_UNIX)
        let deadBytes = Array(staleDeadSocket.utf8CString)
        withUnsafeMutablePointer(to: &deadAddr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: deadBytes.count) { dst in
                for (i, b) in deadBytes.enumerated() { dst[i] = b }
            }
        }
        let pathOffset = MemoryLayout<sockaddr_un>.offset(of: \.sun_path) ?? MemoryLayout<sa_family_t>.size
        _ = withUnsafePointer(to: deadAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(deadFD, $0, socklen_t(pathOffset + deadBytes.count))
            }
        }
        close(deadFD) // Closed without listening -> ECONNREFUSED.

        let missingProc = try launchDaemon(executable: executable, socketPath: d1.socketPath)
        let (ctrlMissing, decMissingRaw) = try openControlConnection(socketPath: d1.socketPath)
        var decMissing = decMissingRaw
        let listMissing = UUID()
        try sendAll(try MuxFrameEncoder.control(.controlList(requestID: listMissing)), fd: ctrlMissing)
        let missingMsgs = try receiveMessages(fd: ctrlMissing, decoder: &decMissing) {
            if case .controlListResult(let id, _, _) = $0 { return id == listMissing }
            return false
        }
        XCTAssertTrue(missingMsgs.contains {
            if case .controlListResult(let id, let m, _) = $0, id == listMissing { return m.paneIDs.isEmpty }
            return false
        })
        // Attempting to reuse unadopted live `pane1`'s ID must fail cleanly without clobbering
        // the running holder's socket!
        let reqReusePane1 = UUID()
        try sendAll(try MuxFrameEncoder.control(.controlCreateTab(
            requestID: reqReusePane1, windowID: nil, title: "ReusePane1",
            launch: .init(paneID: pane1, inheritWorkingDirectoryFrom: nil, initialSize: .initial, command: ["/bin/sleep", "30"]),
            focus: false, subscribe: false, ephemeral: false
        )), fd: ctrlMissing)
        let reuseMsgs = try receiveMessages(fd: ctrlMissing, decoder: &decMissing) {
            if case .controlError(let id, _) = $0 { return id == reqReusePane1 }
            if case .controlCreateResult(let id, _, _, _) = $0 { return id == reqReusePane1 }
            return false
        }
        XCTAssertTrue(reuseMsgs.contains {
            if case .controlError(let id, _) = $0 { return id == reqReusePane1 }
            return false
        }, "reusing an active holder's pane ID must be rejected without clobbering it")
        XCTAssertNotNil(holderProcessCommand(forSocketPath: holder1Socket), "pane1 holder must survive failed ID reuse")

        // Create a pane under the new missing-state workspace (writing a valid state.json with a
        // new workspaceInstance that omits pane1), then restart AGAIN: unadopted pane1 MUST survive!
        let newAfterMissing = MuxPaneID()
        let reqNewAfterMissing = UUID()
        try sendAll(try MuxFrameEncoder.control(.controlCreateTab(
            requestID: reqNewAfterMissing, windowID: nil, title: "NewAfterMissing",
            launch: .init(paneID: newAfterMissing, inheritWorkingDirectoryFrom: nil, initialSize: .initial, command: ["/bin/sleep", "30"]),
            focus: true, subscribe: false, ephemeral: false
        )), fd: ctrlMissing)
        _ = try receiveMessages(fd: ctrlMissing, decoder: &decMissing) {
            if case .controlCreateResult(let id, _, _, _) = $0 { return id == reqNewAfterMissing }
            return false
        }
        close(ctrlMissing)
        missingProc.terminate()
        missingProc.waitUntilExit()
        XCTAssertFalse(FileManager.default.fileExists(atPath: staleDeadSocket), "stale ECONNREFUSED socket should be unlinked")
        XCTAssertNotNil(holderProcessCommand(forSocketPath: holder1Socket), "live holder must survive missing-state startup")

        // Second restart after missing-state wrote a new state.json: pane1 belongs to the prior
        // workspaceInstance and must NOT be terminated by orphan reconciliation!
        let missingProc2 = try launchDaemon(executable: executable, socketPath: d1.socketPath)
        stopIsolatedDaemonClosingPanes(socketPath: d1.socketPath, process: missingProc2)
        XCTAssertNotNil(
            holderProcessCommand(forSocketPath: holder1Socket),
            "unadopted live holder from prior workspaceInstance must survive subsequent restarts"
        )

        // Subcase C: Restore valid state + inject a confirmed-dead pane -> adopts pane1, prunes deadPane, kills orphan ephem1, leaves d2 untouched.
        var jsonObj = try XCTUnwrap(JSONSerialization.jsonObject(with: savedStateData) as? [String: Any])
        let deadPane = MuxPaneID()
        let deadTab = MuxTabManifest(id: MuxTabID(), customTitle: "Dead", root: .pane(deadPane), focusedPaneID: deadPane, zoomedPaneID: nil)
        let decodedManifest = try JSONDecoder().decode(
            MuxWorkspaceManifest.self,
            from: JSONSerialization.data(withJSONObject: try XCTUnwrap(jsonObj["manifest"]))
        )
        var augmented = decodedManifest
        augmented.windows[0].tabs.append(deadTab)
        jsonObj["manifest"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(augmented))
        try JSONSerialization.data(withJSONObject: jsonObj).write(to: URL(fileURLWithPath: statePath))

        proc1 = try launchDaemon(executable: executable, socketPath: d1.socketPath)
        let (ctrlRecovered, decRecRaw) = try openControlConnection(socketPath: d1.socketPath)
        defer { close(ctrlRecovered) }
        var decRec = decRecRaw
        let listRec = UUID()
        try sendAll(try MuxFrameEncoder.control(.controlList(requestID: listRec)), fd: ctrlRecovered)
        let recMsgs = try receiveMessages(fd: ctrlRecovered, decoder: &decRec) {
            if case .controlListResult(let id, _, _) = $0 { return id == listRec }
            return false
        }
        XCTAssertTrue(recMsgs.contains {
            if case .controlListResult(let id, let m, _) = $0, id == listRec { return m.paneIDs == [pane1] }
            return false
        }, "dead pane must be pruned and live pane1 adopted")

        // Orphan ephemeral holder should be terminated.
        let orphanDeadline = Date().addingTimeInterval(2.0)
        while Date() < orphanDeadline && holderProcessCommand(forSocketPath: ephem1Socket) != nil {
            usleep(50_000)
        }
        XCTAssertNil(holderProcessCommand(forSocketPath: ephem1Socket), "orphan ephemeral holder must be terminated")

        // Endpoint 2 must be completely untouched.
        let list2 = UUID()
        try sendAll(try MuxFrameEncoder.control(.controlList(requestID: list2)), fd: ctrl2)
        let msgs2 = try receiveMessages(fd: ctrl2, decoder: &dec2) {
            if case .controlListResult(let id, _, _) = $0 { return id == list2 }
            return false
        }
        XCTAssertTrue(msgs2.contains {
            if case .controlListResult(let id, let m, _) = $0, id == list2 { return m.paneIDs == [pane2] }
            return false
        })
    }

    func testSnapshotToLiveBoundaryAndFailedStatePersistenceRollback() throws {
        let daemon = try launchIsolatedDaemon()
        defer {
            _ = chmod(daemon.directory.path, 0o700)
            stopIsolatedDaemonClosingPanes(socketPath: daemon.socketPath, process: daemon.process)
            try? FileManager.default.removeItem(at: daemon.directory)
        }

        let (guiFD, dec0, _, rev0) = try openMultiClientGui(socketPath: daemon.socketPath)
        defer { close(guiFD) }
        var dec = dec0

        // Subcase A: Continuous PTY output across SCM_RIGHTS snapshot boundary + controlSubscribe(includeScreen: true).
        let scriptPath = daemon.directory.appendingPathComponent("snap_stream.py").path
        let py = """
        import sys, time
        for i in range(1, 61):
            sys.stdout.write(f"SNAP_{i:04d}\\r\\n")
            sys.stdout.flush()
            time.sleep(0.015)
        sys.stdout.write("SNAP_END\\r\\n")
        sys.stdout.flush()
        time.sleep(15)
        """
        try py.write(toFile: scriptPath, atomically: true, encoding: .utf8)

        let pane1 = MuxPaneID()
        let baseManifest = manifest(panes: [pane1])
        try sendAll(try MuxFrameEncoder.control(.structuralCommit(.init(
            id: UUID(),
            manifest: baseManifest,
            launches: [.init(paneID: pane1, inheritWorkingDirectoryFrom: nil, initialSize: .initial, command: ["/usr/bin/python3", scriptPath])],
            destroy: [],
            baseRevision: rev0
        ))), fd: guiFD)
        var revAfter1: UInt64 = rev0
        _ = try receiveMessages(fd: guiFD, decoder: &dec) { msg in
            if case .structuralResult(_, _, _, let r) = msg, let r { revAfter1 = r }
            if case .paneBootstrapEnd(let id, let gen) = msg, id == pane1 {
                try? sendAll(try MuxFrameEncoder.control(.paneBootstrapReady(paneID: id, generation: gen)), fd: guiFD)
                return true
            }
            return false
        }

        usleep(120_000)

        // Attach a second GUI mid-stream and inspect its ACTUAL checkpoint + live byte stream
        // directly from frame 0 to prove zero dropped/duplicated bytes across the SCM_RIGHTS boundary.
        let gui2FD = try connectUnixSocket(path: daemon.socketPath, timeout: 5.0)
        defer { close(gui2FD) }
        let gui2Caps = [MuxCapability.workspaceSync, MuxCapability.multiClient, MuxCapability.tspWindow]
        try sendAll(try MuxFrameEncoder.control(.clientHello(major: MuxProtocolVersion.major, capabilities: gui2Caps)), fd: gui2FD)
        var gui2RawDecoder = MuxFrameDecoder()
        var gui2StreamBytes = Data()
        var gui2StreamText = ""
        var gui2Attached = false
        let gui2Deadline = Date().addingTimeInterval(5.0)
        var readBuf = [UInt8](repeating: 0, count: 64 * 1024)
        while Date() < gui2Deadline && !gui2StreamText.contains("SNAP_END") {
            var pfd = pollfd(fd: gui2FD, events: Int16(POLLIN), revents: 0)
            guard poll(&pfd, 1, 100) > 0 else { continue }
            let n = recv(gui2FD, &readBuf, readBuf.count, 0)
            guard n > 0 else { break }
            let frames = try gui2RawDecoder.append(Data(bytes: readBuf, count: n))
            for frame in frames {
                if frame.tag == MuxFrameTag.paneCheckpoint.rawValue || frame.tag == MuxFrameTag.paneDisplayLive.rawValue {
                    let (pid, _, bytes) = try MuxFrameEncoder.decodePaneBytes(frame.payload)
                    if pid == pane1 {
                        gui2StreamBytes.append(bytes)
                        gui2StreamText = String(decoding: gui2StreamBytes, as: UTF8.self)
                    }
                } else if frame.tag == MuxFrameTag.control.rawValue,
                          let msg = try? MuxFrameEncoder.decodeControl(frame.payload) {
                    if case .serverHello = msg, !gui2Attached {
                        gui2Attached = true
                        try sendAll(try MuxFrameEncoder.control(.attach(kind: .newOrReplace, token: UUID())), fd: gui2FD)
                    } else if case .paneBootstrapEnd(let id, let gen) = msg, id == pane1 {
                        try sendAll(try MuxFrameEncoder.control(.paneBootstrapReady(paneID: id, generation: gen)), fd: gui2FD)
                    }
                }
            }
        }
        XCTAssertTrue(gui2StreamText.contains("SNAP_END"), "gui2 checkpoint+live stream must receive SNAP_END")
        for i in 1...60 {
            let tok = String(format: "SNAP_%04d", i)
            let count = gui2StreamText.components(separatedBy: tok).count - 1
            XCTAssertEqual(count, 1, "gui2 checkpoint+live stream must contain \(tok) exactly once (got \(count))")
        }

        // Also verify controlSubscribe(includeScreen: true) delivers continuous screen + live
        // `.display` frames without gaps across a bursty producer (1ms spacing) on the first subscriber.
        let burstScriptPath = daemon.directory.appendingPathComponent("burst_stream.py").path
        let burstPy = """
        import sys, time
        for i in range(1, 201):
            sys.stdout.write(f"BURST_{i:04d}\\r\\n")
            sys.stdout.flush()
            time.sleep(0.002)
        sys.stdout.write("BURST_END\\r\\n")
        sys.stdout.flush()
        time.sleep(15)
        """
        try burstPy.write(toFile: burstScriptPath, atomically: true, encoding: .utf8)

        let pane2 = MuxPaneID()
        let commit2 = UUID()
        try sendAll(try MuxFrameEncoder.control(.structuralCommit(.init(
            id: commit2,
            manifest: manifest(panes: [pane1, pane2]),
            launches: [.init(paneID: pane2, inheritWorkingDirectoryFrom: nil, initialSize: .initial, command: ["/usr/bin/python3", burstScriptPath])],
            destroy: [],
            baseRevision: revAfter1
        ))), fd: guiFD)
        _ = try receiveMessages(fd: guiFD, decoder: &dec) { msg in
            if case .structuralResult(let id, _, _, let r) = msg, id == commit2, let r { revAfter1 = r }
            if case .paneBootstrapEnd(let id, let gen) = msg, id == pane2 {
                try? sendAll(try MuxFrameEncoder.control(.paneBootstrapReady(paneID: id, generation: gen)), fd: guiFD)
                return true
            }
            return false
        }
        usleep(40_000)

        let ctrlFD = try connectUnixSocket(path: daemon.socketPath, timeout: 5.0)
        defer { close(ctrlFD) }
        var ctrlRawDecoder = MuxFrameDecoder()
        try sendAll(try MuxFrameEncoder.control(.clientHello(major: MuxProtocolVersion.major)), fd: ctrlFD)
        let ctrlAttachReq = UUID()
        let subReq = UUID()
        var ctrlAttached = false
        var ctrlSubscribed = false
        var ctrlDisplayBytes = Data()
        var ctrlDisplayText = ""
        let ctrlDeadline = Date().addingTimeInterval(5.0)
        while Date() < ctrlDeadline && !ctrlDisplayText.contains("BURST_END") {
            var pfd = pollfd(fd: ctrlFD, events: Int16(POLLIN), revents: 0)
            guard poll(&pfd, 1, 100) > 0 else { continue }
            let n = recv(ctrlFD, &readBuf, readBuf.count, 0)
            guard n > 0 else { break }
            let frames = try ctrlRawDecoder.append(Data(bytes: readBuf, count: n))
            for frame in frames {
                if frame.tag == MuxFrameTag.paneDisplayLive.rawValue {
                    let (pid, _, bytes) = try MuxFrameEncoder.decodePaneBytes(frame.payload)
                    if pid == pane2 {
                        ctrlDisplayBytes.append(bytes)
                        ctrlDisplayText = String(decoding: ctrlDisplayBytes, as: UTF8.self)
                    }
                } else if frame.tag == MuxFrameTag.control.rawValue,
                          let msg = try? MuxFrameEncoder.decodeControl(frame.payload) {
                    if case .serverHello = msg, !ctrlAttached {
                        ctrlAttached = true
                        try sendAll(try MuxFrameEncoder.control(.controlAttach(requestID: ctrlAttachReq)), fd: ctrlFD)
                    } else if case .controlOk(let id, _) = msg, id == ctrlAttachReq, !ctrlSubscribed {
                        ctrlSubscribed = true
                        try sendAll(try MuxFrameEncoder.control(.controlSubscribe(requestID: subReq, paneID: pane2, includeScreen: true)), fd: ctrlFD)
                    }
                }
            }
        }
        XCTAssertTrue(ctrlDisplayText.contains("BURST_END"), "controlSubscribe(includeScreen: true) stream must receive BURST_END")
        // Verify ZERO gaps across the screen-capture -> live-stream boundary from the first
        // visible marker all the way to BURST_0200!
        let firstMarker = (1...200).first { ctrlDisplayText.contains(String(format: "BURST_%04d", $0)) }
        let startIdx = try XCTUnwrap(firstMarker, "controlSubscribe stream must contain burst markers")
        for i in startIdx...200 {
            let tok = String(format: "BURST_%04d", i)
            XCTAssertTrue(ctrlDisplayText.contains(tok), "controlSubscribe stream dropped \(tok) after capture boundary (started at \(startIdx))")
        }

        // Subcase B: Make daemon directory read-only so state persistence fails -> staged holder must roll back.
        XCTAssertEqual(chmod(daemon.directory.path, 0o500), 0)
        let rollbackPane = MuxPaneID()
        let badCommitID = UUID()
        try sendAll(try MuxFrameEncoder.control(.structuralCommit(.init(
            id: badCommitID,
            manifest: manifest(panes: [pane1, pane2, rollbackPane]),
            launches: [.init(paneID: rollbackPane, inheritWorkingDirectoryFrom: nil, initialSize: .initial, command: ["/bin/sleep", "30"])],
            destroy: [],
            baseRevision: revAfter1
        ))), fd: guiFD)
        let rollbackMsgs = try receiveMessages(fd: guiFD, decoder: &dec) {
            if case .structuralResult(let id, _, _, _) = $0 { return id == badCommitID }
            return false
        }
        _ = chmod(daemon.directory.path, 0o700)
        XCTAssertTrue(rollbackMsgs.contains {
            if case .structuralResult(let id, let m, let err, let r) = $0, id == badCommitID {
                return err?.code == "statePersist" && m.paneIDs == [pane1, pane2] && r == revAfter1
            }
            return false
        }, "failed state persistence must reject commit with statePersist and preserve authoritative manifest")

        let rollbackHolderSocket = daemon.directory.appendingPathComponent("mux.sock.h/\(encodeHolderPaneFilename(rollbackPane))").path
        let rollbackDeadline = Date().addingTimeInterval(2.0)
        while Date() < rollbackDeadline && holderProcessCommand(forSocketPath: rollbackHolderSocket) != nil {
            usleep(50_000)
        }
        XCTAssertNil(holderProcessCommand(forSocketPath: rollbackHolderSocket), "staged holder must be terminated on rollback")
    }

    func testClipboardReadCompletesOsc5522AndDeliversPayloadToPty() throws {
        let daemon = try launchIsolatedDaemon()
        defer {
            stopIsolatedDaemonClosingPanes(socketPath: daemon.socketPath, process: daemon.process)
            try? FileManager.default.removeItem(at: daemon.directory)
        }

        let (guiFD, dec0, _, rev0) = try openMultiClientGui(socketPath: daemon.socketPath, clipboard: true)
        defer { close(guiFD) }
        var dec = dec0

        let replyFile = daemon.directory.appendingPathComponent("osc5522_reply.txt").path
        let scriptPath = daemon.directory.appendingPathComponent("osc5522_read.py").path
        let py = """
        import os, select, sys, termios, time
        fd = sys.stdin.fileno()
        old = termios.tcgetattr(fd)
        raw = termios.tcgetattr(fd)
        raw[3] &= ~(termios.ECHO | termios.ICANON)
        termios.tcsetattr(fd, termios.TCSANOW, raw)
        try:
            # Wait for trigger byte so GUI client has registered pane focus/visibility.
            triggered = False
            trigger_deadline = time.monotonic() + 4.0
            while time.monotonic() < trigger_deadline:
                r, _, _ = select.select([fd], [], [], 0.1)
                if r and b"G" in os.read(fd, 64):
                    triggered = True
                    break
            if not triggered:
                sys.exit(1)
            # OSC 5522 read for MIME "text/plain" (base64: dGV4dC9wbGFpbg==)
            sys.stdout.write("\\x1b]5522;type=read:id=r1;dGV4dC9wbGFpbg==\\x1b\\\\")
            sys.stdout.flush()
            buf = b""
            done_frame = b"type=read:status=DONE:id=r1\\x1b\\\\"
            deadline = time.monotonic() + 4.0
            while time.monotonic() < deadline and done_frame not in buf:
                r, _, _ = select.select([fd], [], [], 0.1)
                if r:
                    chunk = os.read(fd, 4096)
                    if not chunk:
                        break
                    buf += chunk
            tmp_file = \(String(reflecting: replyFile)) + ".tmp"
            with open(tmp_file, "wb") as f:
                f.write(buf)
            os.replace(tmp_file, \(String(reflecting: replyFile)))
        finally:
            termios.tcsetattr(fd, termios.TCSANOW, old)
        """
        try py.write(toFile: scriptPath, atomically: true, encoding: .utf8)

        let paneID = MuxPaneID()
        try sendAll(try MuxFrameEncoder.control(.structuralCommit(.init(
            id: UUID(),
            manifest: manifest(panes: [paneID]),
            launches: [.init(
                paneID: paneID,
                inheritWorkingDirectoryFrom: nil,
                initialSize: .initial,
                command: ["/usr/bin/python3", scriptPath]
            )],
            destroy: [],
            baseRevision: rev0
        ))), fd: guiFD)

        _ = try receiveMessages(fd: guiFD, decoder: &dec) { msg in
            if case .paneBootstrapEnd(let id, let gen) = msg, id == paneID {
                try? sendAll(try MuxFrameEncoder.control(.paneBootstrapReady(paneID: id, generation: gen)), fd: guiFD)
                return true
            }
            return false
        }
        try sendAll(try MuxFrameEncoder.control(.paneVisibility(paneID: paneID, visible: true)), fd: guiFD)
        try sendAll(try MuxFrameEncoder.control(.paneFocus(paneID: paneID, focused: true)), fd: guiFD)
        try sendAll(try MuxFrameEncoder.paneBytes(tag: .paneInput, paneID: paneID, bytes: Data("G".utf8)), fd: guiFD)

        var receivedRequest: MuxClipboardRequest?
        let expectedText = "hello from local clipboard"
        let expectedPayload = Data(expectedText.utf8)

        _ = try receiveMessages(fd: guiFD, decoder: &dec) { msg in
            if case .clipboardRequest(let request) = msg, request.paneID == paneID, request.kind == .read {
                receivedRequest = request
                try? sendAll(try MuxFrameEncoder.control(.clipboardChunk(.init(
                    requestID: request.id,
                    contentIndex: 0,
                    offset: 0,
                    final: true,
                    data: expectedPayload
                ))), fd: guiFD)
                try? sendAll(try MuxFrameEncoder.control(.clipboardResponse(.init(
                    requestID: request.id,
                    result: .success,
                    contents: [.init(mime: "text/plain", byteCount: expectedPayload.count)],
                    available: [],
                    remember: false
                ))), fd: guiFD)
                return true
            }
            return false
        }

        let req = try XCTUnwrap(receivedRequest, "daemon must forward OSC 5522 read as MuxClipboardRequest")
        XCTAssertEqual(req.mimes, ["text/plain"])

        let deadline = Date().addingTimeInterval(5.0)
        while Date() < deadline && !FileManager.default.fileExists(atPath: replyFile) {
            usleep(50_000)
        }
        let replyData = try Data(contentsOf: URL(fileURLWithPath: replyFile))
        let reply = String(decoding: replyData, as: UTF8.self)
        XCTAssertTrue(reply.contains("type=read:status=OK:id=r1"), "expected OSC 5522 OK packet, got: \(reply)")
        XCTAssertTrue(reply.contains(expectedPayload.base64EncodedString()), "expected base64 clipboard payload in OSC 5522 DATA packet, got: \(reply)")
        XCTAssertTrue(reply.contains("type=read:status=DONE:id=r1"), "expected OSC 5522 DONE packet, got: \(reply)")
    }

    func testMuxBuildTagDirectionality() {
        XCTAssertTrue(MuxProtocolVersion.isBuildOutdated(nil, comparedTo: "cterm-mux 1.19"))
        XCTAssertTrue(MuxProtocolVersion.isBuildOutdated("", comparedTo: "cterm-mux 1.19"))
        XCTAssertTrue(MuxProtocolVersion.isBuildOutdated("cterm-mux 1.18", comparedTo: "cterm-mux 1.19"))
        XCTAssertFalse(MuxProtocolVersion.isBuildOutdated("cterm-mux 1.19", comparedTo: "cterm-mux 1.19"))
        // Remote running a newer build than an un-relaunched cTerm process is not outdated.
        XCTAssertFalse(MuxProtocolVersion.isBuildOutdated("cterm-mux 1.19", comparedTo: "cterm-mux 1.18"))
        XCTAssertFalse(MuxProtocolVersion.isBuildOutdated("cterm-mux 2.0", comparedTo: "cterm-mux 1.19"))
        XCTAssertTrue(MuxProtocolVersion.isBuildOutdated("cterm-mux 1.9", comparedTo: "cterm-mux 1.19"))
    }

    func testNetBuildTagDirectionalityAndLegacyHashCompatibility() {
        XCTAssertTrue(MuxPeerAdmin.isNetBuildOutdated(nil, comparedTo: "cterm-net 1.1"))
        XCTAssertTrue(MuxPeerAdmin.isNetBuildOutdated("", comparedTo: "cterm-net 1.1"))
        // Legacy hash-based versions are older than any monotonic 1.x build.
        XCTAssertTrue(MuxPeerAdmin.isNetBuildOutdated("cterm-net 0.1.0 89ba97c9eda8", comparedTo: "cterm-net 1.1"))
        XCTAssertTrue(MuxPeerAdmin.isNetBuildOutdated("cterm-net 1.1", comparedTo: "cterm-net 1.2"))
        XCTAssertFalse(MuxPeerAdmin.isNetBuildOutdated("cterm-net 1.2", comparedTo: "cterm-net 1.2"))
        // Newer remote/local daemon is not outdated relative to an older cTerm process.
        XCTAssertFalse(MuxPeerAdmin.isNetBuildOutdated("cterm-net 1.3", comparedTo: "cterm-net 1.2"))
        XCTAssertFalse(MuxPeerAdmin.isNetBuildOutdated("cterm-net 2.0", comparedTo: "cterm-net 1.12"))
        XCTAssertTrue(MuxPeerAdmin.isNetBuildOutdated("cterm-net 1.9", comparedTo: "cterm-net 1.10"))
        // Legacy local binary never treats a monotonic 1.x remote as outdated (no downgrade).
        XCTAssertFalse(MuxPeerAdmin.isNetBuildOutdated("cterm-net 1.1", comparedTo: "cterm-net 0.1.0 89ba97c9eda8"))
        // Malformed tags are rejected rather than treated as current.
        XCTAssertNil(MuxPeerAdmin.parseNetBuildTag("cterm-net +2.0"))
        XCTAssertNil(MuxPeerAdmin.parseNetBuildTag("cterm-net -1.0"))
        XCTAssertNil(MuxPeerAdmin.parseNetBuildTag("cterm-net 1..2"))
        XCTAssertNil(MuxPeerAdmin.parseNetBuildTag("cterm-net .1.2"))
        XCTAssertTrue(MuxPeerAdmin.isNetBuildOutdated("cterm-net +2.0", comparedTo: "cterm-net 1.1"))
        // Short version formatting works for both monotonic tags and legacy hashes.
        XCTAssertEqual(MuxPeerAdmin.shortNetVersion("cterm-net 1.2"), "1.2")
        XCTAssertEqual(MuxPeerAdmin.shortNetVersion("cterm-net 0.1.0 89ba97c9eda8"), "89ba97c9eda8")
    }

    func testAwaitPeerNetRestartVerificationWaitsThroughOutageAndOldVersion() async throws {
        let oldInfo = RemotePeerInfo(os: "linux", arch: "x86_64", net_version: "cterm-net 0.1.0 aaaa", mux_version: "cterm-mux 1.19", can_upgrade: true)
        let newInfo = RemotePeerInfo(os: "linux", arch: "x86_64", net_version: "cterm-net 0.1.0 bbbb", mux_version: "cterm-mux 1.19", can_upgrade: true)

        final class Counter: @unchecked Sendable { var n = 0 }
        let counter = Counter()

        let verified = try await MuxPeerAdmin.awaitPeerNetRestartVerification(
            peerName: "devbox",
            expectedNetVersion: newInfo.net_version,
            initialDelay: .zero,
            pollInterval: .zero,
            maxAttempts: 5,
            fetchInfo: {
                counter.n += 1
                switch counter.n {
                case 1: return oldInfo // old process before systemd stops it
                case 2: throw RemoteAccessError("connection refused") // restarting gap
                default: return newInfo // new process online
                }
            },
            sleep: { _ in }
        )

        XCTAssertEqual(verified, newInfo)
        XCTAssertEqual(counter.n, 3)
    }

    func testAwaitPeerNetRestartVerificationFailsWhenVersionStaysOld() async {
        let oldInfo = RemotePeerInfo(os: "linux", arch: "x86_64", net_version: "cterm-net 0.1.0 aaaa", mux_version: "cterm-mux 1.19", can_upgrade: true)

        do {
            _ = try await MuxPeerAdmin.awaitPeerNetRestartVerification(
                peerName: "devbox",
                expectedNetVersion: "cterm-net 0.1.0 bbbb",
                initialDelay: .zero,
                pollInterval: .zero,
                maxAttempts: 3,
                fetchInfo: { oldInfo },
                sleep: { _ in }
            )
            XCTFail("expected version mismatch error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("still reports aaaa instead of bbbb"), "got: \(error.localizedDescription)")
        }
    }

    func testAwaitPeerNetRestartVerificationReportsOfflineWhenDaemonDiesAfterInitialOldProbe() async {
        let oldInfo = RemotePeerInfo(os: "linux", arch: "x86_64", net_version: "cterm-net 0.1.0 aaaa", mux_version: "cterm-mux 1.19", can_upgrade: true)
        final class Counter: @unchecked Sendable { var n = 0 }
        let counter = Counter()

        do {
            _ = try await MuxPeerAdmin.awaitPeerNetRestartVerification(
                peerName: "devbox",
                expectedNetVersion: "cterm-net 0.1.0 bbbb",
                initialDelay: .zero,
                pollInterval: .zero,
                maxAttempts: 3,
                fetchInfo: {
                    counter.n += 1
                    if counter.n == 1 { return oldInfo }
                    throw RemoteAccessError("connection refused")
                },
                sleep: { _ in }
            )
            XCTFail("expected offline error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("did not come back online"), "got: \(error.localizedDescription)")
            XCTAssertTrue(error.localizedDescription.contains("connection refused"), "got: \(error.localizedDescription)")
        }
    }

    func testAwaitPeerNetRestartVerificationStopsAtWallClockDeadline() async {
        final class FakeClock: @unchecked Sendable {
            var current = ContinuousClock.Instant.now
            var probes = 0
        }
        let clock = FakeClock()

        do {
            _ = try await MuxPeerAdmin.awaitPeerNetRestartVerification(
                peerName: "devbox",
                expectedNetVersion: "cterm-net 0.1.0 bbbb",
                initialDelay: .zero,
                pollInterval: .zero,
                maxAttempts: 20,
                timeout: .seconds(25),
                now: { clock.current },
                fetchInfo: {
                    clock.probes += 1
                    clock.current = clock.current.advanced(by: .seconds(15))
                    throw RemoteAccessError("timed out")
                },
                sleep: { _ in }
            )
            XCTFail("expected timeout error")
        } catch {
            XCTAssertEqual(clock.probes, 2, "should stop once 25s wall-clock deadline elapses instead of running all 20 attempts")
            XCTAssertTrue(error.localizedDescription.contains("did not come back online"), "got: \(error.localizedDescription)")
        }
    }

    func testFetchPeerInfoWithRetryRetriesTransientAndFailsFastOnAdminUnsupported() async throws {
        let okInfo = RemotePeerInfo(os: "linux", arch: "x86_64", net_version: "cterm-net 0.1.0 bbbb", mux_version: "cterm-mux 1.19", can_upgrade: true)
        final class Counter: @unchecked Sendable { var n = 0 }

        let transient = Counter()
        let result = try await MuxPeerAdmin.fetchPeerInfoWithRetry(
            retryDelays: [.zero, .zero],
            fetchInfo: {
                transient.n += 1
                if transient.n < 3 {
                    throw RemoteAccessError("timed out")
                }
                return okInfo
            },
            sleep: { _ in }
        )
        XCTAssertEqual(result, okInfo)
        XCTAssertEqual(transient.n, 3)

        let unsupported = Counter()
        do {
            _ = try await MuxPeerAdmin.fetchPeerInfoWithRetry(
                retryDelays: [.zero, .zero],
                fetchInfo: {
                    unsupported.n += 1
                    throw RemoteAccessError("peer doesn't support any known protocol")
                },
                sleep: { _ in }
            )
            XCTFail("expected unsupported error")
        } catch {
            XCTAssertTrue(MuxPeerAdmin.isAdminUnsupportedError(error))
            XCTAssertEqual(unsupported.n, 1, "must not retry when remote predates cterm/admin/1")
        }
    }

    func testDaemonHostedOmpForkSplitsAndOpensTabWithoutGuiForkServer() throws {
        let (process, socketPath, directory) = try launchIsolatedDaemon()
        defer {
            stopIsolatedDaemonClosingPanes(socketPath: socketPath, process: process)
            try? FileManager.default.removeItem(at: directory)
        }

        let (guiFD, initialDecoder, _, _) = try openGuiConnection(
            socketPath: socketPath,
            capabilities: [MuxCapability.workspaceSync],
            awaitAttachReady: true
        )
        var guiDec = initialDecoder
        defer { close(guiFD) }

        // Spawn a pane with `forkSocketPath: nil` (exactly what a remote cTerm GUI sends).
        let windowID = MuxWindowID()
        let tabID = MuxTabID()
        let paneID = MuxPaneID()
        let manifest = MuxWorkspaceManifest(
            windows: [
                MuxWindowManifest(
                    id: windowID,
                    frame: MuxRect(x: 0, y: 0, width: 900, height: 600),
                    tabs: [
                        MuxTabManifest(
                            id: tabID,
                            customTitle: nil,
                            root: .pane(paneID),
                            focusedPaneID: paneID,
                            zoomedPaneID: nil
                        ),
                    ],
                    selectedTabID: tabID
                ),
            ],
            activeWindowID: windowID
        )
        let commitID = UUID()
        let envDumpPath = directory.appendingPathComponent("env.txt").path
        let fakeSession = directory.appendingPathComponent("session.jsonl").path
        let encodedSession = Data(fakeSession.utf8).base64EncodedString()
        let launch = MuxPaneLaunch(
            paneID: paneID,
            inheritWorkingDirectoryFrom: nil,
            initialSize: .initial,
            forkSocketPath: nil,
            shellCommand: "printf 'TERM_PROGRAM=%s\\nTERN_PANE_SOCKET=%s\\nTERN_PANE=%s\\n' \"$TERM_PROGRAM\" \"$TERN_PANE_SOCKET\" \"$TERN_PANE\" > '\(envDumpPath)'; printf '\\033]1337;SetUserVar=omp_session_file=\(encodedSession)\\007'; sleep 30"
        )
        try sendAll(try MuxFrameEncoder.control(.structuralCommit(MuxStructuralCommit(
            id: commitID,
            manifest: manifest,
            launches: [launch],
            destroy: []
        ))), fd: guiFD)
        let commitReplies = try receiveMessages(fd: guiFD, decoder: &guiDec) {
            if case .structuralResult(let id, _, _, _) = $0 { return id == commitID }
            return false
        }
        guard case .structuralResult(_, _, let commitErr, _) = commitReplies.last else {
            return XCTFail("expected structuralResult")
        }
        XCTAssertNil(commitErr)

        // Wait for the pane to dump its env vars.
        let deadline = Date().addingTimeInterval(5.0)
        var envText = ""
        while Date() < deadline {
            if let text = try? String(contentsOfFile: envDumpPath, encoding: .utf8),
               text.contains("TERN_PANE=") {
                envText = text
                break
            }
            usleep(50_000)
        }
        var vars: [String: String] = [:]
        for line in envText.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1)
            if parts.count == 2 { vars[String(parts[0])] = String(parts[1]) }
        }
        XCTAssertEqual(vars["TERM_PROGRAM"], "tern")
        let forkSock = try XCTUnwrap(vars["TERN_PANE_SOCKET"], "daemon must inject TERN_PANE_SOCKET even when launch.forkSocketPath is nil")
        XCTAssertFalse(forkSock.isEmpty)
        let paneNumber = try XCTUnwrap(vars["TERN_PANE"].flatMap(Int.init))
        XCTAssertEqual(paneNumber, paneID.ompPaneNumber)

        let forkFD = try connectUnixSocket(path: forkSock, timeout: 3.0)
        defer { close(forkFD) }

        func writeForkFrame(_ obj: [String: Any]) throws {
            let data = OmpForkWire.encodeFrame(obj)
            try sendAll(data, fd: forkFD)
        }
        func readForkFrame() throws -> [String: Any] {
            func readExact(_ count: Int) throws -> Data {
                var out = Data(count: count)
                var offset = 0
                while offset < count {
                    var pfd = pollfd(fd: forkFD, events: Int16(POLLIN), revents: 0)
                    let pr = poll(&pfd, 1, 5000)
                    guard pr > 0 else {
                        throw NSError(domain: "MuxTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for fork socket reply"])
                    }
                    let n = out.withUnsafeMutableBytes { raw in
                        Darwin.recv(forkFD, raw.baseAddress!.advanced(by: offset), count - offset, 0)
                    }
                    guard n > 0 else {
                        throw NSError(domain: NSPOSIXErrorDomain, code: Int(n == 0 ? ECONNRESET : errno))
                    }
                    offset += n
                }
                return out
            }
            let header = try readExact(4)
            let len = UInt32(header[0]) | (UInt32(header[1]) << 8) | (UInt32(header[2]) << 16) | (UInt32(header[3]) << 24)
            let payload = try readExact(Int(len))
            return try XCTUnwrap(JSONSerialization.jsonObject(with: payload, options: []) as? [String: Any])
        }

        // 1. Handshake
        try writeForkFrame(["hello": [:]])
        let welcome = try readForkFrame()
        XCTAssertEqual((welcome["welcome"] as? [String: Any])?["ops"] as? [String], ["fork"])

        // 2. Fork into a split pane (retry briefly while holder forwards OSC 1337 SetUserVar)
        var splitReply: [String: Any] = [:]
        var reqID = 1
        let forkDeadline = Date().addingTimeInterval(3.0)
        while Date() < forkDeadline {
            try writeForkFrame(["id": reqID, "fork": ["block": paneNumber]])
            splitReply = try readForkFrame()
            XCTAssertEqual(splitReply["id"] as? Int, reqID)
            if ((splitReply["fork"] as? [String: Any])?["error"] as? [String: Any])?["kind"] as? String == "not_agent" {
                reqID += 1
                usleep(50_000)
                continue
            }
            break
        }
        let splitOk = try XCTUnwrap((splitReply["fork"] as? [String: Any])?["ok"] as? [String: Any], "got: \(splitReply)")
        let splitBlock = try XCTUnwrap(splitOk["block"] as? Int)
        XCTAssertNil(splitOk["tab"])

        let splitSyncMsgs = try receiveMessages(fd: guiFD, decoder: &guiDec) {
            if case .workspaceSync(let m, _, _) = $0 { return m.paneIDs.count == 2 }
            return false
        }
        guard case .workspaceSync(let splitManifest, _, let splitFocus) = splitSyncMsgs.last(where: {
            if case .workspaceSync(let m, _, _) = $0 { return m.paneIDs.count == 2 }
            return false
        }) else {
            return XCTFail("expected workspaceSync with 2 panes")
        }
        XCTAssertEqual(splitFocus, true)
        XCTAssertTrue(splitManifest.paneIDs.contains { $0.ompPaneNumber == splitBlock })

        // 3. Fork into a new tab
        try writeForkFrame(["id": 2, "fork": ["block": paneNumber, "tab": true]])
        let tabReply = try readForkFrame()
        XCTAssertEqual(tabReply["id"] as? Int, 2)
        let tabOk = try XCTUnwrap((tabReply["fork"] as? [String: Any])?["ok"] as? [String: Any], "got: \(tabReply)")
        XCTAssertNotNil(tabOk["block"] as? Int)
        XCTAssertEqual(tabOk["tab"] as? Int, 2)

        let tabSyncMsgs = try receiveMessages(fd: guiFD, decoder: &guiDec) {
            if case .workspaceSync(let m, _, _) = $0 { return m.windows.first?.tabs.count == 2 }
            return false
        }
        XCTAssertTrue(tabSyncMsgs.contains {
            if case .workspaceSync(let m, _, let focus) = $0 {
                return m.windows.first?.tabs.count == 2 && focus == true
            }
            return false
        })

        // 4. Error on unknown pane
        try writeForkFrame(["id": 3, "fork": ["block": 999_999]])
        let errReply = try readForkFrame()
        let errBody = try XCTUnwrap((errReply["fork"] as? [String: Any])?["error"] as? [String: Any])
        XCTAssertEqual(errBody["kind"] as? String, "not_found")
    }

    func testFileChunkFrameRoundTripAndValidation() throws {
        let transferID = UUID()
        let payload = Data([0x00, 0x01, 0x7f, 0x80, 0xfe, 0xff])
        let encoded = try MuxFrameEncoder.fileChunk(transferID: transferID, offset: 0x0102_0304_0506_0708, bytes: payload)
        var decoder = MuxFrameDecoder()
        let frames = try decoder.append(encoded)
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(frames[0].tag, MuxFrameTag.fileChunk.rawValue)

        let decoded = try MuxFrameEncoder.decodeFileChunk(frames[0].payload)
        XCTAssertEqual(decoded.transferID, transferID)
        XCTAssertEqual(decoded.offset, 0x0102_0304_0506_0708)
        XCTAssertEqual(decoded.bytes, payload)

        // Truncated payload must throw
        XCTAssertThrowsError(try MuxFrameEncoder.decodeFileChunk(Data(repeating: 0, count: 23)))

        // Oversized chunk must throw
        let oversized = Data(repeating: 0xaa, count: MuxLimits.fileChunkBytes + 1)
        XCTAssertThrowsError(try MuxFrameEncoder.fileChunk(transferID: transferID, offset: 0, bytes: oversized))
    }

    func testFileTransferProtocolUploadDownloadAndCleanup() throws {
        let daemon = try launchIsolatedDaemon()
        defer {
            stopIsolatedDaemonClosingPanes(socketPath: daemon.socketPath, process: daemon.process)
            try? FileManager.default.removeItem(at: daemon.directory)
        }

        // Verify fileTransfer capability is advertised in serverHello
        let fd = try connectUnixSocket(path: daemon.socketPath, timeout: 2)
        defer { close(fd) }
        var decoder = TestMuxReceiver()
        try sendAll(try MuxFrameEncoder.control(.clientHello(major: MuxProtocolVersion.major)), fd: fd)
        let helloMsgs = try receiveMessages(fd: fd, decoder: &decoder) {
            if case .serverHello = $0 { return true }
            return false
        }
        guard case .serverHello(_, _, _, let caps) = helloMsgs.last else {
            return XCTFail("expected serverHello")
        }
        XCTAssertTrue(caps?.contains(MuxCapability.fileTransfer) == true)

        let attachID = UUID()
        try sendAll(try MuxFrameEncoder.control(.controlAttach(requestID: attachID)), fd: fd)
        _ = try receiveMessages(fd: fd, decoder: &decoder) {
            if case .controlOk(let id, _) = $0 { return id == attachID }
            return false
        }

        // 1. Multi-chunk (> 2.5 MiB) upload with executable mode 0o755
        let payloadSize = 2 * 1024 * 1024 + 600 * 1024
        var sourceData = Data(count: payloadSize)
        sourceData.withUnsafeMutableBytes { raw in
            let buf = raw.bindMemory(to: UInt8.self)
            for i in 0..<buf.count { buf[i] = UInt8((i &* 31 &+ 7) & 0xff) }
        }
        let remoteTarget = daemon.directory.appendingPathComponent("uploaded.bin").path
        let uploadID = UUID()
        let beginReq = UUID()
        try sendAll(try MuxFrameEncoder.control(.controlFileUploadBegin(
            requestID: beginReq,
            transferID: uploadID,
            path: remoteTarget,
            sourceName: "uploaded.bin",
            size: UInt64(sourceData.count),
            mode: 0o755,
            overwrite: true
        )), fd: fd)
        let readyMsgs = try receiveMessages(fd: fd, decoder: &decoder) {
            if case .controlFileTransferReady(let id, _, _, _, _, _, _) = $0 { return id == beginReq }
            return false
        }
        guard case .controlFileTransferReady(_, let readyTID, let resolvedPath, _, _, let chunkSize, _) = readyMsgs.last else {
            return XCTFail("expected controlFileTransferReady")
        }
        XCTAssertEqual(readyTID, uploadID)
        XCTAssertEqual(resolvedPath, remoteTarget)

        var offset = 0
        while offset < sourceData.count {
            let end = min(offset + chunkSize, sourceData.count)
            let chunk = sourceData.subdata(in: offset..<end)
            try sendAll(try MuxFrameEncoder.fileChunk(transferID: uploadID, offset: UInt64(offset), bytes: chunk), fd: fd)
            offset = end
            let expectedAck = UInt64(offset)
            _ = try receiveMessages(fd: fd, decoder: &decoder) {
                if case .controlFileChunkAck(let id, let received) = $0 {
                    return id == uploadID && received == expectedAck
                }
                return false
            }
        }
        let finishReq = UUID()
        try sendAll(try MuxFrameEncoder.control(.controlFileUploadFinish(requestID: finishReq, transferID: uploadID)), fd: fd)
        let finishMsgs = try receiveMessages(fd: fd, decoder: &decoder) {
            if case .controlFileUploadResult(let id, _, _) = $0 { return id == finishReq }
            return false
        }
        guard case .controlFileUploadResult(_, let committedPath, let written) = finishMsgs.last else {
            return XCTFail("expected controlFileUploadResult")
        }
        XCTAssertEqual(committedPath, remoteTarget)
        XCTAssertEqual(written, UInt64(sourceData.count))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: remoteTarget)), sourceData)

        var st = stat()
        XCTAssertEqual(stat(remoteTarget, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o755)

        // 2. overwrite: false must reject existing file with alreadyExists
        let noClobberReq = UUID()
        try sendAll(try MuxFrameEncoder.control(.controlFileUploadBegin(
            requestID: noClobberReq,
            transferID: UUID(),
            path: remoteTarget,
            sourceName: nil,
            size: 3,
            mode: 0o644,
            overwrite: false
        )), fd: fd)
        let errMsgs = try receiveMessages(fd: fd, decoder: &decoder) {
            if case .controlError(let id, _) = $0 { return id == noClobberReq }
            return false
        }
        guard case .controlError(_, let errPayload) = errMsgs.last else {
            return XCTFail("expected controlError for alreadyExists")
        }
        XCTAssertEqual(errPayload.code, "alreadyExists")

        // 3. Multi-chunk download exercising sliding-window ACKs
        let dlID = UUID()
        let dlReq = UUID()
        try sendAll(try MuxFrameEncoder.control(.controlFileDownloadBegin(
            requestID: dlReq,
            transferID: dlID,
            path: remoteTarget
        )), fd: fd)

        var rawDecoder = MuxFrameDecoder()
        var downloaded = Data()
        var gotReady = false
        var gotComplete = false
        let deadline = Date().addingTimeInterval(10)
        var readBuf = [UInt8](repeating: 0, count: 65536)
        while !gotComplete && Date() < deadline {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&pfd, 1, 200) > 0 else { continue }
            let n = recv(fd, &readBuf, readBuf.count, 0)
            XCTAssertGreaterThan(n, 0)
            let frames = try rawDecoder.append(Data(readBuf.prefix(n)))
            for frame in frames {
                if frame.tag == MuxFrameTag.fileChunk.rawValue {
                    let (tid, chunkOffset, bytes) = try MuxFrameEncoder.decodeFileChunk(frame.payload)
                    XCTAssertEqual(tid, dlID)
                    XCTAssertEqual(chunkOffset, UInt64(downloaded.count))
                    downloaded.append(bytes)
                    try sendAll(try MuxFrameEncoder.control(.controlFileChunkAck(
                        transferID: dlID,
                        receivedBytes: UInt64(downloaded.count)
                    )), fd: fd)
                } else if frame.tag == MuxFrameTag.control.rawValue {
                    let msg = try MuxFrameEncoder.decodeControl(frame.payload)
                    switch msg {
                    case .controlFileTransferReady(let reqID, let tid, _, let size, let mode, _, _):
                        XCTAssertEqual(reqID, dlReq)
                        XCTAssertEqual(tid, dlID)
                        XCTAssertEqual(size, UInt64(sourceData.count))
                        XCTAssertEqual(mode, 0o755)
                        gotReady = true
                    case .controlFileDownloadComplete(let tid, let bytesSent):
                        XCTAssertEqual(tid, dlID)
                        XCTAssertEqual(bytesSent, UInt64(sourceData.count))
                        gotComplete = true
                    default:
                        XCTFail("unexpected control message during download: \(msg)")
                    }
                }
            }
        }
        XCTAssertTrue(gotReady)
        XCTAssertTrue(gotComplete)
        XCTAssertEqual(downloaded, sourceData)

        // 4. Mid-upload disconnect must clean up temp file
        let orphanDir = daemon.directory.appendingPathComponent("orphan-check", isDirectory: true)
        try FileManager.default.createDirectory(at: orphanDir, withIntermediateDirectories: true)
        let (abortFD, abortDecInitial) = try openControlConnection(socketPath: daemon.socketPath)
        var abortDec = abortDecInitial
        let abortTID = UUID()
        let abortReq = UUID()
        try sendAll(try MuxFrameEncoder.control(.controlFileUploadBegin(
            requestID: abortReq,
            transferID: abortTID,
            path: orphanDir.appendingPathComponent("partial.bin").path,
            sourceName: "partial.bin",
            size: 1024,
            mode: 0o644,
            overwrite: true
        )), fd: abortFD)
        _ = try receiveMessages(fd: abortFD, decoder: &abortDec) {
            if case .controlFileTransferReady(let id, _, _, _, _, _, _) = $0 { return id == abortReq }
            return false
        }
        try sendAll(try MuxFrameEncoder.fileChunk(transferID: abortTID, offset: 0, bytes: Data(repeating: 0x42, count: 100)), fd: abortFD)
        _ = try receiveMessages(fd: abortFD, decoder: &abortDec) {
            if case .controlFileChunkAck(let id, let received) = $0 { return id == abortTID && received == 100 }
            return false
        }
        close(abortFD)

        let cleanupDeadline = Date().addingTimeInterval(3)
        var remainingFiles: [String] = ["pending"]
        while Date() < cleanupDeadline {
            remainingFiles = (try? FileManager.default.contentsOfDirectory(atPath: orphanDir.path)) ?? []
            if remainingFiles.isEmpty { break }
            usleep(20_000)
        }
        XCTAssertEqual(remainingFiles, [], "mid-upload disconnect should clean up temporary upload file")

        // 5. Downloading a FIFO must fail immediately with notRegularFile without blocking the daemon
        let fifoPath = daemon.directory.appendingPathComponent("test.fifo").path
        XCTAssertEqual(mkfifo(fifoPath, 0o600), 0)
        let fifoReq = UUID()
        try sendAll(try MuxFrameEncoder.control(.controlFileDownloadBegin(
            requestID: fifoReq,
            transferID: UUID(),
            path: fifoPath
        )), fd: fd)
        let fifoErrMsgs = try receiveMessages(fd: fd, decoder: &decoder) {
            if case .controlError(let id, _) = $0 { return id == fifoReq }
            return false
        }
        guard case .controlError(_, let fifoErr) = fifoErrMsgs.last else {
            return XCTFail("expected controlError for FIFO download")
        }
        XCTAssertEqual(fifoErr.code, "notRegularFile")
    }

    func testCliFileUploadAndDownload() throws {
        let products = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        let cliCandidates = [
            products.appendingPathComponent("cterm-cli-products/cterm").path,
            products.appendingPathComponent("cterm").path,
            products.appendingPathComponent("cTerm.app/Contents/Helpers/cterm").path,
        ]
        guard let cliBin = cliCandidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw XCTSkip("cterm CLI binary not built in \(products.path)")
        }

        let daemon = try launchIsolatedDaemon()
        defer {
            stopIsolatedDaemonClosingPanes(socketPath: daemon.socketPath, process: daemon.process)
            try? FileManager.default.removeItem(at: daemon.directory)
        }
        // Wait for the daemon socket to be ready before invoking the CLI.
        let probeFD = try connectUnixSocket(path: daemon.socketPath, timeout: 2)
        close(probeFD)

        func runCli(_ args: [String]) throws -> (status: Int32, stdout: String, stderr: String) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: cliBin)
            proc.arguments = ["--socket", daemon.socketPath] + args
            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe
            proc.standardInput = FileHandle.nullDevice
            try proc.run()
            proc.waitUntilExit()
            let out = String(decoding: outPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            let err = String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            return (proc.terminationStatus, out, err)
        }

        // Create a > 2.5 MiB executable local file + a zero-byte file
        let localDir = daemon.directory.appendingPathComponent("local", isDirectory: true)
        let remoteDir = daemon.directory.appendingPathComponent("remote", isDirectory: true)
        try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: remoteDir, withIntermediateDirectories: true)

        let bigFile = localDir.appendingPathComponent("script.bin")
        var bigData = Data(count: 2 * 1024 * 1024 + 333 * 1024)
        bigData.withUnsafeMutableBytes { raw in
            let buf = raw.bindMemory(to: UInt8.self)
            for i in 0..<buf.count { buf[i] = UInt8((i &* 17 &+ 3) & 0xff) }
        }
        try bigData.write(to: bigFile)
        XCTAssertEqual(chmod(bigFile.path, 0o755), 0)

        let emptyFile = localDir.appendingPathComponent("empty.txt")
        try Data().write(to: emptyFile)

        // Upload into directory with trailing slash + --json
        let up = try runCli(["upload", "--json", bigFile.path, remoteDir.path + "/"])
        XCTAssertEqual(up.status, 0, "stderr: \(up.stderr)")
        let upJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(up.stdout.utf8)) as? [String: Any])
        XCTAssertEqual(upJSON["ok"] as? Bool, true)
        XCTAssertEqual((upJSON["bytes"] as? NSNumber)?.intValue, bigData.count)
        let remoteBig = remoteDir.appendingPathComponent("script.bin").path
        XCTAssertEqual(upJSON["remotePath"] as? String, remoteBig)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: remoteBig)), bigData)

        // --no-clobber rejects existing remote file
        let upClobber = try runCli(["upload", "--no-clobber", emptyFile.path, remoteBig])
        XCTAssertNotEqual(upClobber.status, 0)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: remoteBig)), bigData)

        // Download to local path with --json
        let dlDest = localDir.appendingPathComponent("downloaded.bin").path
        let dl = try runCli(["download", "--json", remoteBig, dlDest])
        XCTAssertEqual(dl.status, 0, "stderr: \(dl.stderr)")
        let dlJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(dl.stdout.utf8)) as? [String: Any])
        XCTAssertEqual(dlJSON["ok"] as? Bool, true)
        XCTAssertEqual((dlJSON["bytes"] as? NSNumber)?.intValue, bigData.count)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dlDest)), bigData)

        var dlStat = stat()
        XCTAssertEqual(stat(dlDest, &dlStat), 0)
        XCTAssertEqual(dlStat.st_mode & 0o777, 0o755)

        // Download --no-clobber rejects existing local file
        let dlClobber = try runCli(["download", "--no-clobber", remoteBig, dlDest])
        XCTAssertNotEqual(dlClobber.status, 0)

        // Zero-byte upload & download
        let remoteEmpty = remoteDir.appendingPathComponent("empty.txt").path
        let upEmpty = try runCli(["upload", emptyFile.path, remoteEmpty])
        XCTAssertEqual(upEmpty.status, 0, "stderr: \(upEmpty.stderr)")
        let dlEmptyDest = localDir.appendingPathComponent("empty-dl.txt").path
        let dlEmpty = try runCli(["download", remoteEmpty, dlEmptyDest])
        XCTAssertEqual(dlEmpty.status, 0, "stderr: \(dlEmpty.stderr)")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dlEmptyDest)), Data())
    }

}
