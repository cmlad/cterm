#if canImport(Darwin)
import Darwin
#elseif canImport(Musl)
import CMuxProcess
import Dispatch
import Musl
#else
import CMuxProcess
import Dispatch
import Glibc
#endif
import Foundation

#if canImport(Darwin)
private let handleStreamSocketType: Int32 = SOCK_STREAM
private func handleDisableSigPipe(_ fd: Int32) {
    var one: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one)))
}
private func handleSocketSend(_ fd: Int32, _ pointer: UnsafeRawPointer?, _ length: Int) -> Int {
    Darwin.send(fd, pointer, length, 0)
}
#elseif canImport(Musl)
private let handleStreamSocketType: Int32 = SOCK_STREAM
private func handleDisableSigPipe(_ fd: Int32) {}
private func handleSocketSend(_ fd: Int32, _ pointer: UnsafeRawPointer?, _ length: Int) -> Int {
    Musl.send(fd, pointer, length, Int32(MSG_NOSIGNAL))
}
#else
private let handleStreamSocketType: Int32 = Int32(SOCK_STREAM.rawValue)
private func handleDisableSigPipe(_ fd: Int32) {}
private func handleSocketSend(_ fd: Int32, _ pointer: UnsafeRawPointer?, _ length: Int) -> Int {
    Glibc.send(fd, pointer, length, Int32(MSG_NOSIGNAL))
}
#endif

// MARK: - Blocking Unix Socket Helpers (for off-queue stage / adopt / orphan cleanup)

private enum HolderBlockingIO {
    enum ConnectOutcome {
        case connected(Int32)
        case dead(Int32)       // ENOENT or ECONNREFUSED
        case failed(Int32)
    }

    static func connect(path: String, deadline: DispatchTime = .now() + .seconds(2)) -> ConnectOutcome {
        let fd = socket(AF_UNIX, handleStreamSocketType, 0)
        guard fd >= 0 else { return .failed(errno) }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        handleDisableSigPipe(fd)
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8CString)
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            close(fd)
            return .failed(ENAMETOOLONG)
        }
        withUnsafeMutablePointer(to: &address.sun_path) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: bytes.count) { destination in
                for (index, byte) in bytes.enumerated() { destination[index] = byte }
            }
        }
        let pathOffset = MemoryLayout<sockaddr_un>.offset(of: \.sun_path) ?? MemoryLayout<sa_family_t>.size
        let length = socklen_t(pathOffset + bytes.count)
        while true {
            let rc = withUnsafePointer(to: address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    DarwinOrPosixConnect(fd, $0, length)
                }
            }
            if rc == 0 {
                return .connected(fd)
            }
            let err = errno
            if err == EINTR { continue }
            if err == EAGAIN {
                // Nonblocking AF_UNIX returns EAGAIN when the listener backlog is saturated;
                // retry until `deadline` rather than polling an unconnected socket.
                guard remainingMs(until: deadline) > 0 else {
                    close(fd)
                    return .failed(ETIMEDOUT)
                }
                usleep(5_000)
                continue
            }
            if err == EINPROGRESS {
                while true {
                    let remaining = remainingMs(until: deadline)
                    guard remaining > 0 else {
                        close(fd)
                        return .failed(ETIMEDOUT)
                    }
                    var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    let ready = poll(&pfd, 1, remaining)
                    if ready < 0 {
                        if errno == EINTR { continue }
                        let pollErr = errno
                        close(fd)
                        return .failed(pollErr)
                    }
                    if ready == 0 {
                        close(fd)
                        return .failed(ETIMEDOUT)
                    }
                    var soErr: Int32 = 0
                    var soLen = socklen_t(MemoryLayout<Int32>.size)
                    if getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &soLen) != 0 {
                        let gErr = errno
                        close(fd)
                        return .failed(gErr)
                    }
                    if soErr == 0 {
                        return .connected(fd)
                    }
                    close(fd)
                    if soErr == ENOENT || soErr == ECONNREFUSED {
                        return .dead(soErr)
                    }
                    return .failed(soErr)
                }
            }
            close(fd)
            if err == ENOENT || err == ECONNREFUSED {
                return .dead(err)
            }
            return .failed(err)
        }
    }

    private static func DarwinOrPosixConnect(
        _ fd: Int32,
        _ addr: UnsafePointer<sockaddr>,
        _ len: socklen_t
    ) -> Int32 {
        #if canImport(Darwin)
        Darwin.connect(fd, addr, len)
        #elseif canImport(Musl)
        Musl.connect(fd, addr, len)
        #else
        Glibc.connect(fd, addr, len)
        #endif
    }

    static func remainingMs(until deadline: DispatchTime) -> Int32 {
        let now = DispatchTime.now().uptimeNanoseconds
        let target = deadline.uptimeNanoseconds
        guard target > now else { return 0 }
        let ms = (target - now) / 1_000_000
        return Int32(min(UInt64(Int32.max), max(1, ms)))
    }

    static func writeAll(_ fd: Int32, data: Data, deadline: DispatchTime) -> Bool {
        var offset = 0
        return data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            while offset < data.count {
                let written = handleSocketSend(fd, base.advanced(by: offset), data.count - offset)
                if written > 0 {
                    offset += written
                    continue
                }
                if written < 0, errno == EINTR { continue }
                if written < 0, errno == EAGAIN || errno == EWOULDBLOCK {
                    let ms = remainingMs(until: deadline)
                    if ms <= 0 { return false }
                    var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    let ready = poll(&pfd, 1, ms)
                    if ready <= 0 { return false }
                    continue
                }
                return false
            }
            return true
        }
    }

    static func sendTerminateAndClose(_ fd: Int32) {
        if let frame = try? MuxHolderFrameCodec.encodeCommand(.terminate) {
            _ = writeAll(fd, data: frame, deadline: .now() + .milliseconds(50))
        }
        _ = shutdown(fd, Int32(SHUT_WR))
        close(fd)
    }

    static func readNextEvent(
        _ fd: Int32,
        decoder: inout MuxFrameDecoder,
        pendingFrames: inout [MuxFrame],
        deadline: DispatchTime
    ) -> Result<MuxHolderEvent, Error> {
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            while !pendingFrames.isEmpty {
                let frame = pendingFrames.removeFirst()
                guard frame.tag == MuxHolderFrameTag.control.rawValue else { continue }
                do {
                    return .success(try MuxHolderFrameCodec.decodeEvent(frame.payload))
                } catch {
                    return .failure(error)
                }
            }
            let ms = remainingMs(until: deadline)
            if ms <= 0 {
                return .failure(MuxPaneHandle.HandleError.timeout)
            }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, ms)
            if ready < 0 {
                if errno == EINTR { continue }
                return .failure(MuxServer.ServerError.socket(errno))
            }
            if ready == 0 {
                return .failure(MuxPaneHandle.HandleError.timeout)
            }
            let n = recv(fd, &buffer, buffer.count, 0)
            if n > 0 {
                do {
                    pendingFrames.append(contentsOf: try decoder.append(Data(bytes: buffer, count: n)))
                } catch {
                    return .failure(error)
                }
            } else if n == 0 {
                return .failure(MuxPaneHandle.HandleError.disconnected)
            } else if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK {
                continue
            } else {
                return .failure(MuxServer.ServerError.socket(errno))
            }
        }
    }

    struct HelloResponse {
        let protocolVersion: Int
        let paneID: MuxPaneID?
        let endpointPath: String?
        let workspaceInstance: UUID?
        let staged: Bool
        let state: MuxHolderPaneState?
        let build: String
    }

    static func performHello(
        fd: Int32,
        endpointPath: String,
        decoder: inout MuxFrameDecoder,
        pendingFrames: inout [MuxFrame],
        deadline: DispatchTime
    ) -> Result<HelloResponse, Error> {
        do {
            let hello = try MuxHolderFrameCodec.encodeCommand(.hello(
                protocolVersion: MuxHolderProtocolVersion.current,
                minVersion: MuxHolderProtocolVersion.minSupported,
                endpointPath: endpointPath
            ))
            guard writeAll(fd, data: hello, deadline: deadline) else {
                return .failure(MuxPaneHandle.HandleError.timeout)
            }
        } catch {
            return .failure(error)
        }
        switch readNextEvent(fd, decoder: &decoder, pendingFrames: &pendingFrames, deadline: deadline) {
        case .success(.helloAck(let proto, let paneID, let ep, let wsInstance, let staged, let state, let build)):
            return .success(HelloResponse(
                protocolVersion: proto,
                paneID: paneID,
                endpointPath: ep,
                workspaceInstance: wsInstance,
                staged: staged,
                state: state,
                build: build
            ))
        case .success(.helloRejected(let reason)):
            return .failure(MuxPaneHandle.HandleError.incompatible(reason))
        case .success:
            return .failure(MuxPaneHandle.HandleError.protocolError("unexpected event during holder hello"))
        case .failure(let error):
            return .failure(error)
        }
    }

    static func performHelloTerminateAndClose(fd: Int32, endpointPath: String) {
        var decoder = MuxFrameDecoder()
        var pending: [MuxFrame] = []
        _ = performHello(
            fd: fd,
            endpointPath: endpointPath,
            decoder: &decoder,
            pendingFrames: &pending,
            deadline: DispatchTime.now() + .milliseconds(500)
        )
        sendTerminateAndClose(fd)
    }
}

// MARK: - Staging Operation

nonisolated final class MuxPaneStagingOperation: @unchecked Sendable {
    private let lock = NSLock()
    private let socketPath: String
    private let endpointPath: String
    private var cancelled = false
    private var handedOff = false
    private var completedOnCoordinator = false
    private var connectedFD: Int32 = -1

    init(socketPath: String, endpointPath: String) {
        self.socketPath = socketPath
        self.endpointPath = endpointPath
    }

    func cancel() {
        lock.lock()
        cancelled = true
        // Hold `lock` across `shutdown` so `takeFD()` cannot hand off and close the FD
        // concurrently (preventing `shutdown` on a recycled descriptor).
        if connectedFD >= 0 {
            _ = shutdown(connectedFD, Int32(SHUT_RDWR))
        }
        let needsDirectTerminate = handedOff && !completedOnCoordinator
        lock.unlock()
        if needsDirectTerminate {
            // Shutdown raced after `takeFD()` and before `queue.async` registered the handle;
            // terminate the holder directly so it cannot leak.
            if case .connected(let termFD) = HolderBlockingIO.connect(
                path: socketPath,
                deadline: .now() + .milliseconds(300)
            ) {
                HolderBlockingIO.performHelloTerminateAndClose(fd: termFD, endpointPath: endpointPath)
            }
        }
    }

    fileprivate var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    fileprivate func attachFD(_ fd: Int32, endpointPath: String) -> Bool {
        lock.lock()
        if cancelled {
            lock.unlock()
            HolderBlockingIO.performHelloTerminateAndClose(fd: fd, endpointPath: endpointPath)
            return false
        }
        connectedFD = fd
        lock.unlock()
        return true
    }

    fileprivate func takeFD(handoff: Bool = true) -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        let fd = connectedFD
        connectedFD = -1
        if fd >= 0 && handoff { handedOff = true }
        return fd
    }

    fileprivate func completeOnCoordinator() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        completedOnCoordinator = true
        return !cancelled
    }
}

// MARK: - Coordinator Pane Handle

nonisolated final class MuxPaneHandle: @unchecked Sendable {
    enum LinkState: Equatable, Sendable {
        case connected
        case reconnecting
        case dead
        case terminated
    }

    enum HandleError: LocalizedError {
        case timeout
        case disconnected
        case cancelled
        case incompatible(String)
        case stageFailed(String)
        case protocolError(String)
        case rpcFailed(String)

        var errorDescription: String? {
            switch self {
            case .timeout: "timed out waiting for pane holder"
            case .disconnected: "pane holder disconnected"
            case .cancelled: "pane staging was cancelled"
            case .incompatible(let reason): "incompatible pane holder: \(reason)"
            case .stageFailed(let message): message
            case .protocolError(let message): "pane holder protocol error: \(message)"
            case .rpcFailed(let message): message
            }
        }
    }

    enum AdoptResult {
        case adopted(MuxPaneHandle)
        case dead
        case incompatible(String)
        case transientFailure(String)
    }

    struct SnapshotResult {
        let size: MuxPaneSize
        let metadata: MuxProcessMetadata
        let exitStatus: Int32?
        let shouldRetainInViewerOnExit: Bool
        let checkpointFD: Int32
        let hasLegacyTsp: Bool
    }

    struct ReadScreenResult {
        let data: Data
        let rows: UInt16
        let columns: UInt16
        let scrollbackRows: Int
        let exitedStatus: Int32?
    }

    struct ReadScreenError: Error, Sendable {
        let code: String
        let message: String
    }

    struct SubscribeBoundaryResult {
        let state: MuxHolderPaneState
        let screenData: Data?
    }

    private struct PendingClipboardAssembly {
        let request: MuxClipboardRequest
        var payloads: [Int: Data] = [:]
        var finishedIndices: Set<Int> = []
        var totalBytes = 0

        var expectedNonEmptyCount: Int {
            request.contents.filter { $0.byteCount > 0 }.count
        }
    }

    private struct PendingTspAssembly {
        var header: MuxTspApplied
        let kind: MuxHolderTspKind
        let hasTspState: Bool
        let chatSurfaceInfo: MuxHolderChatSurfaceInfo?
        let clearChatSurface: Bool?
        var payload: Data
    }

    private struct PendingLazyTransfer {
        var completed: [MuxTspApplied] = []
        var current: MuxTspApplied?
        var currentPayload = Data()
        var totalBytes = 0
    }

    private struct PendingLegacyTspChunk {
        var current: MuxTspApplied?
        var payload = Data()
    }

    let id: MuxPaneID
    let endpointPath: String
    let socketPath: String
    let keepOpen: Bool
    let retainAfterExit: Bool
    var shouldRetainInViewerOnExit: Bool { keepOpen || retainAfterExit }

    private(set) var size: MuxPaneSize
    private(set) var metadata: MuxProcessMetadata
    private(set) var exitedStatus: Int32?
    private(set) var retainedTitle: String
    private(set) var ompSessionFile: String?
    private(set) var atPrompt: Bool
    private(set) var awaitingOutputAfterInput: Bool
    private(set) var outputSequence: UInt64
    private(set) var published: Bool
    private(set) var prePublishOverflowed: Bool
    private(set) var hasTspState: Bool
    private(set) var tspChatSurfaceInfo: (surfaceID: String, incarnation: UInt64, mainChildIDs: [String])?
    private(set) var retainedMemoryBytes: Int
    private(set) var holderBuild: String
    private(set) var childPID: pid_t?
    private(set) var linkState: LinkState = .connected

    private var lastReportedOutputAgeMs: Int
    private var lastOutputAgeRecordedNs: UInt64

    var lastOutputAgeMs: Int {
        let now = DispatchTime.now().uptimeNanoseconds
        let elapsedNs = now >= lastOutputAgeRecordedNs ? (now - lastOutputAgeRecordedNs) : 0
        let elapsedMs = Int(min(UInt64(Int.max / 2), elapsedNs / 1_000_000))
        return lastReportedOutputAgeMs + elapsedMs
    }

    private let queue: DispatchQueue
    private var fd: Int32
    private var decoder: MuxFrameDecoder
    private var initialFrames: [MuxFrame]
    private final class SocketCancelTracker: @unchecked Sendable {
        let fd: Int32
        var remaining = 2
        var onClosed: (() -> Void)?
        init(fd: Int32) { self.fd = fd }
    }

    private var readSource: DispatchSourceRead?
    private var writeSource: DispatchSourceWrite?
    private var socketCancelTracker: SocketCancelTracker?
    private var writeArmed = false
    private var outbound: [Data] = []
    private var outboundIndex = 0
    private var outboundOffset = 0
    private var outboundBytes = 0
    private var receivedFDs: [Int32] = []
    private var sourcesAttached = false
    private var exitEmitted = false

    // Chunk reassemblers
    private var pendingTsp: [UUID: PendingTspAssembly] = [:]
    private var pendingClipboard: [UUID: PendingClipboardAssembly] = [:]
    private var pendingScreens: [UUID: Data] = [:]
    private var pendingPrePublish: [UUID: (replay: ((Data) -> Void)?, onComplete: (() -> Void)?)] = [:]
    private var pendingLazyTransfers: [UUID: PendingLazyTransfer] = [:]
    private var pendingLegacyTspChunks: [UUID: PendingLegacyTspChunk] = [:]

    // Pending RPC completions
    private var pendingControlSends: [UUID: (Result<(status: String, outputSequence: UInt64?), Error>) -> Void] = [:]
    private var pendingReadScreens: [UUID: (Result<ReadScreenResult, ReadScreenError>) -> Void] = [:]
    private var pendingSubscribeBoundaries: [UUID: (Result<SubscribeBoundaryResult, Error>) -> Void] = [:]
    private var pendingSnapshots: [UUID: (Result<SnapshotResult, Error>) -> Void] = [:]
    private var pendingLegacyTspNext: [UUID: (Result<MuxTspApplied?, Error>) -> Void] = [:]
    private var pendingLazyHeaders: [UUID: (Result<(updates: [MuxTspApplied], chatSurfaceID: String?, chatIncarnation: UInt64?, addedSentBlobIDs: [String], capturedThroughSequence: UInt64?), Error>) -> Void] = [:]
    private var pendingLazyChildren: [UUID: (Result<(updates: [MuxTspApplied], encodedBytes: Int, addedSentBlobIDs: [String], capturedThroughSequence: UInt64?)?, Error>) -> Void] = [:]
    private var pendingLazyBlobs: [UUID: (Result<(updates: [MuxTspApplied], addedSentBlobIDs: [String]), Error>) -> Void] = [:]
    private var pendingTopLevelChildIDs: [UUID: (Result<String?, Error>) -> Void] = [:]
    private var pendingSearches: [UUID: (Result<(total: Int, hits: [MuxTspSearchHit]), Error>) -> Void] = [:]

    // Coordinator callbacks
    var onDisplay: ((MuxPaneID, Data) -> Void)?
    var onPtyOutput: ((MuxPaneID, Data) -> Void)?
    var onPromptStart: ((MuxPaneID) -> Void)?
    var onNonEchoOutput: ((MuxPaneID, UInt64) -> Void)?
    var onTspApplied: ((MuxTspApplied, MuxHolderTspKind) -> Void)?
    var onClipboardRequest: ((MuxClipboardRequest, [Data]) -> Void)?
    var onExit: ((MuxPaneID, Int32) -> Void)?
    var onNotification: ((MuxPaneID, String, String) -> Void)?
    var onNeedsResync: ((MuxPaneID) -> Void)?
    var onMetadataChanged: ((MuxPaneID, MuxProcessMetadata) -> Void)?
    var onInputRejected: ((MuxPaneID, UInt64, String) -> Void)?
    var onHolderReconnected: ((MuxPaneID) -> Void)?
    var onHolderDead: ((MuxPaneID, Int32) -> Void)?

    private init(
        endpointPath: String,
        socketPath: String,
        fd: Int32,
        decoder: MuxFrameDecoder,
        initialFrames: [MuxFrame],
        state: MuxHolderPaneState,
        holderBuild: String,
        queue: DispatchQueue
    ) {
        self.id = state.paneID
        self.endpointPath = endpointPath
        self.socketPath = socketPath
        self.keepOpen = state.keepOpen
        self.retainAfterExit = state.retainAfterExit
        self.size = state.size
        self.metadata = state.metadata
        self.exitedStatus = state.exitedStatus
        self.retainedTitle = state.retainedTitle
        self.ompSessionFile = state.ompSessionFile
        self.atPrompt = state.atPrompt
        self.awaitingOutputAfterInput = state.awaitingOutputAfterInput
        self.outputSequence = state.outputSequence
        self.published = state.published
        self.prePublishOverflowed = state.prePublishOverflowed
        self.hasTspState = state.hasTspState
        self.tspChatSurfaceInfo = state.tspChatSurfaceInfo.map {
            ($0.surfaceID, $0.incarnation, $0.mainChildIDs)
        }
        self.retainedMemoryBytes = state.retainedMemoryBytes
        self.holderBuild = holderBuild
        self.childPID = state.childPID
        self.lastReportedOutputAgeMs = state.lastOutputAgeMs
        self.lastOutputAgeRecordedNs = DispatchTime.now().uptimeNanoseconds
        self.queue = queue
        self.fd = fd
        self.decoder = decoder
        self.initialFrames = initialFrames
        if state.exitedStatus != nil && state.published {
            self.exitEmitted = true
        }
    }

    // MARK: - Static Lifecycle (Stage / Adopt / Orphan Cleanup)

    static func stage(
        executablePath: String,
        endpointPath: String,
        workspaceInstance: UUID,
        socketPath: String,
        launch: MuxPaneLaunch,
        inheritedWorkingDirectory: String?,
        programVersion: String,
        muxSocketPath: String?,
        capturePrePublish: Bool = false,
        retainAfterExit: Bool = false,
        queue: DispatchQueue,
        completion: @escaping @Sendable (Result<MuxPaneHandle, Error>) -> Void
    ) -> MuxPaneStagingOperation {
        let operation = MuxPaneStagingOperation(socketPath: socketPath, endpointPath: endpointPath)
        let stageRequest = MuxHolderStageRequest(
            paneID: launch.paneID,
            endpointPath: endpointPath,
            workspaceInstance: workspaceInstance,
            launch: launch,
            inheritedWorkingDirectory: inheritedWorkingDirectory,
            programVersion: programVersion,
            muxSocketPath: muxSocketPath,
            capturePrePublish: capturePrePublish,
            retainAfterExit: retainAfterExit
        )
        DispatchQueue.global(qos: .userInitiated).async {
            // Never spawn or send `.terminate` against an already-active holder socket (e.g. pane ID reuse).
            if case .connected(let existingFD) = HolderBlockingIO.connect(path: socketPath) {
                close(existingFD)
                queue.async {
                    completion(.failure(HandleError.stageFailed("pane holder socket is already active")))
                }
                return
            }

            var spawnedPID: pid_t = 0
            let spawnErr = cterm_spawn_detached_mux_holder(executablePath, socketPath, &spawnedPID)
            guard spawnErr == 0 else {
                queue.async { completion(.failure(MuxServer.ServerError.socket(spawnErr))) }
                return
            }

            let connectDeadline = DispatchTime.now() + .seconds(3)
            var connectedFD: Int32 = -1
            while DispatchTime.now() < connectDeadline {
                if operation.isCancelled {
                    // Brief probe (200ms) so if the holder binds quickly we terminate it immediately
                    // rather than waiting for its 10s un-staged timeout.
                    let cancelDeadline = DispatchTime.now() + .milliseconds(200)
                    while DispatchTime.now() < cancelDeadline {
                        if case .connected(let fd) = HolderBlockingIO.connect(path: socketPath) {
                            HolderBlockingIO.performHelloTerminateAndClose(fd: fd, endpointPath: endpointPath)
                            break
                        }
                        usleep(10_000)
                    }
                    queue.async { completion(.failure(HandleError.cancelled)) }
                    return
                }
                switch HolderBlockingIO.connect(path: socketPath) {
                case .connected(let fd):
                    connectedFD = fd
                case .dead:
                    usleep(10_000)
                case .failed(let err):
                    queue.async { completion(.failure(MuxServer.ServerError.socket(err))) }
                    return
                }
                if connectedFD >= 0 { break }
            }
            guard connectedFD >= 0 else {
                queue.async { completion(.failure(HandleError.timeout)) }
                return
            }
            guard operation.attachFD(connectedFD, endpointPath: endpointPath) else {
                queue.async { completion(.failure(HandleError.cancelled)) }
                return
            }

            let handshakeDeadline = DispatchTime.now() + .seconds(5)
            var decoder = MuxFrameDecoder()
            var pendingFrames: [MuxFrame] = []
            let helloResult = HolderBlockingIO.performHello(
                fd: connectedFD,
                endpointPath: endpointPath,
                decoder: &decoder,
                pendingFrames: &pendingFrames,
                deadline: handshakeDeadline
            )
            let hello: HolderBlockingIO.HelloResponse
            switch helloResult {
            case .success(let response):
                if response.staged {
                    // Connected to an already-staged holder (race with an existing live pane);
                    // close without terminating it (and without marking `handedOff`).
                    let fd = operation.takeFD(handoff: false)
                    if fd >= 0 { close(fd) }
                    queue.async {
                        completion(.failure(HandleError.stageFailed("pane holder is already staged")))
                    }
                    return
                }
                hello = response
            case .failure(let error):
                let fd = operation.takeFD(handoff: false)
                if fd >= 0 { HolderBlockingIO.sendTerminateAndClose(fd) }
                queue.async { completion(.failure(error)) }
                return
            }

            do {
                let stageFrame = try MuxHolderFrameCodec.encodeCommand(.stage(stageRequest))
                guard HolderBlockingIO.writeAll(connectedFD, data: stageFrame, deadline: handshakeDeadline) else {
                    throw HandleError.timeout
                }
            } catch {
                let fd = operation.takeFD()
                if fd >= 0 { HolderBlockingIO.sendTerminateAndClose(fd) }
                queue.async { completion(.failure(error)) }
                return
            }

            let stageEvent = HolderBlockingIO.readNextEvent(
                connectedFD,
                decoder: &decoder,
                pendingFrames: &pendingFrames,
                deadline: handshakeDeadline
            )
            let finalFD = operation.takeFD()
            if operation.isCancelled {
                if finalFD >= 0 { close(finalFD) }
                // Connect fresh to terminate the holder cleanly since `cancel()` shut down `finalFD`.
                if case .connected(let termFD) = HolderBlockingIO.connect(path: socketPath) {
                    var termDec = MuxFrameDecoder()
                    var termPending: [MuxFrame] = []
                    if case .success = HolderBlockingIO.performHello(
                        fd: termFD,
                        endpointPath: endpointPath,
                        decoder: &termDec,
                        pendingFrames: &termPending,
                        deadline: .now() + .milliseconds(500)
                    ) {
                        HolderBlockingIO.sendTerminateAndClose(termFD)
                    } else {
                        close(termFD)
                    }
                }
                queue.async { completion(.failure(HandleError.cancelled)) }
                return
            }
            guard finalFD >= 0 else {
                queue.async { completion(.failure(HandleError.cancelled)) }
                return
            }
            switch stageEvent {
            case .success(.stageResult(let ok, let errorMessage, let state)):
                guard ok, let state else {
                    HolderBlockingIO.sendTerminateAndClose(finalFD)
                    queue.async {
                        completion(.failure(HandleError.stageFailed(errorMessage ?? "pane stage failed")))
                    }
                    return
                }
                let handle = MuxPaneHandle(
                    endpointPath: endpointPath,
                    socketPath: socketPath,
                    fd: finalFD,
                    decoder: decoder,
                    initialFrames: pendingFrames,
                    state: state,
                    holderBuild: hello.build,
                    queue: queue
                )
                queue.async {
                    guard operation.completeOnCoordinator() else {
                        handle.terminate()
                        completion(.failure(HandleError.cancelled))
                        return
                    }
                    handle.attachSources()
                    completion(.success(handle))
                }
            case .success:
                HolderBlockingIO.sendTerminateAndClose(finalFD)
                queue.async {
                    completion(.failure(HandleError.protocolError("unexpected response to stage")))
                }
            case .failure(let error):
                HolderBlockingIO.sendTerminateAndClose(finalFD)
                queue.async { completion(.failure(error)) }
            }
        }
        return operation
    }

    static func adopt(
        paneID: MuxPaneID,
        endpointPath: String,
        socketPath: String,
        queue: DispatchQueue,
        deadline: DispatchTime
    ) -> AdoptResult {
        let fd: Int32
        switch HolderBlockingIO.connect(path: socketPath) {
        case .connected(let connected):
            fd = connected
        case .dead:
            return .dead
        case .failed(let err):
            return .transientFailure("connect failed: \(String(cString: strerror(err)))")
        }

        var decoder = MuxFrameDecoder()
        var pendingFrames: [MuxFrame] = []
        switch HolderBlockingIO.performHello(
            fd: fd,
            endpointPath: endpointPath,
            decoder: &decoder,
            pendingFrames: &pendingFrames,
            deadline: deadline
        ) {
        case .success(let hello):
            guard hello.staged, let state = hello.state, state.paneID == paneID else {
                close(fd)
                return .incompatible("holder for \(paneID.rawValue.uuidString) is unstaged or mismatched")
            }
            let handle = MuxPaneHandle(
                endpointPath: endpointPath,
                socketPath: socketPath,
                fd: fd,
                decoder: decoder,
                initialFrames: pendingFrames,
                state: state,
                holderBuild: hello.build,
                queue: queue
            )
            return .adopted(handle)
        case .failure(HandleError.incompatible(let reason)):
            close(fd)
            return .incompatible(reason)
        case .failure(let error):
            close(fd)
            return .transientFailure(error.localizedDescription)
        }
    }

    static func terminateOrphanIfOwned(
        socketPath: String,
        expectedEndpointPath: String,
        expectedWorkspaceInstance: UUID,
        expectedPaneID: MuxPaneID,
        deadline: DispatchTime
    ) {
        let fd: Int32
        switch HolderBlockingIO.connect(path: socketPath) {
        case .connected(let connected):
            fd = connected
        case .dead(let err):
            if err == ECONNREFUSED { _ = unlink(socketPath) }
            return
        case .failed:
            return
        }

        var decoder = MuxFrameDecoder()
        var pendingFrames: [MuxFrame] = []
        let canonicalExpected = (expectedEndpointPath as NSString).standardizingPath
        switch HolderBlockingIO.performHello(
            fd: fd,
            endpointPath: canonicalExpected,
            decoder: &decoder,
            pendingFrames: &pendingFrames,
            deadline: deadline
        ) {
        case .success(let hello):
            let endpointMatches = hello.endpointPath == nil || hello.endpointPath == canonicalExpected
            let paneMatches = hello.paneID == nil || hello.paneID == expectedPaneID
            // Never kill a staged holder belonging to a different workspace instance
            // (e.g. an unadopted live holder that survived a missing-state startup).
            let instanceMatches = !hello.staged || hello.workspaceInstance == expectedWorkspaceInstance
            if endpointMatches && paneMatches && instanceMatches {
                HolderBlockingIO.sendTerminateAndClose(fd)
            } else {
                close(fd)
            }
        case .failure:
            close(fd)
        }
    }

    static func unlinkIfConfirmedDead(socketPath: String) {
        switch HolderBlockingIO.connect(path: socketPath) {
        case .connected(let fd):
            close(fd)
        case .dead(let err):
            if err == ECONNREFUSED { _ = unlink(socketPath) }
        case .failed:
            break
        }
    }

    // MARK: - Queue Attachment & Lifecycle

    func attachSources() {
        guard !sourcesAttached, fd >= 0, linkState == .connected else { return }
        sourcesAttached = true
        installSocketSources(for: fd)
        if !initialFrames.isEmpty {
            let frames = initialFrames
            initialFrames.removeAll(keepingCapacity: false)
            queue.async { [weak self] in
                guard let self, self.linkState == .connected else { return }
                for frame in frames {
                    self.handleFrame(frame)
                }
            }
        }
    }

    func disconnect() {
        guard linkState != .terminated else { return }
        linkState = .terminated
        teardownSocket()
        failAllPendingRPCs(HandleError.disconnected)
    }

    func terminate() {
        guard linkState != .terminated else { return }
        linkState = .terminated
        let currentFD = fd
        let atFrameBoundary = (outboundOffset == 0)
        let socketPath = self.socketPath
        let endpointPath = self.endpointPath
        let paneID = self.id

        // Fast-path: if connected at a clean frame boundary, attempt an immediate non-blocking
        // `.terminate` + SHUT_WR before cancelling DispatchSources (so the FD stays valid until
        // both cancel handlers run and close it safely).
        var sentFastPath = false
        if currentFD >= 0 && atFrameBoundary,
           let frame = try? MuxHolderFrameCodec.encodeCommand(.terminate) {
            let written: Int = frame.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return 0 }
                return handleSocketSend(currentFD, base, frame.count)
            }
            if written == frame.count {
                _ = shutdown(currentFD, Int32(SHUT_WR))
                sentFastPath = true
            } else {
                _ = shutdown(currentFD, Int32(SHUT_RDWR))
            }
        } else if currentFD >= 0 {
            _ = shutdown(currentFD, Int32(SHUT_RDWR))
        }

        let startFallbackTerminate: () -> Void = {
            DispatchQueue.global(qos: .userInitiated).async {
                let deadline = DispatchTime.now() + .seconds(2)
                let canonicalEndpoint = (endpointPath as NSString).standardizingPath
                while DispatchTime.now() < deadline {
                    switch HolderBlockingIO.connect(path: socketPath) {
                    case .connected(let freshFD):
                        var dec = MuxFrameDecoder()
                        var pending: [MuxFrame] = []
                        switch HolderBlockingIO.performHello(
                            fd: freshFD,
                            endpointPath: canonicalEndpoint,
                            decoder: &dec,
                            pendingFrames: &pending,
                            deadline: deadline
                        ) {
                        case .success(let hello):
                            if hello.paneID == nil || hello.paneID == paneID {
                                HolderBlockingIO.sendTerminateAndClose(freshFD)
                            } else {
                                close(freshFD)
                            }
                            return
                        case .failure:
                            close(freshFD)
                            usleep(50_000)
                        }
                    case .dead:
                        return
                    case .failed:
                        usleep(50_000)
                    }
                }
            }
        }

        teardownSocket(onClosed: sentFastPath ? nil : startFallbackTerminate)
        failAllPendingRPCs(HandleError.disconnected)
    }

    // MARK: - Coordinator-Facing Commands

    func publish(
        replayPrePublishTo: ((Data) -> Void)? = nil,
        onComplete: (() -> Void)? = nil
    ) {
        let requestID = UUID()
        pendingPrePublish[requestID] = (replay: replayPrePublishTo, onComplete: onComplete)
        sendCommand(.publish(requestID: requestID, replayPrePublish: replayPrePublishTo != nil))
    }

    func input(_ data: Data, queued: Bool = false, originatorID: UInt64 = 0) {
        guard linkState == .connected else {
            if !queued, originatorID != 0 {
                onInputRejected?(id, originatorID, "closed")
            }
            return
        }
        if !queued {
            // Preserve atomic accept/reject per client frame: send unqueued input as one frame
            // (every valid client `.paneInput` frame fits within `MuxLimits.frameBytes`).
            guard data.count <= MuxLimits.frameBytes - 9 else {
                if originatorID != 0 {
                    onInputRejected?(id, originatorID, "backpressured")
                }
                return
            }
            if let encoded = try? MuxHolderFrameCodec.encodeInput(originatorID: originatorID, bytes: data) {
                enqueueOutbound(encoded)
            }
            return
        }
        for chunk in MuxHolderFrameCodec.splitData(data) {
            if let encoded = try? MuxHolderFrameCodec.encodeRaw(tag: .inputQueued, bytes: chunk) {
                enqueueOutbound(encoded)
            }
        }
    }

    func interrupt(_ data: Data) {
        guard linkState == .connected, !data.isEmpty else { return }
        for chunk in MuxHolderFrameCodec.splitData(data) {
            if let encoded = try? MuxHolderFrameCodec.encodeRaw(tag: .interrupt, bytes: chunk) {
                enqueueOutbound(encoded)
            }
        }
    }

    func resize(_ newSize: MuxPaneSize) {
        size = newSize
        sendCommand(.resize(newSize))
    }

    func setFocus(_ focused: Bool) {
        sendCommand(.setFocus(focused))
    }

    func setVisibility(_ visible: Bool) {
        sendCommand(.setVisibility(visible))
    }

    func setPtyOutputEnabled(_ enabled: Bool) {
        sendCommand(.setPtyOutputEnabled(enabled))
    }

    func clear(_ kind: MuxClearKind) {
        sendCommand(.clear(kind))
    }

    func handleTspInteraction(_ interaction: MuxTspInteraction, queued: Bool) {
        sendCommand(.tspInteraction(interaction, queued: queued))
    }

    func tspRendered(_ rendered: MuxTspRendered) {
        sendCommand(.tspRendered(rendered))
    }

    func appendClipboardResponse(_ chunk: MuxClipboardChunk) {
        sendCommand(.clipboardChunk(chunk))
    }

    func completeClipboard(requestID: UUID, response: MuxClipboardResponse) {
        sendCommand(.clipboardResponse(response))
    }

    func denyClipboardRequests() {
        sendCommand(.denyClipboardRequests)
    }

    func refreshProcessMetadata() {
        sendCommand(.refreshMetadata)
    }

    func reclaimRetainedState(toward target: Int) {
        sendCommand(.reclaimRetained(toward: target))
    }

    // MARK: - Async RPCs

    func controlSend(
        _ data: Data,
        completion: @escaping (Result<(status: String, outputSequence: UInt64?), Error>) -> Void
    ) {
        guard linkState == .connected else {
            completion(.success((status: "closed", outputSequence: nil)))
            return
        }
        let requestID = UUID()
        pendingControlSends[requestID] = completion
        sendCommand(.controlSend(requestID: requestID, data: data))
    }

    func readScreen(
        format: MuxScreenFormat,
        scrollback: Bool,
        lines: Int?,
        completion: @escaping (Result<ReadScreenResult, ReadScreenError>) -> Void
    ) {
        guard linkState == .connected else {
            completion(.failure(ReadScreenError(code: "readScreen", message: "pane holder disconnected")))
            return
        }
        let requestID = UUID()
        pendingReadScreens[requestID] = completion
        sendCommand(.readScreen(requestID: requestID, format: format, scrollback: scrollback, lines: lines))
    }

    func controlSubscribeBoundary(
        includeScreen: Bool,
        completion: @escaping (Result<SubscribeBoundaryResult, Error>) -> Void
    ) {
        guard linkState == .connected else {
            completion(.failure(HandleError.disconnected))
            return
        }
        let requestID = UUID()
        pendingSubscribeBoundaries[requestID] = completion
        sendCommand(.controlSubscribeBoundary(requestID: requestID, includeScreen: includeScreen))
    }

    func requestSnapshot(
        snapshotID: UUID,
        includeLegacyTsp: Bool,
        completion: @escaping (Result<SnapshotResult, Error>) -> Void
    ) {
        guard linkState == .connected else {
            completion(.failure(HandleError.disconnected))
            return
        }
        pendingSnapshots[snapshotID] = completion
        sendCommand(.requestSnapshot(snapshotID: snapshotID, includeLegacyTsp: includeLegacyTsp))
    }

    func requestNextLegacyTsp(
        snapshotID: UUID,
        completion: @escaping (Result<MuxTspApplied?, Error>) -> Void
    ) {
        guard linkState == .connected else {
            completion(.failure(HandleError.disconnected))
            return
        }
        pendingLegacyTspNext[snapshotID] = completion
        sendCommand(.snapshotTspNext(snapshotID: snapshotID))
    }

    func cancelLegacyTsp(snapshotID: UUID) {
        pendingLegacyTspNext.removeValue(forKey: snapshotID)
        pendingLegacyTspChunks.removeValue(forKey: snapshotID)
        if linkState == .connected {
            sendCommand(.snapshotTspCancel(snapshotID: snapshotID))
        }
    }

    func tspLazyRestoreHeader(
        sentBlobIDs: Set<String>,
        completion: @escaping (Result<(updates: [MuxTspApplied], chatSurfaceID: String?, chatIncarnation: UInt64?, addedSentBlobIDs: [String], capturedThroughSequence: UInt64?), Error>) -> Void
    ) {
        guard linkState == .connected else {
            completion(.failure(HandleError.disconnected))
            return
        }
        let requestID = UUID()
        pendingLazyHeaders[requestID] = completion
        sendCommand(.tspLazyRestoreHeader(requestID: requestID, sentBlobIDs: Array(sentBlobIDs)))
    }

    func tspLazyRestoreMainChild(
        surfaceID: String,
        incarnation: UInt64,
        childID: String,
        beforeID: String?,
        sentBlobIDs: Set<String>,
        completion: @escaping (Result<(updates: [MuxTspApplied], encodedBytes: Int, addedSentBlobIDs: [String], capturedThroughSequence: UInt64?)?, Error>) -> Void
    ) {
        guard linkState == .connected else {
            completion(.failure(HandleError.disconnected))
            return
        }
        let requestID = UUID()
        pendingLazyChildren[requestID] = completion
        sendCommand(.tspLazyRestoreMainChild(
            requestID: requestID,
            surfaceID: surfaceID,
            incarnation: incarnation,
            childID: childID,
            beforeID: beforeID,
            sentBlobIDs: Array(sentBlobIDs)
        ))
    }

    func tspLazyBlobIfNeeded(
        blobID: String,
        loadedChatChildIDs: Set<String>,
        sentBlobIDs: Set<String>,
        completion: @escaping (Result<(updates: [MuxTspApplied], addedSentBlobIDs: [String]), Error>) -> Void
    ) {
        guard linkState == .connected else {
            completion(.failure(HandleError.disconnected))
            return
        }
        let requestID = UUID()
        pendingLazyBlobs[requestID] = completion
        sendCommand(.tspLazyBlobIfNeeded(
            requestID: requestID,
            blobID: blobID,
            loadedChatChildIDs: Array(loadedChatChildIDs),
            sentBlobIDs: Array(sentBlobIDs)
        ))
    }

    func tspLazyBlobUpdates(
        blobIDs: Set<String>,
        sentBlobIDs: Set<String>,
        completion: @escaping (Result<(updates: [MuxTspApplied], addedSentBlobIDs: [String]), Error>) -> Void
    ) {
        guard linkState == .connected else {
            completion(.failure(HandleError.disconnected))
            return
        }
        let requestID = UUID()
        pendingLazyBlobs[requestID] = completion
        sendCommand(.tspLazyBlobUpdates(
            requestID: requestID,
            blobIDs: Array(blobIDs),
            sentBlobIDs: Array(sentBlobIDs)
        ))
    }

    func tspTopLevelMainChildID(
        surfaceID: String,
        incarnation: UInt64,
        nodeID: String,
        completion: @escaping (Result<String?, Error>) -> Void
    ) {
        guard linkState == .connected else {
            completion(.failure(HandleError.disconnected))
            return
        }
        let requestID = UUID()
        pendingTopLevelChildIDs[requestID] = completion
        sendCommand(.tspTopLevelMainChildID(
            requestID: requestID,
            surfaceID: surfaceID,
            incarnation: incarnation,
            nodeID: nodeID
        ))
    }

    func tspSearchUnloaded(
        surfaceID: String,
        incarnation: UInt64,
        childIDs: [String],
        query: String,
        completion: @escaping (Result<(total: Int, hits: [MuxTspSearchHit]), Error>) -> Void
    ) {
        guard linkState == .connected else {
            completion(.failure(HandleError.disconnected))
            return
        }
        let requestID = UUID()
        pendingSearches[requestID] = completion
        sendCommand(.tspSearchUnloaded(
            requestID: requestID,
            surfaceID: surfaceID,
            incarnation: incarnation,
            childIDs: childIDs,
            query: query
        ))
    }

    // MARK: - Socket I/O

    private func installSocketSources(for sockFD: Int32) {
        let tracker = SocketCancelTracker(fd: sockFD)
        socketCancelTracker = tracker

        let rSource = DispatchSource.makeReadSource(fileDescriptor: sockFD, queue: queue)
        readSource = rSource
        rSource.setEventHandler { [weak self] in self?.readReady() }
        rSource.setCancelHandler { [tracker] in
            tracker.remaining -= 1
            if tracker.remaining == 0 {
                close(tracker.fd)
                tracker.onClosed?()
                tracker.onClosed = nil
            }
        }

        let wSource = DispatchSource.makeWriteSource(fileDescriptor: sockFD, queue: queue)
        writeSource = wSource
        wSource.setEventHandler { [weak self] in self?.writeReady() }
        wSource.setCancelHandler { [tracker] in
            tracker.remaining -= 1
            if tracker.remaining == 0 {
                close(tracker.fd)
                tracker.onClosed?()
                tracker.onClosed = nil
            }
        }
        writeArmed = false

        rSource.resume()
    }

    private func teardownSocket(onClosed: (() -> Void)? = nil) {
        let currentFD = fd
        let hadSources = sourcesAttached
        let tracker = socketCancelTracker
        socketCancelTracker = nil
        fd = -1

        if hadSources, let tracker {
            tracker.onClosed = onClosed
            readSource?.cancel()
            readSource = nil
            if let wSource = writeSource {
                if !writeArmed {
                    wSource.resume()
                    writeArmed = true
                }
                wSource.cancel()
                writeSource = nil
            }
            writeArmed = false
            sourcesAttached = false
        } else {
            if currentFD >= 0 { close(currentFD) }
            onClosed?()
        }

        closeAllReceivedFDs()
        clearReassemblers()
        outbound.removeAll(keepingCapacity: false)
        outboundIndex = 0
        outboundOffset = 0
        outboundBytes = 0
    }

    private func closeAllReceivedFDs() {
        for rfd in receivedFDs where rfd >= 0 {
            close(rfd)
        }
        receivedFDs.removeAll(keepingCapacity: false)
    }

    private func clearReassemblers() {
        pendingTsp.removeAll(keepingCapacity: false)
        pendingClipboard.removeAll(keepingCapacity: false)
        pendingScreens.removeAll(keepingCapacity: false)
        pendingPrePublish.removeAll(keepingCapacity: false)
        pendingLazyTransfers.removeAll(keepingCapacity: false)
        pendingLegacyTspChunks.removeAll(keepingCapacity: false)
    }

    private func sendCommand(_ command: MuxHolderCommand) {
        guard linkState == .connected else { return }
        do {
            let encoded = try MuxHolderFrameCodec.encodeCommand(command)
            enqueueOutbound(encoded)
        } catch {
            handleLinkLoss()
        }
    }

    private func enqueueOutbound(_ data: Data) {
        guard linkState == .connected else { return }
        guard outboundBytes <= MuxLimits.holderOutboundQueueBytes - data.count else {
            handleLinkLoss()
            return
        }
        outbound.append(data)
        outboundBytes += data.count
        if !writeArmed {
            writeSource?.resume()
            writeArmed = true
        }
        writeReady()
    }

    private func writeReady() {
        guard linkState == .connected, fd >= 0 else { return }
        while outboundIndex < outbound.count {
            let chunk = outbound[outboundIndex]
            let remaining = chunk.count - outboundOffset
            let written: Int = chunk.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return 0 }
                return handleSocketSend(fd, base.advanced(by: outboundOffset), remaining)
            }
            if written > 0 {
                outboundOffset += written
                outboundBytes -= written
                if outboundOffset >= chunk.count {
                    outbound[outboundIndex] = Data()
                    outboundIndex += 1
                    outboundOffset = 0
                } else {
                    break
                }
            } else if written < 0, errno == EINTR {
                continue
            } else if written < 0, errno == EAGAIN || errno == EWOULDBLOCK {
                break
            } else {
                handleLinkLoss()
                return
            }
        }
        if outboundIndex >= outbound.count {
            outbound.removeAll(keepingCapacity: false)
            outboundIndex = 0
            outboundOffset = 0
            outboundBytes = 0
            if writeArmed {
                writeSource?.suspend()
                writeArmed = false
            }
        } else if outboundIndex >= 64, outboundIndex * 2 >= outbound.count {
            outbound.removeFirst(outboundIndex)
            outboundIndex = 0
        }
    }

    private func readReady() {
        guard linkState == .connected, fd >= 0 else { return }
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var fdsBuf = [Int32](repeating: -1, count: 8)
        var budget = 8
        while budget > 0, linkState == .connected {
            budget -= 1
            var fdCount = 0
            let n = cterm_socket_recv_with_fds(fd, &buffer, buffer.count, &fdsBuf, fdsBuf.count, &fdCount)
            if n > 0 {
                if fdCount > 0 {
                    for i in 0..<fdCount {
                        receivedFDs.append(fdsBuf[i])
                    }
                }
                do {
                    let frames = try decoder.append(Data(bytes: buffer, count: n))
                    for frame in frames {
                        guard linkState == .connected else { return }
                        handleFrame(frame)
                    }
                } catch {
                    handleLinkLoss()
                    return
                }
            } else if n == 0 {
                handleLinkLoss()
                return
            } else if errno == EINTR {
                continue
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                return
            } else {
                // Includes EMSGSIZE (MSG_CTRUNC): disconnect and trigger clean reconnect/re-bootstrap.
                handleLinkLoss()
                return
            }
        }
    }

    // MARK: - Link Loss & Reconnect

    private func handleLinkLoss() {
        guard linkState == .connected else { return }
        linkState = .reconnecting
        teardownSocket()
        failAllPendingRPCs(HandleError.disconnected)
        attemptReconnect()
    }

    private func attemptReconnect(delayMs: UInt32 = 0) {
        let endpointPath = self.endpointPath
        let socketPath = self.socketPath
        let paneID = self.id
        let queue = self.queue
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            if delayMs > 0 { usleep(delayMs * 1000) }
            guard let self else { return }
            let outcome = HolderBlockingIO.connect(path: socketPath)
            switch outcome {
            case .connected(let newFD):
                var newDecoder = MuxFrameDecoder()
                var pending: [MuxFrame] = []
                let deadline = DispatchTime.now() + .seconds(2)
                switch HolderBlockingIO.performHello(
                    fd: newFD,
                    endpointPath: endpointPath,
                    decoder: &newDecoder,
                    pendingFrames: &pending,
                    deadline: deadline
                ) {
                case .success(let hello) where hello.staged && hello.state?.paneID == paneID:
                    let state = hello.state!
                    let finalDecoder = newDecoder
                    let finalPending = pending
                    queue.async { [weak self] in
                        guard let self else {
                            close(newFD)
                            return
                        }
                        guard self.linkState == .reconnecting else {
                            close(newFD)
                            return
                        }
                        self.fd = newFD
                        self.decoder = finalDecoder
                        self.initialFrames = finalPending
                        self.applyFullState(state, build: hello.build)
                        self.linkState = .connected
                        self.attachSources()
                        self.onHolderReconnected?(self.id)
                        if let status = self.exitedStatus, self.published, !self.exitEmitted {
                            self.exitEmitted = true
                            self.onExit?(self.id, status)
                        }
                    }
                    return
                default:
                    close(newFD)
                }
            case .dead:
                // Only confirmed ENOENT / ECONNREFUSED transitions the handle to `.dead`.
                queue.async { [weak self] in
                    guard let self, self.linkState == .reconnecting else { return }
                    self.linkState = .dead
                    let status = self.exitedStatus ?? -1
                    self.exitedStatus = status
                    if !self.exitEmitted {
                        self.exitEmitted = true
                        self.onHolderDead?(self.id, status)
                    }
                }
                return
            case .failed:
                break
            }
            // Transient failure (timeout, busy, handshake error): keep retrying without false exit.
            let nextDelay: UInt32 = delayMs == 0 ? 50 : min(1000, delayMs * 2)
            queue.async { [weak self] in
                guard let self, self.linkState == .reconnecting else { return }
                self.attemptReconnect(delayMs: nextDelay)
            }
        }
    }

    private func applyFullState(_ state: MuxHolderPaneState, build: String) {
        size = state.size
        metadata = state.metadata
        exitedStatus = state.exitedStatus
        retainedTitle = state.retainedTitle
        ompSessionFile = state.ompSessionFile
        atPrompt = state.atPrompt
        awaitingOutputAfterInput = state.awaitingOutputAfterInput
        outputSequence = state.outputSequence
        published = state.published
        prePublishOverflowed = state.prePublishOverflowed
        hasTspState = state.hasTspState
        tspChatSurfaceInfo = state.tspChatSurfaceInfo.map {
            ($0.surfaceID, $0.incarnation, $0.mainChildIDs)
        }
        retainedMemoryBytes = state.retainedMemoryBytes
        holderBuild = build
        childPID = state.childPID
        lastReportedOutputAgeMs = state.lastOutputAgeMs
        lastOutputAgeRecordedNs = DispatchTime.now().uptimeNanoseconds
    }

    private func failAllPendingRPCs(_ error: Error) {
        let sends = pendingControlSends; pendingControlSends.removeAll()
        for cb in sends.values { cb(.failure(error)) }

        let screens = pendingReadScreens; pendingReadScreens.removeAll()
        for cb in screens.values { cb(.failure(ReadScreenError(code: "readScreen", message: error.localizedDescription))) }

        let subs = pendingSubscribeBoundaries; pendingSubscribeBoundaries.removeAll()
        for cb in subs.values { cb(.failure(error)) }

        let snaps = pendingSnapshots; pendingSnapshots.removeAll()
        for cb in snaps.values { cb(.failure(error)) }

        let legacy = pendingLegacyTspNext; pendingLegacyTspNext.removeAll()
        for cb in legacy.values { cb(.failure(error)) }

        let headers = pendingLazyHeaders; pendingLazyHeaders.removeAll()
        for cb in headers.values { cb(.failure(error)) }

        let children = pendingLazyChildren; pendingLazyChildren.removeAll()
        for cb in children.values { cb(.failure(error)) }

        let blobs = pendingLazyBlobs; pendingLazyBlobs.removeAll()
        for cb in blobs.values { cb(.failure(error)) }

        let topIDs = pendingTopLevelChildIDs; pendingTopLevelChildIDs.removeAll()
        for cb in topIDs.values { cb(.failure(error)) }

        let searches = pendingSearches; pendingSearches.removeAll()
        for cb in searches.values { cb(.failure(error)) }
    }

    // MARK: - Incoming Frame Dispatch

    private func handleFrame(_ frame: MuxFrame) {
        guard let tag = MuxHolderFrameTag(rawValue: frame.tag) else {
            handleLinkLoss()
            return
        }
        switch tag {
        case .display:
            onDisplay?(id, frame.payload)
        case .ptyOutput:
            onPtyOutput?(id, frame.payload)
        case .control:
            guard let event = try? MuxHolderFrameCodec.decodeEvent(frame.payload) else {
                handleLinkLoss()
                return
            }
            handleEvent(event)
        case .input, .inputQueued, .interrupt:
            handleLinkLoss()
        }
    }

    private func handleEvent(_ event: MuxHolderEvent) {
        switch event {
        case .helloAck, .helloRejected, .stageResult:
            break

        case .prePublishChunk(let requestID, _, _, let data):
            if let entry = pendingPrePublish[requestID] {
                entry.replay?(data)
            }

        case .publishAck(let requestID):
            published = true
            if let entry = pendingPrePublish.removeValue(forKey: requestID) {
                entry.onComplete?()
            }

        case .inputRejected(let originatorID, let reason):
            onInputRejected?(id, originatorID, reason)

        case .stateUpdate(
            let newSize,
            let newMetadata,
            let newTitle,
            let newAtPrompt,
            let newAwaiting,
            let newSeq,
            let newAgeMs,
            let newHasTsp,
            let newChatInfo,
            let clearChat,
            let newRetainedBytes,
            let newOverflowed,
            let newOmpSessionFile,
            let clearOmpSessionFile
        ):
            if let newSize { size = newSize }
            if let newMetadata {
                let changed = newMetadata != metadata
                metadata = newMetadata
                if changed { onMetadataChanged?(id, newMetadata) }
            }
            if let newTitle { retainedTitle = newTitle }
            if let newAtPrompt { atPrompt = newAtPrompt }
            if let newAwaiting { awaitingOutputAfterInput = newAwaiting }
            if let newSeq { outputSequence = newSeq }
            if let newAgeMs {
                lastReportedOutputAgeMs = newAgeMs
                lastOutputAgeRecordedNs = DispatchTime.now().uptimeNanoseconds
            }
            if let newHasTsp { hasTspState = newHasTsp }
            if clearChat == true {
                tspChatSurfaceInfo = nil
            } else if let newChatInfo {
                tspChatSurfaceInfo = (newChatInfo.surfaceID, newChatInfo.incarnation, newChatInfo.mainChildIDs)
            }
            if let newRetainedBytes { retainedMemoryBytes = newRetainedBytes }
            if let newOverflowed { prePublishOverflowed = newOverflowed }
            if clearOmpSessionFile == true {
                ompSessionFile = nil
            } else if let newOmpSessionFile {
                ompSessionFile = newOmpSessionFile
            }

        case .promptStart:
            atPrompt = true
            onPromptStart?(id)

        case .nonEchoOutput(let seq):
            outputSequence = seq
            lastReportedOutputAgeMs = 0
            lastOutputAgeRecordedNs = DispatchTime.now().uptimeNanoseconds
            onNonEchoOutput?(id, seq)

        case .notification(let title, let body):
            onNotification?(id, title, body)

        case .needsResync:
            onNeedsResync?(id)

        case .exited(let status, _):
            exitedStatus = status
            ompSessionFile = nil
            exitEmitted = true
            onExit?(id, status)

        case .clipboardRequest(let request):
            let assembly = PendingClipboardAssembly(request: request)
            if assembly.expectedNonEmptyCount == 0 {
                let emptyPayloads = request.contents.map { _ in Data() }
                onClipboardRequest?(request, emptyPayloads)
            } else {
                pendingClipboard[request.id] = assembly
            }

        case .clipboardRequestChunk(let requestID, let contentIndex, let offset, let isFinal, let data):
            guard var assembly = pendingClipboard[requestID] else { return }
            var current = assembly.payloads[contentIndex, default: Data()]
            guard current.count == offset,
                  assembly.totalBytes <= MuxLimits.tspMessageBytes - data.count else {
                pendingClipboard.removeValue(forKey: requestID)
                handleLinkLoss()
                return
            }
            current.append(data)
            assembly.payloads[contentIndex] = current
            assembly.totalBytes += data.count
            if isFinal {
                assembly.finishedIndices.insert(contentIndex)
            }
            if assembly.finishedIndices.count >= assembly.expectedNonEmptyCount {
                pendingClipboard.removeValue(forKey: requestID)
                let payloads = assembly.request.contents.indices.map { assembly.payloads[$0] ?? Data() }
                onClipboardRequest?(assembly.request, payloads)
            } else {
                pendingClipboard[requestID] = assembly
            }

        case .tspAppliedChunk(let transferID, let chunk, let kind, let newHasTsp, let newChatInfo, let clearChat):
            if chunk.offset == 0 && chunk.final {
                if let newHasTsp { hasTspState = newHasTsp }
                if clearChat == true {
                    tspChatSurfaceInfo = nil
                } else if let newChatInfo {
                    tspChatSurfaceInfo = (newChatInfo.surfaceID, newChatInfo.incarnation, newChatInfo.mainChildIDs)
                }
                onTspApplied?(chunk, kind ?? .other)
                return
            }
            if chunk.offset == 0 {
                guard chunk.payload.count <= MuxLimits.tspMessageBytes else {
                    handleLinkLoss()
                    return
                }
                pendingTsp[transferID] = PendingTspAssembly(
                    header: chunk,
                    kind: kind ?? .other,
                    hasTspState: newHasTsp ?? hasTspState,
                    chatSurfaceInfo: newChatInfo,
                    clearChatSurface: clearChat,
                    payload: chunk.payload
                )
            } else {
                guard var assembly = pendingTsp[transferID],
                      assembly.payload.count == chunk.offset,
                      assembly.payload.count <= MuxLimits.tspMessageBytes - chunk.payload.count else {
                    pendingTsp.removeValue(forKey: transferID)
                    handleLinkLoss()
                    return
                }
                assembly.payload.append(chunk.payload)
                if chunk.final {
                    pendingTsp.removeValue(forKey: transferID)
                    var full = assembly.header
                    full.offset = 0
                    full.final = true
                    full.payload = assembly.payload
                    full.removedBlobIDs = chunk.removedBlobIDs
                    hasTspState = assembly.hasTspState
                    if assembly.clearChatSurface == true {
                        tspChatSurfaceInfo = nil
                    } else if let info = assembly.chatSurfaceInfo {
                        tspChatSurfaceInfo = (info.surfaceID, info.incarnation, info.mainChildIDs)
                    }
                    onTspApplied?(full, assembly.kind)
                } else {
                    pendingTsp[transferID] = assembly
                }
            }

        case .snapshotBoundary(
            let snapshotID,
            let snapSize,
            let snapMetadata,
            let snapExitStatus,
            let snapRetain,
            let hasCheckpointFD,
            let hasLegacyTsp,
            let errorMessage
        ):
            size = snapSize
            metadata = snapMetadata
            if let snapExitStatus { exitedStatus = snapExitStatus }
            let completion = pendingSnapshots.removeValue(forKey: snapshotID)
            if hasCheckpointFD {
                guard !receivedFDs.isEmpty else {
                    completion?(.failure(HandleError.protocolError("missing checkpoint FD")))
                    handleLinkLoss()
                    return
                }
                let checkpointFD = receivedFDs.removeFirst()
                if let completion {
                    completion(.success(SnapshotResult(
                        size: snapSize,
                        metadata: snapMetadata,
                        exitStatus: snapExitStatus,
                        shouldRetainInViewerOnExit: snapRetain,
                        checkpointFD: checkpointFD,
                        hasLegacyTsp: hasLegacyTsp
                    )))
                } else {
                    close(checkpointFD)
                }
            } else {
                completion?(.failure(HandleError.rpcFailed(errorMessage ?? "checkpoint failed")))
            }

        case .snapshotTspChunk(let snapshotID, let update, let done):
            if done {
                pendingLegacyTspChunks.removeValue(forKey: snapshotID)
                let completion = pendingLegacyTspNext.removeValue(forKey: snapshotID)
                completion?(.success(nil))
                return
            }
            guard let chunk = update else { return }
            if chunk.offset == 0 && chunk.final {
                let completion = pendingLegacyTspNext.removeValue(forKey: snapshotID)
                completion?(.success(chunk))
                return
            }
            var state = pendingLegacyTspChunks[snapshotID] ?? PendingLegacyTspChunk()
            if chunk.offset == 0 {
                state.current = chunk
                state.payload = chunk.payload
            } else if state.current != nil,
                      state.payload.count == chunk.offset,
                      state.payload.count <= MuxLimits.tspMessageBytes - chunk.payload.count {
                state.payload.append(chunk.payload)
            } else {
                pendingLegacyTspChunks.removeValue(forKey: snapshotID)
                handleLinkLoss()
                return
            }
            if chunk.final, var full = state.current {
                pendingLegacyTspChunks.removeValue(forKey: snapshotID)
                full.offset = 0
                full.final = true
                full.payload = state.payload
                full.removedBlobIDs = chunk.removedBlobIDs
                let completion = pendingLegacyTspNext.removeValue(forKey: snapshotID)
                completion?(.success(full))
            } else {
                pendingLegacyTspChunks[snapshotID] = state
            }

        case .screenChunk(let requestID, let offset, _, let data):
            var current = pendingScreens[requestID, default: Data()]
            guard current.count == offset,
                  current.count <= MuxLimits.screenReadBytes - data.count else {
                pendingScreens.removeValue(forKey: requestID)
                handleLinkLoss()
                return
            }
            current.append(data)
            pendingScreens[requestID] = current

        case .controlSubscribeBoundaryResult(let requestID, let state, let hasScreen):
            applyFullState(state, build: holderBuild)
            let screen = pendingScreens.removeValue(forKey: requestID)
            if let completion = pendingSubscribeBoundaries.removeValue(forKey: requestID) {
                completion(.success(SubscribeBoundaryResult(
                    state: state,
                    screenData: hasScreen ? (screen ?? Data()) : nil
                )))
            }

        case .readScreenResult(let requestID, let rows, let columns, let scrollbackRows, let exitStatus, let errCode, let errMessage):
            let screen = pendingScreens.removeValue(forKey: requestID) ?? Data()
            guard let completion = pendingReadScreens.removeValue(forKey: requestID) else { return }
            if let errCode {
                completion(.failure(ReadScreenError(code: errCode, message: errMessage ?? "readScreen failed")))
            } else {
                completion(.success(ReadScreenResult(
                    data: screen,
                    rows: rows ?? size.rows,
                    columns: columns ?? size.columns,
                    scrollbackRows: scrollbackRows ?? 0,
                    exitedStatus: exitStatus
                )))
            }

        case .controlSendResult(let requestID, let status, let outputSeq):
            if let outputSeq { outputSequence = outputSeq }
            if let completion = pendingControlSends.removeValue(forKey: requestID) {
                completion(.success((status: status, outputSequence: outputSeq)))
            }

        case .tspLazyTransferChunk(let requestID, let chunk):
            var transfer = pendingLazyTransfers[requestID] ?? PendingLazyTransfer()
            guard chunk.payload.count <= MuxLimits.tspMessageBytes,
                  transfer.totalBytes <= MuxLimits.retainedBytes - chunk.payload.count else {
                pendingLazyTransfers.removeValue(forKey: requestID)
                handleLinkLoss()
                return
            }
            transfer.totalBytes += chunk.payload.count
            if chunk.offset == 0 && chunk.final {
                transfer.completed.append(chunk)
            } else if chunk.offset == 0 {
                transfer.current = chunk
                transfer.currentPayload = chunk.payload
            } else if var current = transfer.current,
                      transfer.currentPayload.count == chunk.offset,
                      transfer.currentPayload.count <= MuxLimits.tspMessageBytes - chunk.payload.count {
                transfer.currentPayload.append(chunk.payload)
                if chunk.final {
                    current.offset = 0
                    current.final = true
                    current.payload = transfer.currentPayload
                    current.removedBlobIDs = chunk.removedBlobIDs
                    transfer.completed.append(current)
                    transfer.current = nil
                    transfer.currentPayload = Data()
                }
            } else {
                pendingLazyTransfers.removeValue(forKey: requestID)
                handleLinkLoss()
                return
            }
            pendingLazyTransfers[requestID] = transfer

        case .tspLazyRestoreHeaderDone(let requestID, let chatSurfaceID, let chatIncarnation, let added, let capturedSeq):
            let updates = pendingLazyTransfers.removeValue(forKey: requestID)?.completed ?? []
            if let completion = pendingLazyHeaders.removeValue(forKey: requestID) {
                completion(.success((
                    updates: updates,
                    chatSurfaceID: chatSurfaceID,
                    chatIncarnation: chatIncarnation,
                    addedSentBlobIDs: added,
                    capturedThroughSequence: capturedSeq
                )))
            }

        case .tspLazyRestoreMainChildDone(let requestID, let found, let encodedBytes, let added, let capturedSeq):
            let updates = pendingLazyTransfers.removeValue(forKey: requestID)?.completed ?? []
            if let completion = pendingLazyChildren.removeValue(forKey: requestID) {
                if found {
                    completion(.success((
                        updates: updates,
                        encodedBytes: encodedBytes,
                        addedSentBlobIDs: added,
                        capturedThroughSequence: capturedSeq
                    )))
                } else {
                    completion(.success(nil))
                }
            }

        case .tspLazyBlobUpdatesDone(let requestID, let added):
            let updates = pendingLazyTransfers.removeValue(forKey: requestID)?.completed ?? []
            if let completion = pendingLazyBlobs.removeValue(forKey: requestID) {
                completion(.success((updates: updates, addedSentBlobIDs: added)))
            }

        case .tspTopLevelMainChildIDResult(let requestID, let childID):
            if let completion = pendingTopLevelChildIDs.removeValue(forKey: requestID) {
                completion(.success(childID))
            }

        case .tspSearchUnloadedResult(let requestID, let total, let hits):
            if let completion = pendingSearches.removeValue(forKey: requestID) {
                completion(.success((total: total, hits: hits)))
            }
        }
    }
}
